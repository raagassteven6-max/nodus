/**
 * Nodus AI router — Cloudflare Workers, dependency-free fetch adapters.
 *
 * Public API:
 *   chat(env, input, options?)
 *   embed(env, text, options?)
 *
 * Secrets are read only from Worker env bindings. Never pass secrets in input.
 */
const GOOGLE_CHAT = [
  // Confirmed current Google API model identifiers as of 2026-12-13.
  "gemini-3.8-flash",
  "gemini-3.5-flash-lite",
];
const GROQ_CHAT = [
  "openai/gpt-oss-120b",
  "qwen/qwen3.8-27b",
  "openai/gpt-oss-20b",
  "minimaxai/minimax-m2.7",
  "meta-models/muse-spark-open",
];
const PAID_CHAT = "anthropic/claude-haiku-5.5";
const EMBEDDING_MODELS = ["gemini-embedding-2", "gemini-embedding-001"];
const GOOGLE_BASE = "https://generativelanguage.googleapis.com/v1beta/models";
const GROQ_CHAT_URL = "https://api.groq.com/openai/v1/chat/completions";
const OPENROUTER_CHAT_URL = "https://openrouter.ai/api/v1/chat/completions";
const DEFAULT_TIMEOUT_MS = 15_000;
const MAX_TIMEOUT_MS = 30_000;
const EMBEDDING_DIMENSIONS = 768;
const PAID_MAX_TOKENS = 768;

function timeoutMs(options) {
  const value = Number(options?.timeoutMs ?? DEFAULT_TIMEOUT_MS);
  if (!Number.isInteger(value) || value < 1_000 || value > MAX_TIMEOUT_MS) {
    throw new TypeError("timeoutMs must be an integer from 1000 to 30000");
  }
  return value;
}

function messagesFor(input) {
  if (!input || !Array.isArray(input.messages) || input.messages.length === 0) {
    throw new TypeError("messages must be a non-empty array");
  }
  return input.messages.map((message) => {
    if (!message || !["user", "assistant", "model"].includes(message.role) ||
        typeof message.content !== "string" || !message.content.trim()) {
      throw new TypeError("Each message requires a supported role and non-empty content");
    }
    return { role: message.role === "assistant" ? "model" : message.role, content: message.content };
  });
}

function openAiMessages(input) {
  const messages = [];
  if (typeof input.system === "string" && input.system.trim()) {
    messages.push({ role: "system", content: input.system });
  }
  for (const message of messagesFor(input)) {
    messages.push({ role: message.role === "model" ? "assistant" : message.role, content: message.content });
  }
  return messages;
}

function safeReason(error) {
  if (error?.name === "AbortError" || error?.name === "TimeoutError") return "timeout";
  const message = String(error?.message ?? "request failed");
  return message.slice(0, 180);
}

async function requestJson(fetchImpl, url, init, ms) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort("provider timeout"), ms);
  try {
    const response = await fetchImpl(url, { ...init, signal: controller.signal });
    if (!response || !response.ok) {
      const status = response?.status ?? "no-response";
      throw new Error(`http_${status}`);
    }
    let body;
    try {
      body = await response.json();
    } catch {
      throw new Error("invalid_json");
    }
    return body;
  } finally {
    clearTimeout(timer);
  }
}

