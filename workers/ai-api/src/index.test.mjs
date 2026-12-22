import test from "node:test";
import assert from "node:assert/strict";
import worker from "./index.mjs";

const env = {
  SUPABASE_URL: "https://staging.example.supabase.co",
  SUPABASE_ANON_KEY: "anon-test-key",
  SUPABASE_SERVICE_ROLE_KEY: "sb_secret_test_key",
  ALLOWED_ORIGINS: "https://app.example.test",
};

test("rejects unauthenticated chat requests before database access", async () => {
  const original = globalThis.fetch;
  let calls = 0;
  globalThis.fetch = async () => { calls += 1; throw new Error("should_not_fetch"); };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/chat", {
      method: "POST", headers: { "content-type": "application/json" },
      body: JSON.stringify({ conversationId: "00000000-0000-4000-8000-000000000001", message: "hello" }),
    }), env);
    assert.equal(response.status, 401);
    assert.deepEqual(await response.json(), { error: "authentication_required" });
    assert.equal(calls, 0);
  } finally { globalThis.fetch = original; }
});

test("prevents cross-user conversation access", async () => {
  const original = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    calls.push({ url: String(url), init });
    if (String(url).endsWith("/auth/v1/user")) {
      return Response.json({ id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" });
    }
    if (String(url).includes("/rest/v1/conversations?")) return Response.json([]);
    throw new Error("unexpected_mock_route");
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/chat", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({
        conversationId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
        message: "private data",
        scope: "vault",
        idempotencyKey: "cross-user-test-0001",
      }),
    }), env);
    assert.equal(response.status, 404);
    assert.deepEqual(await response.json(), { error: "conversation_not_found" });
    const query = new URL(calls.find((c) => c.url.includes("/rest/v1/conversations?")).url).searchParams;
    assert.equal(query.get("owner_id"), "eq.aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa");
    assert.equal(calls.length, 2);
  } finally { globalThis.fetch = original; }
});

test("prevents cross-user document ingestion and does not enqueue a job", async () => {
  const original = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    calls.push({ url: String(url), init });
    if (String(url).endsWith("/auth/v1/user")) {
      return Response.json({ id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" });
    }
    if (String(url).includes("/rest/v1/documents?")) return Response.json([]);
    throw new Error("unexpected_mock_route");
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/documents/ingest", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({ documentId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb" }),
    }), env);
    assert.equal(response.status, 404);
    assert.deepEqual(await response.json(), { error: "document_not_found" });
    assert.equal(calls.some((c) => c.url.includes("/processing_jobs")), false);
  } finally { globalThis.fetch = original; }
});


test("requeues a failed document for a fresh extraction pipeline", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const documentId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    calls.push({ url: String(url), method: init.method ?? "GET", body: init.body ? JSON.parse(init.body) : null });
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: ownerId });
    if (parsed.pathname === "/rest/v1/documents" && (init.method ?? "GET") === "GET") {
      return Response.json([{
        id: documentId, owner_id: ownerId, title: "Scanned PDF", original_filename: "scanned.pdf",
        mime_type: "application/pdf", file_size: 1000, storage_object_key: ownerId + "/original/" + documentId + ".pdf",
        status: "failed", status_detail: "no_chunks_generated", updated_at: "2026-12-13T09:46:08.048Z",
        sha256: "a".repeat(64), deleted_at: null,
      }]);
    }
    if (parsed.pathname === "/rest/v1/processing_jobs" && init.method === "POST") return Response.json([{ id: "cccccccc-cccc-4ccc-8ccc-cccccccccccc" }], { status: 201 });
    if (parsed.pathname === "/rest/v1/documents" && init.method === "PATCH") return Response.json([{ id: documentId, status: "extracting" }]);
    throw new Error("unexpected_mock_route " + parsed.pathname + " " + (init.method ?? "GET"));
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/documents/ingest", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({ documentId }),
    }), env);
    assert.equal(response.status, 202);
    assert.deepEqual(await response.json(), { documentId, status: "queued" });
    const job = calls.find((call) => call.url.includes("/processing_jobs"));
    assert.equal(job.body.idempotency_key, "nodus:" + documentId + ":extract:retry-1797155168048");
    assert.equal(job.body.checkpoint.pipeline_key, "retry-1797155168048");
    const patch = calls.find((call) => call.method === "PATCH");
    assert.equal(patch.body.status, "extracting");
    assert.equal(patch.body.status_detail, null);
  } finally { globalThis.fetch = original; }
});

test("returns CORS headers only to configured origins", async () => {
  const original = globalThis.fetch;
  globalThis.fetch = async () => Response.json({ ok: true });
  try {
    const allowed = await worker.fetch(new Request("https://api.example.test/health", {
      headers: { origin: "https://app.example.test" },
    }), env);
    assert.equal(allowed.status, 200);
    assert.equal(allowed.headers.get("access-control-allow-origin"), "https://app.example.test");
    const blocked = await worker.fetch(new Request("https://api.example.test/health", {
      headers: { origin: "https://attacker.example" },
    }), env);
    assert.equal(blocked.status, 403);
  } finally { globalThis.fetch = original; }
});

test("scheduled queue poll safely treats an empty queue as no work", async () => {
  const original = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async (url) => {
    calls.push(String(url));
    if (String(url).includes("/rpc/claim_job")) return Response.json(null);
    throw new Error("unexpected_mock_route");
  };
  try {
    const pending = [];
    worker.scheduled({}, env, { waitUntil: (promise) => pending.push(promise) });
    await Promise.all(pending);
    assert.equal(calls.length, 1);
    assert.ok(calls[0].includes("/rpc/claim_job"));
  } finally { globalThis.fetch = original; }
});


test("rejects chunked request bodies over the limit without buffering the full body", async () => {
  const original = globalThis.fetch;
  let calls = 0;
  globalThis.fetch = async (url) => {
    calls += 1;
    if (String(url).endsWith("/auth/v1/user")) {
      return Response.json({ id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" });
    }
    throw new Error("database_must_not_be_reached");
  };
  try {
    const payload = new Uint8Array(70 * 1024).fill(65);
    const body = new ReadableStream({
      start(controller) {
        controller.enqueue(payload.subarray(0, 32 * 1024));
        controller.enqueue(payload.subarray(32 * 1024));
        controller.close();
      },
    });
    const response = await worker.fetch(new Request("https://api.example.test/v1/conversations", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body,
      duplex: "half",
    }), env);
    assert.equal(response.status, 413);
    assert.deepEqual(await response.json(), { error: "request_too_large" });
    assert.equal(calls, 1);
  } finally { globalThis.fetch = original; }
});


test("rejects workspace retrieval against a vault conversation", async () => {
  const original = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async (url) => {
    calls.push(String(url));
    if (String(url).endsWith("/auth/v1/user")) {
      return Response.json({ id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" });
    }
    if (String(url).includes("/rest/v1/conversations?")) {
      return Response.json([{ id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", workspace_id: null }]);
    }
    throw new Error("must_not_reach_messages_or_retrieval");
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/chat", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({
        conversationId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
        message: "workspace question",
        scope: "workspace",
        workspaceId: "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
        idempotencyKey: "workspace-scope-test-01",
      }),
    }), env);
    assert.equal(response.status, 403);
    assert.deepEqual(await response.json(), { error: "workspace_mismatch" });
    assert.equal(calls.length, 2);
  } finally { globalThis.fetch = original; }
});


test("stops a claimed job when lease renewal rejects its fencing token", async () => {
  const original = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const path = new URL(String(url)).pathname;
    calls.push(path);
    if (path.endsWith("/rpc/claim_job")) {
      if (calls.filter((p) => p.endsWith("/rpc/claim_job")).length === 1) {
        return Response.json({
          id: "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
          claim_token: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee",
          job_type: "verify",
          target_id: "ffffffff-ffff-4fff-8fff-ffffffffffff",
          owner_id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
          checkpoint: {},
        });
      }
      return Response.json(null);
    }
    if (path.endsWith("/rpc/checkpoint_job")) return Response.json(false);
    if (path.endsWith("/rpc/fail_job")) return Response.json(false);
    throw new Error("stale_worker_must_not_write");
  };
  try {
    const pending = [];
    worker.scheduled({}, env, { waitUntil: (promise) => pending.push(promise) });
    await Promise.all(pending);
    assert.equal(calls.filter((p) => p.endsWith("/rpc/checkpoint_job")).length, 1);
    assert.equal(calls.filter((p) => p.endsWith("/rpc/fail_job")).length, 1);
    assert.equal(calls.some((p) => /documents|chunks|chunk_embeddings|document_contents|storage/.test(p)), false);
  } finally { globalThis.fetch = original; }
});

