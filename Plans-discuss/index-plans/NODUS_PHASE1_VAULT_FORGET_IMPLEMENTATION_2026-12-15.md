# Nodus Phase 1 — Vault Forget Integration Report

**Date:** 2026-12-15  
**Repository:** `raagassteven6-max/nodus`  
**Base commit:** `b1a74cee0a9df2e2a520240c991fa9d656563a68`  
**Implementation branch:** `feat/vault-forget-phase-1`  
**Pull request:** [#20 — feat(vault): connect the Forget lifecycle to Vault](https://github.com/raagassteven6-max/nodus/pull/20)  
**Status:** Draft PR; not merged; not deployed.

**Authored: GPT-6**  
**Co-review: Steven R. — owner approval required before merge and release.**

---

## 1. Objective

Connect the existing Forget backend workflow to the actual Vault UI. Nodus previously had no user-facing delete control. This phase adds an explicit, irreversible confirmation step, starts the existing durable Forget job, exposes progress, and provides the owner with a review queue for uncertain answers.

This phase is intentionally built against the current Vault and universal Chat. It does not depend on Workspace UI or Workspace membership.

## 2. Repository facts verified

At the base commit:

- `src/App.tsx` had no Forget action. The document page explicitly stated that safe deletion controls were not yet integrated.
- `workers/ai-api/src/index.mjs` had upload, ingest, conversation, and chat routes, but no Forget route.
- `src/lib/backend.ts` had no Forget client methods.
- Root SQL defines `begin_forget(p_document_id, p_owner)`, which tombstones the document, creates the redaction tasks, and creates or reuses the durable Forget job.
- Root SQL defines owner-checked `review_keep_answer` and `review_remove_answer` functions.
- `workers/forget-worker/src/index.ts` processes Forget jobs, evaluates answer overlap, performs required redaction work, deletes Storage objects through the Storage API, records the Storage purge, and finalizes the database deletion.
- `workers/forget-worker/wrangler.toml` declares a one-minute cron schedule (`* * * * *`).

These are repository facts, not proof that the same SQL contracts or Worker configuration are active in a live environment.

## 3. Implemented changes

### Authenticated API

Added:

- `POST /v1/documents/forget`
- `POST /v1/documents/forget-status`

The start route authenticates the bearer token first and passes the verified user ID to `begin_forget`. It does not trust an owner ID supplied by the browser. It then reads back the job using owner, job ID, and job type filters and returns the actual durable state.

The status route filters by the authenticated owner, requested document ID, and `job_type=forget`. It returns status, stage, timestamps, and whether Storage deletion has been recorded. It does not expose raw internal error details.

### Vault document page

- Replaced the old list-only document lookup with an owner-scoped single-document lookup that can still read tombstoned metadata.
- Added a deliberate confirmation step before starting permanent Forget.
- Explains the irreversible effect and the handling of derived answers.
- Shows quarantine state, durable job status, current stage, and Storage purge confirmation.
- Polls the status route while the job is active.
- Offers a retry action for permanent job failure; the existing SQL function revives failed/cancelled jobs according to its defined recovery behavior.

### Uncertain-answer review

Added a Vault review queue for `awaiting_review` redaction tasks.

- Reads only the columns granted to the authenticated browser by the existing schema and fetches the corresponding owner-visible answer text.
- Offers explicit **Keep answer** and **Remove answer** decisions.
- Requires a second confirmation before permanently removing an answer.
- Calls the existing owner-checked review RPCs; it does not write redaction task state directly.
- The queue does not display the source document name because the existing browser grant intentionally does not expose `redaction_tasks.document_id`.

## 4. Safety properties

- Owner identity is derived from the verified access token.
- Forget initiation is performed by the backend through `begin_forget`; the browser cannot tombstone or hard-delete a document directly.
- The existing Forget Worker remains responsible for Storage API deletion. No SQL deletion of Storage metadata or direct browser Storage deletion was introduced.
- A tombstoned document remains readable by its owner for progress display, while the existing retrieval and Storage policies are expected to make it unavailable for normal use.
- Review decisions use existing owner-checked database functions.
- No new database function or migration was added.
- No Workspace behavior was added or changed.

## 5. Validation and release gates

The PR adds three backend tests covering:

1. Authenticated Forget initiation and verified-owner propagation.
2. Owner/document/job-type filtering for status reads.
3. Non-disclosure of another owner's Forget job.

The final application-code commit (`1ca0a758fbff66dd6a0f66d2e869706d48021c84`) passed all CI gates:
- Backend tests: **40 passed, 0 failed**.
- Frontend typecheck, tests, and production build: **PASS**.
- Parser validation: **PASS**.
- Staging smoke-script syntax: **PASS**.
- Wrangler Worker bundle dry-run: **PASS**.
- Staging deployment job: **SKIPPED**.

A documentation-only commit subsequently added this report; it did not change application code. No deployment was performed.

**Live release gates remain mandatory:**

1. Verify the deployed database contains the compatible 001 core Forget schema, 002 message-context/lineage contract, and subsequent lease/worker support migrations required by the deployed Forget Worker.
2. Verify the separate `nodus-forget-worker` deployment is active and its cron is actually running.
3. Verify the deployed AI/API Worker has the new routes after merge/deploy.
4. Verify owner-scoped status reads and review RPC grants in the live environment.
5. Only then run a controlled destructive test against a disposable test document and inspect the resulting job, Storage objects, redaction outcomes, and review queue.

The repository SQL files are marked proposed/local-tested. This implementation did **not** access Nodus Supabase, execute SQL, apply migrations, inspect live secrets, deploy Workers, or test deletion against real user data. Those restrictions are intentional.

## 6. Rollback and irreversibility

- Before merge, close the PR or discard the branch; no runtime behavior changes.
- After deployment, application rollback can remove the UI/API integration, but cannot reverse a Forget job that has already started.
- A successfully completed Forget is intentionally irreversible. It must not be presented as recoverable through ordinary rollback.
- Failed jobs can be retried through the existing `begin_forget` recovery path where supported; a completed job is not a restoration mechanism.

## 7. Scope boundary

This PR connects the existing Forget engine to the current product surface. It does not implement Workspaces, Research Mode, RIL, restore, or a general-purpose job center. Those remain separate roadmap items.

---

**GPT-6 — Nodus implementation note.**