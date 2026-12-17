# Written Content Save — Release and Recovery Notes

**Current status (2026-12-18):** PR [#67](https://github.com/raagassteven6-max/nodus/pull/67) was merged into `main` at `25405b07075d563f139dd551f52dfd2eec4c69fd`. The frontend build/deploy and AI API Worker staging deployment workflows for that merge completed successfully. This confirms repository CI and the workflow's configured deployments; it does **not** prove migration 014 has been applied to any database or certify production schema/backup readiness. No production migration is authorized by this document.

See [Written Content Save Technical Architecture](docs/WRITTEN_CONTENT_SAVE_TECHNICAL.md) for the current feature implementation and API/schema details.

## Schema dependency and runner contract

Migration 014 is an ordered, one-time PostgreSQL migration. It requires the core objects from migrations 001–013 and Supabase Auth (`auth.users`, `auth.uid()`). It follows the existing repository convention of explicit `BEGIN`/`COMMIT` blocks. Run the complete file as one transaction in the ordered migration process; do not split it into separate statements/transactions and do not apply migrations automatically from a frontend or Worker deployment workflow. Mark version 014 applied only after the transaction commits successfully.

The migration checks dependencies and fails fast if `public.saved_written_content` already exists. A duplicate-run failure is intentional: compare the migration ledger and catalog instead of using `IF NOT EXISTS` to hide drift. The migration creates a new table and its owner/saved-time index; it does not backfill or alter existing application tables.

## Authorization

The Worker authenticates the user Bearer JWT and uses that same JWT for Workspace, document, chunk, membership, and saved-content REST calls. It never uses the service-role token for saved-content persistence or reads. The table grants authenticated SELECT/INSERT only, denies anon and service_role, and RLS constrains SELECT and INSERT to `auth.uid()`. No UPDATE/DELETE API or policy is introduced by this feature.

## Source lineage contract

A submitted citation must include valid document and chunk UUIDs and a unique positive citation number. The Worker re-queries owner-scoped ready/non-deleted documents, owner-scoped chunks, and the selected Workspace's document membership. It rejects mismatched document/chunk/Workspace references. Stored title, filename, page range, and heading are read from those server-side records, not trusted from client snapshots. Saved records retain source snapshots without FK dependencies on Workspace/document/chunk lifecycle.

## Request sizing

Normal API JSON requests remain capped at 64 KiB. The Save endpoint uses a dedicated streaming 1 MiB request cap (before JSON parsing) and still caps content at 500,000 characters. This permits practical long-form drafts while bounding memory and request handling. Oversized declared or chunked bodies return 413 and are cancelled before database access.

## Retention and deletion

Deleting a Workspace or forgetting/removing source documents does not delete saved writing: Workspace and source identifiers are snapshots without foreign keys. Deleting the Auth user intentionally cascades and permanently deletes that owner's saved content. This is the documented account lifecycle retention boundary. No user-facing saved-record deletion feature is currently provided.

## Rollback / recovery

Before migration: no database rollback is needed; disable or revert the application change if necessary.

After migration but before user saves: if needed, disable the UI/API and retain the empty table; a separately reviewed rollback migration may drop it only after catalog verification and explicit operator approval.

After users have saved content: rollback the application/UI/API only. **Do not drop the table or delete saved rows as a rollback step.** Keep migration 014 applied, preserve data, and deploy a forward-compatible repair. Restore/PITR is for database-level incidents, not routine application rollback.

## Deployment and migration sequence

1. PR #67 is merged; review the merged code and [technical architecture doc](docs/WRITTEN_CONTENT_SAVE_TECHNICAL.md) as the implementation reference.
2. The merge-triggered GitHub Actions Frontend CI, frontend build/deploy, AI API validation, and AI API validation tests completed successfully at commit `25405b07075d563f139dd551f52dfd2eec4c69fd`. The frontend deployment workflow reports successful Cloudflare deployment and response verification. The AI API workflow reports successful deployment to the configured `Nodus-Staging` environment. These workflow results do not establish production DB migration state.
3. Before applying 014 to a populated target, compare the complete migration ledger and actual target catalog with migration assumptions using read-only inspection.
4. Validate 014 in a disposable isolated database/schema clone, including RLS/grants and two-owner isolation.
5. Confirm production backup/PITR retention and a recovery/restore procedure before any production migration.
6. Apply migration 014 manually as a single transaction only after explicit operator approval. Record version 014 only after commit succeeds.
7. Verify table/index/policy/grant metadata with catalog-only queries; avoid scanning production user rows.
8. Deploy the Worker/frontend to the intended environment only after schema readiness is confirmed. Do not run migration from frontend or Worker deploy automation.
9. Smoke-test save/list/detail with non-production test accounts and verify owner isolation, source association rejection, and Markdown round-trip.
10. Keep production migration/deployment under explicit user/operator review. PR merge and a successful staging deployment do not constitute approval to alter the populated production database.

## Verified merge workflow runs

- Frontend CI: [run 50116177522](https://github.com/raagassteven6-max/nodus/actions/runs/50116177522) — success.
- AI API validation tests: [run 50116178176](https://github.com/raagassteven6-max/nodus/actions/runs/50116178176) — success.
- Nodus AI API validation and Nodus-Staging Worker deploy: [run 50116177577](https://github.com/raagassteven6-max/nodus/actions/runs/50116177577) — success.
- Nodus frontend build and Cloudflare deploy: [run 50116177553](https://github.com/raagassteven6-max/nodus/actions/runs/50116177553) — success, including deploy and response verification steps.

## Automated validation coverage

Worker tests cover owner-authenticated insert, authoritative Workspace/document/chunk/membership snapshots, rejection of a chunk/document mismatch before insert, authenticated owner-filtered retrieval, invalid Workspace rejection, and a 100 KB draft through the dedicated request limit. Migration safety contract tests inspect migration prerequisites and release safeguards.

CI validates repository code and test contracts. It does not apply migration 014 or certify the production database schema, backup status, or restore readiness.
