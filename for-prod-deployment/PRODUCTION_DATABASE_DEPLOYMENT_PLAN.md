# Nodus Production Database Deployment Plan

**Status:** Preparation plan only — production database changes have not been approved or executed.  
**Prepared:** 2026-12-17  
**Repository:** [raagassteven6-max/nodus](https://github.com/raagassteven6-max/nodus)  
**Document location:** `for-prod-deployment/PRODUCTION_DATABASE_DEPLOYMENT_PLAN.md`

## Purpose

Prepare a controlled promotion of the validated Nodus-Staging database schema to the clean Primary Nodus Supabase project. This document records the target state, prerequisites, safe execution sequence, verification checks, and approval gate.

This is a **schema/migration promotion**, not a copy of staging test data and not authorization to change production.

## Supabase environments

| Environment | Project | Project ref | Observed state |
|---|---|---|---|
| Primary / intended production | Nodus | `haiywaqbggxhxmlntelq` | Supabase dashboard Healthy; zero migration-history entries and zero public application tables at the latest inspection |
| Staging / validation | Nodus-Staging | `yhutkxwjcorhdoeuibof` | Populated validation environment; 13 migration-history entries and 19 application tables reported at latest inspection |

The staging environment was intentionally created to develop, apply SQL schema, test implementation, and isolate validation from Primary and other projects.

**Scope guard:** Only the two Nodus projects named above are in scope for this Nodus deployment plan. Do not select, inspect, or modify the separate Postloom project as part of this work.

## What staging validation established

Prior staging evidence reports successful live acceptance of a private DOCX upload and extraction, 24 extracted chunks, embedding of all 24 chunks through Google, owner-scoped retrieval, Gemini chat, persisted citations, and cleanup. The backend readiness evidence characterized the result as ready for frontend integration on Nodus-Staging.

This validation is meaningful but does not, by itself, prove that the current `main` branch migration files exactly match the live staging migration ledger, or that all production release gates have been met.

Remaining validation areas previously noted include live lease expiry/reclaim behavior, broader multi-user adversarial testing, and provider fault-injection/log review. Review current project evidence before declaring these resolved.

## Deployment principles

- **No production write until explicit approval.**
- Use the repository's checked-in migration files as the deployable source of schema changes.
- Confirm migration files on `main` match the schema validated in staging before promotion.
- Back up or capture a recoverable snapshot of Primary before applying migrations.
- Use a dry run and inspect the exact migration list before any apply step.
- Promote schema and required database objects only. Do not copy staging users, documents, chunks, embeddings, conversations, messages, or other test records.
- Keep production frontend and Worker configuration separate from staging configuration.
- Never expose service-role keys, provider credentials, or other secret values in logs, documentation, commits, or browser configuration.

## Controlled deployment sequence

### Phase 1 — Read-only inventory

1. Confirm the repository and intended deployment branch: `raagassteven6-max/nodus`, branch `main`.
2. Inventory the migration files currently checked into `main`; note filenames, order, and any gaps or duplicate numbering.
3. Compare the checked-in migration chain with the live Nodus-Staging migration history and validated schema. Resolve any mismatch before proceeding.
4. Confirm the Primary target by project name and ref: **Nodus / `haiywaqbggxhxmlntelq`**.
5. Read the Primary migration ledger and schema inventory without making changes.
6. Record the results and identify any prerequisites or blockers.

### Phase 2 — Recovery preparation

1. Confirm the available backup/snapshot method and recovery expectations for Primary.
2. Capture a backup or schema snapshot before migration execution.
3. Verify the backup/snapshot is available and document how it would be restored.
4. Confirm production secrets, environment bindings, and deployment targets are kept separate from staging; inspect secret names/configuration without revealing secret values.

**Gate:** Do not continue to migration apply if backup/recovery readiness is uncertain.

### Phase 3 — Dry run and review

1. Run the Supabase CLI migration inventory against Primary (for example, `supabase migration list --remote`) with the project link explicitly set to Primary.
2. Run a dry run of the intended migration push (for example, `supabase db push --dry-run --remote`).
3. Review the proposed migration list and SQL impact carefully.
4. Confirm it includes only the expected checked-in migrations and no seed data or unrelated changes.
5. Share the dry-run result for review and obtain explicit user approval before applying.

### Phase 4 — Apply approved migrations

1. Apply the reviewed migration set to Primary only after approval.
2. Capture the command result and migration history.
3. Stop immediately and investigate if an unexpected migration, error, or schema change appears. Do not improvise destructive repair steps in production.

### Phase 5 — Post-migration verification

Verify the expected production database objects and security posture, including as applicable:

- Tables, columns, constraints, and foreign keys
- Indexes and vector-search structures
- RLS enabled on owner-scoped application tables
- RLS policies and owner-isolation behavior
- API grants, column-level grants, and RPC/function permissions
- Triggers and background-worker lease/fencing structures
- Storage buckets and policies, if required by the migration set
- Migration ledger reflects the applied repository migrations
- No staging test records were copied into Primary

Use non-sensitive counts and schema metadata where possible; avoid reading private user document content unnecessarily.

### Phase 6 — Production configuration and acceptance

Only after database migration and verification are complete:

1. Confirm the production frontend points to Primary Nodus, not Nodus-Staging.
2. Confirm the production API Worker uses the intended Primary Supabase URL and production-only secrets; do not print secret values.
3. Confirm allowed origins and frontend/API deployment targets are production-specific.
4. Run a small, controlled acceptance test covering sign-in, private upload/ingestion, retrieval, AI response with citations, and Forget/deletion behavior.
5. Verify cleanup and owner isolation; monitor logs for errors or secret leakage.
6. Record the deployed migration version, verification outcome, and any follow-up issues.

## Stop conditions

Stop before applying changes if any of the following occur:

- Migration files on `main` do not match the staging-validated schema or ledger.
- The target project/ref cannot be positively confirmed as Primary Nodus.
- Backup/recovery readiness is missing or unclear.
- The dry run includes unexpected SQL, seed data, or unrelated operations.
- RLS, grants, owner isolation, or deletion behavior cannot be verified.
- Production secrets/configuration are mixed with staging.
- Any step requires an unreviewed destructive change.

## Current decision

**Next authorized action:** Perform a non-destructive migration inventory and dry run targeting Primary Nodus, then report the exact proposed migration set and blockers.

**Not yet authorized:** Applying migrations, copying staging data, changing production frontend/API configuration, or deploying production Workers.

This deployment plan should be completed and reviewed **before continuing implementation of the Nodus Written Content Save function**, so production database promotion remains a separately tracked, deliberate operation.
