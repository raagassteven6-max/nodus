/**
 * Nodus model-first, provider-second AI router.
 *
 * Routing order:
 *   1. Classify the request into a task class (deterministic; no extra LLM call).
 *   2. Rank model candidates for that task and data class.
 *   3. Resolve each model to eligible provider credentials.
 *   4. Exhaust healthy accounts for that model before moving to the next model.
 *
 * Secrets are read only from Cloudflare Worker bindings. Never pass keys in input.
 */
const GOOGLE_BASE = "https://generativelanguage.googleapis.com/v1beta/models";
const GROQ_CHAT_URL = "https://api.groq.com/openai/v1/chat/completions";
const OPENROUTER_CHAT_URL = "https://openrouter.ai/api/v1/chat/completions";
const OPENROUTER_MODELS_URL = "https://openrouter.ai/api/v1/models?output_modalities=text&input_modalities=text";
const DEFAULT_TIMEOUT_MS = 15_000;
const MAX_TIMEOUT_MS = 30_000;
const EMBEDDING_DIMENSIONS = 768;
const PAID_MAX_TOKENS = 768;
const MODEL_COOLDOWN_MS = 30_000;
const ACCOUNT_COOLDOWN_MS = 60_000;

// Module-local cooldowns are opportunistic per Worker isolate. They prevent
// hot-looping a failed account/model but are not a substitute for shared KV state.
const cooldowns = new Map();

const MODEL_REGISTRY = Object.freeze([
  { id: "gemini-3.8-flash", provider: "google", tasks: ["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction"], rank: { conversation: 1, qa: 1, reasoning: 2, document_analysis: 1, summarization: 1, extraction: 1 } },
  { id: "gemini-3.5-flash-lite", provider: "google", tasks: ["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction"], rank: { conversation: 2, qa: 2, reasoning: 3, document_analysis: 2, summarization: 2, extraction: 2 } },
  { id: "openai/gpt-oss-120b", provider: "groq", tasks: ["reasoning", "document_analysis", "qa"], rank: { reasoning: 1, document_analysis: 2, qa: 3 } },
  { id: "qwen/qwen3.8-27b", provider: "groq", tasks: ["reasoning", "document_analysis", "extraction", "qa"], rank: { reasoning: 2, document_analysis: 1, extraction: 1, qa: 2 } },
  { id: "openai/gpt-oss-20b", provider: "groq", tasks: ["conversation", "qa", "summarization", "extraction"], rank: { conversation: 3, qa: 4, summarization: 3, extraction: 2 } },
  { id: "minimaxai/minimax-m2.7", provider: "groq", tasks: ["reasoning", "document_analysis", "summarization"], rank: { reasoning: 3, document_analysis: 3, summarization: 4 } },
  { id: "meta-models/muse-spark-open", provider: "groq", tasks: ["conversation", "reasoning", "qa"], rank: { conversation: 4, reasoning: 4, qa: 5 } },
  { id: "anthropic/claude-haiku-5.5", provider: "openrouter", tasks: ["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction"], rank: { conversation: 5, qa: 6, reasoning: 5, document_analysis: 5, summarization: 5, extraction: 5 }, paid: true },
]);
const EMBEDDING_MODELS = Object.freeze(["gemini-embedding-2", "gemini-embedding-001"]);