test("rejects malformed Content-Length values instead of treating them as valid numbers", async () => {
  const original = globalThis.fetch;
  let calls = 0;
  globalThis.fetch = async (url) => {
    calls += 1;
    if (String(url).endsWith("/auth/v1/user")) {
      return Response.json({ id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" });
    }
    throw new Error("database_must_not_be_reached");
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/conversations", {
      method: "POST",
      headers: {
        authorization: "Bearer user-jwt",
        "content-type": "application/json",
        "content-length": "not-a-number",
      },
      body: "{}",
    }), env);
    assert.equal(response.status, 400);
    assert.deepEqual(await response.json(), { error: "invalid_content_length" });
    assert.equal(calls, 1);
  } finally { globalThis.fetch = original; }
});


test("verifies embedding coverage across paginated result sets beyond the PostgREST row cap", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const jobId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
  const token = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
  const docId = "ffffffff-ffff-4fff-8fff-ffffffffffff";
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    const path = parsed.pathname;
    calls.push({ path, method: init.method ?? "GET", offset: parsed.searchParams.get("offset") });
    if (path.endsWith("/rpc/claim_job")) {
      if (calls.filter((c) => c.path.endsWith("/rpc/claim_job")).length === 1) {
        return Response.json({
          id: jobId, claim_token: token, job_type: "verify", target_id: docId,
          owner_id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", checkpoint: {},
        });
      }
      return Response.json(null);
    }
    if (path.endsWith("/rpc/checkpoint_job")) return Response.json(true);
    if (path.endsWith("/rpc/complete_job")) return Response.json(true);
    if (path.endsWith("/rpc/set_document_status_for_job")) return Response.json(true);
    if (path.endsWith("/rest/v1/chunks")) {
      const offset = Number(parsed.searchParams.get("offset") ?? 0);
      return Response.json(Array.from({ length: Math.min(500, 1200 - offset) }, (_, i) => ({ id: `chunk-${offset + i}` })));
    }
    if (path.endsWith("/rest/v1/chunk_embeddings")) {
      const offset = Number(parsed.searchParams.get("offset") ?? 0);
      return Response.json(Array.from({ length: Math.min(500, 1200 - offset) }, (_, i) => ({
        chunk_id: `chunk-${offset + i}`, model_id: "gemini-embedding-2",
        provider: "google", dimensions: 768, input_format_version: "nodus-embedding-v1",
      })));
    }
    if (path.endsWith("/rest/v1/documents") && init.method === "PATCH") return Response.json([{ id: docId, status: "ready" }]);
    throw new Error(`unexpected_route_${path}`);
  };
  try {
    const pending = [];
    worker.scheduled({}, env, { waitUntil: (promise) => pending.push(promise) });
    await Promise.all(pending);
    const chunkPages = calls.filter((c) => c.path.endsWith("/rest/v1/chunks"));
    const embeddingPages = calls.filter((c) => c.path.endsWith("/rest/v1/chunk_embeddings"));
    assert.deepEqual(chunkPages.map((c) => c.offset), ["0", "500", "1000"]);
    assert.deepEqual(embeddingPages.map((c) => c.offset), ["0", "500", "1000"]);
    assert.equal(calls.some((c) => c.path.endsWith("/rpc/complete_job")), true);
    assert.equal(calls.some((c) => c.path.endsWith("/rpc/set_document_status_for_job")), true);
  } finally { globalThis.fetch = original; }
});


test("marks a user message failed when all private-data providers fail", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const userId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const conversationId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const messageId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
  const answerId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    calls.push({ path: parsed.pathname, method: init.method ?? "GET", body: init.body });
    if (parsed.pathname.endsWith("/auth/v1/user")) return Response.json({ id: userId });
    if (parsed.pathname.endsWith("/rest/v1/conversations")) {
      return Response.json([{ id: conversationId, workspace_id: null }]);
    }
    if (parsed.pathname.endsWith("/rest/v1/messages") && (init.method ?? "GET") === "GET") {
      return Response.json([]);
    }
    if (parsed.pathname.endsWith("/rest/v1/messages") && init.method === "POST") {
      const body = JSON.parse(init.body);
      return Response.json([{ id: body.role === "assistant" ? answerId : messageId, ...body }]);
    }
    if (parsed.pathname.endsWith("/rpc/select_history")) return Response.json([]);
    if (parsed.pathname.endsWith("/rpc/record_message_context")) return Response.json(0);
    if (parsed.pathname.endsWith("/rpc/search_chunks_keyword")) return Response.json([]);
    if (parsed.pathname.endsWith("/rest/v1/messages") && init.method === "PATCH") return Response.json([]);
    throw new Error(`unexpected_route_${parsed.pathname}`);
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/chat", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({
        conversationId, message: "test question", scope: "vault",
        idempotencyKey: "provider-failure-test-001",
      }),
    }), env);
    assert.equal(response.status, 503);
    assert.deepEqual(await response.json(), { error: "ai_provider_unavailable" });
    const failurePatches = calls.filter((c) => c.method === "PATCH" && c.path.endsWith("/rest/v1/messages"));
    assert.ok(failurePatches.some((c) => JSON.parse(c.body).status === "failed"));
  } finally { globalThis.fetch = original; }
});

test("persists retrieved sources separately from sources actually cited", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const userId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const conversationId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const userMessageId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
  const answerId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
  const sources = [
    { chunk_id: "chunk-1", document_id: "doc-1", page_start: 1, page_end: 1, heading_path: "Intro", content: "Evidence one" },
    { chunk_id: "chunk-2", document_id: "doc-2", page_start: 2, page_end: 2, heading_path: "Details", content: "Evidence two" },
  ];
  let sourceInsert;
  let assistantInsert;
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    const path = parsed.pathname;
    calls.push({ path, method: init.method ?? "GET", body: init.body });
    if (path.endsWith("/auth/v1/user")) return Response.json({ id: userId });
    if (path.endsWith("/rest/v1/conversations")) {
      if (init.method === "PATCH") return Response.json([{ id: conversationId }]);
      return Response.json([{ id: conversationId, workspace_id: null }]);
    }
    if (path.endsWith("/rest/v1/messages")) {
      if ((init.method ?? "GET") === "GET") return Response.json([]);
      if (init.method === "POST") {
        const body = JSON.parse(init.body);
        if (body.role === "user") return Response.json([{ id: userMessageId, ...body }]);
        assistantInsert = body;
        return Response.json([{ id: answerId, ...body }]);
      }
      if (init.method === "PATCH") {
        if (parsed.searchParams.get("id") === `eq.${answerId}`) return Response.json([{ id: answerId, status: "completed" }]);
        return Response.json([{ id: userMessageId, status: "completed" }]);
      }
    }
    if (path.endsWith("/rpc/select_history")) return Response.json([]);
    if (path.endsWith("/rpc/search_chunks_vector")) return Response.json(sources);
    if (path.endsWith("/rpc/search_chunks_keyword")) return Response.json([]);
    if (path.endsWith("/rpc/record_message_context")) return Response.json(0);
    if (path.includes("/models/gemini-embedding-2:embedContent")) {
      return Response.json({ embedding: { values: Array(768).fill(0.1) } });
    }
    if (path.includes("/models/gemini-3.8-flash:generateContent")) {
      return Response.json({ candidates: [{ finishReason: "STOP", content: { parts: [{ text: "Evidence supports this. [1, 2]" }] } }] });
    }
    if (path.endsWith("/rest/v1/message_sources") && init.method === "POST") {
      sourceInsert = JSON.parse(init.body);
      return Response.json([]);
    }
    throw new Error(`unexpected_route_${path}`);
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/chat", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({
        conversationId, message: "Which source supports this?", scope: "vault",
        idempotencyKey: "citation-lineage-test-001",
      }),
    }), { ...env, GEMINI_API_KEY: "test-key" });
    assert.equal(response.status, 200);
    assert.deepEqual(sourceInsert.map((row) => row.cited), [true, true]);
    assert.deepEqual(sourceInsert.map((row) => row.citation_order), [1, 2]);
    assert.equal(assistantInsert.status, "processing");
    assert.ok(calls.some((c) => c.method === "PATCH" && c.path.endsWith("/rest/v1/messages")));
  } finally { globalThis.fetch = original; }
});



