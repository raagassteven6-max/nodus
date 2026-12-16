import test from "node:test";
import assert from "node:assert/strict";
import { chat, selectModel, embed, routerModels, availableChatModels } from "../../../model_route/ai-router.mjs";

const okGoogle = (text = "ok") => Response.json({
  candidates: [{ finishReason: "STOP", content: { parts: [{ text }] } }],
});

test("classifies task and ranks models before provider resolution", () => {
  const reasoning = selectModel({ messages: [{ role: "user", content: "Compare these architectures and reason through the trade-offs step by step." }] });
  assert.equal(reasoning.task, "reasoning");
  assert.equal(reasoning.candidates[0].model, "openai/gpt-oss-120b");
  const summary = selectModel({ messages: [{ role: "user", content: "Summarize this document into key takeaways." }] });
  assert.equal(summary.task, "summarization");
  assert.equal(summary.candidates[0].model, "gemini-3.8-flash");
  assert.equal(routerModels.embeddingDimensions, 768);
});

test("tries every Gemini account for the selected model before changing models", async () => {
  const calls = [];
  const result = await chat({
    GEMINI_API_KEY_1: "secret-one",
    GEMINI_API_KEY_2: "secret-two",
  }, {
    messages: [{ role: "user", content: "Hello there." }],
  }, {
    logger: null,
    fetch: async (url, init) => {
      calls.push({ url: String(url), key: new Headers(init.headers).get("x-goog-api-key") });
      if (calls.length === 1) return new Response("rate limited", { status: 429 });
      return okGoogle("account two worked");
    },
  });
  assert.equal(result.text, "account two worked");
  assert.equal(result.model, "gemini-3.8-flash");
  assert.equal(result.account, "account-2");
  assert.deepEqual(calls.map((call) => call.key), ["secret-one", "secret-two"]);
  assert.ok(calls.every((call) => call.url.includes("/gemini-3.8-flash:generateContent")));
});

test("does not route private Vault data to Groq unless ZDR is explicitly confirmed", async () => {
  const calls = [];
  const result = await chat({
    GEMINI_API_KEY: "google-key",
    GROQ_API_KEY: "groq-key",
    GROQ_ZDR_CONFIRMED: "false",
  }, {
    messages: [{ role: "user", content: "Hello there." }],
  }, {
    logger: null,
    fetch: async (url) => {
      calls.push(String(url));
      return okGoogle("private data stayed on Google");
    },
  });
  assert.equal(result.provider, "google");
  assert.equal(calls.some((url) => url.includes("groq.com")), false);
});

test("routes by model rank, then uses the eligible provider adapter", async () => {
  const calls = [];
  const result = await chat({
    GEMINI_API_KEY: "google-key",
    GROQ_API_KEY: "groq-key",
    GROQ_ZDR_CONFIRMED: "true",
  }, {
    messages: [{ role: "user", content: "Hello there." }],
  }, {
    logger: null,
    fetch: async (url, init) => {
      const target = String(url);
      calls.push(target);
      if (target.includes("generativelanguage.googleapis.com")) return new Response("unavailable", { status: 503 });
      return Response.json({ choices: [{ finish_reason: "stop", message: { content: "groq fallback" } }] });
    },
  });
  assert.equal(result.provider, "groq");
  assert.equal(result.model, "openai/gpt-oss-20b");
  assert.equal(result.text, "groq fallback");
  const firstGroq = calls.findIndex((url) => url.includes("groq.com"));
  assert.equal(firstGroq, 2);
  assert.ok(calls.slice(0, firstGroq).every((url) => url.includes("generativelanguage.googleapis.com")));
});

test("paid OpenRouter model remains synthetic-only and opt-in", async () => {
  let called = false;
  const env = { OPENROUTER_API_KEY: "router-key", ALLOW_PAID: "true" };
  const input = { messages: [{ role: "user", content: "Hello." }] };
  await assert.rejects(() => chat(env, input, {
    dataClass: "private",
    logger: null,
    fetch: async () => { called = true; throw new Error("must not be called"); },
  }), /All Nodus model routes failed/);
  assert.equal(called, false);
});

test("embedding key pool fails over between accounts without changing vector model", async () => {
  const keys = [];
  const result = await embed({
    GEMINI_API_KEY_3: "key-three",
    GEMINI_API_KEY_4: "key-four",
  }, "document passage", {
    logger: null,
    fetch: async (_url, init) => {
      keys.push(new Headers(init.headers).get("x-goog-api-key"));
      if (keys.length === 1) return new Response("quota", { status: 429 });
      return Response.json({ embedding: { values: Array(768).fill(0.25) } });
    },
  });
  assert.deepEqual(keys, ["key-three", "key-four"]);
  assert.equal(result.model, "gemini-embedding-2");
  assert.equal(result.vector.length, 768);
  assert.equal(result.account, "account-4");
});


test("manual model selection calls only the chosen Groq model when ZDR is confirmed", async () => {
  const calls = [];
  const result = await chat({ GROQ_API_KEY: "groq-key", GROQ_ZDR_CONFIRMED: "true" }, {
    messages: [{ role: "user", content: "Hello there." }],
  }, {
    modelId: "openai/gpt-oss-20b", logger: null,
    fetch: async (url, init) => {
      calls.push({ url: String(url), body: JSON.parse(init.body) });
      return Response.json({ choices: [{ finish_reason: "stop", message: { content: "chosen model" } }] });
    },
  });
  assert.equal(result.provider, "groq");
  assert.equal(result.model, "openai/gpt-oss-20b");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].body.model, "openai/gpt-oss-20b");
});

test("manual model selection never silently falls back after a provider rate limit", async () => {
  const calls = [];
  await assert.rejects(() => chat({
    GEMINI_API_KEY: "google-key", GROQ_API_KEY: "groq-key", GROQ_ZDR_CONFIRMED: "true",
  }, { messages: [{ role: "user", content: "Hello there." }] }, {
    modelId: "openai/gpt-oss-20b", logger: null,
    fetch: async (url) => { calls.push(String(url)); return new Response("limited", { status: 429 }); },
  }), (error) => error.code === "selected_model_rate_limited");
  assert.equal(calls.length, 1);
  assert.ok(calls[0].includes("groq.com"));
});

test("private chat model catalog includes only providers with credentials and policy eligibility", async () => {
  const models = availableChatModels({
    GEMINI_API_KEY: "google-key", GROQ_API_KEY: "groq-key",
    GROQ_ZDR_CONFIRMED: "true", OPENROUTER_API_KEY: "router-key", ALLOW_PAID: "false",
  }, { dataClass: "private" });
  assert.ok(models.some((model) => model.provider === "google"));
  assert.ok(models.some((model) => model.provider === "groq"));
  assert.equal(models.some((model) => model.provider === "openrouter"), false);
});

test("manual model selection rejects unknown or policy-ineligible models", async () => {
  const input = { messages: [{ role: "user", content: "Hello there." }] };
  await assert.rejects(() => chat({}, input, { modelId: "not-a-model", logger: null }), (error) => error.code === "selected_model_unknown");
  await assert.rejects(() => chat({ OPENROUTER_API_KEY: "router-key", ALLOW_PAID: "false" }, input, {
    modelId: "anthropic/claude-haiku-5.5", dataClass: "private", logger: null,
  }), (error) => error.code === "selected_model_unavailable");
});
