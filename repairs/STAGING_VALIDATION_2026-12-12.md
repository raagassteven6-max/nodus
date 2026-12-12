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


## Follow-up validation — 2026-12-12 20:45 PHT

### Repaired Worker Cron invocation — PASS (no-job/no-op)

A temporary Cloudflare Cron trigger was installed on `nodus-forget-worker`:

- Temporary expression: `45 12 * * *` (Cloudflare Cron uses UTC).
- Trigger created: `2026-12-12T12:40:47.427106Z`.
- Actual scheduled event: `2026-12-12T12:45:12.789Z` (20:45:12.789 PHT).
- Worker version: `41cdbab7-0592-4273-bd29-727ac3862da6`.
- Cloudflare event type: `scheduled`; cron expression: `45 12 * * *`.
- Observed outcome: `ok`; wall time 1,412 ms; CPU time 1 ms.
- The staging queue was empty before the invocation (0 active/pending/retryable/processing jobs; 0 Auth users, documents, document contents, and redaction tasks). This is the intended no-job/no-op path.

The event was independently visible in Cloudflare Workers Observability as a scheduled event for `nodus-forget-worker`, with no error outcome. The temporary Cron trigger was then removed using an empty schedule list. A subsequent GET confirmed `schedules: []`. No recurring trigger remains.

### Fresh Supabase staging advisor review

The fresh advisor check completed for Nodus-Staging:

- 2 authenticated SECURITY DEFINER warnings: `review_keep_answer` and `review_remove_answer`. These are the documented owner-checked review actions; retain as intentional only while their internal owner checks and narrow grants remain covered by tests.
- 2 RLS-enabled/no-policy notices: `chunk_embeddings` and `message_context`, documented as backend-only tables.
- 12 unused-index notices, expected on an empty staging workload. Reassess after representative data and query traffic exist.
- Security, performance, and health advisor categories all returned complete.

### Independent static code review

Reviewed PR #1's current head (`f84901ecc598424ed68aef7244d39db42f0f9f25`), Worker source and helpers, migrations, staging report, and the repository's independent follow-up review. The review branch's documented remediation now includes recursive descendant redaction for review removal, a lease-fenced four-argument `finish_forget`, the post-lock wall-clock lease checks, and the corrected test bundles. The independent follow-up review records 277/277 clean Neon assertions and a genuine two-session lease-expiry lock-wait regression as passing; these remain Neon evidence, not Supabase Auth/Worker fault-injection evidence.

**New Worker finding — exact 100-task boundary (medium, fix before merge):** `src/index.ts` rejects when `tasks.length >= MAX_TASKS_PER_RUN`, while the README says the Worker fails closed only when there are *more than* 100 tasks. Exactly 100 evaluated pending tasks are therefore rejected without processing and retried indefinitely. Either change the guard to `> MAX_TASKS_PER_RUN` (with a corresponding bounded-batch test) or change the supported limit/behavior explicitly. Do not silently leave the current mismatch.

GitHub returned no combined commit statuses for the current PR head (`statuses: []`); this is not a green CI result.

### Still-open release gates

1. **Worker failure/retry/lease recovery — OPEN.** The Cron invocation verified the deployed scheduled handler and the no-job path only. No disposable failure-injection, retry-after-transient-failure, or two-worker lease-reclaim scenario was executed against the deployed Worker in this run. The earlier Neon SQL race is separate evidence and does not close this Worker integration gate.
2. **Auth-issued JWT owner isolation — OPEN.** The existing SQL claim-simulation test is not equivalent to real Auth-issued JWTs. The available Supabase connector exposes project/database operations but no Auth sign-up/sign-in/session action; no real user JWT was minted or fabricated.
3. **Claude review comparison — OPEN.** No Claude review artifact or text was found in the available conversation or Library materials, and none is present among PR #1's changed files. The independent review above is my own source review, not a Claude review. Obtain the actual Claude review before claiming a comparison.
4. **Worker boundary fix — OPEN.** Resolve the exactly-100-task guard mismatch and add a regression test.
5. **CI — OPEN.** No combined status checks were reported for the current PR head.

### Merge-readiness decision