function googleText(body) {
  const candidate = body?.candidates?.[0];
  const finish = candidate?.finishReason;
  if (finish && !["STOP", "MAX_TOKENS"].includes(finish)) {
    throw new Error(`blocked_or_incomplete_${String(finish).toLowerCase()}`);
  }
  const text = candidate?.content?.parts
    ?.filter((part) => typeof part.text === "string")
    .map((part) => part.text)
    .join("");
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

async function callGoogleChat(env, model, input, fetchImpl, ms) {
  const key = env.GEMINI_API_KEY;
  if (!key) throw new Error("missing_api_key");
  const contents = messagesFor(input).map((message) => ({
    role: message.role,
    parts: [{ text: message.content }],
  }));
  const body = { contents };
  if (typeof input.system === "string" && input.system.trim()) {
    body.systemInstruction = { parts: [{ text: input.system }] };
  }
  if (input.generationConfig) body.generationConfig = input.generationConfig;
  const result = await requestJson(fetchImpl, `${GOOGLE_BASE}/${model}:generateContent`, {
    method: "POST",
    headers: { "content-type": "application/json", "x-goog-api-key": key },
    body: JSON.stringify(body),
  }, ms);
  return googleText(result);
}

async function callOpenAiCompatible(url, key, model, input, fetchImpl, ms, paid = false) {
  if (!key) throw new Error("missing_api_key");
  const body = {
    model,
    messages: openAiMessages(input),
    ...(paid ? { max_tokens: PAID_MAX_TOKENS } : {}),
  };
  const result = await requestJson(fetchImpl, url, {
    method: "POST",
    headers: { "content-type": "application/json", authorization: `Bearer ${key}` },
    body: JSON.stringify(body),
  }, ms);
  return openAiText(result);
}

function logFailure(logger, provider, model, reason) {
  // Deliberately excludes prompt, response body, headers and secret values.
  try { logger?.warn?.("nodus_ai_model_failed", { provider, model, reason }); } catch { /* logging is non-fatal */ }
}

export async function chat(env, input, options = {}) {
  const ms = timeoutMs(options);
  const fetchImpl = options.fetch ?? fetch;
  const logger = options.logger === null ? null : (options.logger ?? console);
  const skipped = [];
  const attempts = [
    ...GOOGLE_CHAT.map((model) => ({
      provider: "google", model,
      run: () => callGoogleChat(env, model, input, fetchImpl, ms),
    })),
  ];
  // Groq is eligible only after the account's Zero Data Retention setting has
  // been independently verified and explicitly recorded in this Worker variable.
  if (env.GROQ_ZDR_CONFIRMED === "true") {
    attempts.push(...GROQ_CHAT.map((model) => ({
      provider: "groq", model,
      run: () => callOpenAiCompatible(GROQ_CHAT_URL, env.GROQ_API_KEY, model, input, fetchImpl, ms),
    })));
  } else {
    for (const model of GROQ_CHAT) skipped.push({ model, reason: "groq_zdr_not_confirmed" });
  }

  // OpenRouter is restricted to synthetic data. dataClass is an internal
  // server-side option; callers must never derive it from a client request.
  if (env.ALLOW_PAID === "true" && options.dataClass === "synthetic") {
    attempts.push({
      provider: "openrouter", model: PAID_CHAT, paid: true,
      run: () => callOpenAiCompatible(OPENROUTER_CHAT_URL, env.OPENROUTER_API_KEY, PAID_CHAT, input, fetchImpl, ms, true),
    });
  } else if (env.ALLOW_PAID !== "true") {
    skipped.push({ model: PAID_CHAT, reason: "paid_fallback_disabled" });
  } else {
    skipped.push({ model: PAID_CHAT, reason: "openrouter_synthetic_only" });
  }

  for (const candidate of attempts) {
    try {
      const text = await candidate.run();
      return {
        text,
        provider: candidate.provider,
        model: candidate.model,
        skipped,
        ...(candidate.paid ? { paid: true } : {}),
      };
    } catch (error) {
      const reason = safeReason(error);
      skipped.push({ model: candidate.model, reason });
      logFailure(logger, candidate.provider, candidate.model, reason);
    }
  }
  throw new Error(`All Nodus chat models failed: ${skipped.map((item) => `${item.model}=${item.reason}`).join("; ")}`);
}

export async function embed(env, text, options = {}) {
  if (typeof text !== "string" || !text.trim()) throw new TypeError("embedding text must be non-empty");
  const ms = timeoutMs(options);
  const fetchImpl = options.fetch ?? fetch;
  const logger = options.logger === null ? null : (options.logger ?? console);
  const skipped = [];

  for (const model of EMBEDDING_MODELS) {
    try {
      if (!env.GEMINI_API_KEY) throw new Error("missing_api_key");
      const result = await requestJson(fetchImpl, `${GOOGLE_BASE}/${model}:embedContent`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-goog-api-key": env.GEMINI_API_KEY },
        body: JSON.stringify({
          model: `models/${model}`,
          content: { parts: [{ text }] },
          taskType: options.taskType ?? "RETRIEVAL_DOCUMENT",
          outputDimensionality: EMBEDDING_DIMENSIONS,
        }),
      }, ms);
      const values = result?.embedding?.values;
      if (!Array.isArray(values) || values.length !== EMBEDDING_DIMENSIONS ||
          !values.every((value) => typeof value === "number" && Number.isFinite(value))) {
        throw new Error("invalid_embedding_vector");
      }
      return { vector: values, provider: "google", model, dimensions: EMBEDDING_DIMENSIONS, skipped };
    } catch (error) {
      const reason = safeReason(error);
      skipped.push({ model, reason });
      logFailure(logger, "google", model, reason);
    }
  }
  return { unavailable: true, skipped };
}

export async function embedBatch(env, texts, options = {}) {
  if (!Array.isArray(texts) || texts.length < 1 || texts.length > 50 ||
      !texts.every((text) => typeof text === "string" && text.trim())) {
    throw new TypeError("texts must contain 1 to 50 non-empty strings");
  }
  const ms = timeoutMs(options);
  const fetchImpl = options.fetch ?? fetch;
  const logger = options.logger === null ? null : (options.logger ?? console);
  const skipped = [];
  for (const model of EMBEDDING_MODELS) {
    try {
      if (!env.GEMINI_API_KEY) throw new Error("missing_api_key");
      const result = await requestJson(fetchImpl, `${GOOGLE_BASE}/${model}:batchEmbedContents`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-goog-api-key": env.GEMINI_API_KEY },
        body: JSON.stringify({
          requests: texts.map((text) => ({
            model: `models/${model}`,
            content: { parts: [{ text }] },
            taskType: options.taskType ?? "RETRIEVAL_DOCUMENT",
            outputDimensionality: EMBEDDING_DIMENSIONS,
          })),
        }),
      }, ms);
      const embeddings = result?.embeddings;
      if (!Array.isArray(embeddings) || embeddings.length !== texts.length ||
          !embeddings.every((item) => Array.isArray(item?.values) &&
            item.values.length === EMBEDDING_DIMENSIONS &&
            item.values.every((value) => typeof value === "number" && Number.isFinite(value)))) {
        throw new Error("invalid_embedding_batch");
      }
      return {
        embeddings: embeddings.map((item) => ({
          vector: item.values, provider: "google", model,
          dimensions: EMBEDDING_DIMENSIONS,
        })),
        provider: "google", model, dimensions: EMBEDDING_DIMENSIONS, skipped,
      };
    } catch (error) {
      const reason = safeReason(error);
      skipped.push({ model, reason });
      logFailure(logger, "google", model, reason);
    }
  }
  return { unavailable: true, skipped };
}

export const routerModels = Object.freeze({
  chat: Object.freeze({
    google: Object.freeze([...GOOGLE_CHAT]),
    groq: Object.freeze([...GROQ_CHAT]),
    paid: PAID_CHAT,
  }),
  embeddings: Object.freeze([...EMBEDDING_MODELS]),
  embeddingDimensions: EMBEDDING_DIMENSIONS,
});
