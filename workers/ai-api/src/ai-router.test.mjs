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
    GROQ_ZDR_CONFIRMED: "true",
  }, { dataClass: "private" });
  assert.ok(models.some((model) => model.provider === "google"));
  assert.ok(models.some((model) => model.provider === "groq"));
});

test("manual model selection rejects unknown or policy-ineligible models", async () => {
  const input = { messages: [{ role: "user", content: "Hello there." }] };
  await assert.rejects(() => chat({}, input, { modelId: "not-a-model", logger: null }), (error) => error.code === "selected_model_unknown");
  await assert.rejects(() => chat({ AWS_BEARER_TOKEN_BEDROCK: "bedrock-token", AWS_BEDROCK_ALLOW_PAID: "false" }, input, {
    modelId: "aws/nova-micro", dataClass: "private", logger: null,
  }), (error) => error.code === "selected_model_unavailable");
});






test("Bedrock credit-backed models are catalogued separately and follow free providers", () => {
  const models = availableChatModels({
    GEMINI_API_KEY: "google-key",
    GROQ_API_KEY: "groq-key",
    GROQ_ZDR_CONFIRMED: "true",
    AWS_BEARER_TOKEN_BEDROCK: "bedrock-token",
  }, { dataClass: "private" });
  assert.ok(models.some((model) => model.provider === "google" && model.costClass === "free_tier"));
  assert.ok(models.some((model) => model.provider === "groq" && model.costClass === "free_tier"));
  assert.ok(models.some((model) => model.provider === "aws-bedrock" && model.costClass === "credit_backed"));
  const selected = selectModel({ messages: [{ role: "user", content: "Hello there." }] });
  assert.ok(selected.candidates.findIndex((item) => item.provider === "aws-bedrock") > selected.candidates.findIndex((item) => item.provider === "groq"));
});

test("Bedrock Converse adapter uses the configured API key and regional model inference profile", async () => {
  const calls = [];
  const result = await chat({ AWS_BEARER_TOKEN_BEDROCK: "bedrock-token", AWS_BEDROCK_REGION: "ap-northeast-1" }, {
    system: "You are Nodus.",
    messages: [{ role: "user", content: "Hello." }],
  }, {
    modelId: "aws/nova-micro", logger: null,
    fetch: async (url, init) => {
      calls.push({ url: String(url), headers: new Headers(init.headers), body: JSON.parse(init.body) });
      return Response.json({ output: { message: { role: "assistant", content: [{ text: "Nova response" }] } }, stopReason: "end_turn" });
    },
  });
  assert.equal(result.provider, "aws-bedrock");
  assert.equal(result.model, "aws/nova-micro");
  assert.equal(result.text, "Nova response");
  assert.equal(calls.length, 1);
  assert.ok(calls[0].url.includes("bedrock-runtime.ap-northeast-1.amazonaws.com"));
  assert.ok(calls[0].url.includes("apac.amazon.nova-micro-v1:0"));
  assert.equal(calls[0].headers.get("authorization"), "Bearer bedrock-token");
  assert.equal(calls[0].body.system[0].text, "You are Nodus.");
  assert.equal(calls[0].body.messages[0].content[0].text, "Hello.");
});

test("all configured AWS Research models use the documented Converse request contract", async () => {
  const cases = [
    ["aws/nova-micro", "apac.amazon.nova-micro-v1:0", null],
    ["aws/nova-lite", "apac.amazon.nova-lite-v1:0", null],
    ["aws/nemotron-nano-3-30b", "nvidia.nemotron-nano-3-30b", null],
    ["aws/gpt-oss-20b", "openai.gpt-oss-20b-1:0", null],
    ["aws/glm-4.7-flash", "zai.glm-4.7-flash", null],
    ["aws/ministral-14b", "mistral.ministral-3-14b-instruct", null],
    ["aws/qwen3-next-80b", "qwen.qwen3-next-80b-a3b", "flex"],
  ];
  for (const [appModel, bedrockModelId, serviceTier] of cases) {
    const calls = [];
    const result = await chat({
      AWS_BEARER_TOKEN_BEDROCK: "bedrock-test-token",
      AWS_BEDROCK_REGION: "ap-northeast-1",
    }, {
      system: "Research system.",
      generationConfig: { maxOutputTokens: 1536, temperature: 0.2 },
      messages: [{ role: "user", content: "Research this test question." }],
    }, {
      task: "research", modelId: appModel, allowPaidFallback: true, logger: null,
      fetch: async (url, init) => {
        calls.push({ url: String(url), headers: new Headers(init.headers), body: JSON.parse(init.body) });
        return Response.json({
          output: { message: { role: "assistant", content: [{ text: "Verified response." }] } },
          stopReason: "end_turn",
        });
      },
    });
    assert.equal(result.model, appModel);
    assert.equal(result.provider, "aws-bedrock");
    assert.equal(result.text, "Verified response.");
    assert.equal(calls.length, 1);
    assert.equal(calls[0].url, `https://bedrock-runtime.ap-northeast-1.amazonaws.com/model/${bedrockModelId}/converse`);
    assert.equal(calls[0].headers.get("authorization"), "Bearer bedrock-test-token");
    assert.equal(calls[0].body.messages[0].role, "user");
    assert.equal(calls[0].body.messages[0].content[0].text, "Research this test question.");
    assert.equal(calls[0].body.inferenceConfig.maxTokens, 1536);
    if (serviceTier) assert.deepEqual(calls[0].body.serviceTier, { type: serviceTier });
    else assert.equal(calls[0].body.serviceTier, undefined);
  }
});

