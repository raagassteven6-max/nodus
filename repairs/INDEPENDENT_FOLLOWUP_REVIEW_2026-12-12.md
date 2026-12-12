# Nodus Forget Workflow — Independent Follow-up Review

**Date:** 2026-12-12  
**Review target:** `raagassteven6-max/nodus`, delivered round-two SQL on `main`  
**Purpose:** Focused review and remediation plan following the round-two Forget repairs.  
**Status:** Findings are proposed for remediation. No migration has been deployed and no Supabase project has been modified.

## Scope and review method

Reviewed the delivered root migrations and their embedded copies in the local test bundles:

- `001_core_schema.sql`
- `002_message_context.sql`
- `001_tests_local_only.sql`
- `002_policy_tests_local_only.sql`
- `003_repair_tests_local_only.sql`
- `concurrency.zip`

The migration copies embedded in the test bundles were compared with the root migration files and matched (apart from trailing newline differences). This review is a separate static review of the delivered source. It does not independently reproduce Claude's PostgreSQL test totals or mutation-test results. The mutation-test driver was not present in the delivered repository/ZIP.

## Findings and required work

### F-01 — Lease expiry must be checked against wall-clock time after acquiring the job lock

**Severity:** High  
**Affected file/functions:** `001_core_schema.sql`: `claim_job`, `checkpoint_job`, `complete_job`, `fail_job`, `mark_storage_purged`.

The current lease comparisons use PostgreSQL `now()`. `now()` is fixed at transaction start. A transaction can begin while a lease is valid, wait on a row lock until after the lease expires, and then evaluate a predicate against the old transaction-start timestamp. This can allow a stale Worker to act after expiry.

**Required change:**

1. Serialize lease-sensitive operations on the job row using `SELECT ... FOR UPDATE`.
2. After the row lock has been acquired, compare `locked_until` with `clock_timestamp()`, not `now()`.
3. Re-check the job id, token, status, and job type while holding that lock.
4. Only then update the row. Do not rely on a pre-lock timestamp predicate.
5. Keep the expired token invalid after another Worker reclaims the job.

**Required regression test:** Two independent PostgreSQL sessions. Session A begins a lease-sensitive operation and blocks on the job row. Session B holds that row lock until after the lease expires, then releases it. The old token must be rejected and the row must remain unchanged. Also test a normal unexpired lease and a reclaimed lease.

### F-02 — Review removal must have an explicit descendant-propagation policy

**Severity:** High / privacy semantics  
**Affected file/functions:** `002_message_context.sql`: `_extend_chain`, `_task_evidence`; `003_repair_tests_local_only.sql`: `review_remove_answer`.

A review-pending answer is quarantined from future prompts, but answers generated before it was flagged may already have used it. If the owner later removes the review-pending answer, the current `review_remove_answer()` path redacts that answer but does not re-evaluate descendants that previously used it.

This is a real gap in the stronger interpretation of the Forget guarantee. The current report also acknowledges it.

**Required design and change:**

1. Define the product guarantee precisely: when an owner removes a review-pending answer, do already-generated descendants need to be removed conservatively?
2. Recommended privacy-preserving behavior: propagate a conservative whole-answer redaction to every existing descendant whose recorded prompt context contains the removed answer, then continue transitively through descendants. Do not attempt lexical overlap matching after the source document has already been deleted.
3. Preserve message/task lock ordering and idempotency. A descendant must not be reintroduced into history or retrieval while propagation is pending.
4. Ensure the propagation can complete after the source document row has been deleted. If the current task/document foreign keys prevent that, introduce a durable redaction-propagation record or another explicit tombstone-independent mechanism rather than silently skipping descendants.
5. Record aggregate outcomes without retaining deleted source text.

**Required regression tests:** Parent answer is flagged for review; one or more descendants already exist; owner removes parent after Forget has finished and the source document row is gone. Assert parent and all transitive descendants are redacted, unrelated sibling answers remain intact, retries are no-ops, and concurrent review actions do not deadlock.

**Do not weaken the existing quarantine rule.** The owner choosing Keep should restore eligibility for future context use, but must not retroactively change what was actually used in already-generated prompts.

