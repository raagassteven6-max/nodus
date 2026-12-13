import test from "node:test";
import assert from "node:assert/strict";
import { chat, embed, embedBatch, routerModels } from "./ai-router.mjs";

const ok = (body) => new Response(JSON.stringify(body), { status: 200 });
const fail = (status) => new Response("provider error", { status });

function googleSuccess(text = "hello") {
  return ok({ candidates: [{ finishReason: "STOP", content: { parts: [{ text }] } }] });
}
function openAiSuccess(text = "hello") {
  return ok({ choices: [{ finish_reason: "stop", message: { content: text } }] });
}

test("Google first-model 429 falls through to next Google model", async () => {
  const calls = [];
  const result = await chat({ GEMINI_API_KEY: "g", GROQ_API_KEY: "r", GROQ_ZDR_CONFIRMED: "true" }, {
    system: "sys", messages: [{ role: "user", content: "hi" }],
  }, {
    logger: null,
    fetch: async (url) => {
      calls.push(url);
      return calls.length === 1 ? fail(429) : googleSuccess("second");
    },
  });
  assert.equal(result.text, "second");
  assert.equal(result.model, routerModels.chat.google[1]);
  assert.equal(calls.length, 2);
  assert.equal(new Set(calls).size, calls.length);
});

test("all Google candidates fail, then Groq is attempted", async () => {
  const calls = [];
  const result = await chat({ GEMINI_API_KEY: "g", GROQ_API_KEY: "r", GROQ_ZDR_CONFIRMED: "true" }, {
    messages: [{ role: "user", content: "hi" }],
  }, {
    logger: null,
    fetch: async (url) => {
      calls.push(url);
      return url.includes("generativelanguage") ? fail(503) : openAiSuccess("groq");
    },
  });
  assert.equal(result.provider, "groq");
  assert.equal(result.text, "groq");
  assert.equal(calls.length, routerModels.chat.google.length + 1);
});

test("paid OpenRouter fallback is used only when explicitly enabled", async () => {
  const urlsOff = [];
  await assert.rejects(
    chat({ GEMINI_API_KEY: "g", GROQ_API_KEY: "r", OPENROUTER_API_KEY: "o" }, {
      messages: [{ role: "user", content: "hi" }],
    }, { logger: null, fetch: async (url) => { urlsOff.push(url); return fail(503); } }),
    /All Nodus chat models failed/,
  );
  assert.equal(urlsOff.some((url) => url.includes("openrouter")), false);

  let paidBody;
  const result = await chat({
    GEMINI_API_KEY: "g", GROQ_API_KEY: "r", GROQ_ZDR_CONFIRMED: "true", OPENROUTER_API_KEY: "o", ALLOW_PAID: "true",
  }, { messages: [{ role: "user", content: "hi" }] }, { dataClass: "synthetic",
    logger: null,
    fetch: async (url, init) => {
      if (url.includes("openrouter")) {
        paidBody = JSON.parse(init.body);
        return openAiSuccess("paid");
      }
      return fail(503);
    },
  });
  assert.equal(result.provider, "openrouter");
  assert.equal(result.paid, true);
  assert.equal(paidBody.model, "anthropic/claude-haiku-5.5");
  assert.equal(paidBody.max_tokens, 768);
});

test("embedding fallback returns model identity and fixed 768 dimensions", async () => {
  const calls = [];
  const result = await embed({ GEMINI_API_KEY: "g" }, "document text", {
    logger: null,
    fetch: async (url, init) => {
      calls.push({ url, body: JSON.parse(init.body) });
      if (calls.length === 1) return fail(429);
      return ok({ embedding: { values: Array(768).fill(0.125) } });
    },
  });
  assert.equal(result.model, "gemini-embedding-001");
  assert.equal(result.dimensions, 768);
  assert.equal(result.vector.length, 768);
  assert.equal(calls[1].body.outputDimensionality, 768);
  assert.equal(new Set(calls.map((call) => call.url)).size, 2);
});

test("embedding returns unavailable rather than using paid or non-Google providers", async () => {
  const calls = [];
  const result = await embed({ GEMINI_API_KEY: "g", OPENROUTER_API_KEY: "o" }, "text", {
    logger: null,
    fetch: async (url) => { calls.push(url); return fail(503); },
  });
  assert.equal(result.unavailable, true);
  assert.equal(calls.length, 2);
  assert.ok(calls.every((url) => url.includes("generativelanguage")));
});