test("Bedrock HTTP errors preserve safe AWS error codes and messages without credentials", async () => {
  const warnings = [];
  await assert.rejects(() => chat({
    AWS_BEARER_TOKEN_BEDROCK: "bedrock-test-token",
    AWS_BEDROCK_REGION: "ap-northeast-1",
  }, {
    messages: [{ role: "user", content: "Test." }],
  }, {
    task: "research", modelId: "aws/nemotron-nano-3-30b", allowPaidFallback: true,
    logger: { warn: (...args) => warnings.push(args) },
    fetch: async () => new Response(JSON.stringify({
      code: "ValidationException",
      message: "Invalid inference parameter. Authorization: Bearer abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ",
    }), { status: 400, headers: { "content-type": "application/json" } }),
  }), (error) => error.code === "selected_model_failed");
  assert.equal(warnings.length, 1);
  assert.match(warnings[0][1].reason, /http_400:ValidationException:Invalid inference parameter/);
  assert.doesNotMatch(warnings[0][1].reason, /abcdefghijklmnopqrstuvwxyz0123456789/);
});

test("Bedrock paid fallback can be explicitly disabled without affecting free providers", async () => {
  const models = availableChatModels({
    GEMINI_API_KEY: "google-key",
    AWS_BEARER_TOKEN_BEDROCK: "bedrock-token",
    AWS_BEDROCK_ALLOW_PAID: "false",
  }, { dataClass: "private" });
  assert.ok(models.some((model) => model.provider === "google"));
  assert.equal(models.some((model) => model.provider === "aws-bedrock"), false);
});

test("Groq secondary key is tried when the primary key is rate-limited", async () => {
  const keys = [];
  const result = await chat({ GROQ_API_KEY: "primary", GROQ_API_KEY_2: "secondary", GROQ_ZDR_CONFIRMED: "true" }, {
    messages: [{ role: "user", content: "Hello there." }],
  }, {
    modelId: "meta-models/muse-spark-open", logger: null,
    fetch: async (_url, init) => {
      keys.push(new Headers(init.headers).get("authorization"));
      if (keys.length === 1) return new Response("rate limited", { status: 429 });
      return Response.json({ choices: [{ finish_reason: "stop", message: { content: "secondary worked" } }] });
    },
  });
  assert.equal(result.text, "secondary worked");
  assert.equal(result.model, "meta-models/muse-spark-open");
  assert.deepEqual(keys, ["Bearer primary", "Bearer secondary"]);
  assert.equal(result.account, "groq-secondary");
});



test("Research manual Groq account selection maps each selector to its exact secret and honors the selected model", async () => {
  const cases = [
    ["GQ-KEY1", "primary-test"],
    ["GQ-KEY2", "secondary-test"],
    ["GQ-KEY3", "tertiary-test"],
  ];
  for (const [groqAccountId, expectedKey] of cases) {
    const calls = [];
    const result = await chat({
      GROQ_API_KEY: "primary-test", GROQ_API_KEY_2: "secondary-test",
      GROQ_API_KEY_3: "tertiary-test", GROQ_ZDR_CONFIRMED: "true",
    }, { messages: [{ role: "user", content: "Research this." }] }, {
      task: "research", modelId: "openai/gpt-oss-20b", groqAccountId, logger: null,
      fetch: async (url, init) => {
        calls.push({ url: String(url), auth: new Headers(init.headers).get("authorization"), body: JSON.parse(init.body) });
        return Response.json({ choices: [{ finish_reason: "stop", message: { content: "selected" } }] });
      },
    });
    assert.equal(result.model, "openai/gpt-oss-20b");
    assert.equal(result.account, groqAccountId);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].auth, `Bearer ${expectedKey}`);
    assert.equal(calls[0].body.model, "openai/gpt-oss-20b");
    assert.equal(calls[0].url, "https://api.groq.com/openai/v1/chat/completions");
  }
});

test("Research missing selected Groq key fails closed without trying another account or provider", async () => {
  const calls = [];
  await assert.rejects(() => chat({
    GROQ_API_KEY: "primary-test", GROQ_API_KEY_3: "tertiary-test",
    GEMINI_API_KEY: "google-test", GROQ_ZDR_CONFIRMED: "true",
  }, { messages: [{ role: "user", content: "Research this." }] }, {
    task: "research", modelId: "openai/gpt-oss-20b", groqAccountId: "GQ-KEY2", logger: null,
    fetch: async url => { calls.push(String(url)); return new Response("unexpected"); },
  }), error => error.code === "selected_account_unavailable");
  assert.deepEqual(calls, []);
});

