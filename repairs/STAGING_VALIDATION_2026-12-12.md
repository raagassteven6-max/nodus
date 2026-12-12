# Nodus — Supabase Staging Validation

**Date:** 2026-12-12  
**Target:** Supabase account `Nodus Staging`, organization `Stage Org`, project `Nodus-Staging`  
**Project ref:** `yhutkxwjcorhdoeuibof`  
**PostgreSQL:** 17.12  
**Scope:** Isolated staging only. No production project was modified.

## Applied migrations

The following migrations were applied successfully and appear in the staging migration history:

1. `001_core_schema`
2. `002_message_context`
3. `003_forget_worker_leases`
4. `004_foreign_key_indexes`

The staging project began with no application tables, no application migrations, and no user data. The expected private `vault` bucket was created by migration 001 with a 25 MB object limit. The bucket is private. Exactly two Storage object policies exist: owner-scoped select and insert; there is no browser delete policy.

PostgreSQL extension check confirmed `vector` 0.8.2 installed in `extensions`, satisfying the migration's pgvector requirement.

## Tests performed

### 1. Owner-isolation policy check — PASS (SQL claim simulation)

Created two temporary Auth user rows and one document/workspace owned by the first user. Under the PostgreSQL `authenticated` role, set `request.jwt.claim.sub` to each user ID in turn.

- Owner A saw the one document and one workspace.
- Owner B saw zero documents and zero workspaces.
- For a test Storage metadata row, Owner A saw one object and Owner B saw zero.

This exercises the actual RLS policies with simulated Supabase claim settings. It is **not** an Auth-issued JWT sign-in test and should not be described as full Auth integration validation.

All fixture users, documents, workspaces, and the metadata-only Storage test row were removed. No file bytes were uploaded.

### 2. Function privileges — PASS

Verified that:

- `service_role` can execute the lease-fenced evaluation and redaction RPCs.
- `authenticated` cannot execute those RPCs.
- The older unfenced `evaluate_forget` and `complete_redaction_task` RPCs are no longer executable by `service_role`.
- `authenticated` cannot read `message_context`.

### 3. Forget workflow and stale-token regression — PASS

Ran the local-only test at `tests/forget_worker_lease_tests_local_only.sql` against staging. It creates its fixtures inside a transaction and rolls them back.

The test verifies:

- An expired worker token is rejected by the lease-fenced evaluation wrapper.
- A replacement worker receives a fresh token.
- The old token is rejected by the lease-fenced redaction wrapper.
- The current token can redact the answer, record the no-object Storage checkpoint, finish Forget, and complete the job.
- Function grants are restricted to the intended service role.

A separate staging run of the same end-to-end no-object path completed and explicitly cleaned up all fixtures; zero test users, documents, jobs, and messages remained.

This exercises the database portion of Forget, including stale-worker fencing. It does **not** exercise deletion of an actual Storage object through the Storage API.

### 4. Worker span-cut unit tests — PASS (4/4)

The deterministic cut/remap helper tests cover:

- Removing segments attributed exclusively to the forgotten document.
- Preserving text and citations that are also attributed to another document.
- Correct PostgreSQL character-offset handling for supplementary Unicode characters.
- Fail-closed behavior for overlapping or invalid ranges.

These are local Node tests for the helper logic, not a deployed Worker integration test.

### 5. Supabase advisors

- The 28 unindexed foreign-key findings were addressed by migration 004.
- The remaining performance advisor findings are unused-index notices. The staging project has no workload, so those are expected at this stage and are not evidence that the indexes are unnecessary.
- Security advisor notices:
  - RLS-enabled tables `chunk_embeddings` and `message_context` have no policies by design; they are backend-only.
  - `review_keep_answer` and `review_remove_answer` are authenticated SECURITY DEFINER functions by design; they check the caller's owner identity internally and are the owner-facing review actions.

## Worker implementation and Cloudflare staging deployment

The Cloudflare Worker is deployed in the user's Cloudflare account:

- Worker: `nodus-forget-worker`
- Latest scheduled-only deployment ID: `41cdbab705924273bd29727ac3862da6`
- Entrypoint: `index.js` (compiled from the current branch TypeScript source and its `.mjs` helpers for the API upload)
- Supabase URL binding: `https://yhutkxwjcorhdoeuibof.supabase.co`
- Lease variable: `WORKER_LEASE_SECONDS=300`
- Encrypted secret binding: `SUPABASE_SERVICE_ROLE_KEY` — present in Cloudflare's secret inventory; its value was never retrieved or exposed.
- Modern `sb_secret_*` key auth was verified with successful staging REST and Storage API calls using the `apikey` header only.
- Observability and persisted invocation logs are enabled.

### Claim-response repair

The first scheduled executions exposed a Worker-side handling bug: a no-job result was treated as a job, and the Worker attempted a documents lookup with null identifiers (`id=eq.null`, `owner_id=eq.null`). The Worker now passes the `claim_job` response through a strict normalizer:

- null and all-null composite responses are treated as no work;
- a partial-null or malformed job is rejected before any document lookup;
- the claimed row must have valid UUIDs for job, owner, target and claim token, and must be a processing Forget job.

The helper is covered by four new Node tests. Together with the existing citation-cut tests, **8 Worker unit tests passed, 0 failed**.

### Storage-backed Forget end-to-end test — PASS

A disposable Auth user, document, document-content row, and actual Forget job were created in Nodus-Staging. Two real text objects were uploaded to the private `vault` bucket through the Worker using the staging secret.

The exact Worker processing function (`processOne`, also called by the scheduled handler) was then invoked through a temporary one-time test route:

- Worker claimed the real staging Forget job.
- The document was evaluated; no redaction tasks were required for this fixture.
- The Worker deleted the original and extracted files through the Supabase Storage API.
- The Worker recorded the Storage-purged checkpoint.
- `finish_forget()` removed the tombstoned document and its contents.
- `complete_job()` marked the job completed.

Verified results:

- Job reached `completed` with `storage_purged_at` populated.
- Document row and document-content row were absent.
- Both exact Storage object keys were absent from `storage.objects`.
- Synthetic Auth user, job and any redaction tasks were subsequently removed.
- Final fixture counts: 0 Auth users, 0 documents, 0 document contents, 0 jobs, 0 redaction tasks.
- Only the two zero-byte `.emptyFolderPlaceholder` entries remain under the synthetic user's original/extracted folders.

The temporary upload/run routes were removed by redeploying the scheduled-only Worker. The workers.dev subdomain was disabled again. The temporary `pg_net` extension used to make the isolated test calls was dropped and verified absent.

**Important distinction:** the successful end-to-end run used a temporary protected invocation of the same `processOne` function; it was not a post-fix Cron-triggered invocation. Cloudflare Cron executions had been observed before the parser repair, but the post-fix scheduled trigger still needs a separate verification. The Cron schedule is currently empty, and the Worker has no public workers.dev endpoint.

## Current release status

The SQL hardening remains validated on the disposable Neon PostgreSQL 17.12 branch: **277 assertions passed, 0 failed**. The genuine two-independent-session lease-expiry race also passed. The staging database migrations 001–004 are applied and recorded.

The Worker now has a successful Storage-backed staging Forget run. However, PR #1 is **not yet merge-ready**. Remaining release gates:

1. Re-enable a temporary Cron trigger, verify a scheduled invocation on the repaired deployment (including the no-job/no-op path), then remove the trigger and verify it is empty again.
2. Exercise actual Worker failure/retry and lease-recovery cases against disposable staging fixtures; retain the Neon concurrency regression as separate database evidence.
3. Run an Auth-issued JWT owner-isolation test. Current RLS checks simulated PostgreSQL claims and are not a real Auth sign-in/session test.
4. Run a fresh Supabase advisor review and inspect post-fix Worker logs.
5. Obtain the independent final code review before asking the user to approve merge.

No primary Supabase Nodus or Postloom project was modified. No production deployment occurred. PR #1 remains a draft and unmerged.
