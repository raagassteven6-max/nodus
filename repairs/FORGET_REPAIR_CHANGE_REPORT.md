# Forget Workflow Repair — Change Report (round 1 + independent review round 2)

**Scope:** `001_core_schema.sql`, `002_message_context.sql` · **Date:** 2026-12-12
**Status:** PROPOSED. Not deployed. Never run against live Supabase. **Not production-ready** (see §8).

Round 1 (2026-12-11) repaired F1–F7. Round 2 (this update) answers the independent review of the uploaded repository
(`Nodus_Forget_SQL_Independent_Audit_2026-12-12.md`): R1, R2, R3, P1, O1, Q1–Q3. §1–§2 cover both; §3 is round 2 in detail.

---

## 1. Results (exact)

Environment: **PostgreSQL 16.16, pgvector 0.8.0**, one scratch server, Supabase `auth`/`storage`/roles replaced by a small stub
(the stub copies Supabase's default function privileges; `storage.objects` got a `created_at` column for the sweep).
Each bundle was run once, from an empty database.

| Suite | File | Result | Notes |
|---|---|---|---|
| Core (original) | `001_tests_local_only.sql` | **237 / 237** | 001 only. Also 237/237 with 001+002 |
| Policy (original) | `002_policy_tests_local_only.sql` | **140 / 140** | |
| Repair (round 1 + 2) | `003_repair_tests_local_only.sql` | **256 / 256** | was 156 in round 1; +100 |
| Two-session concurrency | `concurrency/conc_repair.sh` | **16 PASS, 0 FAIL, 1 INFO** | real separate psql sessions; was 12 PASS |
| Mutation checks | `mut_repair.py` | **33 mutants, 33 caught** | was reported as 17; the round-1 list actually held 18; 15 new |

Unique SQL checks: 237 + 140 + 256 = **633**. Concurrency scenarios: K1–K9 (K2 repeats one scenario 20 times, counted once).

**Defects reproduced on the pre-patch files first.** The new repair suite run against the round-1 files fails **48 of 251** checks:
R1 (workspace delete blocked by the foreign key), R2 (a non-empty list accepted after completion; stored context 1, expected 0),
R3 (the repeated-survivor remap accepted; the survivor segment ended up at the wrong text, `Gamma from Z here. | m Z here.`),
Q1 (expired lease still accepted by checkpoint / fail / mark), P1, O1 (function missing). The later R3 cases cascade from the
first accepted call, so only the duplicate case is an independent reproduction.

**Original 373 checks — what changed in them (nothing else beyond mechanical signature changes):**
1. Policy suite, two assertions rewritten in round 1 (recording a different list is now a replace/refuse, not "silently ignored").
2. **Core suite, one assertion rewritten in round 2:** "delete workspace that has conversations" expected an error (RESTRICT). It now expects success (detach). Marked REWRITTEN in its label.
3. **Core suite, one fixture corrected:** message `mF1`'s second segment was recorded at offsets 19–37 and remapped to 0–18 although the words are at 18–37 and 0–19 (the full stop was cut off). The new "same words" check rejected it; fixed the fixture, expected value `1:0-19`.
4. Placeholder strings in old tests follow the approved wording (P1).

**Mutants caught (round 2 additions):** no duplicate check on the remap (20 failures), no same-words check (5), no shape check (3), marker ignored (3), RESTRICT back (6), no name-remembering trigger (1), checkpoint / complete / fail / mark ignoring expiry (6 / 1 / 4 / 2), sweep lists live documents (3), sweep without age guard (3), sweep open to signed-in users (2), old placeholder (2), browser can write the label (1).
**Two mutants survived the first run** and exposed test gaps: the duplicate check (my duplicate case used two different ranges, so the same-words check caught it anyway; the reviewer's exact case — same survivor, same range, other survivor omitted — was untested) and the shape check (no test for garbage values). Both tests added; both mutants now caught.

**Still simulated / not proven:** the Storage API (the stub table stands in), real `auth.uid()`/JWT, real default privileges, the Worker (not written), `statement_timeout`, hardware speed. `evaluate_forget` timing (79 ms on 10k chunks, round 1) was **not re-measured**.

---

## 2. Finding → fix → regression test (all rounds)

| ID | Finding | Fix | Tests |
|---|---|---|---|
| F1 | Second redaction restores first document's text | `complete_redaction_task` locks the message row, compares `md5(content)` with the hash the Worker read; mismatch → `40001`. `task_cut_input()` gives current text + hash. New text must not contain a removed passage (≥12 chars) | repair F1 ×11; **K1** |
| F2 | `permanent_failure` job never restarts | `begin_forget` revives `permanent_failure`/`cancelled` jobs (queued, attempts 0, lease cleared, diagnostics kept). `complete_job` refuses a forget job while the document exists | repair F2 ×11; **K5** |
| F3 | Tombstoned copies counted as survivors | `overlap_hits`: a copy counts only if live and searchable | repair F3 ×6; **K4** |
| F4 | No ownership check | `p_owner` required on all destructive functions; wrong owner → `P0002`, nothing revealed | repair F4 ×16 |
| F5 | `service_role` gets EXECUTE on new functions | revoke-all then explicit grants; new functions revoke/grant explicitly after the blanket | repair PRIV ×4 (exact catalog), m5, m31 |
| F6 | `finish_forget` blind to Storage | `storage_purged_at`; lease-fenced `mark_storage_purged`; `finish_forget` refuses without it | repair F6 ×13 |
| F7 | Whole-answer redaction deadlock | message row, then its tasks in `id` order, everywhere | **K2** |
| — | `p_min_hits = 0` auto-redacts | `p_k` 4–20, `p_min_hits` 1–20, owner not null | repair PARAM ×14 |
| — | Context recorded during Forget escapes | per-conversation advisory lock (exclusive in evaluate, shared in record) | **K3a/b/c** |
| — | Review-pending answers usable as context | quarantined in `check_message_context` / `select_history` | repair REV ×9 |
| — | Direct chunk read during deletion | RLS on chunks/contents/Storage requires a live document | repair READ ×11, STO ×6 |
| **R1** | Workspace delete blocked by conversations | `ON DELETE SET NULL (workspace_id)`; BEFORE DELETE trigger stores `former_workspace_name` + `workspace_deleted_at`; Postgres ≥ 15 checked at start; browser cannot write those columns | repair WS ×24; core test rewritten; mutants m23, m24, m33 |
| **R2** | Empty context list leaves no trace | `messages.context_recorded_at` set by `record_message_context` (also backfilled for existing rows) | repair R2 ×15; mutant m22 |
| **R3** | Remap checked by count, not set | strictly: array of objects with uuid + integers; no repeats; exactly the surviving set; in range; **each range holds the same words as before** | repair R3 ×27; mutants m19, m20, m21 |
| **P1** | Placeholder wording | `[Answer removed because it may contain information derived from a deleted source.]` | repair P1 ×2 + exact-string in core suite; mutant m32 |
| **O1** | Orphan Storage object after upload/Forget race | `orphan_vault_objects()` (service_role only) lists candidates; strict path pattern in the insert policy | repair O1 ×20; **K8b**; mutants m29–m31 |
| **Q1** | Lease expiry semantics | an expired lease is no authority for `checkpoint_job`, `complete_job`, `fail_job`, `mark_storage_purged` | repair Q1 ×10; **K9**; mutants m25–m28 |

---

## 3. Round 2 in detail (verdicts, evidence, residual risk)

### R1 — Workspace deletion: confirmed as a code/contract mismatch; the "approved" status I could not confirm
**Verdict: implemented.** The old foreign key was `RESTRICT`, and my own round-1 reports listed it as owner decision C, open. I searched this session's record and the project docs: the review's statement that detach was *already approved* is not something I can find. The spec only says deletion happens "according to an explicit confirmation flow". I implemented detach because you attached the review as the direction, and because it is the safer default for the data (nothing deleted, nothing redacted). **If you did not intend this, tell me; it is a one-line revert (`on delete restrict`), and mutant m23 shows exactly which tests would flip.**
What happens now: the workspace and its document links go; the conversation keeps `owner_id`, becomes `workspace_id = null`, keeps messages, context, citations, Vault documents; `former_workspace_name` and `workspace_deleted_at` say it used to belong to a deleted workspace. Forget still reaches detached conversations (tested).
**A bug I introduced while doing it and caught:** my first constraint forbade the label while `workspace_id` was still set, which blocked the trigger itself. It surfaced only because the *old* "delete is blocked" test kept passing for the wrong reason (error 23514, not the foreign key). The constraint is now "both label fields or neither".
**Residual:** the stored workspace name stays in the conversation row after the workspace is deleted (needed for the label). Old messages in a detached conversation may still carry `retrieval_scope = 'workspace'`; the Worker must read `conversations.workspace_id` and, if null, not use workspace scopes (`search_chunks_keyword` already raises for a workspace that does not exist; tested). **Not verified on real Supabase:** the composite `SET NULL (column)` needs Postgres ≥ 15 (checked by the migration), and the trigger-versus-RLS path with a real JWT.

### R2 — Empty context list: confirmed
Old behavior reproduced: record empty → complete → record a non-empty list → accepted (stored rows 1, expected refusal). Fixed with a marker column, because an empty list has no rows to remember. Retained: identical retry no-op; different list while pending/processing replaces atomically; different list after generation `NB001` (now also after an empty recording); first recording on a completed, never-recorded answer is still allowed; null/duplicate/self/other-conversation refused with no marker set.

### R3 — Remap: confirmed (duplicate accepted); two further gaps found
Reproduced: `[segb, segb]` accepted with two survivors, leaving the survivors at wrong offsets. Also found by reading: a missing `start` made the range test NULL, which skips the error. All now refused with `22023`, state unchanged (snapshot compared after every refusal).
**Q2 — trust boundary, answered.** SQL *can* prove more than IDs and bounds. Every surviving segment's new range must contain **exactly the words it had before** (`substr(new text)` equals `substr(old text)` at the old offsets). So after a redaction every kept citation still points at its own sentence, deterministically, with no model involved. **What stays trusted:** the Worker's choice of what to remove beyond the leak check (passages ≥ 12 characters), and a Worker that legitimately needs to *reword inside* a surviving segment (a sentence cited by both a deleted and a kept document) is now refused. If you want such rewording, that is a policy change, not a bug fix; I did not make it.

### P1 — Placeholder: applied
I could not find the "previously approved" string in my record either (round-1 listed placeholder wording as open); the review's wording is clearer, so it is adopted. Exact-string assertions in the core and repair suites.

### O1 — Orphan files: candidate listing built and tested; deletion is Worker work, not built
`orphan_vault_objects(p_min_age default 1 hour, p_limit default 200)`, service_role only. A file is listed only if: bucket `vault`; name exactly `<owner uuid>/(original|extracted)/<doc uuid>.<ext>`; no document row with that id **and** that owner (live *or* tombstoned); older than the age. Any other file is never listed or touched. Listing is the dry run. The Worker deletes through the Storage API and calls it again until empty; repeating is harmless (tested).
**Threshold analysis (the review asked me to validate "older than a day"):** age is not what protects live files. A live document always has a row, so its files are never candidates, at any age. The browser cannot upload without a live document row (insert policy), and the Worker writes extracted text only for existing documents. What age guards against is a remaining window I cannot see from here: how soon after an upload starts Supabase Storage creates the `storage.objects` row. I chose **1 hour default, 10 minute floor** (enforced) instead of one day: a day only delays the privacy cleanup, adds no safety I can demonstrate. **Unverified:** the real timing of that row, and whether `created_at` is set at upload start or end. Check before enabling a schedule.
Also tightened: the upload policy used `[0-9a-f-]{36}` for ids, which accepts 36 dashes (a name the sweep would never match); it is now a strict uuid pattern.
**K8 / K8b:** upload in flight while the document is forgotten still leaves one object and zero documents (accepted limitation, policies cannot lock the document row). The sweep then lists it only after the age threshold, exactly once, and nothing after removal.
**Not tested (cannot be locally):** a real Storage API delete, a sweep running concurrently with a live upload, and the schedule. The requirement "test concurrent upload, Forget, retries, repeated sweeps" is met for upload+Forget (K8), retries and repeated sweeps (repair O1, K8b) but **not** for a sweep racing a live upload, because the deletion step does not exist in SQL.

### Q1 — Lease expiry: decision, and why
Before: authority was the `claim_token` only. That was already safe for one job (a reclaim changes the token atomically, so a stale token can never act after a reclaim). The gap was elsewhere: `claim_job`'s one-Forget-per-owner rule treats an expired lease as free, so an *unreclaimed* slow worker could still checkpoint (resurrecting its lease), mark Storage, or complete while a second Forget of the same owner had started. **Decision: expiry itself ends authority.** `checkpoint_job`, `complete_job`, `fail_job`, `mark_storage_purged` all require `locked_until >= now()` and return `false`, changing nothing. No operation-specific exception. The cost: a Worker that finishes late has its result refused and the job runs again; every step is idempotent, so this wastes time, not data. Workers must renew with `checkpoint_job` before the lease runs out. `now()` is transaction start time. K9 uses real sessions, but expiry is time-based, not a lock race, so it demonstrates the contract rather than a race.

### Q3 — Workspace deletion decision
See R1: implemented; the "not open" claim is not provable from my record, hence the revert note.

### Recommendations from the review I did not follow, or changed
- "Remap offsets are bounds only": went further than asked (same-words check), because it is deterministic and cheap.
- "Older than a day": replaced by 1 hour with reasoning above.
- Repository state: the review found only `concurrency.zip`, not the scripts. The zip is refreshed; the repository copies are now **stale** (001, 002, three test bundles, this report, the zip all changed).

---

## 4. Round 1 recommendations I challenged (unchanged)
1. Durable per-owner serialization: each hazard is fixed where it happens; the lease-based rule in `claim_job` is a second layer that no correctness check depends on. K6 does not isolate that rule's advisory lock; SER tests and mutant m17 do.
2. Content hash adopted; "database computes the cut itself" rejected (changes agreed behavior for shared passages).
3. Lock in `begin_forget` added then removed (mutation showed it redundant).
4. Review-pending lineage: quarantine new answers; flag propagation rejected. Residual: answers built before the flag are not re-checked.
5. Non-searchable documents do not count as surviving duplicates (leans toward more redaction).
6. No SQL can verify Storage deletion; `storage_purged_at` is a lease-fenced record.
7. Bounds `p_k` 4–20, `p_min_hits` 1–20.
8. Blanket revoke assumes a blank project.

---

## 5. Updated Worker contract (not written yet)

Owner id comes from the **verified JWT** at request time and from the **job row** afterwards. Never from a request body.

```
POST /forget {document_id}     user JWT
 1. verify JWT -> owner;  user-scoped select of the document (RLS) must return a row, else 404
 2. begin_forget(doc, owner) -> job_id      (also revives a failed job; P0002 = already finished -> treat as done)
 3. claim_job(worker, lease, ['forget']) -> job, claim_token   (null = another Forget of this owner is running; poll later)
    LEASE RULE: checkpoint_job(...) between steps renews the lease. If it returns false (lease expired OR lost), STOP:
    do nothing further with that token; claim_job again later.
 4. loop evaluate_forget(doc, owner) until deferred = 0         (22023 = bad parameters, bug; do not retry)
 5. for each task with status = pending:
      whole task : complete_redaction_task(task, owner)
      cut task   : in = task_cut_input(task, owner); compute new text from in.content;
                   remap = EVERY surviving segment exactly once, pointing at the SAME words in the new text (never reworded);
                   complete_redaction_task(task, owner, in.content_hash, new_text, remap)
                   40001 -> re-read with task_cut_input and recompute (never reuse old text)
                   22023 on a remap = Worker bug, fail the job
 6. Storage API remove([original_key, extracted_key]);  200 or 404 = success, anything else = retry later
 7. mark_storage_purged(job, claim_token)    only after step 6 succeeded; false = lease lost or expired, stop
 8. finish_forget(doc, owner)
 9. complete_job(job, claim_token)           refused (55000) while the document exists; false = lease lost or expired
checkpoint_job between steps; fail_job on errors.

SCHEDULED (separate Worker task, service role):
 S1. rows = orphan_vault_objects()                 (dry run: log COUNT and object names only, never contents)
 S2. Storage API remove each name; 404 = fine
 S3. repeat until the list is empty or a page limit is hit
```

| SQLSTATE | Meaning | Worker action |
|---|---|---|
| `P0002` | not found / not yours / already finished | treat as done (after the ownership check passed once) |
| `55000` | wrong state (pending tasks, Storage not recorded) | do the missing step, retry |
| `40001` / `40P01` | stale text / deadlock | retry (re-read first for `40001`) |
| `22023` | invalid argument or remap | bug; fail the job |
| `NB001` | context already recorded and generation started | keep the original; do not retry |
| `42501` | permission denied | wrong key or role; alert |

Chat side: insert the answer row as `pending`/`processing`, **then** `record_message_context` (an empty list is valid and counts; replaceable until generation ends, immutable after), then generate. Use `select_history` only. Use `conversations.workspace_id` to decide workspace scopes (null = detached or global: no workspace retrieval); show `former_workspace_name` when `workspace_deleted_at` is set.
Retrieval: Worker-side vector/semantic search must filter `documents.deleted_at is null` itself (service role bypasses RLS); the lint test fails any new function that reads chunks without mentioning it.

---

## 6. What a retry does at each crash point

| Crash point | State | Next attempt |
|---|---|---|
| after `begin_forget` | tombstoned, job queued | claim, continue |
| during redactions | some tasks done | continue (each call idempotent) |
| lease expires mid-way | job still `processing`, old token dead | another claim (attempt counted), continue; the slow worker's late calls return false |
| Storage deleted, `mark_storage_purged` lost | files gone, no record | delete again (404 = ok), mark |
| marked, `finish_forget` failed | purge recorded | finish (checkpoint survives revival) |
| finished, `complete_job` lost | document gone | lease expires, re-claim, `P0002` → done, `complete_job` closes |
| job `permanent_failure` | tombstoned, dead | owner retries → `begin_forget` revives it |
| upload in flight at Forget | orphan file, no document | scheduled sweep removes it after the age threshold |

---

## 7. Remaining deployment preflight checklist (nothing below has been done)

1. Confirm the real project's Postgres major version ≥ 15 (the migration aborts otherwise) and pgvector ≥ 0.7.
2. **Use a scratch/new Supabase project, not the real one**, for the first run. Apply 001 then 002 in the SQL editor.
3. Immediately run the catalog queries (PRIV and EXT blocks in `003_repair_tests_local_only.sql`) against it. This is what proves the real default privileges.
4. Confirm bucket `vault` is private with the 25 MB limit and no stray policies (the migration checks this).
5. Check the real Storage API: removal of an object, removal of a missing object, one resumable upload, **and when the `storage.objects` row appears and what `created_at` means** (sets the sweep's age threshold).
6. Disable public sign-ups in the dashboard.
7. Measure `evaluate_forget` on a realistic vault and read the role's `statement_timeout`.
8. Delete a workspace through the real API with a real JWT: conversation detached, label set, messages intact (R1 uses a trigger and column-level grants that only the real stack can fully confirm).
9. Write the Worker against §5 (including lease renewal and the scheduled sweep); verify Cron Triggers are available on the plan; then rerun the concurrency scenarios against the Worker.
10. Decide open items: OpenRouter fallback; whether documents still being indexed should count as surviving duplicates; confirm decision C (detach) and the placeholder wording.

## 8. Status of each item

- **Fixed (tested locally):** F1, F2, F3, F4, F6 (record + enforcement), F7, parameter validation, context race, review-pending quarantine, context idempotency and empty-list marker (R2), remap set + same-words validation (R3), workspace detach (R1), placeholder (P1), lease expiry (Q1), direct reads, extension preflight, function privileges (against an emulated default).
- **Built, SQL part only:** orphan sweep candidates (O1). The deletion and the schedule belong to the Worker.
- **Accepted limitations:** upload in flight during Forget leaves an orphan until the sweep runs; descendants built before an answer was flagged are not re-checked on a later "remove"; overlap detection misses paraphrases and short facts; the owner sees the document row (status `deleting`) during deletion; the former workspace name persists on detached conversations; a Worker may no longer reword inside a surviving segment.
- **Unverified on real Supabase:** default privileges, Storage API behavior and timing, `storage.objects` policies, `auth.uid()`/JWT plumbing, trigger + column grants under a real session, `statement_timeout`, performance, Postgres version.
- **Not done on purpose:** Worker code, deployment, any contact with the live project.
