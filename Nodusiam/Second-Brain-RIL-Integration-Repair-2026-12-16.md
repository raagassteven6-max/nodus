# Second Brain RIL integration repair — 16 December 2026

## Verified repository findings

Main was inspected at `cd3b4ca85cc9e0a3963348ccf34578b0d54064ce`, after PR #32 was merged. The Worker already contains the bounded coordinator in `workers/ai-api/src/ril-extraction.mjs`: 30 chunks / 48,000 source characters per model call, up to 12 calls, 360 chunks / 576,000 source characters globally, with aggregate candidate/evidence/output ceilings and one final persistence RPC. PR #32's CI evidence is recorded in the merged PR description.

The Second Brain source picker still described 30 chunks / 48,000 characters as a combined selection limit. That was stale UI guidance: it contradicted the merged coordinator and led the user to believe that selecting fewer documents was the normal solution. The limits are per model call; larger selections are split automatically, subject to the global ceiling.

Knowledge Review loads RIL records directly through the authenticated Supabase client. Its queries cover `ril_entities`, `ril_claims`, `ril_relationships`, `ril_evidence`, and `ril_reviews`, then fetch document/chunk metadata. This is separate from the Worker extraction endpoint. The screenshot's generic readiness state is consistent with a missing PostgREST table/RPC, but the screenshot alone cannot identify the exact object. This repository-only run did not access Supabase (and did not inspect production or staging), so no live schema/deployment root cause is asserted.

## Changes in this PR

- Correct the Second Brain copy: up to five selected documents; per-call limits; global multi-batch limits.
- Make frontend RIL error guidance distinguish PostgREST missing-function (PGRST202), missing-table/view (PGRST205), permission denial (42501), and opaque HTTP 404. An opaque 404 is no longer described as proof that a RIL table or function is missing.
- Explain that the batch budget error can indicate an outdated Worker or a single oversized chunk, rather than recommending that the user reduce an otherwise valid long document.
- Add regression tests for the four error classes and retain unrelated-error pass-through.

## Deployment and verification boundary

PR #32 established isolated PostgreSQL 16 + pgvector validation of migrations 001–013, including lease renewal and stale-token/expiry/role denial cases. That validates the repository SQL in a disposable CI database only; it does not prove that the connected Supabase project has those migrations applied or that PostgREST has refreshed its schema cache.

Required owner-controlled release sequence after review:
1. Confirm the intended Supabase project and compare its migration ledger with migrations 001–013; do not blindly replay migrations.
2. Verify all five RIL tables, their RLS policies, required RPC signatures and EXECUTE grants, especially `begin_ril_extraction`, `persist_ril_extraction`, `renew_ril_extraction_lease`, and `review_ril_records`.
3. Verify the deployed Worker contains the PR #32 batch coordinator and matching RPC contract.
4. Only after review and explicit deployment authorization, apply any reviewed migration reconciliation and deploy the matching Worker; refresh PostgREST schema cache as appropriate.
5. Re-test one short document and one document exceeding 30 chunks / 48,000 characters, then Knowledge Review load, approval, refresh and history.

No database was queried or changed, no migration was applied, no Worker was deployed, no secrets/configuration were changed, no document was reprocessed, and no PDF.js/OCR or Forget job was touched.


## Verification update — PR #33

Frontend GitHub Actions run **49649021965** completed successfully: `npm install --no-audit --no-fund`, `npm run typecheck`, `npm test` (3 test files, 13 tests passed), and `npm run build`. The production build succeeded; Vite emitted its existing advisory that the main JS chunk is slightly above 500 kB. Job log: https://github.com/raagassteven6-max/nodus/actions/runs/49649021965/jobs/152916358505

The multi-batch coordinator regressions remain covered by the merged PR #32 AI API validation run **49641504656** (67 tests passed) and the isolated PostgreSQL 16 + pgvector migration/lease suite **49641504739** (migrations 001–013 and lease-fencing assertions passed). These are inherited verified results, not new runs caused by PR #33. PR #33 changes no Worker or SQL code.
