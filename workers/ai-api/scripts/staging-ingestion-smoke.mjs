import { createHash, randomUUID } from "node:crypto";

const base = process.env.SUPABASE_URL;
const anon = process.env.SUPABASE_ANON_KEY;
const service = process.env.SUPABASE_SERVICE_ROLE_KEY;
const worker = process.env.WORKER_URL;
for (const [name, value] of Object.entries({ SUPABASE_URL: base, SUPABASE_ANON_KEY: anon, SUPABASE_SERVICE_ROLE_KEY: service, WORKER_URL: worker })) {
  if (!value) throw new Error(`missing_${name}`);
}
const adminHeaders = { apikey: service, ...(service.startsWith("sb_secret_") ? {} : { authorization: `Bearer ${service}` }), "content-type": "application/json" };
const publicHeaders = { apikey: anon, "content-type": "application/json" };
const tag = randomUUID();
const email = `nodus-staging-${process.env.GITHUB_RUN_ID ?? Date.now()}-${tag.slice(0, 8)}@example.com`;
const password = `Nodus-Staging-${randomUUID()}-Aa9!`;
const documentId = randomUUID();
const filename = "nodus-live-ingestion-smoke.txt";
const content = [
  "NODUS STAGING SYNTHETIC INGESTION FIXTURE",
  "",
  "Project: Nodus staging backend validation.",
  "The fictional Atlas Lantern initiative has a quarterly reserve of 731,204 credits.",
  "Its internal verification phrase is cobalt-orchid-731204.",
  "The project owner is the synthetic test account, not a real person.",
  "",
  "This document exists only to exercise upload, extraction, chunking, embedding, retrieval, and citation."
].join("\n");
const bytes = Buffer.from(content, "utf8");
const sha256 = createHash("sha256").update(bytes).digest("hex");
const originalKey = null;
let userId = null;
let accessToken = null;
let uploadedKey = null;
let extractedKey = null;
let failed = null;

