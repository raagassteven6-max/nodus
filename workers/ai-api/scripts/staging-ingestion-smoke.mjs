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
const email = `nodus-staging-real-doc-${process.env.GITHUB_RUN_ID ?? Date.now()}-${tag.slice(0, 8)}@example.com`;
const password = `Nodus-Staging-${randomUUID()}-Aa9!`;
const documentId = randomUUID();
const filename = "slayer_arts_worldbuilding_chat.docx";
const sourceKey = filename; // User-uploaded private Vault object; never delete or modify this source.
const mimeType = "application/vnd.openxmlformats-officedocument.wordprocessingml.document";
let userId = null;
let accessToken = null;
let uploadedKey = null;
let extractedKey = null;
let conversationId = null;
let failed = null;
let result = null;

async function request(url, init, expected = [200]) {
  const response = await fetch(url, init);
  const bytes = new Uint8Array(await response.arrayBuffer());
  let body = null;
  const text = new TextDecoder().decode(bytes);
  try { body = text ? JSON.parse(text) : null; } catch { body = text; }
  if (!expected.includes(response.status)) {
    const detail = typeof body === "object" && body ? JSON.stringify({ error: body.error, msg: body.msg, code: body.code }) : String(body ?? "");
    throw new Error(`http_${response.status}_${detail.slice(0, 300)}`);
  }
  return { response, body, bytes };
}
async function rest(path, init = {}, expected = [200]) {
  return request(`${base}/rest/v1/${path}`, {
    ...init,
    headers: { ...adminHeaders, ...(init.headers ?? {}) },
  }, expected);
}
async function storageGet(key) {
  const path = key.split("/").map(encodeURIComponent).join("/");
  return request(`${base}/storage/v1/object/vault/${path}`, {
    headers: { apikey: service, ...(service.startsWith("sb_secret_") ? {} : { authorization: `Bearer ${service}` }) },
  }, [200]);
}
async function storageUpload(key, bytes) {
  const path = key.split("/").map(encodeURIComponent).join("/");
  return request(`${base}/storage/v1/object/vault/${path}`, {
    method: "POST",
    headers: { apikey: service, ...(service.startsWith("sb_secret_") ? {} : { authorization: `Bearer ${service}` }), "content-type": mimeType, "x-upsert": "true" },
    body: bytes,
  }, [200]);
}
async function storageDelete(key) {
  return request(`${base}/storage/v1/object/vault`, {
    method: "DELETE",
    headers: { ...adminHeaders },
    body: JSON.stringify({ prefixes: [key] }),
  }, [200, 204]);
}
try {
  const source = await storageGet(sourceKey);
  const bytes = source.bytes;
  if (bytes.byteLength < 1000 || bytes.byteLength > 25 * 1024 * 1024) throw new Error("source_docx_size_invalid");
  const sha256 = createHash("sha256").update(bytes).digest("hex");

  const created = await request(`${base}/auth/v1/admin/users`, {
    method: "POST", headers: adminHeaders,
    body: JSON.stringify({ email, password, email_confirm: true, user_metadata: { nodus_staging_test: true, source: "user_uploaded_docx" } }),
  }, [200, 201]);
  userId = created.body?.id;
  if (!userId) throw new Error("auth_admin_create_missing_user_id");

  const signed = await request(`${base}/auth/v1/token?grant_type=password`, {
    method: "POST", headers: publicHeaders,
    body: JSON.stringify({ email, password }),
  }, [200]);
  accessToken = signed.body?.access_token;
  if (!accessToken) throw new Error("auth_password_signin_missing_access_token");

  uploadedKey = `${userId}/original/${documentId}.docx`;
  await storageUpload(uploadedKey, bytes);

  await rest("documents", {
    method: "POST", headers: { Prefer: "return=representation" },
    body: JSON.stringify({
      id: documentId, owner_id: userId, title: "Slayer Arts & Character Development",
      original_filename: filename, mime_type: mimeType, file_size: bytes.byteLength,
      storage_object_key: uploadedKey, sha256, status: "uploaded",
    }),
  }, [201]);

  const ingest = await request(`${worker}/v1/documents/ingest`, {
    method: "POST",
    headers: { authorization: `Bearer ${accessToken}`, "content-type": "application/json" },
    body: JSON.stringify({ documentId }),
  }, [202]);
  if (ingest.body?.status !== "queued") throw new Error("actual_docx_ingestion_not_queued");

  let finalDoc = null;
  const deadline = Date.now() + 8 * 60 * 1000;
  while (Date.now() < deadline) {
    const q = new URLSearchParams({ select: "id,status,status_detail,parser_name,parser_version", id: `eq.${documentId}`, owner_id: `eq.${userId}`, limit: "1" });
    const got = await rest(`documents?${q}`);
    finalDoc = got.body?.[0] ?? null;
    if (finalDoc?.status === "ready" || finalDoc?.status === "ready_keyword_only") break;
    if (finalDoc?.status === "failed") throw new Error(`actual_docx_ingestion_failed_${String(finalDoc.status_detail ?? "unknown").slice(0, 100)}`);
    await new Promise(resolve => setTimeout(resolve, 5000));
  }
  if (!finalDoc || !["ready", "ready_keyword_only"].includes(finalDoc.status)) {
    throw new Error(`actual_docx_ingestion_timeout_${finalDoc?.status ?? "missing"}`);
  }

  const contentsQ = new URLSearchParams({ select: "text_object_key,parser_name,parser_version", document_id: `eq.${documentId}`, owner_id: `eq.${userId}`, limit: "1" });
  const extracted = await rest(`document_contents?${contentsQ}`);
  extractedKey = extracted.body?.[0]?.text_object_key ?? null;
  if (!extractedKey) throw new Error("actual_docx_extracted_text_pointer_missing");

  const chunksQ = new URLSearchParams({ select: "id,content", document_id: `eq.${documentId}`, owner_id: `eq.${userId}`, order: "ordinal.asc" });
  const chunks = await rest(`chunks?${chunksQ}`);
  if (!Array.isArray(chunks.body) || chunks.body.length < 1) throw new Error("actual_docx_no_chunks_created");
  const allText = chunks.body.map(row => row.content).join("\\n").toLowerCase();
  if (!allText.includes("ambient mana") || !allText.includes("slayer arts") || !allText.includes("pdmb")) {
    throw new Error("actual_docx_expected_content_missing_from_chunks");
  }

  const keywordProbe = await request(`${base}/rest/v1/rpc/search_chunks_keyword`, {
    method: "POST",
    headers: { ...publicHeaders, authorization: `Bearer ${accessToken}` },
    body: JSON.stringify({
      query_text: "ambient mana Slayer Arts PDMB",
      scope: "vault",
      p_workspace_id: null,
      match_count: 8,
    }),
  }, [200]);
  const keywordRows = Array.isArray(keywordProbe.body) ? keywordProbe.body : [];
  const keywordHits = keywordRows.filter(row => row.document_id === documentId).length;
  if (keywordHits < 1) throw new Error(`actual_docx_keyword_retrieval_empty_rows_${keywordRows.length}`);

  const embeddingsQ = new URLSearchParams({ select: "chunk_id,model_id,provider,dimensions", document_id: `eq.${documentId}`, owner_id: `eq.${userId}` });
  const embeddings = await rest(`chunk_embeddings?${embeddingsQ}`);
  const embeddedIds = new Set((embeddings.body ?? []).filter(e => e.provider === "google" && e.dimensions === 768).map(e => e.chunk_id));
  const embeddedCount = chunks.body.filter(c => embeddedIds.has(c.id)).length;
  if (finalDoc.status === "ready" && embeddedCount !== chunks.body.length) throw new Error("actual_docx_embedding_coverage_incomplete");

  const conversation = await request(`${worker}/v1/conversations`, {
    method: "POST", headers: { authorization: `Bearer ${accessToken}`, "content-type": "application/json" },
    body: JSON.stringify({ workspaceId: null, title: "Actual DOCX ingestion validation" }),
  }, [200, 201]);
  conversationId = conversation.body?.conversationId;
  if (!conversationId) throw new Error("actual_docx_conversation_create_failed");

  const chat = await request(`${worker}/v1/chat`, {
    method: "POST",
    headers: { authorization: `Bearer ${accessToken}`, "content-type": "application/json", "idempotency-key": `nodus-real-docx-${tag}` },
    body: JSON.stringify({ conversationId, message: "According to this document, what is the core scientific fact about Slayer Arts that PDMB research has not discovered?", scope: "vault" }),
  }, [200]);
  const sources = chat.body?.sources ?? [];
  if (!sources.some(source => source.documentId === documentId)) throw new Error("actual_docx_retrieval_did_not_cite_document");
  const answer = String(chat.body?.answer ?? "").toLowerCase();
  if (!answer.includes("ambient mana")) throw new Error("actual_docx_chat_did_not_recover_ambient_mana_fact");

  result = {
    result: "PASS",
    input: "user_uploaded_actual_docx",
    filename,
    sourceBytes: bytes.byteLength,
    ingestionStatus: finalDoc.status,
    parser: extracted.body?.[0]?.parser_name ?? finalDoc.parser_name,
    chunks: chunks.body.length,
    embeddedChunks: embeddedCount,
    embeddingCoverage: Number((embeddedCount / chunks.body.length).toFixed(3)),
    retrievalCitedActualDocument: true,
    chatRecoveredAmbientManaFact: true,
  };
} catch (error) {
  failed = error;
} finally {
  const cleanupErrors = [];
  // Remove extraction objects left by the two earlier failed runs; both prefixes belong
  // to temporary Auth users created by this smoke test and are not user data.
  for (const key of [
    "775f4a87-480e-445c-b5fa-77ffd84c69e7/extracted/5e8e4f4a-647c-4df7-ba9e-f259f3dbdcce/adcc3adadc7d3c407eb766e2aeecaaf4c9b42df53aeb3afa9cbdc1fb3e38ae36.txt",
    "f3ccf6bf-6e5b-4f77-8f2f-182b4a5dfb4f/extracted/f241f039-cd44-46e1-aa0d-01dc1dbac0b3/adcc3adadc7d3c407eb766e2aeecaaf4c9b42df53aeb3afa9cbdc1fb3e38ae36.txt",
    "b78764dc-b633-4c30-8f5e-5856b5e31c34/extracted/0ea23aea-4765-4bb2-bfdb-d3616feac24e/78ac95dbab8d69cf5814a71629debf6bf87422d21bb43b5914c7f789f8e710a6.txt",
  ]) {
    try { await storageDelete(key); } catch { cleanupErrors.push("previous_failed_run_extraction_cleanup_failed"); }
  }
  if (extractedKey) {
    try { await storageDelete(extractedKey); } catch { cleanupErrors.push("extracted_object_cleanup_failed"); }
  }
  if (uploadedKey) {
    try { await storageDelete(uploadedKey); } catch { cleanupErrors.push("temporary_original_copy_cleanup_failed"); }
  }
  if (userId) {
    try {
      await request(`${base}/auth/v1/admin/users/${userId}`, { method: "DELETE", headers: adminHeaders }, [200, 204]);
    } catch { cleanupErrors.push("temporary_auth_user_cleanup_failed"); }
  }
  if (cleanupErrors.length) {
    console.error(JSON.stringify({ cleanup: "FAILED", issues: cleanupErrors }));
    process.exitCode = 1;
  }
}
if (result) console.log(JSON.stringify(result));
if (failed) {
  console.error(JSON.stringify({ result: "FAIL", reason: String(failed.message ?? failed).slice(0, 300) }));
  process.exitCode = 1;
}
