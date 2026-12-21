import test from "node:test";
import assert from "node:assert/strict";
import { chat, embed, embedBatch, routerModels, selectModel } from "./ai-router.mjs";

const ok = (body) => new Response(JSON.stringify(body), { status: 200 });
const fail = (status) => new Response("provider error", { status });
const googleSuccess = (text = "hello") => ok({ candidates: [{ finishReason: "STOP", content: { parts: [{ text }] } }] });
const openAiSuccess = (text = "hello") => ok({ choices: [{ finish_reason: "stop", message: { content: text } }] });

test("task classification ranks models before provider selection", () => {
  const reasoning = selectModel({ messages: [{ role: "user", content: "Reason through these architecture trade-offs step by step." }] });
  assert.equal(reasoning.task, "reasoning");
  assert.equal(reasoning.candidates[0].model, "openai/gpt-oss-120b");
  const summary = selectModel({ messages: [{ role: "user", content: "Summarize this document into key takeaways." }] });
  assert.equal(summary.task, "summarization");
  assert.equal(summary.candidates[0].model, "gemini-3.8-flash");
});

test("Google first-model 429 falls through to next model", async () => {
  const calls = [];
  const result = await chat({ GEMINI_API_KEY_201: "g201" }, {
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

test("all ranked Google models fail before the eligible Groq model is attempted", async () => {
  const calls = [];
  const result = await chat({ GEMINI_API_KEY_202: "g202", GROQ_API_KEY: "r", GROQ_ZDR_CONFIRMED: "true" }, {
    messages: [{ role: "user", content: "hi" }],
  }, {
    logger: null,
    fetch: async (url) => {
      calls.push(url);
      return url.includes("generativelanguage") ? fail(503) : openAiSuccess("groq");
    },
  });
  assert.equal(result.provider, "groq");
  assert.equal(result.model, "openai/gpt-oss-20b");
  assert.equal(result.text, "groq");
  assert.equal(calls.length, 3);
  assert.ok(calls.slice(0, 2).every((url) => url.includes("generativelanguage")));
});

test("Gemini accounts are exhausted for a model before the router moves to the next model", async () => {
  const calls = [];
  const result = await chat({ GEMINI_API_KEY_211: "key-a", GEMINI_API_KEY_212: "key-b" }, {
    messages: [{ role: "user", content: "hi" }],
  }, {
    logger: null,
    fetch: async (url, init) => {
      calls.push({ url, key: new Headers(init.headers).get("x-goog-api-key") });
      if (calls.length === 1) return fail(429);
      return googleSuccess("second account");
    },
  });
  assert.equal(result.model, "gemini-3.8-flash");
  assert.equal(result.account, "account-212");
  assert.deepEqual(calls.map((call) => call.key), ["key-a", "key-b"]);
  assert.ok(calls.every((call) => call.url.includes("/gemini-3.8-flash:generateContent")));
});

test("free providers are exhausted before Bedrock is used as credit-backed fallback", async () => {
  const calls = [];
  const result = await chat({
    GEMINI_API_KEY_203: "g",
    GROQ_API_KEY: "r",
    GROQ_ZDR_CONFIRMED: "true",
    AWS_BEARER_TOKEN_BEDROCK: "bedrock-token",
    AWS_BEDROCK_REGION: "ap-northeast-1",
  }, { messages: [{ role: "user", content: "hi" }] }, {
    logger: null,
    fetch: async (url, init) => {
      calls.push(String(url));
      if (String(url).includes("generativelanguage") || String(url).includes("groq.com")) return fail(503);
      return ok({ output: { message: { role: "assistant", content: [{ text: "Bedrock fallback" }] } }, stopReason: "end_turn" });
    },
  });
  assert.equal(result.provider, "aws-bedrock");
  assert.equal(result.model, "aws/nova-micro");
  assert.equal(result.paid, true);
  assert.equal(result.costClass, "credit_backed");
  assert.equal(result.text, "Bedrock fallback");
  assert.ok(calls.slice(0, -1).every((url) => url.includes("generativelanguage") || url.includes("groq.com")));
  assert.ok(calls.at(-1).includes("bedrock-runtime.ap-northeast-1.amazonaws.com"));
});

test("Qwen3 Next uses the Flex service tier for its Tokyo Bedrock pricing", async () => {
  let body;
  await chat({ AWS_BEARER_TOKEN_BEDROCK: "bedrock-token" }, {
    messages: [{ role: "user", content: "Explain this." }],
  }, {
    modelId: "aws/qwen3-next-80b", logger: null,
    fetch: async (_url, init) => {
      body = JSON.parse(init.body);
      return ok({ output: { message: { content: [{ text: "Qwen response" }] } }, stopReason: "end_turn" });
    },
  });
  assert.deepEqual(body.serviceTier, { type: "flex" });
});

test("private Vault content never reaches Groq without confirmed ZDR", async () => {
  const calls = [];
  await assert.rejects(
    chat({ GEMINI_API_KEY_205: "g", GROQ_API_KEY: "r" }, {
      messages: [{ role: "user", content: "private vault text" }],
    }, {
      dataClass: "private", logger: null,
      fetch: async (url) => { calls.push(url); return fail(503); },
    }),
    /groq_zdr_not_confirmed/,
  );
  assert.ok(calls.every((url) => url.includes("generativelanguage")));
});

test("missing credentials cause no provider calls and unique model/account attempts", async () => {
  let calls = 0;
  await assert.rejects(
    chat({}, { messages: [{ role: "user", content: "hi" }] }, {
      logger: null, fetch: async () => { calls += 1; return fail(500); },
    }),
    /All Nodus model routes failed/,
  );
  assert.equal(calls, 0);
  assert.equal(routerModels.chat.google.length + routerModels.chat.groq.length + routerModels.chat.awsBedrock.length,
    new Set([...routerModels.chat.google, ...routerModels.chat.groq, ...routerModels.chat.awsBedrock]).size);
});

test("blocked Google response falls through to another model", async () => {
  let count = 0;
  const result = await chat({ GEMINI_API_KEY_206: "g" }, {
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

test("embedding fallback returns model identity and fixed 768 dimensions", async () => {
  const calls = [];
  const result = await embed({ GEMINI_API_KEY_207: "g" }, "document text", {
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
  const result = await embed({ GEMINI_API_KEY_208: "g" }, "text", {
    logger: null,
    fetch: async (url) => { calls.push(url); return fail(503); },
  });
  assert.equal(result.unavailable, true);
  assert.equal(calls.length, 2);
  assert.ok(calls.every((url) => url.includes("generativelanguage")));
});

test("Google batch embeddings validate every 768-vector and preserve retrieval task type", async () => {
  const calls = [];
  const result = await embedBatch({ GEMINI_API_KEY_209: "g" }, ["one", "two"], {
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
  assert.equal(calls[1].body.requests[0].taskType, "RETRIEVAL_DOCUMENT");
  assert.equal(calls[1].body.requests[0].outputDimensionality, 768);
});

test("Google batch embeddings fail closed on incomplete provider output", async () => {
  const calls = [];
  const result = await embedBatch({ GEMINI_API_KEY_210: "g" }, ["one", "two"], {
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
  await embed({ GEMINI_API_KEY_213: "g" }, "query", {
    logger: null, taskType: "RETRIEVAL_QUERY",
    fetch: async (_url, init) => {
      body = JSON.parse(init.body);
      return ok({ embedding: { values: Array(768).fill(0.3) } });
    },
  });
  assert.equal(body.taskType, "RETRIEVAL_QUERY");
});

test("timeout setting is bounded", async () => {
  await assert.rejects(
    chat({}, { messages: [{ role: "user", content: "hi" }] }, { timeoutMs: 90_000 }),
    /timeoutMs/,
  );
});


test("Research manually selected Bedrock model runs directly with credit-backed labeling and requested output depth", async () => {
  let call;
  const result = await chat({
    AWS_BEARER_TOKEN_BEDROCK: "bedrock-token",
    AWS_BEDROCK_REGION: "ap-northeast-1",
  }, {
    system: "Research system.",
    generationConfig: { maxOutputTokens: 2048, temperature: 0.2 },
    messages: [{ role: "user", content: "Investigate this question." }],
  }, {
    task: "research", dataClass: "private", modelId: "aws/nova-micro",
    allowPaidFallback: true, logger: null,
    fetch: async (url, init) => {
      call = { url: String(url), headers: init.headers, body: JSON.parse(init.body) };
      return ok({ output: { message: { content: [{ text: "Bedrock research report" }] } }, stopReason: "end_turn" });
    },
  });
  assert.ok(call.url.includes("/model/apac.amazon.nova-micro-v1:0/converse"));
  assert.equal(call.headers.authorization, "Bearer bedrock-token");
  assert.equal(call.body.inferenceConfig.maxTokens, 2048);
  assert.equal(result.provider, "aws-bedrock");
  assert.equal(result.model, "aws/nova-micro");
  assert.equal(result.costClass, "credit_backed");
  assert.equal(result.text, "Bedrock research report");
});

test("manual Research model failure never falls back to another provider", async () => {
  const calls = [];
  await assert.rejects(chat({
    AWS_BEARER_TOKEN_BEDROCK: "bedrock-token",
    GEMINI_API_KEY_214: "google-key",
    GROQ_API_KEY: "groq-key",
    GROQ_ZDR_CONFIRMED: "true",
  }, { messages: [{ role: "user", content: "Investigate this." }] }, {
    task: "research", modelId: "aws/nova-micro", allowPaidFallback: true, logger: null,
    fetch: async url => { calls.push(String(url)); return fail(503); },
  }), error => error?.code === "selected_model_failed");
  assert.equal(calls.length, 1);
  assert.ok(calls[0].includes("bedrock-runtime"));
});


test("manual selected-model errors retain a sanitized provider reason separately from the stable error code", async () => {
  await assert.rejects(chat({ GEMINI_API_KEY: "test-key" }, { messages: [{ role: "user", content: "extract facts" }] }, {
    task: "extraction", modelId: "gemini-3.8-flash", logger: null,
    fetch: async () => new Response(JSON.stringify({ error: { code: "PERMISSION_DENIED", message: "API key rejected" } }), { status: 403 }),
  }), error => error?.code === "selected_model_failed" && error?.safeReason === "http_403:PERMISSION_DENIED:API key rejected");
});


test("Google extraction request sends JSON MIME type to provider", async () => {
  let body;
  await chat({GEMINI_API_KEY_300:"g"}, {system:"extract",messages:[{role:"user",content:"JSON please"}],generationConfig:{maxOutputTokens:2048,responseMimeType:"application/json"}}, {
    modelId:"gemini-3.8-flash",task:"extraction",logger:null,fetch:async(_url,init)=>{body=JSON.parse(init.body);return googleSuccess('{"ok":true}');}
  });
  assert.equal(body.generationConfig.responseMimeType,"application/json");
});
test("Groq extraction request enables JSON object response format on an isolated account/model", async () => {
  let body;
  await chat({GROQ_API_KEY_2:"r",GROQ_ZDR_CONFIRMED:"true"}, {system:"extract",messages:[{role:"user",content:"JSON please"}],generationConfig:{maxOutputTokens:8192,responseMimeType:"application/json"}}, {
    modelId:"openai/gpt-oss-20b",groqAccountId:"GQ-KEY2",task:"extraction",logger:null,fetch:async(_url,init)=>{body=JSON.parse(init.body);return openAiSuccess('{"ok":true}');}
  });
  assert.deepEqual(body.response_format,{type:"json_object"});
  assert.equal(body.max_tokens,8192);
});