### F-03 — Storage policy preflight must identify policies by exact expected identity

**Severity:** Medium / security hardening  
**Affected file:** `001_core_schema.sql`, Storage policy preflight and vault policy creation near the end of the migration.

The preflight excludes policies by a broad `vault_\%` name prefix. An unrelated or legacy permissive policy using that prefix could evade the collision check.

**Required change:**

- Do not treat a naming prefix as proof that a policy is owned by this migration.
- Require the exact expected policy names and, where practical, verify their command, roles, permissiveness, and expressions.
- Fail closed on unexpected existing policies affecting `storage.objects` and the `vault` bucket.
- Keep the migration safe to run only under its documented clean-project assumptions; do not silently drop unknown policies.

**Required regression tests:** A pre-existing permissive policy named `vault_legacy_access` must cause preflight failure. Exact expected policies should be accepted only when their definitions match.

### F-04 — Validate assistant role even when the recorded context list is empty

**Severity:** Medium / data integrity  
**Affected file/function:** `002_message_context.sql`: `record_message_context(uuid, uuid[])`.

The assistant-role invariant currently lives in a trigger on `message_context`. An empty context list inserts no rows, so the trigger does not execute. The function can therefore mark a non-assistant message as having recorded an empty context list.

**Required change:**

- Check `m.role = 'assistant'` inside `record_message_context()` after locking/reloading the message row and before accepting either an empty or non-empty context list.
- Preserve the existing conversation advisory-lock and message-row locking order.
- Use a consistent constraint-style SQLSTATE (for example `23514`) for the invalid role.

**Required regression tests:** Empty context on an assistant message succeeds; empty and non-empty context on a user message fail; no marker or context rows are written after failure.

### F-05 — Decide whether finish_forget must be lease-fenced

**Severity:** Medium / consistency with lease contract  
**Affected file/function:** `001_core_schema.sql`: `finish_forget(uuid, uuid)`.

The function checks tombstone state, pending redaction tasks, and recorded Storage purge, but it does not accept or validate the active job claim token. The report describes lease expiry as ending Worker authority, while this final destructive step is not fenced.

**Required change:**

- Prefer a lease-fenced signature that includes the job id and claim token, locks the processing-job row, and verifies the active, unexpired Forget lease using the same post-lock wall-clock rule as F-01.
- Verify that the job owner and target document match the requested document.
- Keep the finalization prerequisites and idempotent retry behavior.
- Update function grants and every caller/test to the new signature.
- If an unfenced finalizer is intentionally retained, document the precise safety argument and add a test proving why a stale Worker cannot finalize work owned by another Worker.

**Required regression tests:** Active token succeeds; expired token fails; reclaimed job rejects old token; new token succeeds; wrong owner/target fails; already-finished retry remains safe under the documented contract.

## Additional delivery and validation requirements

1. Include the mutation-test driver (including `mut_repair.py`, if that is the file used) and exact invocation instructions. Report which mutants were killed and any surviving mutants.
2. Preserve the existing root migrations and test bundles as the baseline until all changes are reviewed.
3. Keep embedded migration copies synchronized with the root migration files.
4. Run the full local suite from a clean database after the changes, then run the two-session lease-expiry race test.
5. Do not describe local stub tests as proof of real Supabase compatibility.
6. No live Supabase migrations, deployments, bucket changes, role changes, or production data operations are authorized by this review.

## Acceptance criteria

- F-01 through F-05 are either implemented with regression tests or explicitly dispositioned with a technical rationale accepted by the project owner.
- No test bundle contains stale embedded migration SQL.
- Full local tests pass from an empty scratch database.
- Concurrency tests exercise a real lock wait crossing lease expiry, not only a lease that was already expired before the function call.
- The mutation test harness and results are reproducible from delivered files.
- The implementation remains on a review branch until independently inspected; do not overwrite `main` or deploy.

## Reviewer challenge

If any finding is incorrect, provide the exact function/constraint/trigger and a reproducible test demonstrating why the current behavior is safe. Do not dismiss a finding solely because the current happy-path suite passes.

## Implementation status on the review branch