test("uses database-selected conversation history and records lineage before model generation", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const userId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const conversationId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const userMessageId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
  const answerId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
  const priorUserId = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
  const priorAssistantId = "ffffffff-ffff-4fff-8fff-ffffffffffff";
  let generationBody;
  let contextBody;
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    const path = parsed.pathname;
    calls.push({ path, method: init.method ?? "GET", body: init.body, search: parsed.search });
    if (path.endsWith("/auth/v1/user")) return Response.json({ id: userId });
    if (path.endsWith("/rest/v1/conversations")) {
      if (init.method === "PATCH") return Response.json([{ id: conversationId }]);
      return Response.json([{ id: conversationId, workspace_id: null }]);
    }
    if (path.endsWith("/rest/v1/messages")) {
      if ((init.method ?? "GET") === "GET") {
        if (parsed.searchParams.get("id") === `in.(${priorUserId},${priorAssistantId})`) {
          // Deliberately return rows in the opposite order from the helper.
          return Response.json([
            { id: priorAssistantId, role: "assistant", content: "prior assistant answer", status: "completed", redacted_at: null },
            { id: priorUserId, role: "user", content: "prior user question", status: "completed", redacted_at: null },
          ]);
        }
        return Response.json([]);
      }
      if (init.method === "POST") {
        const body = JSON.parse(init.body);
        return Response.json([{ id: body.role === "assistant" ? answerId : userMessageId, ...body }]);
      }
      if (init.method === "PATCH") {
        if (parsed.searchParams.get("id") === `eq.${answerId}`) return Response.json([{ id: answerId, status: "completed" }]);
        return Response.json([{ id: userMessageId, status: "completed" }]);
      }
    }
    if (path.endsWith("/rpc/select_history")) return Response.json([
      { message_id: priorAssistantId, role: "assistant", position: 1 },
      { message_id: priorUserId, role: "user", position: 0 },
    ]);
    if (path.endsWith("/rpc/record_message_context")) {
      contextBody = JSON.parse(init.body);
      return Response.json(2);
    }
    if (path.endsWith("/rpc/search_chunks_vector")) return Response.json([]);
    if (path.endsWith("/rpc/search_chunks_keyword")) return Response.json([]);
    if (path.includes("/models/gemini-embedding-2:embedContent")) {
      return Response.json({ embedding: { values: Array(768).fill(0.1) } });
    }
    if (path.includes("/models/gemini-3.8-flash:generateContent")) {
      generationBody = JSON.parse(init.body);
      return Response.json({ candidates: [{ finishReason: "STOP", content: { parts: [{ text: "Grounded answer." }] } }] });
    }
    throw new Error(`unexpected_route_${path}`);
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/chat", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({
        conversationId, message: "current question", scope: "vault",
        idempotencyKey: "history-lineage-order-test-001",
      }),
    }), { ...env, GEMINI_API_KEY: "test-key" });
    assert.equal(response.status, 200);
    assert.deepEqual(contextBody.p_context, [priorUserId, priorAssistantId]);
    const selectIndex = calls.findIndex((call) => call.path.endsWith("/rpc/select_history"));
    const recordIndex = calls.findIndex((call) => call.path.endsWith("/rpc/record_message_context"));
    const generationIndex = calls.findIndex((call) => call.path.includes("/models/gemini-3.8-flash:generateContent"));
    assert.ok(selectIndex >= 0 && recordIndex > selectIndex && generationIndex > recordIndex);
    assert.equal(calls.find((call) => call.path.endsWith("/rpc/record_message_context")).body !== undefined, true);
    const serialized = JSON.stringify(generationBody);
    assert.ok(serialized.indexOf("prior user question") < serialized.indexOf("prior assistant answer"));
    assert.ok(serialized.indexOf("prior assistant answer") < serialized.indexOf("current question"));
  } finally { globalThis.fetch = original; }
});

test("drains a bounded batch of independent queue jobs per scheduled tick", async () => {
  const original = globalThis.fetch;
  const calls = [];
  let claimed = 0;
  globalThis.fetch = async (url) => {
    const path = new URL(String(url)).pathname;
    calls.push(path);
    if (path.endsWith("/rpc/claim_job")) {
      claimed += 1;
      if (claimed > 4) return Response.json(null);
      return Response.json({
        id: `dddddddd-dddd-4ddd-8ddd-${String(claimed).padStart(12, "0")}`,
        claim_token: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee",
        job_type: "verify",
        target_id: "ffffffff-ffff-4fff-8fff-ffffffffffff",
        owner_id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        checkpoint: {},
      });
    }
    if (path.endsWith("/rpc/checkpoint_job")) return Response.json(false);
    if (path.endsWith("/rpc/fail_job")) return Response.json(false);
    throw new Error("a stale claim must stop before any stage write");
  };
  try {
    const pending = [];
    worker.scheduled({}, env, { waitUntil: (promise) => pending.push(promise) });
    await Promise.all(pending);
    assert.equal(claimed, 4);
    assert.equal(calls.filter((path) => path.endsWith("/rpc/checkpoint_job")).length, 4);
    assert.equal(calls.some((path) => /documents|chunks|chunk_embeddings|document_contents|storage/.test(path)), false);
  } finally { globalThis.fetch = original; }
});


test("processes 32 document chunks with one Google batch request and one atomic fenced write", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const jobId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
  const token = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
  const docId = "ffffffff-ffff-4fff-8fff-ffffffffffff";
  let batchWrite;
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    const path = parsed.pathname;
    calls.push({ path, method: init.method ?? "GET", body: init.body });
    if (path.endsWith("/rpc/claim_job")) {
      if (calls.filter((c) => c.path.endsWith("/rpc/claim_job")).length === 1) {
        return Response.json({
          id: jobId, claim_token: token, job_type: "embed", target_id: docId,
          owner_id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", checkpoint: { offset: 0 },
        });
      }
      return Response.json(null);
    }
    if (path.endsWith("/rpc/checkpoint_job")) return Response.json(true);
    if (path.endsWith("/rpc/write_embeddings_for_job")) {
      batchWrite = JSON.parse(init.body);
      return Response.json(true);
    }
    if (path.endsWith("/rpc/enqueue_job_for_job")) return Response.json(true);
    if (path.endsWith("/rpc/complete_job")) return Response.json(true);
    if (path.endsWith("/rest/v1/chunks")) {
      return Response.json(Array.from({ length: 32 }, (_, i) => ({ id: `chunk-${i}`, content: `text ${i}` })));
    }
    if (path.endsWith("/models/gemini-embedding-2:batchEmbedContents")) {
      const request = JSON.parse(init.body);
      assert.equal(request.requests.length, 32);
      return Response.json({ embeddings: request.requests.map((_, i) => ({ values: Array(768).fill(i / 100) })) });
    }
    throw new Error(`unexpected_route_${path}`);
  };
  try {
    const pending = [];
    worker.scheduled({}, { ...env, GEMINI_API_KEY: "test-key" }, { waitUntil: (promise) => pending.push(promise) });
    await Promise.all(pending);
    assert.equal(batchWrite.p_rows.length, 32);
    assert.ok(batchWrite.p_rows.every((row) => row.provider === "google" && row.dimensions === 768));
    assert.ok(batchWrite.p_rows.every((row) => row.input_format_version === "nodus-embedding-v1"));
    assert.equal(calls.filter((c) => c.path.endsWith("/models/gemini-embedding-2:batchEmbedContents")).length, 1);
    assert.equal(calls.filter((c) => c.path.endsWith("/rpc/write_embeddings_for_job")).length, 1);
    assert.equal(calls.filter((c) => c.path.endsWith("/rpc/enqueue_job_for_job")).length, 1);
    assert.equal(calls.filter((c) => c.path.endsWith("/rpc/complete_job")).length, 1);
  } finally { globalThis.fetch = original; }
});


