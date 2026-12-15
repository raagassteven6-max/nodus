# Nodus Phase 0 — Chat History Safety Implementation Report

**Project:** Nodus  
**Repository:** `raagassteven6-max/nodus`  
**Date:** 15 December 2026  
**Phase:** 0 — Safe shared foundation  
**Status:** Code and automated CI checks pass; PR remains draft and unmerged  
**Branch:** `fix/chat-history-quarantine-phase-0`  
**Pull request:** [#19 — Enforce redaction-safe history before generation](https://github.com/raagassteven6-max/nodus/pull/19)

**Authored: Steven R.**  
**Co-author: GPT-6 — Author reviewed.**

---

## 1. Scope

This phase addresses the existing universal Chat history/redaction mismatch. It does not implement Workspace, Forget UI, RIL, or Research Mode.

No Supabase project was accessed. No migration was applied. No Worker or frontend was deployed.

## 2. Confirmed prior behavior

The previous Worker implementation selected up to 20 completed, unredacted messages directly from the `messages` REST endpoint. That did not exclude assistant answers with a related redaction task in `pending` or `awaiting_review`.

The existing database helper `select_history(p_message, p_limit)` already defines the intended policy: select completed user/assistant exchanges and skip exchanges whose assistant answer is awaiting redaction or owner review.

The Forget repair contract also requires the assistant answer row to exist and `record_message_context` to record the exact prompt-history IDs before model generation. This lets Forget serialize context recording against its evaluation path and preserve answer-on-answer lineage.

Historical repository staging evidence reports that `select_history` and `record_message_context` exist in the staging database. That evidence was not rechecked live during this phase because Nodus Supabase access is not authorized.

## 3. Changes made

### Worker: `workers/ai-api/src/index.mjs`

1. Removed the direct recent-message REST history query.
2. Calls `select_history` with the current user-message ID.
3. Fetches only the returned message IDs, reapplying owner, conversation, completed-status, and unredacted filters.
4. Reconstructs the exact helper order because PostgREST `IN` queries do not guarantee ordering.
5. Fails closed if the helper is unavailable, returns malformed data, or a selected message disappears before content retrieval. There is no unsafe direct-query fallback.
6. Reserves the assistant message row in `processing` state before generation.
7. Calls `record_message_context` with the exact selected history IDs before retrieval/model generation.
8. Completes the reserved assistant row only after generation and source-lineage persistence succeed.
9. Marks the reserved assistant row and current user message failed when a safety gate or provider operation fails.

### Tests: `workers/ai-api/src/index.test.mjs`

Added a regression test proving that:
- The database helper's selected IDs are authoritative.
- Helper positions, not REST return order, determine prompt order.
- Only selected history is passed to the model.
- Prompt lineage is recorded before model generation.

Updated the provider-failure and citation-lineage fixtures for the new call order.

## 4. Behavior change

The old direct query allowed up to 20 recent messages. The helper uses the conversation's `history_exchanges` setting, whose database default is 2 exchanges. This is intentional: the existing schema contract makes history length configurable per conversation and the helper returns complete exchanges, not an arbitrary message tail.

Universal Chat remains universal. This change does not attach conversations to Workspaces or alter retrieval scope.

## 5. Verification

GitHub Actions on the final PR head `92ec22e71580815b631fea98f758d1e0a9693c1b`:

| Check | Result |
|---|---|
| AI API backend `npm test` | **37 passed, 0 failed** |
| Worker Wrangler dry-run bundle validation | **PASS** |
| Staging smoke-script syntax check | **PASS** |
| Separate parser validation workflow | **PASS** |
| Staging deployment job | **Skipped** — pull-request event |

The first CI attempt exposed a missing test mock for the new context RPC. The fixture was corrected, and the subsequent complete backend workflow passed.

## 6. Outstanding release gate

The PR intentionally remains draft and unmerged.

Before a release:
1. Confirm through an explicitly authorized read-only check that the target database exposes `select_history` and `record_message_context` to the Worker service role.
2. Verify the deployed Worker and database contract are compatible.
3. Merge only after owner review.
4. Deploy only after explicit release authorization.
5. Test a quarantined pending-redaction exchange, an awaiting-review exchange, a clean exchange, an empty-history first message, and retry behavior against an authorized test environment.

The code fails closed with a temporary backend error if `select_history` is unavailable. It does not silently fall back to the previous unsafe query.

## 7. Change boundary

- Application code changed only on the feature branch.
- No changes to `main`.
- No schema or migration changes.
- No Nodus Supabase access or mutation.
- No Cloudflare configuration, secret, or deployment change.
- No frontend change.
- No Workspace or deletion feature was represented as implemented.

---

**Phase 0 implementation status:** automated repository checks pass. The change is ready for owner review, not yet released. Live database compatibility and deployed behavior remain explicit release gates.