test("Research is a dedicated task with free-tier candidates ahead of any credit-backed models", () => {
  const selected = selectModel({ messages: [{ role: "user", content: "Investigate the question and synthesize the source material." }] }, { task: "research" });
  assert.equal(selected.task, "research");
  assert.ok(selected.candidates.length >= 3);
  assert.ok(selected.candidates.some(item => item.provider === "aws-bedrock" && item.paid));
  assert.ok(selected.candidates.findIndex(item => item.provider === "aws-bedrock") > selected.candidates.findIndex(item => item.provider === "google"));
  assert.equal(selected.candidates[0].model, "gemini-3.8-flash");
});

test("Research explicitly disables credit-backed fallback even when AWS credentials exist", async () => {
  const calls = [];
  const result = await chat({
    GEMINI_API_KEY_99: "google-key",
    AWS_BEARER_TOKEN_BEDROCK: "bedrock-token",
    GROQ_API_KEY: "groq-key",
    GROQ_ZDR_CONFIRMED: "true",
  }, {
    system: "Research system.",
    generationConfig: { maxOutputTokens: 2048, temperature: 0.2 },
    messages: [{ role: "user", content: "Investigate this question." }],
  }, {
    task: "research", dataClass: "private", allowPaidFallback: false, logger: null,
    fetch: async (url, init) => {
      calls.push({ url: String(url), body: JSON.parse(init.body) });
      if (String(url).includes("generativelanguage")) return okGoogle("Research completed.");
      throw new Error("paid_or_unexpected_provider_must_not_run");
    },
  });
  assert.equal(result.provider, "google");
  assert.equal(result.costClass, "free_tier");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].body.generationConfig.maxOutputTokens, 2048);
  assert.equal(calls.some(call => call.url.includes("bedrock-runtime") || call.url.includes("groq.com")), false);
});


test("Research fails closed instead of using Bedrock when no eligible free provider remains", async () => {
  const calls = [];
  await assert.rejects(() => chat({
    GEMINI_API_KEY_98: "google-key",
    GROQ_API_KEY: "groq-key",
    GROQ_ZDR_CONFIRMED: "false",
    AWS_BEARER_TOKEN_BEDROCK: "bedrock-token",
  }, {
    messages: [{ role: "user", content: "Investigate this question." }],
  }, {
    task: "research", dataClass: "private", allowPaidFallback: false, logger: null,
    fetch: async (url) => {
      calls.push(String(url));
      return new Response("temporarily unavailable", { status: 503 });
    },
  }), /All Nodus model routes failed/);
  assert.ok(calls.some(url => url.includes("generativelanguage.googleapis.com")));
  assert.equal(calls.some(url => url.includes("groq.com") || url.includes("bedrock-runtime")), false);
});


test("Chat manual Groq account selection uses the exact selected binding and model independently", async () => {
  const cases = [
    ["GQ-KEY1", "primary-chat-test", "openai/gpt-oss-20b"],
    ["GQ-KEY2", "secondary-chat-test", "openai/gpt-oss-120b"],
    ["GQ-KEY3", "tertiary-chat-test", "qwen/qwen3.8-27b"],
  ];
  for (const [groqAccountId, expectedKey, modelId] of cases) {
    const calls = [];
    const result = await chat({
      GROQ_API_KEY: "primary-chat-test", GROQ_API_KEY_2: "secondary-chat-test",
      GROQ_API_KEY_3: "tertiary-chat-test", GROQ_ZDR_CONFIRMED: "true",
    }, { messages: [{ role: "user", content: "What is a manual model selection?" }] }, {
      modelId, groqAccountId, logger: null,
      fetch: async (url, init) => {
        calls.push({ url: String(url), auth: new Headers(init.headers).get("authorization"), body: JSON.parse(init.body) });
        return Response.json({ choices: [{ finish_reason: "stop", message: { content: "chat selected" } }] });
      },
    });
    assert.equal(result.provider, "groq");
    assert.equal(result.model, modelId);
    assert.equal(result.account, groqAccountId);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].auth, "Bearer " + expectedKey);
    assert.equal(calls[0].body.model, modelId);
  }
});

test("Chat missing selected Groq account fails closed without another account or provider", async () => {
  const calls = [];
  await assert.rejects(() => chat({
    GROQ_API_KEY: "primary-chat-test", GROQ_API_KEY_3: "tertiary-chat-test",
    GEMINI_API_KEY: "google-chat-test", GROQ_ZDR_CONFIRMED: "true",
  }, { messages: [{ role: "user", content: "Hello." }] }, {
    modelId: "openai/gpt-oss-20b", groqAccountId: "GQ-KEY2", logger: null,
    fetch: async url => { calls.push(String(url)); return new Response("unexpected"); },
  }), error => error.code === "selected_account_unavailable");
  assert.deepEqual(calls, []);
});