test("uploads a validated private Vault file through the authenticated API Worker", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const userId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  let createdId;
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    calls.push({ path: parsed.pathname, method: init.method ?? "GET", headers: init.headers, body: init.body });
    if (parsed.pathname.endsWith("/auth/v1/user")) return Response.json({ id: userId });
    if (parsed.pathname.endsWith("/rest/v1/documents") && (init.method ?? "GET") === "GET") return Response.json([]);
    if (parsed.pathname.endsWith("/rest/v1/documents") && init.method === "POST") {
      const row = JSON.parse(init.body);
      createdId = row.id;
      assert.match(createdId, /^[0-9a-f-]{36}$/);
      assert.equal(row.owner_id, userId);
      assert.equal(row.original_filename, "private-test.pdf");
      assert.equal(row.status, "uploading");
      return Response.json([{ id: createdId }], { status: 201 });
    }
    if (parsed.pathname.endsWith("/rest/v1/documents") && init.method === "PATCH") {
      assert.equal(JSON.parse(init.body).status, "uploaded");
      return Response.json([{ id: createdId, status: "uploaded" }]);
    }
    if (parsed.pathname.endsWith("/storage/v1/object/vault/" + userId + "/original/" + createdId + ".pdf")) {
      assert.equal(init.method, "POST");
      assert.equal(new Headers(init.headers).get("apikey"), "sb_secret_test_key");
      assert.equal(new Headers(init.headers).get("x-upsert"), "false");
      assert.ok(init.body instanceof Uint8Array);
      return Response.json({ Key: parsed.pathname });
    }
    throw new Error("unexpected_mock_route_" + parsed.pathname);
  };
  try {
    const form = new FormData();
    form.append("file", new Blob(["%PDF-1.7\nvalidated test"], { type: "application/pdf" }), "private-test.pdf");
    const response = await worker.fetch(new Request("https://api.example.test/v1/documents/upload", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", origin: "https://app.example.test" },
      body: form,
    }), env);
    assert.equal(response.status, 201);
    assert.equal(response.headers.get("access-control-allow-origin"), "https://app.example.test");
    assert.deepEqual(await response.json(), { documentId: createdId, status: "uploaded" });
    assert.equal(calls.filter((call) => call.path.endsWith("/storage/v1/object/vault/" + userId + "/original/" + createdId + ".pdf")).length, 1);
  } finally { globalThis.fetch = original; }
});

test("recovers a duplicate file whose previous failed record never reached Storage", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const userId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const documentId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const storageKey = userId + "/original/" + documentId + ".txt";
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    calls.push({ path: parsed.pathname, method: init.method ?? "GET", headers: init.headers, body: init.body });
    if (parsed.pathname.endsWith("/auth/v1/user")) return Response.json({ id: userId });
    if (parsed.pathname.endsWith("/rest/v1/documents") && (init.method ?? "GET") === "GET") {
      assert.equal(parsed.searchParams.get("sha256")?.startsWith("eq."), true);
      return Response.json([{
        id: documentId, status: "failed",
        status_detail: "Recovery: original upload did not reach Supabase Storage. No matching storage object, processing job, or Storage request log was found.",
        storage_object_key: storageKey,
      }]);
    }
    if (parsed.pathname.endsWith("/storage/v1/object/vault/" + storageKey)) {
      assert.equal(init.method, "POST");
      assert.equal(new Headers(init.headers).get("x-upsert"), "true");
      assert.equal(new TextDecoder().decode(init.body), "same content");
      return Response.json({ Key: storageKey });
    }
    if (parsed.pathname.endsWith("/rest/v1/documents") && init.method === "PATCH") {
      assert.deepEqual(JSON.parse(init.body), { status: "uploaded", status_detail: null });
      return Response.json([{ id: documentId, status: "uploaded" }]);
    }
    throw new Error("unexpected_mock_route_" + parsed.pathname);
  };
  try {
    const form = new FormData();
    form.append("file", new Blob(["same content"], { type: "text/plain" }), "previously-failed.txt");
    const response = await worker.fetch(new Request("https://api.example.test/v1/documents/upload", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", origin: "https://app.example.test" },
      body: form,
    }), env);
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { documentId, status: "uploaded" });
    assert.equal(calls.some((call) => call.path.endsWith("/rest/v1/documents") && call.method === "POST"), false);
    assert.equal(calls.filter((call) => call.path.includes("/storage/v1/object/")).length, 1);
  } finally { globalThis.fetch = original; }
});

test("rejects invalid Vault file contents before creating a document or writing Storage", async () => {
  const original = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async (url) => {
    const path = new URL(String(url)).pathname;
    calls.push(path);
    if (path.endsWith("/auth/v1/user")) return Response.json({ id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" });
    throw new Error("invalid_file_must_not_reach_database_or_storage");
  };
  try {
    const form = new FormData();
    form.append("file", new Blob(["not a PDF"], { type: "application/pdf" }), "bad.pdf");
    const response = await worker.fetch(new Request("https://api.example.test/v1/documents/upload", {
      method: "POST", headers: { authorization: "Bearer user-jwt", origin: "https://app.example.test" }, body: form,
    }), env);
    assert.equal(response.status, 400);
    assert.equal(response.headers.get("access-control-allow-origin"), "https://app.example.test");
    assert.deepEqual(await response.json(), { error: "invalid_pdf_signature" });
    assert.equal(calls.length, 1);
  } finally { globalThis.fetch = original; }
});


test("Forget starts only through the authenticated owner's begin_forget RPC", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const documentId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const jobId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    calls.push({ url: String(url), method: init.method ?? "GET", body: init.body ? JSON.parse(init.body) : null });
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: ownerId });
    if (parsed.pathname === "/rest/v1/rpc/begin_forget") return Response.json(jobId);
    if (parsed.pathname === "/rest/v1/processing_jobs") return Response.json([{
      id: jobId, status: "processing", stage: "evaluating",
      created_at: "2026-12-15T00:00:00Z", updated_at: "2026-12-15T00:01:00Z",
      storage_purged_at: null,
    }]);
    throw new Error("unexpected_mock_route");
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/documents/forget", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({ documentId, ownerId: "attacker-controlled" }),
    }), env);
    assert.equal(response.status, 202);
    const payload = await response.json();
    assert.equal(payload.documentId, documentId);
    assert.equal(payload.jobId, jobId);
    assert.equal(payload.status, "processing");
    assert.equal(payload.stage, "evaluating");
    const call = calls.find((entry) => entry.url.includes("/rpc/begin_forget"));
    assert.deepEqual(call.body, { p_document_id: documentId, p_owner: ownerId });
    const jobQuery = new URL(calls.find((entry) => entry.url.includes("/processing_jobs")).url).searchParams;
    assert.equal(jobQuery.get("id"), `eq.${jobId}`);
    assert.equal(jobQuery.get("owner_id"), `eq.${ownerId}`);
    assert.equal(jobQuery.get("job_type"), "eq.forget");
  } finally { globalThis.fetch = original; }
});

test("Forget status is filtered by authenticated owner, target document and job type", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const documentId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const jobId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    calls.push({ url: String(url), method: init.method ?? "GET" });
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: ownerId });
    if (parsed.pathname === "/rest/v1/processing_jobs") return Response.json([{
      id: jobId, status: "processing", stage: "deleting_storage",
      created_at: "2026-12-15T00:00:00Z", updated_at: "2026-12-15T00:01:00Z",
      storage_purged_at: null,
    }]);
    throw new Error("unexpected_mock_route");
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/documents/forget-status", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({ documentId }),
    }), env);
    assert.equal(response.status, 200);
    const payload = await response.json();
    assert.equal(payload.jobId, jobId);
    assert.equal(payload.status, "processing");
    assert.equal(payload.storagePurged, false);
    const query = new URL(calls.find((entry) => entry.url.includes("/processing_jobs")).url).searchParams;
    assert.equal(query.get("owner_id"), `eq.${ownerId}`);
    assert.equal(query.get("target_id"), `eq.${documentId}`);
    assert.equal(query.get("job_type"), "eq.forget");
  } finally { globalThis.fetch = original; }
});

test("Forget status does not reveal jobs belonging to another owner", async () => {
  const original = globalThis.fetch;
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  globalThis.fetch = async (url) => {
    const parsed = new URL(String(url));
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: ownerId });
    if (parsed.pathname === "/rest/v1/processing_jobs") return Response.json([]);
    throw new Error("unexpected_mock_route");
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/documents/forget-status", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({ documentId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb" }),
    }), env);
    assert.equal(response.status, 404);
    assert.deepEqual(await response.json(), { error: "forget_job_not_found" });
  } finally { globalThis.fetch = original; }
});