**NOT MERGE-READY.** The post-fix scheduled Cron/no-op path is now verified and its temporary trigger is confirmed removed. The SQL/Neon evidence and fresh staging advisor review are recorded. Merge remains blocked by the Worker fault/retry/lease-recovery integration tests, real Auth-issued JWT isolation, the 100-task boundary defect, missing Claude review comparison, and absent CI status evidence.

No primary Supabase Nodus or Postloom project was accessed or modified. No production deployment or merge was performed. PR #1 remains open, draft, and unmerged.


## Follow-up validation — 2026-12-12 late session

### Worker task-batch boundary — FIXED

The Worker previously queried at most 100 evaluated pending redaction tasks and rejected when the returned count was greater than or equal to 100. This incorrectly rejected a valid batch of exactly 100.

The branch now:
- Requests up to 101 rows (MAX_TASKS_PER_RUN + 1) so it can distinguish exactly 100 from more than 100.
- Rejects only when the returned count exceeds 100.
- Keeps the README contract that workloads with more than 100 evaluated pending tasks fail closed.
- Adds a regression test proving 100 is accepted and 101 is rejected.

### GitHub Actions CI — PASS

Added .github/workflows/forget-worker-tests.yml to run the Worker helper tests on the hardening branch and on pull requests touching the Worker.