A first, deliberately narrow remediation pass has been applied on branch `codex/forget-hardening-2026-12-12`:

- **F-01 partial implementation:** `checkpoint_job`, `complete_job`, `fail_job`, and `mark_storage_purged` now lock the job row first and compare lease expiry against `clock_timestamp()` after acquiring the lock. The two-session lock-wait regression test has **not** yet been implemented or run. `finish_forget()` remains unfenced pending the F-05 decision.
- **F-03 implemented in migration:** the Storage preflight now fails on any pre-existing policy on `storage.objects` instead of allowing a broad `vault_\%` prefix. This is intentionally fail-closed and retains the clean-project assumption.
- **F-04 implemented in migration:** `record_message_context()` now checks the target message role itself, including for an empty list. Three regression assertions were added to the repair test bundle.
- **F-02 not implemented:** descendant propagation after a user removes a review-pending answer requires a tombstone-independent, idempotent propagation design. It must not be approximated by a superficial recursive update.
- **F-05 not implemented:** finalizer lease-fencing remains open pending the explicit contract and caller/test update.

**Validation limitation:** No local PostgreSQL server/client or Docker runtime was available in this editing environment. The modified SQL has been inspected statically, but the SQL suites and concurrency tests have not been executed. Do not treat this branch as validated or deployable. The test bundles have not yet been regenerated from the changed root migrations; the added F-04 assertions are present in the repair bundle, but a clean regeneration/synchronization pass is still required before relying on the bundles.


### Follow-up source correction — malformed PL/pgSQL delimiters

During controlled Neon validation, the review-branch copy of `001_core_schema.sql` was found to contain three malformed function terminators: `end; $;` instead of `end; $$;`. These occurred at the ends of `checkpoint_job`, `complete_job`, and `fail_job`. This is a source syntax defect, not a Neon parser quirk. The three terminators have now been corrected on this review branch only. The test harness had previously needed a temporary in-memory correction to get past this syntax error; that workaround is no longer needed for the current branch source. No change was made to `main`.

**Validation note:** the prior partially executed Neon test branch is contaminated and its assertion totals are not valid as a full-suite result. A new clean Neon branch will be used for the next run. The earlier nine reported assertion failures were caused by missing test-helper schema privileges in the harness, but because the run was partial and the fixtures were subsequently mutated, those results are not counted as a pass or failure of the application SQL.


## Controlled Neon validation — 2026-12-12

**Environment:** Neon project `nodus-sql-lab` (`late-sound-74679454`), PostgreSQL 17.12, disposable branch `nodus-clean-validation-20261212` (`br-lively-cherry-bip4y9r2`), database `nodus_dev`. No Supabase project was accessed or changed.

### Migration application

- Supabase test stubs: 16 statements applied.
- Root `001_core_schema.sql`: 127 parsed statements applied successfully after the three malformed `$;` terminators were corrected in the review branch. No temporary in-memory delimiter patch was needed for this run.
- Root `002_message_context.sql`: 18 statements applied successfully.
- Test helpers: 26 statements applied, with explicit scratch-role grants for the helper harness.

This confirms the corrected root migrations parse and apply on PostgreSQL 17.12 with the test stubs. It is not proof of full Supabase compatibility.

### Repair-suite execution outcome

The repair test section parsed into 428 statements. The harness completed the run sequence, but it is **not a clean passing suite**:

- Recorded assertions: **290 total — 268 pass, 22 fail**.
- Three fixture statements for O1 documents (`OS1`, `OS2`, `OS3`) hit duplicate primary keys. The surrounding suite therefore has fixture-order/re-execution contamination and those statements did not complete on their individual retries.
- Ten R3 malformed-remap assertions passed in the first R3 block. A second copy of those malformed-remap assertions appears after the valid mapping has already completed the task. Since `complete_redaction_task()` intentionally returns immediately for a task already marked `done`, those later duplicate assertions fail. This is a test-order/duplication defect, not evidence that the earlier validation checks failed. The first R3 block also verifies the exact one-to-one mapping successfully.
- O1 has one count assertion failure: the fixture expected five remaining objects but observed six. The branch contained objects created by earlier storage-path tests, so this aggregate count is not isolated to the O1 fixture. The three orphan candidate names themselves matched the expected list.
- Q1's “job unchanged” assertion failed because the test role `postgres` lacked SELECT privilege on helper table `t.q1`. This is a test-harness grant omission. The missing grant was added after the assertion, but the exact historical snapshot assertion could not be replayed after the Q1 test had advanced the job to a reclaimed/new lease.