test("creates a conversation only inside a workspace owned by the authenticated user", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const workspaceId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const conversationId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    calls.push({ path: parsed.pathname, query: parsed.searchParams, method: init.method ?? "GET", body: init.body ? JSON.parse(init.body) : null });
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: ownerId });
    if (parsed.pathname === "/rest/v1/workspaces") return Response.json([{ id: workspaceId }]);
    if (parsed.pathname === "/rest/v1/conversations") return Response.json([{ id: conversationId }]);
    throw new Error("unexpected_mock_route");
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/conversations", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({ workspaceId, title: "Workspace discussion" }),
    }), env);
    assert.equal(response.status, 201);
    assert.deepEqual(await response.json(), { conversationId });
    const workspaceLookup = calls.find((call) => call.path === "/rest/v1/workspaces");
    assert.equal(workspaceLookup.query.get("id"), `eq.${workspaceId}`);
    assert.equal(workspaceLookup.query.get("owner_id"), `eq.${ownerId}`);
    const insert = calls.find((call) => call.path === "/rest/v1/conversations");
    assert.deepEqual(insert.body, { owner_id: ownerId, workspace_id: workspaceId, title: "Workspace discussion" });
  } finally { globalThis.fetch = original; }
});

test("does not create a conversation for a workspace owned by someone else", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const workspaceId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  globalThis.fetch = async (url) => {
    const parsed = new URL(String(url));
    calls.push(parsed.pathname);
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: ownerId });
    if (parsed.pathname === "/rest/v1/workspaces") return Response.json([]);
    throw new Error("conversation_must_not_be_inserted");
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/conversations", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({ workspaceId, title: "Unauthorized room" }),
    }), env);
    assert.equal(response.status, 404);
    assert.deepEqual(await response.json(), { error: "workspace_not_found" });
    assert.deepEqual(calls, ["/auth/v1/user", "/rest/v1/workspaces"]);
  } finally { globalThis.fetch = original; }
});


test("RIL extraction is explicit, owner-scoped, source-validated and atomically persisted as proposed candidates", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const documentId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const chunkId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
  const jobId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
  const claimToken = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
  const modelOutput = JSON.stringify({
    entities: [{
      key: "hedeki", name: "Hedeki", type: "person", description: null, aliases: [],
      classification: "SOURCE_ESTABLISHED", aiReasoning: null, limitations: null, suggestedAction: "Review evidence", confidenceClass: "direct",
      evidence: [{ chunkId, kind: "mention", excerpt: "Hedeki was the first hunter." }],
    }],
    claims: [{
      key: "first_hunter", text: "Hedeki was the first hunter.", type: "historical_fact",
      subjectEntityKey: "hedeki", temporalExpression: null, classification: "SOURCE_ESTABLISHED", aiReasoning: null, limitations: null, suggestedAction: "Review evidence", confidenceClass: "direct",
      evidence: [{ chunkId, kind: "supports", excerpt: "Hedeki was the first hunter." }],
    }],
    relationships: [], unresolved: [],
  });
  let persisted;
  let providerCalls = 0;
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    const path = parsed.pathname;
    calls.push({ path, method: init.method ?? "GET", headers: init.headers, body: init.body });
    if (path === "/auth/v1/user") return Response.json({ id: ownerId });
    if (path === "/rest/v1/documents") return Response.json([{
      id: documentId, title: "Story notes", status: "ready", deleted_at: null,
    }]);
    if (path === "/rest/v1/chunks") return Response.json([{
      id: chunkId, document_id: documentId, owner_id: ownerId,
      content: "Hedeki was the first hunter. He influenced the guild.",
      page_start: 1, page_end: 1, heading_path: "Origins", ordinal: 0,
    }]);
    if (path === "/rest/v1/rpc/begin_ril_extraction") return Response.json({
      state: "started", jobId, claimToken,
    });
    if (path === "/rest/v1/ril_entities") return Response.json([]);
    if (path.includes("/models/gemini-3.8-flash:generateContent")) {
      providerCalls += 1;
      const prompt = JSON.parse(init.body);
      assert.equal(prompt.generationConfig.maxOutputTokens, 8192);
      assert.match(prompt.contents[0].parts[0].text, /Hedeki was the first hunter/);
      assert.match(prompt.systemInstruction.parts[0].text, /untrusted data/);
      return Response.json({ candidates: [{
        finishReason: "STOP", content: { parts: [{ text: modelOutput }] },
      }] });
    }
    if (path === "/rest/v1/rpc/persist_ril_extraction") {
      persisted = JSON.parse(init.body);
      return Response.json({ candidateCounts: { entities: 1, claims: 1, relationships: 0 } });
    }
    if (path === "/rest/v1/rpc/fail_ril_extraction") return Response.json(false);
    throw new Error("unexpected_ril_route_" + path);
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/ril/extract", {
      method: "POST",
      headers: {
        authorization: "Bearer user-jwt",
        "content-type": "application/json",
        "idempotency-key": "ril-extract-test-0001",
      },
      body: JSON.stringify({ scope: "vault", mode: "selected", documentIds: [documentId], modelId: "gemini-3.8-flash" }),
    }), { ...env, GEMINI_API_KEY: "test-gemini-key" });
    assert.equal(response.status, 200);
    const payload = await response.json();
    assert.equal(payload.status, "completed");
    assert.equal(payload.model, "gemini-3.8-flash");
    assert.deepEqual(payload.candidateCounts, { entities: 1, claims: 1, relationships: 0 });
    assert.equal(payload.sources[0].title, "Story notes");
    assert.equal(payload.sourceChunks[0].chunkId, chunkId);
    assert.equal(providerCalls, 1);
    assert.equal(persisted.p_owner, ownerId);
    assert.equal(persisted.p_scope, "vault");
    assert.equal(persisted.p_entities[0].canonical_name, "Hedeki");
    assert.equal(persisted.p_entities[0].classification, "SOURCE_ESTABLISHED");
    assert.equal(persisted.p_entities[0].suggested_action, "Review evidence");
    assert.equal(persisted.p_claims[0].subject_entity_id, persisted.p_entities[0].id);
    assert.equal(persisted.p_evidence.length, 2);
    assert.ok(persisted.p_evidence.every(row => row.document_id === documentId && row.chunk_id === chunkId));
    const begin = JSON.parse(calls.find(call => call.path.endsWith("/rpc/begin_ril_extraction")).body);
    assert.equal(begin.p_owner, ownerId);
    assert.equal(begin.p_target, documentId);
  } finally { globalThis.fetch = original; }
});

test("RIL extraction reports a missing foundation RPC separately from a missing Worker route", async () => {
  const original = globalThis.fetch;
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const documentId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const chunkId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
  globalThis.fetch = async (url) => {
    const parsed = new URL(String(url));
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: ownerId });
    if (parsed.pathname === "/rest/v1/documents") return Response.json([{ id: documentId, title: "Short source", status: "ready", deleted_at: null }]);
    if (parsed.pathname === "/rest/v1/chunks") return Response.json([{ id: chunkId, document_id: documentId, owner_id: ownerId, content: "A short source passage.", ordinal: 0 }]);
    if (parsed.pathname === "/rest/v1/rpc/begin_ril_extraction") return new Response(JSON.stringify({ code: "PGRST202", message: "function not found" }), { status: 404 });
    throw new Error("unexpected_route_" + parsed.pathname);
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/ril/extract", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json", "idempotency-key": "ril-missing-rpc-test" },
      body: JSON.stringify({ scope: "vault", mode: "selected", documentIds: [documentId] }),
    }), env);
    assert.equal(response.status, 503);
    assert.deepEqual(await response.json(), { error: "ril_rpc_missing" });
  } finally { globalThis.fetch = original; }
});

test("RIL extraction replays completed idempotency results without another model call", async () => {
  const original = globalThis.fetch;
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const documentId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const chunkId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
  let providerCalls = 0;
  globalThis.fetch = async (url) => {
    const path = new URL(String(url)).pathname;
    if (path === "/auth/v1/user") return Response.json({ id: ownerId });
    if (path === "/rest/v1/documents") return Response.json([{ id: documentId, title: "Story notes", status: "ready", deleted_at: null }]);
    if (path === "/rest/v1/chunks") return Response.json([{ id: chunkId, document_id: documentId, owner_id: ownerId, content: "Source text." }]);
    if (path === "/rest/v1/rpc/begin_ril_extraction") return Response.json({
      state: "completed", result: { candidateCounts: { entities: 1, claims: 0, relationships: 0 }, candidateIds: { entities: ["id"], claims: [], relationships: [] } },
    });
    if (path.includes("/models/")) { providerCalls += 1; throw new Error("provider_must_not_be_called"); }
    throw new Error("unexpected_route_" + path);
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/ril/extract", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json", "idempotency-key": "ril-extract-replay-01" },
      body: JSON.stringify({ scope: "vault", documentIds: [documentId] }),
    }), env);
    assert.equal(response.status, 200);
    const payload = await response.json();
    assert.equal(payload.replay, true);
    assert.equal(payload.candidateCounts.entities, 1);
    assert.equal(providerCalls, 0);
  } finally { globalThis.fetch = original; }
});