- Workflow run: [#48990880721](https://github.com/raagassteven6-max/nodus/actions/runs/48990880721)
- Tested commit: 2f3810be84e095dc09c3db4d700b855ef11282be
- Job: Worker unit tests
- Result: **9 tests passed, 0 failed**.
- The test log confirms the new exact-100/101 boundary regression passed.

This is a green CI result for the Worker Node test suite. It is not a full SQL, Auth, Storage, or deployed Worker integration pipeline.

### Worker failure/retry and lease-recovery attempt — NOT VERIFIED

A disposable staging fixture was prepared to exercise:
- A retryable Forget evaluation deferred by a still-processing message.
- A separate processing job with an expired lease and an old claim token, intended for Worker reclaim.

A temporary every-minute Cron schedule was configured and a new deployment was created using the same scheduled Worker version. However, no scheduled invocation evidence appeared during the test window, and the database fixtures remained unchanged:
- Retry fixture: still queued, attempt count 0.
- Expired-lease fixture: still processing with its original expired token and attempt count 1.

Therefore this attempt does **not** count as Worker failure/retry or lease-recovery integration evidence. The temporary Cron schedule was removed and a GET verification returned an empty schedule list. All synthetic staging rows were explicitly deleted; final checks returned zero matching users, documents, jobs, and redaction tasks.

The earlier successful scheduled no-job/no-op invocation remains valid evidence for the Cron handler, but it does not close these fault/recovery scenarios.

### Auth-issued JWT owner isolation — OPEN

No real Auth-issued access token was minted or used in this session. The available Supabase connector supports project/database operations but does not expose an Auth sign-up/sign-in action. SQL claim simulation remains separate evidence and must not be described as a real Auth JWT test. No user JWT was fabricated.

### Claude review comparison — OPEN

The repository contains repairs/INDEPENDENT_FOLLOWUP_REVIEW_2026-12-12.md, which is a separate static review, not an identified Claude review. The actual Claude review artifact/text is still unavailable in the accessible conversation and PR materials. A comparison cannot be claimed until that artifact is supplied.

### Current gate status

| Gate | Status |
|---|---|
| Worker 100/101 boundary correction | **PASS — fixed and regression-tested** |
| Worker unit-test CI | **PASS — 9/9** |
| Scheduled Cron no-job/no-op path | **PASS — prior run** |
| Worker failure/retry integration | **OPEN — no invocation evidence in this attempt** |
| Worker lease-recovery integration | **OPEN — no invocation evidence in this attempt** |
| Real Auth-issued JWT owner isolation | **OPEN** |
| Claude review comparison | **OPEN — artifact required** |
| SQL/Neon regression suite | **PASS — 277/277** |
| Genuine two-session Neon lease-expiry race | **PASS** |

**Merge-readiness remains HOLD.** The exact-100 boundary defect is fixed and CI is green, but Worker failure/retry/lease-recovery and real Auth-issued JWT tests remain open. The actual Claude review is also required for the requested comparison.

No primary Supabase Nodus or Postloom project was accessed or modified. No production deployment or merge occurred. PR #1 remains open, draft, and unmerged.


## Final adversarial validation update — 2026-12-12

This section supersedes the earlier follow-up table above. The user elected to proceed without waiting for Claude because of rate limits. No Claude review is claimed; an independent code review and the following staging tests were performed instead.

### Worker failure, retry, and successful resumption — PASS

The deployed staging Worker was invoked through a temporary, random-path-only fetch shim that called the exact `processOne(env)` function used by its scheduled handler.

- A Forget job with one assistant answer still in `processing` was claimed.
- Evaluation correctly deferred the answer; the Worker returned the expected retryable failure and the job entered `retryable_failure` with its lease released.
- After the synthetic answer was marked completed and the task was made eligible, the next invocation resumed and completed Forget.
- The job reached `completed`, Storage purge was checkpointed, and the document row was removed.

### Expired-lease reclaim — PASS

A separate job was seeded in `processing` with an expired lease and stale claim token. The Worker reclaimed it with a fresh claim, processed the Forget job, recorded Storage purge, and completed it. The original stale lease did not retain ownership.

### Permanent-failure handling — PASS

A deliberately malformed pending review task was used to exercise the Worker's non-retryable path. The job entered `permanent_failure`; the document remained present. The Worker did not purge or finalize it.

### 100/101 task boundary — PASS, with bounded continuation

A real deployed Worker run exposed Cloudflare's Free-plan external-subrequest ceiling. Processing 100 tasks in one invocation exceeded that ceiling, so the original single-invocation interpretation of the 100-task limit was not operationally safe.

The implementation now:
- Retains a **100 pending-task per-document ceiling** and queries 101 rows to detect overflow.
- Processes at most **15 tasks per Worker invocation**, leaving headroom for lease, evaluation, checkpoint, and finalization calls.
- If pending tasks remain, records a retryable continuation with immediate eligibility. It does not delete Storage or finalize the document until every pending task is complete.
- Treats 101 or more pending tasks as a permanent fail-closed condition.
- Uses the existing `begin_forget()` maximum of 20 attempts; a 100-task workload completed in seven invocations.

Staging evidence:
- Exactly 100 tasks: **100 completed**, job completed after seven Worker invocations, Storage purge checkpoint present, document removed.
- 101 tasks: job entered `permanent_failure` before processing any task; all 101 remained pending and the document remained present.
- The continuation-specific `fail_job()` SQL behavior was also verified on the disposable Neon branch: the continuation error sets `next_retry_at` immediately and releases the lease.

Migration `005_worker_batch_continuation.sql` applies the immediate-continuation behavior. The Worker README documents the 15-task slice and 100-task total cap.

### Real Supabase Auth JWT isolation — PASS

Two synthetic users were created through the staging Auth Admin API. Supabase Auth's password-grant endpoint issued two real access JWTs; the test did not fabricate JWTs or rely on SQL claim simulation.

| Adversarial check | Result |
|---|---|
| Owner A reads their document | PASS |
| Owner B cannot read Owner A's document | PASS |
| Owner A reads their workspace | PASS |
| Owner B cannot read Owner A's workspace | PASS |
| Owner B inserts a document claiming Owner A | Rejected, HTTP 403 |
| Owner B updates Owner A's document | Zero rows affected |
| Owner B deletes Owner A's workspace | Zero rows affected |

The test document and workspace were removed. Two synthetic Auth user records remain in staging; the available account-safety controls blocked the Auth-user deletion action. They have no remaining documents, workspaces, jobs, Storage objects, or active sessions retained by the test harness. The temporary Auth test function was redeployed as a 410 response with JWT verification enabled.

### Worker CI — PASS

The latest workflow run bundles the TypeScript Worker entrypoint with esbuild before running the Node tests.

- Workflow run: [#48993870799](https://github.com/raagassteven6-max/nodus/actions/runs/48993870799)
- Result: **10 tests passed, 0 failed**.
- The Worker entrypoint bundle step succeeded.
- This CI job is still a Worker build/unit-test check, not a full Supabase integration pipeline.

### Advisors and remaining configuration notices

The latest staging advisor run completed all security, performance, and health checks. It reported:
- Two expected SECURITY DEFINER warnings for `review_keep_answer` and `review_remove_answer`; both contain explicit `auth.uid()` ownership checks and are intentional owner-review actions.
- Two RLS-enabled/no-policy notices for backend-only `chunk_embeddings` and `message_context`.
- Five unused-index notices in the otherwise empty staging workload.
- One Auth configuration warning: leaked-password protection is disabled. This is a project Auth setting, not a code defect; enable it before production launch.

No critical advisor finding was returned.

### Test-harness cleanup and deployment state

- Temporary Worker fetch handler removed; deployed Worker is scheduled-only.
- workers.dev disabled.
- Temporary Cron schedule removed; live schedule list verified empty. The repository's `wrangler.toml` retains the intended every-minute Cron trigger for deployment.
- The earlier successful scheduled no-job/no-op invocation remains evidence for the scheduled handler. A second post-batching Cron attempt did not produce a new scheduled event within its observation window, so it is not counted as new evidence.
- Temporary `pg_net` extension removed and verified absent.
- Worker fixture rows, documents, messages, conversations, tasks, and jobs cleaned; zero matching fixture rows remain.
- The two synthetic Auth users noted above are the only known staging test residue.

### Independent review and readiness

Claude was intentionally skipped at the user's direction; no Claude comparison is claimed. Independent review covered the lease-fenced SQL functions, review-removal descendant propagation, Worker task continuation, retry classification, storage path validation, and owner-scoped review functions. The adversarial staging tests above exercised the highest-risk paths.

**Decision: READY FOR USER REVIEW.** The previously open Worker failure/retry, lease recovery, real Auth JWT isolation, and 100/101 task-boundary gates are now closed with observed evidence. PR #1 remains draft, open, and unmerged until the user explicitly approves merge and shipping. No production deployment occurred. Primary Supabase Nodus and Postloom remain untouched.


## Post-merge verification — 2026-12-13

### GitHub merge and CI — PASS

- PR #1 is merged and closed: https://github.com/raagassteven6-max/nodus/pull/1
- Merge commit: `21b0200f5e06dd876f61786297687efebd641eca`; GitHub reports a verified signature.
- `main` points to that exact merge commit. Its parents are the prior main commit `c515961a3066c261b1f600a5a2106ff7088633a4` and PR head `0cbdc3832c0f6b7c3e1871f4d367bb6c579097de`.
- Post-merge push workflow #49008354867 completed successfully on the merge SHA: Worker entrypoint bundle and Worker unit tests both passed. Job conclusion: success.
- GitHub combined commit-status endpoint returned no legacy status contexts; the Actions workflow run above is the actual CI evidence. Main branch protection and required status checks are not enabled, so this repository currently does not enforce CI as a merge gate.

### Nodus-Staging schema — PASS

- Read-only migration history confirms all five expected migrations: 001_core_schema, 002_message_context, 003_forget_worker_leases, 004_foreign_key_indexes, and 005_worker_batch_continuation.
- Database reports PostgreSQL 17.12 and 15 public tables (including migration bookkeeping); all 14 application tables inspected have RLS enabled.
- Read-only residue check: 0 documents, 0 processing jobs, 0 redaction tasks, and 0 workspaces. No disposable fixtures remain in those tables.
- The two synthetic Auth users from the prior JWT isolation test were explicitly deleted after user approval; the associated session count was verified at zero. This supersedes the earlier statement in this report that two synthetic users remained.
- No fresh destructive Forget E2E or Auth-JWT fixture was created during this post-merge check. The previously recorded adversarial staging tests remain the integration evidence; this run verifies deployed schema/history and clean state.

### Cloudflare Worker — deployment verified; scheduled trigger not active

- The deployed `nodus-forget-worker` remains at 100% on version `bb6af2f3-e5d0-44e9-bbee-7cef5ed9f476` (deployment `cd02916b-f2e0-4a96-94ec-7f667c0ba4c5`).
- workers.dev remains disabled.
- Cloudflare API currently returns an empty Cron schedule list. The repository configuration specifies the intended every-minute trigger, but it is not active on the deployed staging Worker. Therefore automated background Forget processing is **not yet operationally enabled** in staging.
- Cloudflare architecture discovery completed. Persisted Worker logs are enabled; traces are disabled. This check did not retrieve a bounded event-log window, so it makes no new claim about absence of runtime errors.

### Post-merge readiness decision

**Merge integrity and CI: PASS. Staging schema integrity: PASS. Prior Forget/Auth adversarial integration evidence: PASS. Current scheduled processing activation: NOT ENABLED.** Do not call the system production-ready.

Recommended next sequence:
1. Resolve staging operational activation deliberately: verify the intended Cron configuration and enable it on Nodus-Staging only, then observe a scheduled no-op and a disposable queued job end-to-end before treating the Worker as operational.
2. Freeze and document the backend API contract: Auth/session assumptions, document upload/ingestion status, workspace/document operations, conversation/context operations, review actions, Forget lifecycle, error envelopes, and job polling/realtime behavior.
3. Build the frontend against those contracts, starting with auth shell, workspace/document library, upload/ingestion progress, conversation/retrieval display with citations, review controls, and Forget confirmation/status.
4. Add browser-to-backend E2E tests and CI coverage for SQL migrations, Auth/RLS, Storage, and Worker integration; configure required status checks before future merges.
5. Before production: enable leaked-password protection, verify backups/restore and retention behavior, secrets and deployment separation, monitoring/alerting, and a production migration/deployment checklist.

No primary Supabase Nodus or Postloom project was accessed or modified. No production deployment, production data change, secret rotation, or application code change was made during this post-merge check.


## Follow-up verification — 2026-12-13 04:25 PHT

### Deployed Cron trigger — PASS

A fresh Cloudflare architecture/configuration read at 04:25:28 PHT confirms the every-minute schedule remains attached to `nodus-forget-worker`:

- Account: `245fb1239ad7d1a9de17280766745649`
- Cron: `* * * * *`
- Active deployment: `cd02916b-f2e0-4a96-94ec-7f667c0ba4c5`
- Active version: `bb6af2f3-e5d0-44e9-bbee-7cef5ed9f476` (100% traffic)
- workers.dev remains disabled; logs enabled, traces disabled.

No code, deployment, bindings, or secrets were changed during this verification.

### Fresh scheduled invocations — PASS (execution observed; empty-queue semantics not proven)

Cloudflare Workers Observability queries completed successfully for 2026-12-13 04:10:00–04:25:44 PHT (2026-12-12 20:10:00–20:25:44 UTC), filtered to this Worker. Six fresh scheduled events were returned, at approximately 04:20:18, 04:21:18, 04:22:18, 04:23:18, 04:24:18, and 04:25:18 PHT. Each event reports:

- `eventType: scheduled`, `origin: scheduled`, and trigger `* * * * *`;
- the active version ID above;
- `outcome: ok`;
- wall time between 330 ms and 1,655 ms; CPU time 0–1 ms.

A separate error-event query for the same Worker and time window returned **0 events**. The invocation/event query returned six records. However, the returned event payloads contain only the platform scheduled-event record (message is the Cron expression); there are no application-level log lines or queue counters in the available telemetry. Thus these records prove the scheduled handler ran and completed without a reported platform exception, but they do **not** prove the queue was empty or that the handler performed no database writes.

The last read-only Nodus-Staging residue check documented earlier in this report found zero documents, jobs, redaction tasks, and workspaces, but that check was not repeated as part of this Cloudflare-only verification. No Supabase project was accessed in this run. The prior successful scheduled no-job/no-op test remains separate historical evidence; it is not upgraded by these new events.

**Gate result:** Cron configuration **PASS**; fresh scheduled execution **PASS**; no telemetry-reported errors **PASS**; fresh empty-queue/no-unintended-write proof **NOT VERIFIED**. Do not claim the last item is closed.

### Scope and next step

This was read-only verification after the earlier Cron activation. No Worker code, deployment, bindings, secrets, unrelated Worker, Supabase schema/data, primary project, or production resource was changed. The next backend step remains the Backend Readiness & API Contract milestone, but first close the observability gap for empty-queue proof using an approved staging-only test with explicit before/after queue-state evidence and application-level outcome evidence. Do not infer no writes solely from `outcome: ok`.
