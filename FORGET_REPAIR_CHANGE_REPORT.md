# Forget Workflow Repair — Change Report

**Scope:** `001_core_schema.sql`, `002_message_context.sql` · **Date:** 2026-12-11
**Status:** PROPOSED. Not deployed. Never run against live Supabase. **Not production-ready** (see §7).

---

## 1. Results (exact)

Environment: **PostgreSQL 16.16, pgvector 0.8.0**, scratch server, Supabase `auth`/`storage`/roles replaced by a small stub.
The stub now also copies Supabase's default function privileges (EXECUTE to `anon`, `authenticated`, `service_role`) and no longer pre-grants the `extensions` schema, so the migrations must do these things themselves.

| Suite | File | Result | Notes |
|---|---|---|---|
| Core (original) | `001_tests_local_only.sql` | **237 / 237** | 001 only. Also 237/237 with 001+002 |
| Policy (original) | `002_policy_tests_local_only.sql` | **140 / 140** | was 136; see "changed assertions" below |
| Repair (new) | `003_repair_tests_local_only.sql` | **156 / 156** | one fresh database, run once |
| Two-session concurrency (new) | `concurrency/conc_repair.sh` | **12 PASS, 0 FAIL, 1 INFO** | real separate psql sessions, see §3 |
| Extension preflight abort | manual | pass | pgvector pre-installed in `public` aborts 001, no tables created |

Unique checks: 237 + 140 + 156 = **533** SQL checks + **12** concurrency scenarios (K2 repeats one scenario 20 times; counted once).
Each bundle was verified from an empty database.

**Original 373 checks:** all still run. Two assertions were **deliberately rewritten** (not just adapted to new signatures):
the old "recording again is idempotent" test passed a *different* list and expected it to be silently ignored. Under the new contract a different list replaces the old one while the answer is processing, so it became six checks (identical retry, replace, restore, positions). Every other change to old tests is mechanical (added owner argument, hash argument, and a `t.purge()` shortcut standing in for the Storage step in the *old* suites only).

**Mutation checks** (broken copies of the migrations; a test that cannot fail proves nothing): 17 mutants, all caught.
Single-session suite: no content-hash check (6 failures), no `p_min_hits` check (7), tombstoned counted as survivor (5), `finish_forget` ignores Storage (6), no blanket revoke (4), no job revival (15), `complete_job` unguarded (8), unfiltered chunk policy (2), no owner check (2), no leak check (2), review-pending usable as context (2), context replacement ignored (6), Storage policy unfiltered (1), unfenced `mark_storage_purged` (3), no per-owner claim rule (2).
Two-session scripts: evaluate without conversation lock (K3a, K3b fail), recording without lock (K3a, K3b fail), message-row lock order removed (**5 deadlocks in 20 rounds**, plus a restored-text failure).

**Still simulated / not proven:** the Storage API (a counter column stands in for "the Worker called Storage"), real Supabase `auth.uid()`/JWT, real default privileges, the Worker itself (not written), real `statement_timeout`, real hardware speed. `evaluate_forget` timing (79 ms on 10k chunks) was **not re-measured** after these changes.

---

## 2. Finding → fix → regression test