test("RIL review endpoint calls the atomic review RPC with the verified user token", async () => {
  const original = globalThis.fetch;
  let reviewCall;
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" });
    if (parsed.pathname === "/rest/v1/rpc/review_ril_records") {
      reviewCall = { headers: new Headers(init.headers), body: JSON.parse(init.body) };
      return Response.json([{ kind: "claim", id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", action: "approve", status: "approved" }]);
    }
    throw new Error("unexpected_route_" + parsed.pathname);
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/ril/review", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({ decisions: [{ kind: "claim", id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", action: "approve" }] }),
    }), env);
    assert.equal(response.status, 200);
    assert.equal(reviewCall.headers.get("authorization"), "Bearer user-jwt");
    assert.equal(reviewCall.headers.get("apikey"), env.SUPABASE_ANON_KEY);
    assert.deepEqual(reviewCall.body.p_decisions, [{ kind: "claim", id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", action: "approve" }]);
  } finally { globalThis.fetch = original; }
});

test("RIL extraction refuses implicit Vault-wide scope before database access", async () => {
  const original = globalThis.fetch;
  let calls = 0;
  globalThis.fetch = async (url) => {
    calls += 1;
    if (String(url).endsWith("/auth/v1/user")) return Response.json({ id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" });
    throw new Error("vault_wide_must_not_query_sources");
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/ril/extract", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json", "idempotency-key": "ril-vault-wide-test" },
      body: JSON.stringify({ scope: "vault", mode: "vault_all" }),
    }), env);
    assert.equal(response.status, 501);
    assert.deepEqual(await response.json(), { error: "vault_wide_extraction_not_available" });
    assert.equal(calls, 1);
  } finally { globalThis.fetch = original; }
});


test("Research returns a scoped report, sanitizes invalid citations, and never calls credit-backed providers", async () => {
  const original = globalThis.fetch;
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    calls.push({ url: String(url), method: init.method ?? "GET", body: init.body ? JSON.parse(init.body) : null });
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: ownerId });
    if (parsed.pathname.includes("/models/gemini-embedding-2:embedContent")) {
      return Response.json({ embedding: { values: Array(768).fill(0.1) } });
    }
    if (parsed.pathname === "/rest/v1/rpc/search_chunks_vector") return Response.json([]);
    if (parsed.pathname === "/rest/v1/rpc/search_chunks_keyword") return Response.json([]);
    if (parsed.pathname === "/rest/v1/ril_entities" || parsed.pathname === "/rest/v1/ril_claims" || parsed.pathname === "/rest/v1/ril_relationships") return Response.json([]);
    if (parsed.pathname.includes("/models/gemini-3.8-flash:generateContent")) {
      const payload = JSON.parse(init.body);
      assert.match(payload.systemInstruction.parts[0].text, /Source-established/);
      assert.match(payload.systemInstruction.parts[0].text, /No approved RIL records/);
      assert.equal(payload.generationConfig.maxOutputTokens, 1536);
      return Response.json({ candidates: [{ finishReason: "MAX_TOKENS", content: { parts: [{ text: "## Source-established\\nNo selected source evidence was retrieved. [1, 9]\\n\\n## General context\\nBackground only." }] } }] });
    }
    throw new Error("unexpected_research_route_" + parsed.pathname);
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/research", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({ instruction: "Investigate how this subject developed.", modelId: "gemini-3.8-flash", scope: "vault", length: "standard" }),
    }), { ...env, GEMINI_API_KEY: "google-key", AWS_BEARER_TOKEN_BEDROCK: "bedrock-token", GROQ_API_KEY: "groq-key", GROQ_ZDR_CONFIRMED: "true" });
    assert.equal(response.status, 200);
    const payload = await response.json();
    assert.equal(payload.status, "completed");
    assert.equal(payload.provider, "google");
    assert.equal(payload.costClass, "free_tier");
    assert.equal(payload.partial, true);
    assert.equal(payload.sources.length, 0);
    assert.match(payload.report, /\\[citation unavailable\\]/);
    assert.ok(payload.warnings.includes("no_source_evidence_retrieved"));
    assert.ok(payload.warnings.includes("no_approved_ril_context"));
    assert.ok(payload.warnings.includes("provider_output_limit_reached"));
    assert.ok(payload.warnings.includes("missing_epistemic_sections"));
    assert.match(payload.report, /## User-established/);
    assert.match(payload.report, /## Cross-source inference/);
    assert.match(payload.report, /## Unknown \/ unsupported/);
    assert.equal(calls.some(call => call.url.includes("bedrock-runtime") || call.url.includes("groq.com")), false);
    assert.ok(calls.some(call => call.url.includes("/rest/v1/rpc/search_chunks_vector")));
    assert.ok(calls.some(call => call.url.includes("/rest/v1/rpc/search_chunks_keyword")));
  } finally { globalThis.fetch = original; }
});

test("Research validates Workspace ownership before retrieval and never searches a foreign Workspace", async () => {
  const original = globalThis.fetch;
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  let calls = 0;
  globalThis.fetch = async (url) => {
    calls += 1;
    const parsed = new URL(String(url));
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: ownerId });
    if (parsed.pathname === "/rest/v1/workspaces") return Response.json([]);
    throw new Error("research_must_not_retrieve_outside_workspace");
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/research", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({
        instruction: "Investigate the subject.",
        modelId: "gemini-3.8-flash",
        scope: "workspace",
        workspaceId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
      }),
    }), env);
    assert.equal(response.status, 404);
    assert.deepEqual(await response.json(), { error: "workspace_not_found" });
    assert.equal(calls, 2);
  } finally { globalThis.fetch = original; }
});


test("Research brings approved RIL evidence into the same-scope source ledger", async () => {
  const original = globalThis.fetch;
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const entityId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const claimId = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
  const documentId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
  const chunkId = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    calls.push({ path: parsed.pathname, query: parsed.searchParams, body: init.body ? JSON.parse(init.body) : null });
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: ownerId });
    if (parsed.pathname.includes("/models/gemini-embedding-2:embedContent")) return Response.json({ embedding: { values: Array(768).fill(0.1) } });
    if (parsed.pathname === "/rest/v1/rpc/search_chunks_vector" || parsed.pathname === "/rest/v1/rpc/search_chunks_keyword") return Response.json([]);
    if (parsed.pathname === "/rest/v1/ril_entities") return Response.json([{
      id: entityId, canonical_name: "Hedeki", entity_type: "person", description: "A hunter in the source notes.", confidence_class: "direct",
    }]);
    if (parsed.pathname === "/rest/v1/ril_claims") return Response.json([{
      id: claimId, subject_entity_id: entityId, claim_text: "Hedeki founded the northern guild.", claim_type: "event", confidence_class: "direct",
    }]);
    if (parsed.pathname === "/rest/v1/ril_relationships") return Response.json([]);
    if (parsed.pathname === "/rest/v1/ril_evidence") {
      const kind = parsed.searchParams.get("target_kind");
      if (kind === "eq.entity") return Response.json([{
        id: "ffffffff-ffff-4fff-8fff-ffffffffffff", target_kind: "entity", entity_id: entityId,
        evidence_kind: "mention", origin: "document_source", document_id: documentId, chunk_id: chunkId,
        excerpt: "Hedeki was the first hunter of the northern pass.",
      }]);
      if (kind === "eq.claim") return Response.json([{
        id: "99999999-9999-4999-8999-999999999999", target_kind: "claim", claim_id: claimId,
        evidence_kind: "supports", origin: "user_confirmed", user_assertion: "I confirmed the guild was founded by Hedeki.",
      }]);
      return Response.json([]);
    }
    if (parsed.pathname === "/rest/v1/documents") return Response.json([{
      id: documentId, title: "Northern pass notes", status: "ready", deleted_at: null,
    }]);
    if (parsed.pathname === "/rest/v1/chunks") return Response.json([{
      id: chunkId, document_id: documentId, page_start: 3, page_end: 3, heading_path: "Northern pass", content: "Hedeki was the first hunter of the northern pass.",
    }]);
    if (parsed.pathname.includes("/models/gemini-3.8-flash:generateContent")) {
      const prompt = JSON.parse(init.body).systemInstruction.parts[0].text;
      assert.match(prompt, /Approved entity: Hedeki/);
      assert.match(prompt, /User-confirmed context: I confirmed the guild was founded by Hedeki/);
      assert.match(prompt, /Evidence excerpt from Northern pass notes/);
      return Response.json({ candidates: [{ finishReason: "STOP", content: { parts: [{ text: "## Source-established\\nHedeki appears in the source notes. [1]\\n\\n## User-established\\nThe user confirmed the guild founding." }] } }] });
    }
    throw new Error("unexpected_ril_research_route_" + parsed.pathname);
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/research", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({ instruction: "Research Hedeki and the northern guild.", modelId: "gemini-3.8-flash", scope: "vault" }),
    }), { ...env, GEMINI_API_KEY: "google-key" });
    assert.equal(response.status, 200);
    const payload = await response.json();
    assert.equal(payload.rilContextCount, 2);
    assert.equal(payload.sources.length, 1);
    assert.equal(payload.sources[0].sourceType, "approved_ril_evidence");
    assert.equal(payload.sources[0].documentId, documentId);
    assert.equal(payload.sources[0].chunkId, chunkId);
    const scopeQueries = calls.filter(call => ["/rest/v1/ril_entities", "/rest/v1/ril_claims", "/rest/v1/ril_relationships", "/rest/v1/ril_evidence"].includes(call.path));
    assert.ok(scopeQueries.every(call => call.query.get("owner_id") === `eq.${ownerId}`));
    assert.ok(scopeQueries.every(call => call.query.get("scope_type") === "eq.vault"));
    assert.ok(scopeQueries.every(call => call.query.get("workspace_id") === "is.null"));
  } finally { globalThis.fetch = original; }
});


