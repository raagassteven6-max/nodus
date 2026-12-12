import { cutSegments } from "./cut.mjs";

interface Env {
  SUPABASE_URL: string;
  SUPABASE_SERVICE_ROLE_KEY: string;
  WORKER_LEASE_SECONDS?: string;
}

type Job = {
  id: string;
  owner_id: string;
  target_id: string;
  claim_token: string;
  checkpoint?: Record<string, unknown>;
};

type RedactionTask = {
  id: string;
  action: "redact_whole_message" | "redact_cited_segments" | "review_only";
  status: string;
  evaluated_at: string | null;
};

const DEFAULT_LEASE_SECONDS = 300;
const MAX_TASKS_PER_RUN = 100;

class RetryableError extends Error {}

function required(value: string | undefined, name: string): string {
  if (!value) throw new Error(`Missing required secret: ${name}`);
  return value;
}

function supabaseAuthHeaders(key: string): Record<string, string> {
  const headers: Record<string, string> = { apikey: key };
  // New sb_secret_* keys are API keys, not JWTs; Supabase expects them on apikey only.
  // Legacy service_role keys are JWTs and continue to use Authorization as well.
  if (!key.startsWith("sb_secret_")) headers.Authorization = `Bearer ${key}`;
  return headers;
}

function normalizeOne<T>(value: T | T[] | null): T | null {
  if (Array.isArray(value)) return value[0] ?? null;
  return value;
}

function normalizeClaimedJob(value: Job | Job[] | null): Job | null {
  const row = normalizeOne(value) as Partial<Job> | null;
  if (!row) return null;

  // A scalar composite RPC may arrive as an all-null object when the function
  // returns NULL. Do not let that sentinel become a PostgREST filter such as
  // id=eq.null in the next request.
  if (row.id == null) {
    const hasAnyValue = Object.values(row).some((field) => field != null);
    if (hasAnyValue) throw new Error("claim_job returned a malformed partial-null job");
    return null;
  }

  const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
  for (const field of ["id", "owner_id", "target_id", "claim_token"] as const) {
    if (typeof row[field] !== "string" || !uuid.test(row[field] as string)) {
      throw new Error(`claim_job returned an invalid ${field}`);
    }
  }
  if (row.job_type !== "forget" || row.status !== "processing") {
    throw new Error("claim_job returned a job outside the expected Forget processing state");
  }
  return row as Job;
}

async function api(
  env: Env,
  path: string,
  init: RequestInit = {},
): Promise<unknown> {
  const base = required(env.SUPABASE_URL, "SUPABASE_URL").replace(/\/$/, "");
  const key = required(env.SUPABASE_SERVICE_ROLE_KEY, "SUPABASE_SERVICE_ROLE_KEY");
  let response: Response;
  try {
    response = await fetch(`${base}${path}`, {
      ...init,
      headers: {
        ...supabaseAuthHeaders(key),
        "Content-Type": "application/json",
        ...(init.headers ?? {}),
      },
    });
  } catch (error) {
    throw new RetryableError(`Supabase network request failed: ${error instanceof Error ? error.message : String(error)}`);
  }
  const body = await response.text();
  if (!response.ok) {
    const detail = body.slice(0, 1200);
    if (response.status === 408 || response.status === 429 || response.status >= 500 ||
        response.status === 409 || body.includes("40001")) {
      throw new RetryableError(`Supabase transient failure ${response.status}: ${detail}`);
    }
    throw new Error(`Supabase ${init.method ?? "GET"} ${path} failed (${response.status}): ${detail}`);
  }
  if (!body) return null;
  try {
    return JSON.parse(body);
  } catch {
    throw new Error(`Supabase returned non-JSON for ${path}`);
  }
}

async function rpc<T>(env: Env, name: string, args: Record<string, unknown>): Promise<T> {
  return await api(env, `/rest/v1/rpc/${name}`, {
    method: "POST",
    body: JSON.stringify(args),
  }) as T;
}

async function checkpoint(env: Env, job: Job, stage: string, checkpointData: Record<string, unknown>): Promise<void> {
  const ok = await rpc<boolean>(env, "checkpoint_job", {
    p_job: job.id,
    p_token: job.claim_token,
    p_stage: stage,
    p_checkpoint: checkpointData,
    p_lease: `${leaseSeconds(env)} seconds`,
  });
  if (ok !== true) throw new RetryableError("Forget lease lost; worker stopped without further writes");
}

function leaseSeconds(env: Env): number {
  const parsed = Number(env.WORKER_LEASE_SECONDS ?? DEFAULT_LEASE_SECONDS);
  if (!Number.isInteger(parsed) || parsed < 60 || parsed > 900) {
    throw new Error("WORKER_LEASE_SECONDS must be an integer from 60 to 900");
  }
  return parsed;
}

function safeStorageKey(key: string, ownerId: string, documentId: string): boolean {
  const owner = ownerId.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const doc = documentId.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp(`^${owner}/(?:original/${doc}\\.[a-z0-9]{1,8}|extracted/${doc}\\.txt)$`).test(key);
}

