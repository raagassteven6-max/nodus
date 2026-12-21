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
  { id: "gemini-3.8-flash", provider: "google", tasks: ["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction", "research"], rank: { conversation: 1, qa: 1, reasoning: 2, document_analysis: 1, summarization: 1, extraction: 1, research: 1 } },
  { id: "gemini-3.5-flash-lite", provider: "google", tasks: ["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction", "research"], rank: { conversation: 2, qa: 2, reasoning: 3, document_analysis: 2, summarization: 2, extraction: 2, research: 3 } },
  { id: "openai/gpt-oss-120b", provider: "groq", tasks: ["reasoning", "document_analysis", "qa", "research"], rank: { reasoning: 1, document_analysis: 2, qa: 3, research: 4 } },
  { id: "qwen/qwen3.8-27b", provider: "groq", tasks: ["reasoning", "document_analysis", "extraction", "qa", "research"], rank: { reasoning: 2, document_analysis: 1, extraction: 1, qa: 2, research: 2 } },
  { id: "openai/gpt-oss-20b", provider: "groq", tasks: ["conversation", "qa", "summarization", "extraction", "research"], rank: { conversation: 3, qa: 4, summarization: 3, extraction: 2 } },
  { id: "minimaxai/minimax-m2.7", provider: "groq", tasks: ["reasoning", "document_analysis", "summarization"], rank: { reasoning: 3, document_analysis: 3, summarization: 4 } },
  { id: "meta-models/muse-spark-open", provider: "groq", tasks: ["conversation", "reasoning", "qa"], rank: { conversation: 4, reasoning: 4, qa: 5 } },
  { id: "aws/nova-micro", name: "Amazon Nova Micro", provider: "aws-bedrock", bedrockModelId: "apac.amazon.nova-micro-v1:0", tasks: ["conversation", "qa", "summarization", "extraction", "research"], rank: { conversation: 6, qa: 6, summarization: 6, extraction: 6, research: 20 }, paid: true, costClass: "credit_backed", price: "$0.042 in / $0.168 out per 1M tokens" },
  { id: "aws/nova-lite", name: "Amazon Nova Lite", provider: "aws-bedrock", bedrockModelId: "apac.amazon.nova-lite-v1:0", tasks: ["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction", "research"], rank: { conversation: 7, qa: 7, reasoning: 8, document_analysis: 8, summarization: 7, extraction: 7, research: 20 }, paid: true, costClass: "credit_backed", price: "$0.072 in / $0.288 out per 1M tokens" },
  { id: "aws/nemotron-nano-3-30b", name: "NVIDIA Nemotron Nano 3 30B", provider: "aws-bedrock", bedrockModelId: "nvidia.nemotron-nano-3-30b", tasks: ["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction", "research"], rank: { conversation: 8, qa: 8, reasoning: 5, document_analysis: 6, summarization: 8, extraction: 6, research: 20 }, paid: true, costClass: "credit_backed", price: "$0.070 in / $0.290 out per 1M tokens" },
  { id: "aws/gpt-oss-20b", name: "OpenAI gpt-oss-20b", provider: "aws-bedrock", bedrockModelId: "openai.gpt-oss-20b-1:0", tasks: ["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction", "research"], rank: { conversation: 9, qa: 9, reasoning: 6, document_analysis: 7, summarization: 9, extraction: 8, research: 20 }, paid: true, costClass: "credit_backed", price: "$0.080 in / $0.360 out per 1M tokens" },
  { id: "aws/glm-4.7-flash", name: "Z.AI GLM 4.7 Flash", provider: "aws-bedrock", bedrockModelId: "zai.glm-4.7-flash", tasks: ["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction", "research"], rank: { conversation: 10, qa: 10, reasoning: 7, document_analysis: 9, summarization: 10, extraction: 9, research: 20 }, paid: true, costClass: "credit_backed", price: "$0.080 in / $0.480 out per 1M tokens" },
  { id: "aws/ministral-14b", name: "Mistral Ministral 14B 3.0", provider: "aws-bedrock", bedrockModelId: "mistral.ministral-3-14b-instruct", tasks: ["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction", "research"], rank: { conversation: 11, qa: 11, reasoning: 9, document_analysis: 10, summarization: 11, extraction: 10, research: 20 }, paid: true, costClass: "credit_backed", price: "$0.240 in / $0.240 out per 1M tokens" },
  { id: "aws/qwen3-next-80b", name: "Qwen3 Next 80B A3B", provider: "aws-bedrock", bedrockModelId: "qwen.qwen3-next-80b-a3b", tasks: ["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction", "research"], rank: { conversation: 12, qa: 12, reasoning: 10, document_analysis: 11, summarization: 12, extraction: 11, research: 20 }, paid: true, costClass: "credit_backed", serviceTier: "flex", price: "Flex $0.090 in / $0.720 out per 1M tokens" },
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
function safeProviderErrorDetail(raw) {
  let parsed;
  try { parsed = JSON.parse(raw); } catch { parsed = null; }
  const code = parsed && typeof parsed === "object"
    ? (parsed.code ?? parsed.__type ?? parsed.Code ?? parsed.error?.code)
    : null;
  const message = parsed && typeof parsed === "object"
    ? (parsed.message ?? parsed.Message ?? parsed.error?.message)
    : null;
  const safeCode = typeof code === "string" ? code.replace(/[^A-Za-z0-9_.#:-]/g, "").slice(0, 72) : "";
  const safeMessage = typeof message === "string"
    ? message.replace(/Bearer\s+[^\s,"]+/gi, "Bearer [redacted]")
      .replace(/(?:AKIA|ASIA)[A-Z0-9]{16}/g, "[redacted]")
      .replace(/[A-Za-z0-9_+/=-]{40,}/g, "[redacted]")
      .replace(/\s+/g, " ").trim().slice(0, 220)
    : "";
  return [safeCode, safeMessage].filter(Boolean).join(":");
}
async function requestJson(fetchImpl, url, init, ms) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort("provider timeout"), ms);
  try {
    const response = await fetchImpl(url, { ...init, signal: controller.signal });
    if (!response?.ok) {
      const raw = await response?.text?.().catch(() => "") ?? "";
      const detail = safeProviderErrorDetail(raw);
      throw new Error(`http_${response?.status ?? "no_response"}${detail ? `:${detail}` : ""}`);
    }
    try { return await response.json(); } catch { throw new Error("invalid_json"); }
  } finally { clearTimeout(timer); }
}
function googleText(body) {
  const candidate = body?.candidates?.[0];
  const finish = candidate?.finishReason;
  if (finish && !["STOP", "MAX_TOKENS"].includes(finish)) throw new Error(`blocked_or_incomplete_${String(finish).toLowerCase()}`);
  const text = candidate?.content?.parts?.filter((part) => typeof part.text === "string").map((part) => part.text).join("");
  if (typeof text !== "string" || !text.trim()) throw new Error("empty_response");
  return { text, partial: finish === "MAX_TOKENS" };
}
function openAiText(body) {
  const choice = body?.choices?.[0];
  if (choice?.finish_reason === "content_filter") throw new Error("blocked_response");
  const text = choice?.message?.content;
  if (typeof text !== "string" || !text.trim()) throw new Error("empty_response");
  return { text, partial: choice?.finish_reason === "length" };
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
function accountFor(env, provider, selectedAccount) {
  if (provider === "google") return geminiAccounts(env);
  if (provider === "groq") {
    const bindings = {
      "GQ-KEY1": { name: "GROQ_API_KEY", alias: "GQ-KEY1" },
      "GQ-KEY2": { name: "GROQ_API_KEY_2", alias: "GQ-KEY2" },
      "GQ-KEY3": { name: "GROQ_API_KEY_3", alias: "GQ-KEY3" },
    };
    if (selectedAccount !== undefined) {
      const selected = bindings[selectedAccount];
      if (!selected) return [];
      const key = env[selected.name];
      return typeof key === "string" && key.trim() ? [{ ...selected, key: key.trim() }] : [];
    }
    return [
      { name: "GROQ_API_KEY", key: env.GROQ_API_KEY, alias: "groq-primary" },
      { name: "GROQ_API_KEY_2", key: env.GROQ_API_KEY_2, alias: "groq-secondary" },
      { name: "GROQ_API_KEY_3", key: env.GROQ_API_KEY_3, alias: "groq-tertiary" },
    ].filter(item => typeof item.key === "string" && item.key.trim());
  }
  if (provider === "aws-bedrock") return typeof env.AWS_BEARER_TOKEN_BEDROCK === "string" && env.AWS_BEARER_TOKEN_BEDROCK.trim()
    ? [{ name: "AWS_BEARER_TOKEN_BEDROCK", key: env.AWS_BEARER_TOKEN_BEDROCK.trim(), alias: "aws-bedrock-api-key" }] : [];
  return [];
}
function taskFor(input, options) {
  if (["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction", "research"].includes(options.task)) return options.task;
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
    .sort((a, b) => (a.rank[task] ?? 99) - (b.rank[task] ?? 99));
}
export function providerEligible(env, model, options = {}) {
  if (model.paid && options.allowPaidFallback === false) return false;
  if (model.provider === "groq" && env.GROQ_ZDR_CONFIRMED !== "true") return false;
  if (model.provider === "aws-bedrock" && env.AWS_BEDROCK_ALLOW_PAID === "false") return false;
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
async function callOpenAiCompatible(url, account, model, input, fetchImpl, ms) {
  const requestedTokens = Number(input.generationConfig?.maxOutputTokens);
  const maxTokens = Number.isInteger(requestedTokens) ? Math.min(8192, Math.max(128, requestedTokens)) : PAID_MAX_TOKENS;
  const body = { model, messages: openAiMessages(input), max_tokens: maxTokens,
    ...(input.generationConfig?.responseMimeType === "application/json" ? { response_format: { type: "json_object" } } : {}) };
  return openAiText(await requestJson(fetchImpl, url, {
    method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${account.key}` }, body: JSON.stringify(body),
  }, ms));
}
function bedrockText(body) {
  const message = body?.output?.message;
  const text = Array.isArray(message?.content) ? message.content.filter((part) => typeof part?.text === "string").map((part) => part.text).join("") : "";
  if (body?.stopReason === "guardrail_intervened" || body?.stopReason === "content_filtered") throw new Error("blocked_response");
  if (!text.trim()) throw new Error("empty_response");
  return { text, partial: body?.stopReason === "max_tokens" };
}
async function callBedrockConverse(account, model, input, fetchImpl, ms, env) {
  const region = typeof env.AWS_BEDROCK_REGION === "string" && env.AWS_BEDROCK_REGION.trim() ? env.AWS_BEDROCK_REGION.trim() : "ap-northeast-1";
  const messages = messagesFor(input).map((message) => ({
    role: message.role === "model" ? "assistant" : message.role,
    content: [{ text: message.content }],
  }));
  const body = {
    messages,
    inferenceConfig: { maxTokens: Number.isInteger(Number(input.generationConfig?.maxOutputTokens)) ? Math.min(3072, Math.max(128, Number(input.generationConfig.maxOutputTokens))) : PAID_MAX_TOKENS },
    ...(model.serviceTier ? { serviceTier: { type: model.serviceTier } } : {}),
    ...(typeof input.system === "string" && input.system.trim() ? { system: [{ text: input.system }] } : {}),
  };
  const url = `https://bedrock-runtime.${region}.amazonaws.com/model/${model.bedrockModelId}/converse`;
  return bedrockText(await requestJson(fetchImpl, url, {
    method: "POST",
    headers: { "content-type": "application/json", authorization: `Bearer ${account.key}` },
    body: JSON.stringify(body),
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

export function availableChatModels(env, options = {}) {
  return MODEL_REGISTRY
    .filter((model) => providerEligible(env, model, options) && accountFor(env, model.provider).length > 0)
    .map(({ id, name, provider, paid = false, tasks, costClass, price }) => ({
      id, name: name ?? id, provider, paid, costClass: costClass ?? "free_tier",
      ...(price ? { price } : {}), tasks, available: true,
    }));
}

export async function chat(env, input, options = {}) {
  const ms = timeoutMs(options);
  const fetchImpl = options.fetch ?? fetch;
  const logger = options.logger === null ? null : (options.logger ?? console);
  const routing = selectModel(input, options);
  const skipped = [];
  const attempted = new Set();
  const manual = typeof options.modelId === "string" && options.modelId !== "auto";
  const selected = manual ? MODEL_REGISTRY.find((item) => item.id === options.modelId) : null;
  if (manual && !selected) throw Object.assign(new Error("selected_model_unknown"), { code: "selected_model_unknown" });
  if (manual && !selected.tasks.includes(routing.task)) throw Object.assign(new Error("selected_model_not_supported_for_task"), { code: "selected_model_not_supported_for_task" });
  const candidates = manual ? [{ model: selected.id, provider: selected.provider, ...(selected.paid ? { paid: true } : {}) }] : routing.candidates;
  for (const candidate of candidates) {
    const candidateModel = MODEL_REGISTRY.find((model) => model.id === candidate.model);
    if (!providerEligible(env, candidateModel, options)) {
      if (manual) throw Object.assign(new Error("selected_model_unavailable_policy"), { code: "selected_model_unavailable" });
      skipped.push({ model: candidate.model, reason: candidate.provider === "groq" ? "groq_zdr_not_confirmed" : "aws_paid_fallback_disabled" });
      continue;
    }
    const accounts = accountFor(env, candidate.provider, candidate.provider === "groq" ? options.groqAccountId : undefined);
    if (!accounts.length) {
      if (manual && candidate.provider === "groq" && options.groqAccountId !== undefined) {
        throw Object.assign(new Error("selected_groq_account_unavailable"), { code: "selected_account_unavailable" });
      }
      if (manual) throw Object.assign(new Error("selected_model_provider_unavailable"), { code: "selected_model_unavailable" });
      skipped.push({ model: candidate.model, reason: "provider_credentials_missing" });
      continue;
    }
    for (const account of accounts) {
      const key = cooldownKey(candidate.provider, candidate.model, account.alias);
      if (isCoolingDown(key)) {
        if (manual && account === accounts.at(-1)) throw Object.assign(new Error("selected_model_rate_limited_retry_later"), { code: "selected_model_rate_limited" });
        skipped.push({ model: candidate.model, account: account.alias, reason: "account_cooldown" }); continue;
      }
      const attemptId = `${candidate.provider}:${candidate.model}:${account.alias}`;
      if (attempted.has(attemptId)) continue;
      attempted.add(attemptId);
      try {
        const generated = candidate.provider === "google"
          ? await callGoogleChat(account, candidate.model, input, fetchImpl, ms)
          : candidate.provider === "groq"
            ? await callOpenAiCompatible(GROQ_CHAT_URL, account, candidate.model, input, fetchImpl, ms)
            : await callBedrockConverse(account, candidateModel, input, fetchImpl, ms, env);
        return {
          text: generated.text, provider: candidate.provider, model: candidate.model, task: routing.task,
          account: account.alias, skipped,
          ...(generated.partial ? { partial: true } : {}),
          ...(candidate.paid ? { paid: true, costClass: candidateModel.costClass ?? "paid" } : { costClass: "free_tier" }),
        };
      } catch (error) {
        const reason = safeReason(error);
        markCooldown(key, reason);
        skipped.push({ model: candidate.model, account: account.alias, reason });
        logFailure(logger, candidate.provider, candidate.model, account, reason);
        if (manual && account === accounts.at(-1)) throw Object.assign(new Error(reason === "http_429" || reason === "http_408" || reason === "timeout" ? "selected_model_rate_limited_retry_later" : "selected_model_request_failed"), { code: reason === "http_429" || reason === "http_408" || reason === "timeout" ? "selected_model_rate_limited" : "selected_model_failed", safeReason: reason });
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
    awsBedrock: Object.freeze(MODEL_REGISTRY.filter((item) => item.provider === "aws-bedrock").map((item) => item.id)),
  }),
  tasks: Object.freeze(["conversation", "qa", "reasoning", "document_analysis", "summarization", "extraction", "research"]),
  registry: MODEL_REGISTRY,
  embeddings: EMBEDDING_MODELS,
  embeddingDimensions: EMBEDDING_DIMENSIONS,
  credentialPattern: "Gemini/Groq free-tier keys; AWS_BEARER_TOKEN_BEDROCK for credit-backed/paid fallback",
});