| ID | Finding | Fix (where) | Tests |
|---|---|---|---|
| F1 | Second redaction restores first document's text | `complete_redaction_task` takes the message row lock, then compares `md5(content)` with the hash the Worker read; mismatch → `40001`. New `task_cut_input()` gives the Worker current text + hash. Also: remap must list every surviving segment inside the new text; new text must not still contain a removed passage (≥12 chars) | repair: F1 ×11; **K1** (real 2 sessions, S2 blocked 1.42 s, then refused, retry correct) |
| F2 | `permanent_failure` job never restarts | `begin_forget` revives `permanent_failure`/`cancelled` jobs: status queued, attempts 0, lease cleared; `last_error` kept; `revived_count`/`revived_from`/`last_failure` recorded; Storage checkpoint kept. Repeats while queued don't revive again. `complete_job` on a forget job refuses while the document exists, so a "completed" job always means finished | repair: F2 ×11; **K5** (two simultaneous requests → one revival) |
| F3 | Tombstoned copies counted as survivors | `overlap_hits`: another copy counts only if live (`deleted_at is null`) and searchable (`ready`/`ready_keyword_only`) | repair: F3 ×6 (sequential: live copy, failed copy, half-uploaded copy, both tombstoned first); **K4** (concurrent begin, concurrent evaluate, tombstone-during-evaluate: every answer redacted or flagged) |
| F4 | No ownership check in destructive functions | `p_owner` is a required argument of `begin_forget`, `evaluate_forget`, `task_cut_input`, `complete_redaction_task`, `finish_forget`. Wrong owner → `P0002` (`evaluate_forget`: `{"document":"gone"}`, `finish_forget`: no-op), so nothing is revealed. `mark_storage_purged` is bound to the job's lease | repair: F4 ×16 |
| F5 | Real Supabase gives `service_role` EXECUTE on every new function | `revoke execute on all functions in schema public from public, anon, authenticated, service_role`, then explicit grants. 002 revokes by name from all four roles | repair: PRIV ×4 (exact catalog comparison: every function × every role); mutant m5 |
| F6 | `finish_forget` could not tell Storage was done | `processing_jobs.storage_purged_at`; `mark_storage_purged(job, claim_token)` is lease-fenced; `finish_forget` refuses without it | repair: F6 ×13 (wrong token, stale lease, twice, revival keeps it, interrupted) |
| F7 | Deadlock between whole-answer redactions | Fixed lock order: message row, then all tasks of that message in `id` order (`_lock_message_tasks`), used by `complete_redaction_task` and both review actions | **K2** (20 rounds, 0 deadlocks, 20/20 answers redacted); mutant: 5/20 deadlocks |
| — | `p_min_hits = 0` redacted answers with no evidence (reproduced on the old schema: `hits=0 → redact_whole_message`) | `evaluate_forget` requires `p_k` 4–20, `p_min_hits` 1–20, owner not null (`22023`) | repair: PARAM ×14 |
| — | Context recorded after Forget evaluated it escaped lineage (reproduced on the old schema: context row, 0 derived tasks) | `evaluate_forget` takes a per-conversation advisory lock exclusively; `record_message_context` takes it shared | **K3a/K3b/K3c** |
| — | Review-pending answers usable as context | `check_message_context` and `select_history` treat `awaiting_review` like `pending` | repair: REV ×9 |
| — | Context list idempotency | `record_message_context`: identical = no-op; different while `pending`/`processing` = atomic replace; different after generation = `NB001`; null / duplicate / self refused | repair: CTX ×16; **K7** |
| — | Direct chunk read during deletion | RLS on `chunks` and `document_contents` requires a live document; Storage select/insert policies too | repair: READ ×11, STO ×6 |
| — | pgvector placement / privileges | 001 grants `extensions` USAGE to `authenticated`/`service_role` itself, then **checks** placement and privileges and aborts otherwise | repair: EXT ×3; abort scenario |
| — | Future retrieval paths | Lint test: any function that reads chunks/embeddings/contents must mention `deleted_at` or be on a short reviewed list | repair: LINT ×3 |
| — | Parallel Forgets of one owner | `claim_job` runs one Forget per owner at a time (lease-based, advisory lock inside) | repair: SER ×5; K6 |

---

## 3. Recommendations I challenged (and what the evidence says)

1. **"A transaction-level advisory lock is insufficient; assess durable per-owner serialization."** The premise is right, the conclusion is not needed for correctness. Each cross-RPC hazard is fixed where it happens: F1 by a content hash checked under a row lock (K1), F7 by lock order (K2), the context race by a lock that lives *inside one RPC* (`evaluate_forget` is a single transaction, K3). I did add a durable, lease-based rule in `claim_job` (one Forget per owner at a time) as a second layer; it cuts the number of interleavings but **no correctness check depends on it**. Honest caveat: K6 does not isolate that rule's advisory lock (row locking on prefetched candidates also serializes the two claimers); the single-session SER tests and mutant m17 are what prove the rule.
2. **"Redaction must operate on current stored content" via a hash, or equivalent.** Adopted the hash. A stronger option (the database computes the cut itself) was rejected for now: it changes which text is removed for passages shared by two documents, which is an agreed-behavior change. Instead the database now refuses cut text that still contains a removed passage and remaps that skip survivors, so a buggy Worker cannot mark a task done with the text still in.
3. **Lock in `begin_forget`.** I added one, then removed it: mutation m13 showed the `evaluate_forget` lock is what matters, and `begin_forget` is safe without it because an answer recorded around it is either refused (upstream already has a pending task) or committed before evaluation, which waits for open recordings. Fewer locks, fewer deadlock edges.
4. **Review-pending lineage: "prevent descendants escaping, or implement an uncertain-lineage mechanism".** Chose quarantine for *new* answers (cannot use a pending-review answer as context; history skips it). Rejected propagating flags: every later answer in a chat has the earlier ones in its history window, so one flagged answer would flag the whole conversation tail. **Residual (accepted):** answers that were already built on an answer *before* that answer was flagged are not re-checked if the owner later chooses "remove". Trade-off for the owner: while an item awaits review, follow-ups lose that exchange from memory.
5. **Excluding non-searchable documents as "surviving".** Adopted. Direction of error is more redaction, not less (a copy in a document still indexing no longer protects an answer). Say so if you'd rather count indexing documents.
6. **Storage.** No SQL can verify files are gone; `storage_purged_at` is a lease-fenced *record* that the Worker saw an OK/404. A reconciliation sweep is **recommended, not built** (see §6). K8 shows the Storage policy cannot fully close "upload in flight while Forget runs": the file arrived after the document was gone (0 documents, 1 object). The sweep is the backstop.
7. **Bounds for `p_k`/`p_min_hits`:** the proposal said "reject unreasonable values" without numbers. I chose 4–20 and 1–20; `p_k < 4` cannot produce any window anyway (windows need ≥3 non-stopwords).
8. **Blanket revoke.** The old per-name revoke lists would have left `service_role` (and any function not named) with Supabase's default EXECUTE. Replaced by revoke-all-then-grant. It assumes a **blank project** (it touches every function in `public`).