async function getDocument(env: Env, job: Job): Promise<{ storage_object_key: string | null; deleted_at: string | null } | null> {
  const query = new URLSearchParams({
    select: "storage_object_key,deleted_at",
    id: `eq.${job.target_id}`,
    owner_id: `eq.${job.owner_id}`,
    limit: "1",
  });
  const rows = await api(env, `/rest/v1/documents?${query}`) as { storage_object_key: string | null; deleted_at: string | null }[];
  return rows[0] ?? null;
}

async function getExtractedKey(env: Env, job: Job): Promise<string | null> {
  const query = new URLSearchParams({
    select: "text_object_key",
    document_id: `eq.${job.target_id}`,
    owner_id: `eq.${job.owner_id}`,
    limit: "1",
  });
  const rows = await api(env, `/rest/v1/document_contents?${query}`) as { text_object_key: string | null }[];
  return rows[0]?.text_object_key ?? null;
}

async function storageObjectExists(env: Env, key: string): Promise<boolean> {
  const base = required(env.SUPABASE_URL, "SUPABASE_URL").replace(/\/$/, "");
  const secret = required(env.SUPABASE_SERVICE_ROLE_KEY, "SUPABASE_SERVICE_ROLE_KEY");
  const encodedPath = key.split("/").map(encodeURIComponent).join("/");
  let response: Response;
  try {
    response = await fetch(`${base}/storage/v1/object/info/vault/${encodedPath}`, {
      headers: supabaseAuthHeaders(secret),
    });
  } catch (error) {
    throw new RetryableError(`Storage metadata lookup failed: ${error instanceof Error ? error.message : String(error)}`);
  }
  if (response.status === 404) return false;
  if (!response.ok) {
    const detail = (await response.text()).slice(0, 1200);
    if (response.status === 408 || response.status === 429 || response.status >= 500) {
      throw new RetryableError(`Storage metadata lookup failed (${response.status}): ${detail}`);
    }
    throw new Error(`Storage metadata lookup failed (${response.status}): ${detail}`);
  }
  return true;
}

async function deleteStorageObjects(env: Env, keys: string[]): Promise<void> {
  const unique = [...new Set(keys.filter(Boolean))];
  if (!unique.length) return;
  if (unique.length > 2) throw new Error("Unexpected number of document Storage keys");

  // Distinguish a missing object from a missing bucket. A missing object is an
  // idempotent success; a missing bucket or failed metadata lookup is not.
  await api(env, "/storage/v1/bucket/vault");
  const existing: string[] = [];
  for (const key of unique) {
    if (await storageObjectExists(env, key)) existing.push(key);
  }
  if (!existing.length) return;

  const response = await api(env, "/storage/v1/object/vault", {
    method: "DELETE",
    body: JSON.stringify({ prefixes: existing }),
  });
  // Storage's remove endpoint returns the deleted object list. SQL storage.objects
  // deletion is deliberately never used.
  if (!Array.isArray(response)) throw new Error("Storage remove did not return a deletion result list");
}

async function processTask(env: Env, job: Job, task: RedactionTask): Promise<void> {
  if (task.action === "redact_whole_message") {
    await rpc(env, "complete_redaction_task_leased", {
      p_task: task.id,
      p_owner: job.owner_id,
      p_job_id: job.id,
      p_token: job.claim_token,
      p_expected_hash: null,
      p_new_content: null,
      p_remap: [],
      p_lease: `${leaseSeconds(env)} seconds`,
    });
    return;
  }

  if (task.action !== "redact_cited_segments") {
    throw new Error(`Unexpected pending redaction action: ${task.action}`);
  }

  const input = await rpc<{
    content: string;
    content_hash: string;
    segments: {
      segment_id: string;
      start: number;
      end: number;
      cites_this_document: boolean;
      cites_only_this_document: boolean;
    }[];
  }>(env, "task_cut_input", {
    p_task: task.id,
    p_owner: job.owner_id,
  });

  const cut = cutSegments(input.content, input.segments);
  await rpc(env, "complete_redaction_task_leased", {
    p_task: task.id,
    p_owner: job.owner_id,
    p_job_id: job.id,
    p_token: job.claim_token,
    p_expected_hash: input.content_hash,
    p_new_content: cut.content,
    p_remap: cut.remap,
    p_lease: `${leaseSeconds(env)} seconds`,
  });
}