The run is therefore useful diagnostic evidence, but it must **not** be reported as a full-suite pass or a reliable final total for the SQL implementation. The duplicate R3 block, O1 fixture isolation/count, Q1 helper grants, and O1 duplicate fixture inserts must be corrected before a clean rerun. The test file should be executed once, from a fresh empty database, with a deterministic reset/fixture order.

### Still not tested

- Two-session lock-wait crossing lease expiry. The Neon SQL action used here does not provide a reliable way to hold two independent SQL sessions concurrently, so F-01's critical race remains unverified.
- F-02 descendant propagation after review removal.
- F-05 lease fencing for `finish_forget()`.
- Real Supabase JWT/RLS/storage policy behavior, actual Storage API deletion, Worker behavior, and performance under realistic data volume.

**Disposition:** Keep PR #1 draft and do not merge/deploy. The source delimiter correction is retained on the review branch. The current validation is partial and diagnostic only.


---

## Round-three implementation and clean validation — 2026-12-12

This section supersedes the earlier diagnostic-only result of 290 assertions (268 pass / 22 fail). Those earlier counts came from a contaminated run and are not the final result.

### Implemented

**F-02 — review-removal descendant propagation**

- Added `_redact_review_descendants(uuid)` in `002_message_context.sql`.
- Replaced `review_remove_answer(uuid)` after the message-context schema is installed.
- The owner-review removal path obtains the conversation advisory transaction lock before locking the root task/message. This serializes it against context recording and other Forget-chain operations in that conversation.
- The helper traverses the persistent `message_context` graph recursively, prevents revisiting a message in a path, locks descendant messages in stable UUID order, and conservatively redacts every not-already-redacted descendant answer.
- Each affected descendant receives a durable `redaction_tasks` row with `origin='derived'`, `action='redact_whole_message'`, its graph depth, and a completed system resolution. The task retains the original document UUID as audit lineage; it does not depend on the document row still existing.
- The review-removal transaction is atomic. A retry after the root task is completed by the owner is an idempotent no-op.

**F-05 — lease-fenced `finish_forget()`**

- Changed the function signature to `finish_forget(uuid, uuid, uuid, uuid)`: document ID, owner ID, processing-job ID, and lease token.
- The function locks the document first, then locks the exact processing job. It verifies owner, target document, Forget job type, processing status, token equality, non-null lease, and expiry using `clock_timestamp()` after the job lock is acquired.
- It also requires `storage_purged_at` and no pending redaction tasks before deleting source rows and the document.
- The old two-argument function is no longer the granted worker entry point. The service-role grant now targets only the four-argument signature.
- Test helpers were changed to pass an actual test lease; they no longer silently bypass lease fencing.

**Test-bundle repair**

- Synchronized the embedded core and message-context migrations in `001_tests_local_only.sql`, `002_policy_tests_local_only.sql`, and `003_repair_tests_local_only.sql` with the root migration files.
- The current repair bundle has one R3 block. It was retained; the earlier claim of a second duplicate R3 block was incorrect. The previous apparent duplicates came from re-executing portions of the suite on a mutated branch.
- O1 fixture IDs now have an isolated prefix, the survivor count matches exact bucket/key pairs, and the cleanup statement is scoped to the vault bucket.
- Q1 grants its snapshot table to the scratch `postgres` role.
- The test-only `t.lease()`, `t.purge()`, and `t.finish()` helpers now create/use a real processing-job lease and pass its token.

### Clean Neon validation

**Environment:** Neon project `late-sound-74679454`, PostgreSQL 17.12, database `nodus_dev`, disposable branch `nodus-forget-hardening-fresh-20261212` (`br-plain-fog-bifcan5q`). The branch was reset to an empty test-fixture state before the final run. No Supabase project was accessed or changed.