---

## 4. Updated Worker contract (not written yet)

Owner id comes from the **verified JWT** at request time and from the **job row** afterwards. Never from a request body.

```
POST /forget {document_id}     user JWT
 1. verify JWT -> owner;  user-scoped select of the document (RLS) must return a row, else 404
 2. begin_forget(doc, owner) -> job_id      (also revives a failed job; P0002 = already finished -> treat as done)
 3. claim_job(worker, lease, ['forget']) -> job, claim_token   (null = another Forget of this owner is running; poll later)
 4. loop evaluate_forget(doc, owner) until deferred = 0         (22023 = bad parameters, bug; do not retry)
 5. for each task with status = pending:
      whole task : complete_redaction_task(task, owner)
      cut task   : in = task_cut_input(task, owner); compute new text from in.content;
                   complete_redaction_task(task, owner, in.content_hash, new_text, remap_of_ALL_surviving_segments)
                   40001 -> re-read with task_cut_input and recompute (never reuse old text)
 6. Storage API remove([original_key, extracted_key]);  200 or 404 = success, anything else = retry later
 7. mark_storage_purged(job, claim_token)    only after step 6 succeeded; false = lease lost, stop
 8. finish_forget(doc, owner)
 9. complete_job(job, claim_token)           refused (55000) while the document still exists
checkpoint_job between steps; fail_job on errors.
```

| SQLSTATE | Meaning | Worker action |
|---|---|---|
| `P0002` | not found / not yours / already finished | treat as done (after the ownership check passed once) |
| `55000` | wrong state (pending tasks, Storage not recorded, context refused) | do the missing step, retry |
| `40001` / `40P01` | stale text / deadlock | retry (re-read first for `40001`) |
| `22023` | invalid argument | bug; fail the job |
| `NB001` | context already recorded and generation started | keep the original; do not retry |
| `42501` | permission denied | wrong key or role; alert |

Chat side: insert the answer row as `pending`/`processing`, **then** `record_message_context` (replaceable until generation ends, immutable after), then generate. Use `select_history` only (it skips answers awaiting redaction or review).
Retrieval: Worker-side vector/semantic search must filter `documents.deleted_at is null` itself (service role bypasses RLS); the lint test fails any new function that reads chunks without mentioning it.

---

## 5. What a retry does at each crash point

| Crash point | State | Next attempt |
|---|---|---|
| after `begin_forget` | tombstoned, job queued | claim, continue |
| during redactions | some tasks done | continue (each call idempotent) |
| Storage deleted, `mark_storage_purged` lost | files gone, no record | delete again (404 = ok), mark |
| marked, `finish_forget` failed | purge recorded | finish (checkpoint survives revival) |
| finished, `complete_job` lost | document gone | lease expires, re-claim, `P0002` → done, `complete_job` closes |
| job `permanent_failure` | tombstoned, dead | owner retries → `begin_forget` revives it |

---

## 6. Remaining deployment preflight checklist (nothing below has been done)

1. Confirm the real project's Postgres major version ≥ 15 and pgvector ≥ 0.7 (the migration aborts otherwise).
2. **Use a scratch/new Supabase project, not the real one**, for the first run. Apply 001 then 002 in the SQL editor.
3. Immediately run the catalog queries from `003_repair_tests_local_only.sql` (PRIV and EXT blocks) against it and compare. This is what proves the real default privileges; local stand-ins cannot.
4. Confirm bucket `vault` is private with the 25 MB limit and no stray policies (the migration checks this).
5. Check the real Storage API: removal of an object, removal of a missing object (expect 404-style success), and one TUS upload.
6. Disable public sign-ups in the dashboard.
7. Measure `evaluate_forget` on a realistic vault and read the role's `statement_timeout`.
8. Write the Worker against §4, then rerun the concurrency script's scenarios against the Worker.
9. Build the orphan sweep: list objects under `<owner>/`, treat any whose document id has no row as an orphan; delete only if older than a day; dry run first.
10. Decide open items: workspace deletion (still `RESTRICT`), placeholder wording, OpenRouter fallback.

## 7. Status of each item

- **Fixed (tested locally):** F1, F2, F3, F4, F6 (record + enforcement), F7, parameter validation, context race, review-pending quarantine, context idempotency, direct reads, extension preflight, function privileges (against an emulated default).
- **Unresolved by design / accepted:** orphan file when an upload is in flight during Forget (K8); descendants built before an answer was flagged are not re-checked on later "remove"; overlap detection misses paraphrases and short facts; the owner can still see the document *row* (status `deleting`) during deletion.
- **Unverified on real Supabase:** default privileges, Storage API behavior and policies on `storage.objects`, `auth.uid()` plumbing, `statement_timeout`, performance, Postgres version.
- **Not done on purpose:** Worker code, deployment, orphan sweep implementation.