function timeoutMs(options) {
  const value = Number(options?.timeoutMs ?? DEFAULT_TIMEOUT_MS);
  if (!Number.isInteger(value) || value < 1_000 || value > MAX_TIMEOUT_MS) {
    throw new TypeError("timeoutMs must be an integer from 1000 to 30000");
  }
  return value;
}
function messagesFor(input) {
  if (!input || !Array.isArray(input.messages) || input.messages.length === 0) throw new TypeError("messages must be a non-empty array");
  return input.messages.map((message) => {
    if (!message || !["user", "assistant", "model"].includes(message.role) || typeof message.content !== "string" || !message.content.trim()) {
      throw new TypeError("Each message requires a supported role and non-empty content");
    }
    return { role: message.role === "assistant" ? "model" : message.role, content: message.content };
  });
}
function openAiMessages(input) {
  const messages = [];
  if (typeof input.system === "string" && input.system.trim()) messages.push({ role: "system", content: input.system });
  for (const message of messagesFor(input)) messages.push({ role: message.role === "model" ? "assistant" : message.role, content: message.content });
  return messages;
}
function safeReason(error) {
  if (error?.name === "AbortError" || error?.name === "TimeoutError") return "timeout";
  return String(error?.message ?? "request_failed").slice(0, 180);
}
async function requestJson(fetchImpl, url, init, ms) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort("provider timeout"), ms);
  try {
    const response = await fetchImpl(url, { ...init, signal: controller.signal });
    if (!response?.ok) throw new Error(`http_${response?.status ?? "no_response"}`);
    try { return await response.json(); } catch { throw new Error("invalid_json"); }
  } finally { clearTimeout(timer); }
}
function googleText(body) {
  const candidate = body?.candidates?.[0];
  const finish = candidate?.finishReason;
  if (finish && !["STOP", "MAX_TOKENS"].includes(finish)) throw new Error(`blocked_or_incomplete_${String(finish).toLowerCase()}`);
  const text = candidate?.content?.parts?.filter((part) => typeof part.text === "string").map((part) => part.text).join("");
  if (typeof text !== "string" || !text.trim()) throw new Error("empty_response");
  return text;
}
function openAiText(body) {
  const choice = body?.choices?.[0];
  if (choice?.finish_reason === "content_filter") throw new Error("blocked_response");
  const text = choice?.message?.content;
  if (typeof text !== "string" || !text.trim()) throw new Error("empty_response");
  return text;
}
function geminiAccounts(env) {
  return Object.keys(env ?? {})
    .filter((name) => /^GEMINI_API_KEY(?:_\d+)?$/.test(name) && typeof env[name] === "string" && env[name].trim())
    .map((name) => ({ name, key: env[name].trim(), alias: name === "GEMINI_API_KEY" ? "legacy" : name.replace("GEMINI_API_KEY_", "account-") }))
    .sort((a, b) => {
      const an = a.name === "GEMINI_API_KEY" ? 0 : Number(a.name.split("_").pop());
      const bn = b.name === "GEMINI_API_KEY" ? 0 : Number(b.name.split("_").pop());
      return an - bn;
    });
}
function accountFor(env, provider) {
  if (provider === "google") return geminiAccounts(env);
  if (provider === "groq") return env.GROQ_API_KEY ? [{ name: "GROQ_API_KEY", key: env.GROQ_API_KEY, alias: "groq-primary" }] : [];
  if (provider === "openrouter") return env.OPENROUTER_API_KEY ? [{ name: "OPENROUTER_API_KEY", key: env.OPENROUTER_API_KEY, alias: "openrouter-primary" }] : [];
  return [];
}
function taskFor(input, options) {
  if (["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction"].includes(options.task)) return options.task;
  const userText = (input.messages ?? []).filter((m) => m.role === "user").map((m) => m.content).join("\n").toLowerCase();
  if (/extract|return (only )?(json|csv)|structured data|fields? from|classify these/.test(userText)) return "extraction";
  if (/summari[sz]e|tl;dr|key takeaways|executive summary/.test(userText)) return "summarization";
  if (/document|attached file|uploaded file|according to (the )?(file|document)|in the vault|sources? say|cite/.test(userText) || userText.length > 7000 || String(input.system ?? "").length > 9000) return "document_analysis";
  if (/prove|derive|step by step|reason through|debug|root cause|architecture|trade-?offs|compare .*design/.test(userText)) return "reasoning";
  if (/what is|who is|when did|where is|how does|why does|explain/.test(userText)) return "qa";
  return "conversation";
}
function rankedModels(task, options) {
  return MODEL_REGISTRY.filter((model) => model.tasks.includes(task))
    .filter((model) => !model.paid || options.dataClass === "synthetic")
    .sort((a, b) => (a.rank[task] ?? 99) - (b.rank[task] ?? 99));
}
export function providerEligible(env, model, options = {}) {
  if (model.provider === "groq" && env.GROQ_ZDR_CONFIRMED !== "true") return false;
  if (model.provider === "openrouter" && !(env.ALLOW_PAID === "true" && options.dataClass === "synthetic")) return false;
  return true;
}
function cooldownKey(provider, model, account) { return `${provider}:${model}:${account}`; }
function isCoolingDown(key) { return (cooldowns.get(key) ?? 0) > Date.now(); }
function markCooldown(key, reason) {
  if (reason === "http_429" || reason === "http_408" || reason === "timeout") cooldowns.set(key, Date.now() + ACCOUNT_COOLDOWN_MS);
  else if (/^http_5/.test(reason)) cooldowns.set(key, Date.now() + MODEL_COOLDOWN_MS);
}
async function callGoogleChat(account, model, input, fetchImpl, ms) {
  const contents = messagesFor(input).map((message) => ({ role: message.role, parts: [{ text: message.content }] }));
  const body = { contents };
  if (typeof input.system === "string" && input.system.trim()) body.systemInstruction = { parts: [{ text: input.system }] };
  if (input.generationConfig) body.generationConfig = input.generationConfig;
  return googleText(await requestJson(fetchImpl, `${GOOGLE_BASE}/${model}:generateContent`, {
    method: "POST", headers: { "content-type": "application/json", "x-goog-api-key": account.key }, body: JSON.stringify(body),
  }, ms));
}
async function callOpenAiCompatible(url, account, model, input, fetchImpl, ms, paid = false) {
  const body = { model, messages: openAiMessages(input), ...(paid ? { max_tokens: PAID_MAX_TOKENS } : {}) };
  return openAiText(await requestJson(fetchImpl, url, {
    method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${account.key}` }, body: JSON.stringify(body),
  }, ms));
}
function logFailure(logger, provider, model, account, reason) {
  try { logger?.warn?.("nodus_ai_model_failed", { provider, model, account: account.alias, reason }); } catch { /* logging is non-fatal */ }
}

/** Exposed for deterministic tests and operator diagnostics; contains no credentials. */
export function selectModel(input, options = {}) {
  const task = taskFor(input, options);
  return { task, candidates: rankedModels(task, options).map(({ id, provider, paid = false }) => ({ model: id, provider, ...(paid ? { paid: true } : {}) })) };
}

export async function fetchOpenRouterFreeModels(env, options = {}) {
  const account = accountFor(env, "openrouter")[0];
  if (!account) return [];
  const fetchImpl = options.fetch ?? fetch;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort("OpenRouter catalog timeout"), options.timeoutMs ?? 7000);
  try {
    const response = await fetchImpl(OPENROUTER_MODELS_URL, {
      method: "GET",
      headers: { authorization: `Bearer ${account.key}`, accept: "application/json" },
      signal: controller.signal,
    });
    if (!response?.ok) return [];
    const payload = await response.json();
    return (Array.isArray(payload?.data) ? payload.data : [])
      .filter((item) => {
        const id = typeof item?.id === "string" ? item.id : "";
        const input = item?.architecture?.input_modalities ?? [];
        const output = item?.architecture?.output_modalities ?? [];
        const description = String(item?.description ?? "").toLowerCase();
        const promptPrice = Number(item?.pricing?.prompt);
        const completionPrice = Number(item?.pricing?.completion);
        return id.length > 0 && input.includes("text") && output.includes("text") &&
          item?.pricing?.prompt != null && item?.pricing?.completion != null &&
          promptPrice === 0 && completionPrice === 0 &&
          !/(decision model|behavior scoring|scoring model|rerank|embedding|transcri|text.to.speech|only returns the tool call|never generates text)/i.test(description);
      })
      .map((item) => ({
        id: item.id, provider: "openrouter", paid: false, freeTier: item.id.endsWith(":free"),
        name: typeof item.name === "string" ? item.name : item.id,
        contextLength: Number.isFinite(item.context_length) ? item.context_length : null,
        tasks: ["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction"],
      }))
      .sort((a, b) => a.name.localeCompare(b.name));
  } catch {
    return [];
  } finally {
    clearTimeout(timer);
  }
}

export function availableChatModels(env, options = {}) {
  const fixed = MODEL_REGISTRY.filter((model) => providerEligible(env, model, options) && accountFor(env, model.provider).length > 0)
    .map(({ id, provider, paid = false, tasks }) => ({ id, provider, paid, tasks, available: true }));
  const dynamic = (options.openRouterModels ?? []).map((model) => ({
    id: model.id, provider: "openrouter", paid: false, name: model.name, freeTier: model.freeTier, tasks: model.tasks,
    available: providerEligible(env, model, options) && accountFor(env, "openrouter").length > 0,
    unavailableReason: options.dataClass === "private" ? "OpenRouter is restricted to synthetic data by the current privacy policy." : undefined,
  }));
  return [...fixed, ...dynamic];
}

export async function chat(env, input, options = {}) {
  const ms = timeoutMs(options);
  const fetchImpl = options.fetch ?? fetch;
  const logger = options.logger === null ? null : (options.logger ?? console);
  const routing = selectModel(input, options);
  const skipped = [];
  const attempted = new Set();
  const manual = typeof options.modelId === "string" && options.modelId !== "auto";
  const selected = manual ? (MODEL_REGISTRY.find((item) => item.id === options.modelId) ?? (options.openRouterModels ?? []).find((item) => item.id === options.modelId)) : null;
  if (manual && !selected) throw Object.assign(new Error("selected_model_unknown"), { code: "selected_model_unknown" });
  if (manual && !selected.tasks.includes(routing.task)) throw Object.assign(new Error("selected_model_not_supported_for_task"), { code: "selected_model_not_supported_for_task" });
  const candidates = manual ? [{ model: selected.id, provider: selected.provider, ...(selected.paid ? { paid: true } : {}) }] : routing.candidates;
  for (const candidate of candidates) {
    const candidateModel = MODEL_REGISTRY.find((model) => model.id === candidate.model) ??
      (options.openRouterModels ?? []).find((model) => model.id === candidate.model);
    if (!providerEligible(env, candidateModel, options)) {
      if (manual) throw Object.assign(new Error("selected_model_unavailable_policy"), { code: "selected_model_unavailable" });
      skipped.push({ model: candidate.model, reason: candidate.provider === "groq" ? "groq_zdr_not_confirmed" : "paid_fallback_disabled" });
      continue;
    }
    const accounts = accountFor(env, candidate.provider);
    if (!accounts.length) {
      if (manual) throw Object.assign(new Error("selected_model_provider_unavailable"), { code: "selected_model_unavailable" });
      skipped.push({ model: candidate.model, reason: "provider_credentials_missing" });
      continue;
    }
    for (const account of accounts) {
      const key = cooldownKey(candidate.provider, candidate.model, account.alias);
      if (isCoolingDown(key)) {
        if (manual) throw Object.assign(new Error("selected_model_rate_limited_retry_later"), { code: "selected_model_rate_limited" });
        skipped.push({ model: candidate.model, account: account.alias, reason: "account_cooldown" }); continue;
      }
      const attemptId = `${candidate.provider}:${candidate.model}:${account.alias}`;
      if (attempted.has(attemptId)) continue;
      attempted.add(attemptId);
      try {
        const text = candidate.provider === "google"
          ? await callGoogleChat(account, candidate.model, input, fetchImpl, ms)
          : await callOpenAiCompatible(candidate.provider === "groq" ? GROQ_CHAT_URL : OPENROUTER_CHAT_URL, account, candidate.model, input, fetchImpl, ms, candidate.paid);
        return {
          text, provider: candidate.provider, model: candidate.model, task: routing.task,
          account: account.alias, skipped,
          ...(candidate.paid ? { paid: true } : {}),
        };
      } catch (error) {
        const reason = safeReason(error);
        markCooldown(key, reason);
        skipped.push({ model: candidate.model, account: account.alias, reason });
        logFailure(logger, candidate.provider, candidate.model, account, reason);
        if (manual) throw Object.assign(new Error(reason === "http_429" || reason === "http_408" || reason === "timeout" ? "selected_model_rate_limited_retry_later" : "selected_model_request_failed"), { code: reason === "http_429" || reason === "http_408" || reason === "timeout" ? "selected_model_rate_limited" : "selected_model_failed" });
      }
    }
  }
  throw new Error(`All Nodus model routes failed (task=${routing.task}): ${skipped.map((item) => `${item.model}/${item.account ?? "provider"}=${item.reason}`).join("; ")}`);
}

async function embedWithAccount(account, model, text, options, fetchImpl, ms) {
  const result = await requestJson(fetchImpl, `${GOOGLE_BASE}/${model}:embedContent`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-goog-api-key": account.key },
    body: JSON.stringify({ model: `models/${model}`, content: { parts: [{ text }] }, taskType: options.taskType ?? "RETRIEVAL_DOCUMENT", outputDimensionality: EMBEDDING_DIMENSIONS }),
  }, ms);
  const values = result?.embedding?.values;
  if (!Array.isArray(values) || values.length !== EMBEDDING_DIMENSIONS || !values.every((value) => typeof value === "number" && Number.isFinite(value))) throw new Error("invalid_embedding_vector");
  return values;
}
export async function embed(env, text, options = {}) {
  if (typeof text !== "string" || !text.trim()) throw new TypeError("embedding text must be non-empty");
  const ms = timeoutMs(options);
  const fetchImpl = options.fetch ?? fetch;
  const logger = options.logger === null ? null : (options.logger ?? console);
  const skipped = [];
  const accounts = geminiAccounts(env);
  for (const model of EMBEDDING_MODELS) {
    for (const account of accounts) {
      const key = cooldownKey("google", model, account.alias);
      if (isCoolingDown(key)) { skipped.push({ model, account: account.alias, reason: "account_cooldown" }); continue; }
      try {
        const vector = await embedWithAccount(account, model, text, options, fetchImpl, ms);
        return { vector, provider: "google", model, dimensions: EMBEDDING_DIMENSIONS, account: account.alias, skipped };
      } catch (error) {
        const reason = safeReason(error);
        markCooldown(key, reason);
        skipped.push({ model, account: account.alias, reason });
        logFailure(logger, "google", model, account, reason);
      }
    }
  }
  return { unavailable: true, skipped };
}
export async function embedBatch(env, texts, options = {}) {
  if (!Array.isArray(texts) || texts.length < 1 || texts.length > 50 || !texts.every((text) => typeof text === "string" && text.trim())) {
    throw new TypeError("texts must contain 1 to 50 non-empty strings");
  }
  const ms = timeoutMs(options);
  const fetchImpl = options.fetch ?? fetch;
  const logger = options.logger === null ? null : (options.logger ?? console);
  const skipped = [];
  for (const model of EMBEDDING_MODELS) {
    for (const account of geminiAccounts(env)) {
      const key = cooldownKey("google", model, account.alias);
      if (isCoolingDown(key)) { skipped.push({ model, account: account.alias, reason: "account_cooldown" }); continue; }
      try {
        const result = await requestJson(fetchImpl, `${GOOGLE_BASE}/${model}:batchEmbedContents`, {
          method: "POST", headers: { "content-type": "application/json", "x-goog-api-key": account.key },
          body: JSON.stringify({ requests: texts.map((text) => ({
            model: `models/${model}`, content: { parts: [{ text }] },
            taskType: options.taskType ?? "RETRIEVAL_DOCUMENT", outputDimensionality: EMBEDDING_DIMENSIONS,
          })) }),
        }, ms);
        const embeddings = result?.embeddings;
        if (!Array.isArray(embeddings) || embeddings.length !== texts.length || !embeddings.every((item) =>
          Array.isArray(item?.values) && item.values.length === EMBEDDING_DIMENSIONS && item.values.every((value) => typeof value === "number" && Number.isFinite(value)))) {
          throw new Error("invalid_embedding_batch");
        }
        return { embeddings: embeddings.map((item) => ({ vector: item.values, provider: "google", model, dimensions: EMBEDDING_DIMENSIONS })), provider: "google", model, dimensions: EMBEDDING_DIMENSIONS, account: account.alias, skipped };
      } catch (error) {
        const reason = safeReason(error);
        markCooldown(key, reason);
        skipped.push({ model, account: account.alias, reason });
        logFailure(logger, "google", model, account, reason);
      }
    }
  }
  return { unavailable: true, skipped };
}

export const routerModels = Object.freeze({
  chat: Object.freeze({
    google: Object.freeze(MODEL_REGISTRY.filter((item) => item.provider === "google").map((item) => item.id)),
    groq: Object.freeze(MODEL_REGISTRY.filter((item) => item.provider === "groq").map((item) => item.id)),
    paid: MODEL_REGISTRY.find((item) => item.paid)?.id,
  }),
  tasks: Object.freeze(["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction"]),
  registry: MODEL_REGISTRY,
  embeddings: EMBEDDING_MODELS,
  embeddingDimensions: EMBEDDING_DIMENSIONS,
  credentialPattern: "GEMINI_API_KEY or GEMINI_API_KEY_1, GEMINI_API_KEY_2, ...",
});