async function runForget(env: Env, job: Job): Promise<void> {
  const doc = await getDocument(env, job);

  // A previous attempt may have committed finish_forget() but lost the response
  // before complete_job(). The database is the source of truth; finish is idempotent.
  if (!doc) {
    const completed = await rpc<boolean>(env, "complete_job", {
      p_job: job.id,
      p_token: job.claim_token,
    });
    if (completed !== true) throw new RetryableError("Could not complete already-finished Forget job");
    return;
  }

  if (!doc.deleted_at) throw new Error("Refusing to process a Forget job whose document is not tombstoned");

  const storageKey = doc.storage_object_key;
  const extractedKey = await getExtractedKey(env, job);
  for (const key of [storageKey, extractedKey]) {
    if (key && !safeStorageKey(key, job.owner_id, job.target_id)) {
      throw new Error("Refusing to delete a Storage key outside the document's exact owner/document path");
    }
  }

  await checkpoint(env, job, "evaluating", { document_id: job.target_id });
  const evaluation = await rpc<{
    document?: string;
    deferred?: number;
    pending_redactions?: number;
  }>(env, "evaluate_forget_leased", {
    p_document_id: job.target_id,
    p_owner: job.owner_id,
    p_job_id: job.id,
    p_token: job.claim_token,
    p_k: 6,
    p_min_hits: 2,
    p_lease: `${leaseSeconds(env)} seconds`,
  });

  if (evaluation?.document === "gone") {
    const completed = await rpc<boolean>(env, "complete_job", {
      p_job: job.id,
      p_token: job.claim_token,
    });
    if (completed !== true) throw new RetryableError("Could not complete already-finished Forget job");
    return;
  }

  if ((evaluation.deferred ?? 0) > 0) {
    throw new RetryableError(`Forget evaluation deferred ${evaluation.deferred} answer(s) still in progress`);
  }

  const taskQuery = new URLSearchParams({
    select: "id,action,status,evaluated_at",
    document_id: `eq.${job.target_id}`,
    owner_id: `eq.${job.owner_id}`,
    status: "eq.pending",
    evaluated_at: "not.is.null",
    order: "created_at.asc",
    limit: String(MAX_TASKS_PER_RUN),
  });
  const tasks = await api(env, `/rest/v1/redaction_tasks?${taskQuery}`) as RedactionTask[];
  if (tasks.length >= MAX_TASKS_PER_RUN) {
    throw new RetryableError("Forget has more than one bounded batch of redaction tasks; split-batch support is required before proceeding");
  }

  let completedTasks = 0;
  for (const task of tasks) {
    await checkpoint(env, job, "redacting", {
      document_id: job.target_id,
      completed_tasks: completedTasks,
      total_tasks: tasks.length,
    });
    await processTask(env, job, task);
    completedTasks += 1;
  }

  // Awaiting-review tasks intentionally remain intact and are visible to the owner.
  const remaining = await api(env, `/rest/v1/redaction_tasks?${new URLSearchParams({
    select: "id",
    document_id: `eq.${job.target_id}`,
    owner_id: `eq.${job.owner_id}`,
    evaluated_at: "is.null",
    status: "eq.pending",
    limit: "1",
  })}`) as unknown[];
  if (remaining.length > 0) {
    throw new RetryableError("Forget still has unevaluated redaction tasks");
  }

  await checkpoint(env, job, "deleting_storage", {
    document_id: job.target_id,
    redaction_tasks_completed: completedTasks,
  });
  await deleteStorageObjects(env, [storageKey ?? "", extractedKey ?? ""]);

  const marked = await rpc<boolean>(env, "mark_storage_purged", {
    p_job: job.id,
    p_token: job.claim_token,
  });
  if (marked !== true) throw new RetryableError("Storage purge checkpoint rejected; lease may have expired");

  await checkpoint(env, job, "finishing", {
    document_id: job.target_id,
    storage_purged: true,
  });
  await rpc(env, "finish_forget", {
    p_document_id: job.target_id,
    p_owner: job.owner_id,
    p_job_id: job.id,
    p_token: job.claim_token,
  });

  const completed = await rpc<boolean>(env, "complete_job", {
    p_job: job.id,
    p_token: job.claim_token,
  });
  if (completed !== true) throw new RetryableError("Forget completed its database steps but job completion was rejected");
}

async function processOne(env: Env): Promise<void> {
  const claimResponse = await rpc<Job | Job[] | null>(env, "claim_job", {
    p_worker: `nodus-forget-worker:${crypto.randomUUID()}`,
    p_lease: `${leaseSeconds(env)} seconds`,
    p_types: ["forget"],
  });
  const claimed = normalizeClaimedJob(claimResponse);

  // PostgREST can represent a NULL composite return as a row whose fields are
  // all null. Treat that as "no work", never as a claimed job with null IDs.
  if (!claimed) return;

  try {
    await runForget(env, claimed);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    // fail_job is lease-fenced. If this worker lost its lease, this call returns false
    // and the current holder remains authoritative.
    try {
      await rpc(env, "fail_job", {
        p_job: claimed.id,
        p_token: claimed.claim_token,
        p_error: message,
        p_permanent: !(error instanceof RetryableError),
      });
    } catch {
      // Preserve the original failure; lease expiry/reclaim is the recovery path.
    }
    throw error;
  }
}

export default {
  async scheduled(_controller: ScheduledController, env: Env): Promise<void> {
    await processOne(env);
  },
};