test("no model is attempted twice, including missing-key skips", async () => {
  const calls = [];
  const result = await chat({}, { messages: [{ role: "user", content: "hi" }] }, {
    logger: null,
    fetch: async (url) => { calls.push(url); return fail(500); },
  }).catch((error) => error);
  assert.match(result.message, /All Nodus chat models failed/);
  assert.equal(calls.length, 0);
  assert.equal(routerModels.chat.google.length + routerModels.chat.groq.length,
    new Set([...routerModels.chat.google, ...routerModels.chat.groq]).size);
});

test("blocked and empty responses are treated as model failures", async () => {
  let count = 0;
  const result = await chat({ GEMINI_API_KEY: "g" }, {
    messages: [{ role: "user", content: "hi" }],
  }, {
    logger: null,
    fetch: async () => {
      count += 1;
      return count === 1
        ? ok({ candidates: [{ finishReason: "SAFETY", content: { parts: [] } }] })
        : googleSuccess("recovered");
    },
  });
  assert.equal(result.text, "recovered");
  assert.equal(result.skipped.find((item) => item.model === routerModels.chat.google[0]).reason, "blocked_or_incomplete_safety");
});


test("Groq is skipped unless account-level ZDR is explicitly confirmed", async () => {
  const calls = [];
  await assert.rejects(
    chat({ GEMINI_API_KEY: "g", GROQ_API_KEY: "r" }, {
      messages: [{ role: "user", content: "private vault text" }],
    }, {
      logger: null,
      fetch: async (url) => { calls.push(url); return fail(503); },
    }),
    /groq_zdr_not_confirmed/,
  );
  assert.ok(calls.every((url) => url.includes("generativelanguage")));
});

test("OpenRouter remains unavailable for non-synthetic data even when paid fallback is enabled", async () => {
  const calls = [];
  await assert.rejects(
    chat({
      GEMINI_API_KEY: "g", GROQ_API_KEY: "r", GROQ_ZDR_CONFIRMED: "true",
      OPENROUTER_API_KEY: "o", ALLOW_PAID: "true",
    }, { messages: [{ role: "user", content: "private vault text" }] }, {
      logger: null,
      fetch: async (url) => { calls.push(url); return fail(503); },
    }),
    /openrouter_synthetic_only/,
  );
  assert.equal(calls.some((url) => url.includes("openrouter")), false);
});

test("timeout setting is bounded", async () => {
  await assert.rejects(
    chat({}, { messages: [{ role: "user", content: "hi" }] }, { timeoutMs: 90_000 }),
    /timeoutMs/,
  );
});


test("Google batch embeddings use one bounded provider request and validate every 768-vector", async () => {
  const calls = [];
  const result = await embedBatch({ GEMINI_API_KEY: "g" }, ["one", "two"], {
    logger: null, taskType: "RETRIEVAL_DOCUMENT",
    fetch: async (url, init) => {
      calls.push({ url, body: JSON.parse(init.body) });
      if (calls.length === 1) return fail(429);
      return ok({ embeddings: [
        { values: Array(768).fill(0.1) },
        { values: Array(768).fill(0.2) },
      ] });
    },
  });
  assert.equal(result.unavailable, undefined);
  assert.equal(result.embeddings.length, 2);
  assert.ok(result.embeddings.every((item) => item.provider === "google" && item.dimensions === 768));
  assert.equal(calls.length, 2);
  assert.ok(calls.every((call) => call.url.includes(":batchEmbedContents")));
  assert.equal(calls[1].body.requests.length, 2);
  assert.equal(calls[1].body.requests[0].taskType, "RETRIEVAL_DOCUMENT");
  assert.equal(calls[1].body.requests[0].outputDimensionality, 768);
});

test("Google batch embeddings fail closed on incomplete or malformed provider output", async () => {
  const calls = [];
  const result = await embedBatch({ GEMINI_API_KEY: "g" }, ["one", "two"], {
    logger: null,
    fetch: async (url) => {
      calls.push(url);
      return ok({ embeddings: [{ values: Array(768).fill(0.1) }] });
    },
  });
  assert.equal(result.unavailable, true);
  assert.equal(calls.length, 2);
  assert.ok(calls.every((url) => url.includes("generativelanguage")));
});

test("Google single embeddings use retrieval-query task type when requested", async () => {
  let body;
  await embed({ GEMINI_API_KEY: "g" }, "query", {
    logger: null, taskType: "RETRIEVAL_QUERY",
    fetch: async (_url, init) => {
      body = JSON.parse(init.body);
      return ok({ embedding: { values: Array(768).fill(0.3) } });
    },
  });
  assert.equal(body.taskType, "RETRIEVAL_QUERY");
});