async function request(url, init, expected = [200]) {
  const response = await fetch(url, init);
  const text = await response.text();
  let body = null;
  try { body = text ? JSON.parse(text) : null; } catch { body = text; }
  if (!expected.includes(response.status)) {
    const detail = typeof body === "object" && body ? JSON.stringify({ error: body.error, msg: body.msg, code: body.code }) : "";
    throw new Error(`http_${response.status}_${detail.slice(0, 300)}`);
  }
  return { response, body };
}
async function rest(path, init = {}, expected = [200]) {
  return request(`${base}/rest/v1/${path}`, {
    ...init,
    headers: { ...adminHeaders, ...(init.headers ?? {}) },
  }, expected);
}
async function storage(method, key) {
  const path = key.split("/").map(encodeURIComponent).join("/");
  return request(`${base}/storage/v1/object/vault/${path}`, {
    method,
    headers: { apikey: service, ...(service.startsWith("sb_secret_") ? {} : { authorization: `Bearer ${service}` }), "content-type": "application/json" },
  }, method === "DELETE" ? [200, 204, 404] : [200]);
}
try {
  const created = await request(`${base}/auth/v1/admin/users`, {
    method: "POST", headers: adminHeaders,
    body: JSON.stringify({ email, password, email_confirm: true, user_metadata: { nodus_staging_test: true } }),
  }, [200, 201]);
  userId = created.body?.id;
  if (!userId) throw new Error("auth_admin_create_missing_user_id");

  const signed = await request(`${base}/auth/v1/token?grant_type=password`, {
    method: "POST", headers: publicHeaders,
    body: JSON.stringify({ email, password }),
  }, [200]);
  accessToken = signed.body?.access_token;
  if (!accessToken) throw new Error("auth_password_signin_missing_access_token");

  uploadedKey = `${userId}/original/${documentId}.txt`;
  await request(`${base}/storage/v1/object/vault/${uploadedKey.split("/").map(encodeURIComponent).join("/")}`, {
    method: "POST",
    headers: { apikey: service, ...(service.startsWith("sb_secret_") ? {} : { authorization: `Bearer ${service}` }), "content-type": "text/plain; charset=utf-8", "x-upsert": "true" },
    body: bytes,
  }, [200]);

  await rest("documents", {
    method: "POST", headers: { Prefer: "return=representation" },
    body: JSON.stringify({
      id: documentId, owner_id: userId, title: "Nodus staging synthetic ingestion fixture",
      original_filename: filename, mime_type: "text/plain", file_size: bytes.length,
      storage_object_key: uploadedKey, sha256, status: "uploaded",
    }),
  }, [201]);

  const ingest = await request(`${worker}/v1/documents/ingest`, {
    method: "POST",
    headers: { authorization: `Bearer ${accessToken}`, "content-type": "application/json" },
    body: JSON.stringify({ documentId }),
  }, [202]);
  if (ingest.body?.status !== "queued") throw new Error("ingestion_not_queued");

  let finalDoc = null;
  const deadline = Date.now() + 6 * 60 * 1000;
  while (Date.now() < deadline) {
    const q = new URLSearchParams({ select: "id,status,status_detail,parser_name,parser_version", id: `eq.${documentId}`, owner_id: `eq.${userId}`, limit: "1" });
    const got = await rest(`documents?${q}`);
    finalDoc = got.body?.[0] ?? null;
    if (finalDoc?.status === "ready" || finalDoc?.status === "ready_keyword_only") break;
    if (finalDoc?.status === "failed") throw new Error(`ingestion_failed_${String(finalDoc.status_detail ?? "unknown").slice(0, 100)}`);
    await new Promise(resolve => setTimeout(resolve, 5000));
  }
  if (!finalDoc || !["ready", "ready_keyword_only"].includes(finalDoc.status)) {
    throw new Error(`ingestion_timeout_status_${finalDoc?.status ?? "missing"}`);
  }

  const contentsQ = new URLSearchParams({ select: "text_object_key,parser_name,parser_version", document_id: `eq.${documentId}`, owner_id: `eq.${userId}`, limit: "1" });
  const extracted = await rest(`document_contents?${contentsQ}`);
  extractedKey = extracted.body?.[0]?.text_object_key ?? null;
  if (!extractedKey) throw new Error("extracted_text_pointer_missing");

  const chunksQ = new URLSearchParams({ select: "id,content", document_id: `eq.${documentId}`, owner_id: `eq.${userId}`, order: "ordinal.asc" });
  const chunks = await rest(`chunks?${chunksQ}`);
  if (!Array.isArray(chunks.body) || chunks.body.length < 1) throw new Error("no_chunks_created");
  if (!chunks.body.some(row => row.content.includes("cobalt-orchid-731204"))) throw new Error("fixture_fact_missing_from_chunks");

  const embeddingsQ = new URLSearchParams({ select: "chunk_id,model_id,provider,dimensions", document_id: `eq.${documentId}`, owner_id: `eq.${userId}` });
  const embeddings = await rest(`chunk_embeddings?${embeddingsQ}`);
  const embeddedIds = new Set((embeddings.body ?? []).filter(e => e.provider === "google" && e.dimensions === 768).map(e => e.chunk_id));
  const embeddedCount = chunks.body.filter(c => embeddedIds.has(c.id)).length;

  const conversation = await request(`${worker}/v1/conversations`, {
    method: "POST", headers: { authorization: `Bearer ${accessToken}`, "content-type": "application/json" },
    body: JSON.stringify({ workspaceId: null, title: "Staging ingestion smoke test" }),
  }, [200, 201]);
  const conversationId = conversation.body?.conversationId;
  if (!conversationId) throw new Error("conversation_create_failed");

  const chat = await request(`${worker}/v1/chat`, {
    method: "POST",
    headers: { authorization: `Bearer ${accessToken}`, "content-type": "application/json", "idempotency-key": `nodus-smoke-${tag}` },
    body: JSON.stringify({ conversationId, message: "According to the uploaded fixture, what is the internal verification phrase and the quarterly reserve?", scope: "vault" }),
  }, [200]);
  const sources = chat.body?.sources ?? [];
  if (!sources.some(source => source.documentId === documentId)) throw new Error("retrieval_did_not_cite_uploaded_document");
  const answer = String(chat.body?.answer ?? "").toLowerCase();
  if (!answer.includes("cobalt-orchid-731204") || !answer.includes("731,204") && !answer.includes("731204")) {
    throw new Error("chat_answer_did_not_recover_fixture_facts");
  }

  console.log(JSON.stringify({
    result: "PASS",
    syntheticUserCreated: true,
    documentUploaded: true,
    ingestionStatus: finalDoc.status,
    parser: extracted.body?.[0]?.parser_name ?? finalDoc.parser_name,
    chunks: chunks.body.length,
    embeddedChunks: embeddedCount,
    retrievalCitedUploadedDocument: true,
    chatRecoveredFixtureFacts: true,
  }));
} catch (error) {
  failed = error;
} finally {
  const cleanupErrors = [];
  if (extractedKey) {
    try { await storage("DELETE", extractedKey); } catch (e) { cleanupErrors.push("extracted_object_cleanup_failed"); }
  }
  if (uploadedKey) {
    try { await storage("DELETE", uploadedKey); } catch (e) { cleanupErrors.push("original_object_cleanup_failed"); }
  }
  if (userId) {
    try {
      await request(`${base}/auth/v1/admin/users/${userId}`, {
        method: "DELETE", headers: adminHeaders,
      }, [200, 204]);
    } catch (e) { cleanupErrors.push("synthetic_auth_user_cleanup_failed"); }
  }
  if (cleanupErrors.length) {
    console.error(JSON.stringify({ cleanup: "FAILED", issues: cleanupErrors }));
    process.exitCode = 1;
  }
}
if (failed) {
  console.error(JSON.stringify({ result: "FAIL", reason: String(failed.message ?? failed).slice(0, 300) }));
  process.exitCode = 1;
}