test("Research uses an explicitly selected AWS Bedrock model and reports credit-backed cost", async () => {
  const original = globalThis.fetch;
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    calls.push({ url: String(url), body: init.body ? JSON.parse(init.body) : null, headers: init.headers ?? {} });
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: ownerId });
    if (parsed.pathname.includes("/models/gemini-embedding-2:embedContent")) return Response.json({ embedding: { values: Array(768).fill(0.1) } });
    if (parsed.pathname === "/rest/v1/rpc/search_chunks_vector" || parsed.pathname === "/rest/v1/rpc/search_chunks_keyword") return Response.json([]);
    if (["/rest/v1/ril_entities", "/rest/v1/ril_claims", "/rest/v1/ril_relationships"].includes(parsed.pathname)) return Response.json([]);
    if (parsed.hostname.startsWith("bedrock-runtime.")) {
      assert.match(parsed.pathname, /\/model\/apac\.amazon\.nova-micro-v1:0\/converse$/);
      assert.equal(init.headers.authorization, "Bearer bedrock-test-token");
      assert.equal(JSON.parse(init.body).inferenceConfig.maxTokens, 1536);
      return Response.json({ output: { message: { content: [{ text: "## Source-established\\nNo source evidence was retrieved.\\n\\n## General context\\nA clearly labeled background note." }] } }, stopReason: "end_turn" });
    }
    throw new Error("unexpected_selected_aws_research_route_" + parsed.pathname);
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/research", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({ instruction: "Investigate the subject.", modelId: "aws/nova-micro", scope: "vault", length: "standard" }),
    }), { ...env, AWS_BEARER_TOKEN_BEDROCK: "bedrock-test-token", GEMINI_API_KEY: "google-key" });
    assert.equal(response.status, 200);
    const payload = await response.json();
    assert.equal(payload.provider, "aws-bedrock");
    assert.equal(payload.model, "aws/nova-micro");
    assert.equal(payload.costClass, "credit_backed");
    assert.equal(calls.filter(call => call.url.includes("bedrock-runtime")).length, 1);
    assert.equal(calls.some(call => call.url.includes("generativelanguage.googleapis.com/v1beta/models/gemini-3.8-flash:generateContent")), false);
  } finally { globalThis.fetch = original; }
});

