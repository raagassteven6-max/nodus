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

Added a Cloudflare Worker under `workers/forget-worker/` and deployed it to the connected Cloudflare account:

- Worker: `nodus-forget-worker`
- Deployment ID: `2939db018cb6417c95c97b1adefc9ab9`
- Entry point: scheduled-only; no public HTTP handler.
- Worker subdomain: disabled.
- Cron schedules: none configured; the Worker is intentionally dormant.
- Bindings configured: `SUPABASE_URL` (plain-text project URL) and `WORKER_LEASE_SECONDS=300`.
- Secret bindings: none configured yet.
- Verified Cloudflare encrypted-secret write/read-inventory/delete permissions using a temporary non-sensitive probe binding; the probe was deleted and the final secret inventory is empty.
- Observability and persisted invocation logs enabled.
- Claims only `forget` jobs.
- Uses transactionally lease-fenced RPCs for evaluation and redaction.
- Supports both legacy JWT `service_role` keys and modern `sb_secret_*` API keys (the latter are sent only in the `apikey` header).
- Uses the Supabase Storage API for exact object-key deletion; it never deletes `storage.objects` rows directly.
- Leaves `awaiting_review` answers for the owner.
- Retries transient network/API failures and stops on stale leases.

The deployed Worker is not scheduled and has no public URL. Its required privileged Supabase key has not been configured because the Supabase connector exposes publishable keys but does not expose the staging project's secret/service-role key value. No key was copied into chat or source control. The Worker is therefore not yet processing jobs.

The Worker TypeScript compiled successfully with the installed TypeScript compiler, and the four citation-cut unit tests passed again (4/4). The source's document-row type assertion was corrected to include `deleted_at`.

## Remaining release gates

This PR is **not merge-ready yet**. The remaining checks are:

1. Create or retrieve a dedicated service-role-capable Supabase secret key for `Nodus-Staging`, then add it to the Cloudflare Worker as encrypted secret `SUPABASE_SERVICE_ROLE_KEY`. The Worker already has the staging project URL.
2. Upload a disposable test file through the real Supabase Storage API, run Forget end-to-end, and verify the object is absent through the Storage API after completion.
3. Run an Auth-issued JWT test (real sign-in/session) for owner isolation and denied cross-owner access; current RLS tests simulate claims at the database role level.
4. Enable the one-minute Cron trigger only after the secret is configured, then run a two-worker staging race with real Worker invocations, including lease expiry/reclaim during evaluation, redaction, and Storage deletion.
5. Re-run advisors and inspect Worker logs after the real integration run.

No production Nodus or Postloom project was touched. PR #1 remains a draft, unmerged, and undeployed.
