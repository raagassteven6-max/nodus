# Written Content Save — Release and Recovery Notes

Status: PR #67 review artifact. This document does not authorize a migration, merge, or deployment.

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

Before migration: no database rollback is needed; revert or disable the application change.

After migration but before user saves: if needed, disable the UI/API and retain the empty table; a separately reviewed rollback migration may drop it only after catalog verification and explicit operator approval.

After users have saved content: rollback the application/UI/API only. **Do not drop the table or delete saved rows as a rollback step.** Keep migration 014 applied, preserve data, and deploy a forward-compatible repair. Restore/PITR is for database-level incidents, not routine application rollback.

## Release sequence

1. Review PR #67 and the complete ordered migration history against the target schema.
2. Validate 014 in a disposable isolated database/schema clone, including RLS/grants and two-owner isolation.
3. Confirm production backup/PITR and restore procedure before any production migration.
4. Apply migration 014 manually as a single transaction, record successful application, and verify catalog-only table/index/policy/grant metadata.
5. Deploy the Worker/frontend only after the migration is confirmed, using the existing controlled release workflow; no migration is run by deploy automation.
6. Smoke-test save/list/detail with non-production test accounts and verify owner isolation, source association rejection, and Markdown round-trip.
7. Keep PR unmerged and deployment untriggered until user approval.

## Automated validation coverage

Worker tests cover owner-authenticated insert, authoritative Workspace/document/chunk/membership snapshots, rejection of a chunk/document mismatch before insert, authenticated owner-filtered retrieval, invalid Workspace rejection, and a 100 KB draft through the dedicated request limit. CI still needs to run against the final branch head.
