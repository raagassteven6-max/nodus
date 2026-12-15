export function normalizeClaimedJob(value) {
  let row = value;
  if (Array.isArray(row)) {
    if (row.length === 0) return null;
    if (row.length !== 1) throw new Error("claim_job returned more than one job");
    [row] = row;
  }
  if (row == null) return null;
  if (typeof row !== "object" || Array.isArray(row)) {
    throw new Error("claim_job returned an unexpected response shape");
  }
  if (Object.hasOwn(row, "claim_job") && !Object.hasOwn(row, "id")) {
    row = row.claim_job;
    if (row == null) return null;
    if (typeof row !== "object" || Array.isArray(row)) {
      throw new Error("claim_job returned an unexpected nested response shape");
    }
  }
  if (row.id == null) {
    const hasAnyValue = Object.values(row).some((field) => field != null);
    if (hasAnyValue) throw new Error("claim_job returned a malformed partial-null job");
    return null;
  }
  const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
  for (const field of ["id", "owner_id", "target_id", "claim_token"]) {
    if (typeof row[field] !== "string" || !uuid.test(row[field])) {
      throw new Error(`claim_job returned an invalid ${field}`);
    }
  }
  if (row.job_type !== "forget" || row.status !== "processing") {
    throw new Error("claim_job returned a job outside the expected Forget processing state");
  }
  return row;
}

export function exceedsTaskLimit(taskCount, limit) {
  return taskCount > limit;
}

export function selectTaskBatch(tasks, limit) {
  if (!Array.isArray(tasks) || !Number.isInteger(limit) || limit < 1) {
    throw new Error("task batch requires an array and a positive integer limit");
  }
  return tasks.slice(0, limit);
}


// Supabase Storage may encode a missing object as HTTP 400 with a JSON
// statusCode of 404. Only this exact Storage error is an idempotent absence.
export function isMissingStorageObjectResponse(status, body) {
  if (status === 404) return true;
  if (status !== 400 || typeof body !== "string") return false;
  try {
    const parsed = JSON.parse(body);
    return String(parsed?.statusCode) === "404" && parsed?.code === "NoSuchKey";
  } catch {
    return false;
  }
}

// The object-info endpoint is safe to interpret only after the expected
// bucket itself has been positively identified.
export function isExpectedStorageBucket(value, expected = "vault") {
  const bucket = Array.isArray(value) && value.length === 1 ? value[0] : value;
  return Boolean(bucket && typeof bucket === "object" &&
    bucket.id === expected && bucket.name === expected);
}
