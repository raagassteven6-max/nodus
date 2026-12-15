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


## Live read-only verification update — 16 December 2026

The user authorized read-only inspection of the connected Nodus-Staging project only. Supabase returned project yhutkxwjcorhdoeuibof (region ap-northeast-1, ACTIVE_HEALTHY, PostgreSQL 17.12). A read-only list_tables inspection of the public schema returned the existing core tables (documents, chunks, workspaces, etc.) but none of the five required RIL tables: ril_entities, ril_claims, ril_relationships, ril_evidence, or ril_reviews. This is direct staging evidence of a missing RIL foundation schema, not merely a frontend cache symptom. No rows were read or changed.

The ordered repository migration 012_ril_foundation.sql creates those five tables and the RIL RPC contract; 013_ril_extraction_lease_renewal.sql adds renew_ril_extraction_lease. Both files explicitly state they are repository artifacts and not applied to live databases. Migration 012 grants authenticated SELECT on the five RIL tables (with owner RLS policies) and authenticated EXECUTE on review_ril_records(jsonb); extraction lifecycle RPCs are service-role-only. The Worker source has both POST /v1/ril/extract and POST /v1/ril/review routes. The extraction route first calls begin_ril_extraction, so a missing foundation migration causes a Supabase REST/RPC 404 even when the Worker route itself exists.

The screenshot's extraction 404 is therefore consistent with the staging project's absent migration 012 (the first RIL RPC call cannot resolve); the Knowledge Review PGRST205 state is directly consistent with the five absent tables. The actual HTTP response body and deployed Worker bundle were not read from the user's browser/runtime, so this does not prove which exact remote URL produced the screenshot's 404 or certify the deployed Worker version. It does establish the connected staging schema gap.

### Diagnostic hardening in this follow-up PR

- Worker RIL RPC calls now translate a 404 for the known RIL lifecycle RPCs into ril_rpc_missing, distinct from route_not_found (the latter means the deployed Worker itself does not implement the requested path).
- Frontend messages now distinguish a missing RIL database RPC, a missing Worker route, and a generic Supabase REST 404.
- Added regression coverage for the Worker route reaching an absent begin_ril_extraction RPC and returning the explicit database-contract error, plus frontend classification tests.

### Verified staging release prerequisites (owner-controlled)

1. Review migration 012 and 013 against the connected staging migration ledger; do not blindly replay or apply them based only on table absence.
2. If the ledger confirms they are unapplied, the owner must authorize applying 012 then 013 to Nodus-Staging only. This automation did not apply either migration.
3. Refresh/reload the PostgREST schema cache after the migration, and verify the five RIL tables and review_ril_records(jsonb) are exposed with the intended authenticated grants/RLS.
4. Deploy the repository-matched AI API Worker only after separate owner authorization; the current repository route contract includes both RIL endpoints. This automation did not deploy or probe the deployed Worker.
5. Re-test Knowledge Review loading and one short extraction; then test a selection exceeding 30 chunks / 48,000 source characters. No document reprocessing was initiated.

Production was not accessed. Staging was inspected read-only only. No secrets/configuration, database rows, migrations, Worker deployments, Forget jobs, OCR/PDF.js code or Neon databases were changed.


### Follow-up PR #34 CI evidence

Branch commit under test: 202882eabfab87f4c02681711a604bd4c8065daf.

- Frontend CI run 49654422506: npm install, npm run typecheck, npm test (3 test files / 14 tests passed), and npm run build all passed. The Vite build retains the existing 500 kB advisory (main JS bundle 504.86 kB). Job log: https://github.com/raagassteven6-max/nodus/actions/runs/49654422506/jobs/152935722338
- AI API backend run 49654422422: npm test passed (68 tests, 0 failures); staging smoke script syntax passed; Wrangler deploy --dry-run bundle validation passed without deploying. Job log: https://github.com/raagassteven6-max/nodus/actions/runs/49654422422/jobs/152935721319
- Parser validation run 49654422238: 12 tests passed, 0 failures. Job log: https://github.com/raagassteven6-max/nodus/actions/runs/49654422238/jobs/152935719241
- Supabase Preview was skipped by workflow policy. No live preview, database mutation, or deployment occurred.
- The isolated PostgreSQL 16 + pgvector migration validation remains the previously completed PR #32 run 49641504739; this follow-up adds no SQL migration and does not claim a new database-suite execution.

These checks validate the changed code and mocked missing-RPC behavior. They do not make the staging RIL schema available; migrations 012–013 and owner-controlled deployment remain prerequisites.