| Component | Executed |
|---|---:|
| Supabase stand-in stubs | 16 statements |
| Root `001_core_schema.sql` | 127 statements |
| Root `002_message_context.sql` | 20 statements |
| Test helper definitions | 28 statements |
| Repair test section | 459 statements |
| Recorded assertions | **277 / 277 passed** |

The final repair run recorded **277 total, 277 passed, 0 failed**. It completed once from the reset test-fixture state. No R3 assertions were removed to achieve this result.

Specific regression coverage includes:
- F-02: root answer removed after its source document is already deleted; first- and second-generation descendants redacted; unrelated sibling preserved; two durable derived tasks recorded at depths 1 and 2; retry creates no duplicate tasks.
- F-05: wrong token and expired lease cannot finish Forget and both leave the document present; existing F6 tests cover missing Storage checkpoint, valid lease, and successful finish.
- O1: isolated orphan candidates, exact bucket/key survivor count, minimum-age and limit bounds, idempotent sweep behavior.
- Q1: helper snapshot grants and lease reclaim assertions.
- R3: malformed remaps are rejected and the exact surviving-segment mapping assertions pass.

### F-01 lease-expiry timing test

A separate transaction-age test was run on the same disposable branch:
1. A job lease was valid when the transaction began.
2. The transaction deliberately waited 10 seconds, beyond the 8-second lease.
3. The post-delay check confirmed the lease had expired.
4. `checkpoint_job()` returned `false`, and `locked_until` remained unchanged.

This verifies that the function checks wall-clock expiry rather than relying on the transaction-start timestamp.

**Important limitation:** this was not the requested two-independent-session row-lock-wait test. Concurrent Neon SQL tool calls were serialized by the available action layer. A direct independent connection attempt required credentials that could not safely be passed through the SQL action. The temporary dblink/helper experiment was cleaned up. Therefore the specific lock-wait-across-expiry race remains unverified, even though the transaction-age regression passed.

### Remaining limitations and disposition

- The true two-session F-01 row-lock-wait test remains open.
- Real Supabase JWT behavior, production RLS/policy composition, Storage API deletion, Worker implementation/lease renewal, and realistic performance remain unverified.
- No Forget Worker has been implemented or exercised.
- The Neon run is isolated validation, not a Supabase integration test and not production sign-off.

**Disposition:** PR #1 remains draft and unmerged. Do not deploy. The source changes and repaired test bundles are on `codex/forget-hardening-2026-12-12` only. No changes were made to `main`, Supabase, or production data.


### F-01 two-independent-session lock-wait regression — PASS

The previously open race test has now been executed successfully on the same disposable Neon PostgreSQL 17.12 branch using a real second PostgreSQL connection established through `dblink`.

Test sequence:
1. A processing job was committed in advance with a lease expiring at `07:08:56.144288 UTC`.
2. Session A opened an independent connection (Session B) to the same Neon branch.
3. Session B acquired `SELECT ... FOR UPDATE` on the committed job row, then held that row lock while sleeping for approximately 12 seconds.
4. Session A confirmed the lease was still valid immediately before calling `checkpoint_job()`.
5. `checkpoint_job()` blocked on the row lock until Session B released it.
6. After the lock wait, Session A evaluated the lease with `clock_timestamp()` and rejected the expired lease.

Observed result:
- Before lock wait: `07:08:52.860966 UTC` — lease valid.
- Lease deadline: `07:08:56.144288 UTC`.
- After lock wait: `07:09:04.822883 UTC` — lease expired.
- Actual lock wait: **11.961917 seconds**.
- `checkpoint_job()`: **false**.
- Job's `locked_until` and claim token remained unchanged.

This is the genuine two-session row-lock-wait-across-expiry test that was previously outstanding. The second session returned the expected job ID after releasing the row lock. The temporary dblink extension, login role, credentials table, helper functions, and test job were removed after the test. The test was isolated to the disposable Neon branch.

**F-01 disposition: PASS.** The original stale transaction-time hazard is now covered both by the transaction-age test and by a real independent-session row-lock wait crossing lease expiry.