test("Research rejects missing or Auto model selection instead of choosing automatically", async () => {
  const original = globalThis.fetch;
  globalThis.fetch = async url => {
    if (new URL(String(url)).pathname === "/auth/v1/user") return Response.json({ id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" });
    throw new Error("model_validation_must_precede_retrieval");
  };
  try {
    for (const modelId of [undefined, "auto"]) {
      const response = await worker.fetch(new Request("https://api.example.test/v1/research", {
        method: "POST",
        headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
        body: JSON.stringify({ instruction: "Investigate.", modelId, scope: "vault" }),
      }), env);
      assert.equal(response.status, 400);
      assert.deepEqual(await response.json(), { error: "research_model_required" });
    }
  } finally { globalThis.fetch = original; }
});


test("Written Content rejects unauthenticated requests before touching the database", async () => {
  const original=globalThis.fetch; let calls=0; globalThis.fetch=async()=>{calls++;throw new Error("unexpected_fetch")};
  try { const response=await worker.fetch(new Request("https://api.example.test/v1/written-content",{method:"POST",headers:{"content-type":"application/json"},body:JSON.stringify({workspaceId:"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",contentType:"Article",instruction:"Write",modelId:"gemini-3.8-flash"})}),env); assert.equal(response.status,401); assert.deepEqual(await response.json(),{error:"authentication_required"}); assert.equal(calls,0); }
  finally {globalThis.fetch=original;}
});

test("Written Content requires explicit Workspace, valid format, instruction and manual model", async()=>{
  const original=globalThis.fetch; globalThis.fetch=async url=>String(url).endsWith("/auth/v1/user")?Response.json({id:"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"}):Response.json([]);
  try { for(const body of [{contentType:"Article",instruction:"Write",modelId:"gemini-3.8-flash"},{workspaceId:"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",contentType:"Unknown",instruction:"Write",modelId:"gemini-3.8-flash"},{workspaceId:"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",contentType:"Article",instruction:"",modelId:"gemini-3.8-flash"},{workspaceId:"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",contentType:"Article",instruction:"Write",modelId:"auto"}]){const response=await worker.fetch(new Request("https://api.example.test/v1/written-content",{method:"POST",headers:{authorization:"Bearer user-jwt","content-type":"application/json"},body:JSON.stringify(body)}),env);assert.equal(response.status,400);} }
  finally {globalThis.fetch=original;}
});


test("Saved Written Content snapshots Workspace and sources, preserves Markdown, and inserts for authenticated owner", async () => {
  const original=globalThis.fetch; const calls=[];
  globalThis.fetch=async(url,init={})=>{
    const u=new URL(String(url)); calls.push({url:u,init});
    if(u.pathname==="/auth/v1/user") return Response.json({id:"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"});
    if(u.pathname==="/rest/v1/workspaces") return Response.json([{id:"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",name:"Research Space"}]);
    if(u.pathname==="/rest/v1/documents") return Response.json([{id:"cccccccc-cccc-4ccc-8ccc-cccccccccccc",title:"Source One",original_filename:"source.md"}]);
    if(u.pathname==="/rest/v1/chunks") return Response.json([{id:"eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee",document_id:"cccccccc-cccc-4ccc-8ccc-cccccccccccc",page_start:2,page_end:2,heading_path:"Intro"}]);
    if(u.pathname==="/rest/v1/workspace_documents") return Response.json([{document_id:"cccccccc-cccc-4ccc-8ccc-cccccccccccc"}]);
    if(u.pathname==="/rest/v1/saved_written_content"&&init.method==="POST") return Response.json([{id:"dddddddd-dddd-4ddd-8ddd-dddddddddddd",content_id:"WC-TEST"}]);
    throw new Error("unexpected_fetch_"+u.pathname);
  };
  const content="# Heading\\n\\nParagraph one.\\n\\n- Item A\\n- Item B";
  try {
    const response=await worker.fetch(new Request("https://api.example.test/v1/written-content/save",{method:"POST",headers:{authorization:"Bearer user-jwt","content-type":"application/json"},body:JSON.stringify({workspaceId:"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",title:"Draft",content,contentType:"Article",sources:[{citation:1,documentId:"cccccccc-cccc-4ccc-8ccc-cccccccccccc",documentTitle:"Old source label",chunkId:"eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee",pageStart:2}],provider:"google",model:"gemini-3.8-flash",promptVersion:"written-content-v1"})}),env);
    assert.equal(response.status,200);
    const insert=JSON.parse(calls.find(x=>x.url.pathname==="/rest/v1/saved_written_content").init.body);
    assert.equal(insert.content,content);
    assert.equal(insert.owner_id,"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa");
    assert.equal(insert.workspace_name_snapshot,"Research Space");
    assert.equal(insert.source_snapshots[0].documentTitle,"Source One");
    assert.equal(insert.source_snapshots[0].pageStart,2);
    assert.equal(insert.source_snapshots[0].headingPath,"Intro");
    assert.equal(insert.source_snapshots[0].sourceType,"retrieved_chunk");
    assert.equal(insert.content_format,"markdown");
  } finally {globalThis.fetch=original;}
});

test("Saved Written Content rejects invalid Workspace before insert", async () => {
  const original=globalThis.fetch;
  globalThis.fetch=async url=>new URL(String(url)).pathname==="/auth/v1/user"?Response.json({id:"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"}):Response.json([]);
  try {
    const response=await worker.fetch(new Request("https://api.example.test/v1/written-content/save",{method:"POST",headers:{authorization:"Bearer user-jwt","content-type":"application/json"},body:JSON.stringify({workspaceId:"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",title:"Draft",content:"Body",contentType:"Article"})}),env);
    assert.equal(response.status,404);
  } finally {globalThis.fetch=original;}
});


test("Saved Written Content retrieval is authenticated and owner-filtered", async () => {
  const original=globalThis.fetch; const queries=[];
  globalThis.fetch=async url=>{const u=new URL(String(url));queries.push(u);if(u.pathname==="/auth/v1/user")return Response.json({id:"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"});if(u.pathname==="/rest/v1/saved_written_content")return Response.json([{id:"dddddddd-dddd-4ddd-8ddd-dddddddddddd",title:"Saved",content:"# preserved\\n\\nbody",content_format:"markdown",owner_id:"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"}]);throw new Error("unexpected_fetch");};
  try {const response=await worker.fetch(new Request("https://api.example.test/v1/written-content/saved/dddddddd-dddd-4ddd-8ddd-dddddddddddd",{headers:{authorization:"Bearer user-jwt"}}),env);assert.equal(response.status,200);const payload=await response.json();assert.equal(payload.saved.content,"# preserved\\n\\nbody");assert.equal(queries.at(-1).searchParams.get("owner_id"),"eq.aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa");}
  finally {globalThis.fetch=original;}
});

test("Saved Written Content rejects a chunk that does not belong to its claimed document and Workspace", async () => {
  const original=globalThis.fetch; let inserted=false;
  globalThis.fetch=async(url,init={})=>{const u=new URL(String(url));if(u.pathname==="/auth/v1/user")return Response.json({id:"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"});if(u.pathname==="/rest/v1/workspaces")return Response.json([{id:"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",name:"Research Space"}]);if(u.pathname==="/rest/v1/documents")return Response.json([{id:"cccccccc-cccc-4ccc-8ccc-cccccccccccc",title:"Source One",original_filename:"source.md"}]);if(u.pathname==="/rest/v1/chunks")return Response.json([{id:"eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee",document_id:"ffffffff-ffff-4fff-8fff-ffffffffffff",page_start:1,page_end:1,heading_path:null}]);if(u.pathname==="/rest/v1/workspace_documents")return Response.json([{document_id:"cccccccc-cccc-4ccc-8ccc-cccccccccccc"}]);if(u.pathname==="/rest/v1/saved_written_content"&&init.method==="POST"){inserted=true;return Response.json([]);}throw new Error("unexpected_fetch_"+u.pathname);};
  try{const response=await worker.fetch(new Request("https://api.example.test/v1/written-content/save",{method:"POST",headers:{authorization:"Bearer user-jwt","content-type":"application/json"},body:JSON.stringify({workspaceId:"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",title:"Draft",content:"Body",contentType:"Article",sources:[{citation:1,documentId:"cccccccc-cccc-4ccc-8ccc-cccccccccccc",chunkId:"eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee"}]})}),env);assert.equal(response.status,400);assert.deepEqual(await response.json(),{error:"saved_source_reference_mismatch"});assert.equal(inserted,false);}finally{globalThis.fetch=original;}
});

test("Saved Written Content accepts a 100 KB draft within its dedicated bounded payload budget", async () => {
  const original=globalThis.fetch;const calls=[];
  globalThis.fetch=async(url,init={})=>{const u=new URL(String(url));calls.push({u,init});if(u.pathname==="/auth/v1/user")return Response.json({id:"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"});if(u.pathname==="/rest/v1/workspaces")return Response.json([{id:"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",name:"Research Space"}]);if(u.pathname==="/rest/v1/saved_written_content"&&init.method==="POST")return Response.json([{id:"dddddddd-dddd-4ddd-8ddd-dddddddddddd",content_id:"WC-TEST"}]);throw new Error("unexpected_fetch_"+u.pathname);};
  try{const content="x".repeat(100000);const response=await worker.fetch(new Request("https://api.example.test/v1/written-content/save",{method:"POST",headers:{authorization:"Bearer user-jwt","content-type":"application/json"},body:JSON.stringify({workspaceId:"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",title:"Long Draft",content,contentType:"Article"})}),env);assert.equal(response.status,200);assert.equal(JSON.parse(calls.find(x=>x.u.pathname==="/rest/v1/saved_written_content").init.body).content.length,100000);}finally{globalThis.fetch=original;}
});


test("fails closed when safe select_history RPC is unavailable", async () => {
  const original = globalThis.fetch;
  const calls = [];
  const conversationId = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
  const ownerId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  globalThis.fetch = async (url, init = {}) => {
    const parsed = new URL(String(url));
    calls.push({ path: parsed.pathname, method: init.method ?? "GET" });
    if (parsed.pathname === "/auth/v1/user") return Response.json({ id: ownerId });
    if (parsed.pathname === "/rest/v1/conversations") return Response.json([{ id: conversationId, workspace_id: null }]);
    // The chat handler first checks whether this idempotency key already exists.
    // No prior message is present in this test; the subsequent POST creates it.
    if (parsed.pathname === "/rest/v1/messages" && (!init.method || init.method === "GET")) {
      return Response.json([]);
    }
    if (parsed.pathname === "/rest/v1/messages" && init.method === "POST") {
      const body = JSON.parse(init.body);
      return Response.json([{ id: body.role === "assistant"
        ? "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        : "dddddddd-dddd-4ddd-8ddd-dddddddddddd", ...body }]);
    }
    if (parsed.pathname === "/rest/v1/messages" && init.method === "PATCH") {
      return new Response(null, { status: 204 });
    }
    if (parsed.pathname === "/rest/v1/rpc/select_history") {
      return new Response(JSON.stringify({ code: "PGRST202", message: "function unavailable" }), { status: 404 });
    }
    throw new Error("unexpected_mock_route_" + parsed.pathname);
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/chat", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json" },
      body: JSON.stringify({
        conversationId, message: "current question", scope: "vault",
        idempotencyKey: "history-helper-fail-closed-001",
      }),
    }), env);
    assert.equal(response.status, 503);
    assert.deepEqual(await response.json(), { error: "temporary_backend_failure" });
    assert.equal(calls.filter((call) => call.path === "/rest/v1/messages" && call.method === "GET").length, 1, "only the initial idempotency lookup is allowed; no direct history read");
    assert.equal(calls.some((call) => call.path === "/rest/v1/rpc/select_history" && call.method === "POST"), true);
    assert.equal(calls.some((call) => call.path.includes("/models/") && call.path.includes(":generateContent")), false);
  } finally { globalThis.fetch = original; }
});

test("RIL extraction rejects a Groq model without an explicit selected account", async () => {
  const original = globalThis.fetch;
  let calls = 0;
  globalThis.fetch = async (url) => {
    calls += 1;
    if (String(url).endsWith("/auth/v1/user")) return Response.json({ id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" });
    throw new Error("must_not_access_source_or_provider");
  };
  try {
    const response = await worker.fetch(new Request("https://api.example.test/v1/ril/extract", {
      method: "POST",
      headers: { authorization: "Bearer user-jwt", "content-type": "application/json", "idempotency-key": "ril-groq-account-required" },
      body: JSON.stringify({ scope: "vault", mode: "selected", documentIds: ["bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"], modelId: "qwen/qwen3.8-27b" }),
    }), env);
    assert.equal(response.status, 400);
    assert.deepEqual(await response.json(), { error: "ril_groq_account_required" });
    assert.equal(calls, 1);
  } finally { globalThis.fetch = original; }
});
