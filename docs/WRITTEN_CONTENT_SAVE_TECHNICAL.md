# Written Content Save — Technical Architecture and Implementation

**Last updated:** 2026-12-18  
**Implementation reference:** PR [#67](https://github.com/raagassteven6-max/nodus/pull/67), merged commit `25405b07075d563f139dd551f52dfd2eec4c69fd`  
**Feature migration:** `014_saved_written_content.sql`  
**Status:** Describes the implementation currently present on `main`. This document is technical reference, not authorization to apply a database migration or deploy.

## 1. Purpose and scope

Written Content is a Lab workflow that generates a long-form draft grounded in material stored in a user's Nodus Vault and selected Workspace. Generation produces an editable, unsaved draft in the browser. Persistence is deliberately a separate, explicit user action: **Save Content**. Saved records can later be browsed and opened from the Saved Content views.

The feature stores the complete text and a source-lineage snapshot, plus generation metadata. Saved writing is an independent artifact: removing a Workspace or forgetting a source document does not cascade-delete the saved writing or its citation snapshots.

The implementation is single-user-per-account with multi-tenant owner isolation. This feature does not introduce sharing, collaboration, draft autosave, record editing, saved-record deletion, scheduled publishing, or automatic migration/deployment.

## 2. Component architecture

### Browser application

- React 19, TypeScript, Vite frontend.
- Main route composition is in `src/App.tsx`.
- Written Content UI: `/lab/written-content`.
- Saved Content index: `/lab/saved-content`.
- Saved Content detail: `/lab/saved-content/:id`.
- API client and feature contracts: `src/lib/backend.ts`.
- The browser obtains the Supabase Auth session and sends its access token as a Bearer token to the AI/API Worker.
- The draft is held in frontend state until the user chooses Save. The UI renders Markdown, supports copying, accepts a user-entered title, and displays generation warnings and the cited source trail.
- Saved index/detail pages call the Worker and display persisted summaries or complete saved content with source snapshots.

### Cloudflare Worker API

Implementation: `workers/ai-api/src/index.mjs`.

The Worker is the authenticated API boundary for generation and persistence. It validates request shape, verifies Workspace/document/chunk ownership and association, performs retrieval and model routing, and uses Supabase REST/Auth endpoints for data operations.

The Worker has:
- Bearer-token authentication via Supabase Auth `/auth/v1/user`.
- Origin allow-list handling via `ALLOWED_ORIGINS`.
- User-JWT database access for Workspace/source/saved-content operations.
- Shared JSON response handling with `Cache-Control: no-store`.
- A default 64 KiB streaming JSON request limit, with a dedicated 1 MiB cap for Save Written Content.

### Supabase

Supabase provides:
- Auth identity and JWT validation.
- Postgres schema, REST/PostgREST access, row-level security, and database constraints.
- Existing Vault, document, chunk, Workspace, and Workspace membership records used as retrieval and citation evidence.

The feature adds only the `public.saved_written_content` table through migration 014. It does not modify existing Vault, Workspace, document, chunk, conversation, or RIL records.

### Model routing

Generation uses the existing `model_route/ai-router.mjs` routing layer, not a feature-specific direct model SDK. Provider/model/cost metadata returned by generation is carried into the draft and stored when available. Model selection and Groq account-key selection are validated by the Worker; provider credentials remain server-side environment secrets.

## 3. End-to-end lifecycle

### A. Generate (no persistence)

1. User opens Lab → Written Content and chooses a Workspace, content type, writing instruction, and model.
2. Browser posts a generation request to `POST /v1/written-content` with the authenticated session token.
3. Worker validates Workspace UUID and ownership, content type, instruction length, model ID, and provider-specific account selection.
4. Worker builds a bounded retrieval plan: the user's instruction plus two complementary evidence queries for key facts and limitations/counterpoints.
5. The existing retrieval path searches eligible Workspace evidence, merges rankings with reciprocal-rank fusion (RRF), deduplicates and selects a bounded source context.
6. The existing AI router generates the requested writing using retrieved evidence and citation instructions.
7. Worker validates citation references against the selected evidence, removes invalid citations, assesses possible incomplete output, and returns the draft, sources, provider/model, prompt version, retrieval diagnostics, and warnings.
8. Browser displays the draft and source trail. This stage does **not** insert a saved-content row.

Generation response fields include `status`, `draft`, `partial`, `sources[]`, `provider`, `model`, `costClass`, `workspaceId`, `contentType`, `promptVersion`, `retrieval`, and `warnings`.

The prompt version currently used is `written-content-v1`. Warnings can include no Workspace evidence, invalid citations removed, provider output limit reached, and draft may be incomplete. Users should review and refine the draft before saving or using it externally.

### B. Save (explicit persistence)

1. User supplies a title and presses Save Content.
2. Browser posts the draft, Workspace ID, content type, citation source references, and provider/model/prompt metadata to `POST /v1/written-content/save`.
3. Worker reads the request with a streaming 1 MiB cap before JSON parsing/database access. The ordinary API body cap remains 64 KiB.
4. Worker validates the Workspace exists and belongs to the authenticated owner.
5. Each citation must contain a valid document UUID, chunk UUID, and unique positive citation number (up to 100 citations).
6. Worker queries owner-scoped documents that are ready/ready-keyword-only and not deleted, owner-scoped chunks belonging to the submitted document IDs, and the selected Workspace's owner-scoped document memberships.
7. Any missing document/chunk, mismatched chunk-document pair, or document outside the selected Workspace causes rejection before insert.
8. Source snapshots are constructed from authoritative DB values: document title/filename and chunk ID/page range/heading. Client-provided display metadata is not trusted.
9. Worker inserts one row using the authenticated user's JWT and returns the saved record.
10. UI displays the generated content ID as save confirmation.

Save limits: title 1–300 characters; content non-empty and at most 500,000 characters; at most 100 source citations; request payload at most 1 MiB. Content is stored as Markdown.

## 4. API contracts

All feature endpoints require a valid Bearer access token. The Worker validates the token with Supabase Auth before dispatching authenticated routes.

| Method | Path | Purpose |
|---|---|---|
| POST | `/v1/written-content` | Generate an unsaved Workspace-grounded draft |
| POST | `/v1/written-content/save` | Persist a user-reviewed draft |
| GET | `/v1/written-content/saved` | List up to 100 saved items for the owner, newest first |
| GET | `/v1/written-content/saved/:id` | Fetch one saved item and full content for the owner |

List response returns `items[]` summary fields: internal ID, public content ID, title, content type, Workspace-name snapshot, saved timestamp, provider and model.

Detail response returns `saved` including full content, format, content type, Workspace-name snapshot, source snapshots, timestamp, provider/model and prompt version.

Common validation/API errors include authentication required/invalid token, method not allowed, route not found, invalid Workspace, invalid title/content/content type, invalid source references, source reference mismatch, invalid saved record ID, saved record not found, oversized request (413), and insert failure (503). The API does not reveal a record belonging to another user; owner-filtered lookup returns not found.

## 5. Database schema — migration 014

Table: `public.saved_written_content`.

| Column | Purpose |
|---|---|
| `id` | UUID primary key, generated by Postgres |
| `content_id` | Human-readable unique owner-scoped ID, default `WC-` plus uppercase UUID fragment |
| `owner_id` | Auth user UUID; defaults to `auth.uid()`; FK to `auth.users(id)` with cascade delete |
| `title` | Required 1–300 character title |
| `content` | Complete non-empty generated writing |
| `content_format` | `markdown` or `plain_text`; current Worker saves Markdown |
| `content_type` | Article, Blog Post, Academic Writing, Report, Journalism / News, or Custom Content |
| `workspace_id` | Workspace UUID snapshot/reference, intentionally no Workspace FK |
| `workspace_name_snapshot` | Name at save time |
| `source_snapshots` | JSON array of authoritative citation metadata; defaults to empty array |
| `provider`, `model`, `prompt_version` | Optional generation provenance |
| `saved_at` | Timestamp, defaults to database time |

Constraints/indexes:
- Primary key on `id`.
- Owner-scoped unique `(content_id, owner_id)`.
- Index on `(owner_id, saved_at DESC)`.
- JSON type check ensures `source_snapshots` is an array.
- Content format/type and title/content checks constrain stored values.

No foreign keys to Workspace, documents, or chunks are intentional. The saved item preserves its original lineage as a snapshot, even if those current-source records later change or disappear.

## 6. Authorization and data isolation

Migration 014 enables RLS and defines owner-only SELECT and INSERT policies using `auth.uid()`.

Table privileges:
- `anon`: revoked.
- `authenticated`: SELECT and INSERT only.
- `service_role`: revoked for this table by migration 014.
- No UPDATE or DELETE grants/policies are introduced.

The Worker authenticates the request, then uses the user's JWT for saved-content insertion and reads. The Worker also filters by `owner_id`; RLS remains the database enforcement layer. The owner ID supplied in the insert is derived from the verified Auth user, not accepted from the client.

The existing Worker still uses service-role access for other established backend operations such as storage and asynchronous ingestion. This feature's saved-content reads and writes are explicitly user-JWT scoped and must not be changed to service-role persistence without a separate security review.

## 7. Retention, deletion and lifecycle

- **Workspace deletion:** saved records survive; Workspace name is retained as a snapshot.
- **Document Forget/source deletion:** saved content and stored citation snapshots survive; no source FK cascade exists.
- **Workspace membership removal:** saved item remains; its snapshot records the source trail at save time.
- **Auth user deletion:** the owner FK cascades and deletes that user's saved content. Account deletion is the retention boundary.
- **Saved-item editing/deletion:** no feature API or RLS policy currently supports it.
- **Generation without Save:** remains transient frontend state; no database row is created.

Snapshots preserve provenance metadata, not the original source file or a guarantee that the source remains available or unchanged. Citation IDs and page/heading values describe the source state verified at save time.

## 8. Migration and release safety

Migration 014 is an ordered one-time artifact. It checks for core tables (`workspaces`, `documents`, `chunks`, `workspace_documents`) and Supabase Auth objects (`auth.users`, `auth.uid()`), then fails if the target table already exists. It follows the explicit transaction convention in migrations 001–013. Run the entire migration as one transaction and record it applied only after commit succeeds. Do not run it from frontend or Worker deployment automation.

Migration 014 creates a new table/index/policies/grants and does not backfill existing data. Duplicate-run failure is intentional; inspect the migration ledger and catalog instead of masking drift with `IF NOT EXISTS`.

Rollback/recovery:
- Before migration: revert or disable the application code.
- After migration but before any saved data: retain the table by default; dropping it requires separate explicit approval and catalog verification.
- After users save content: application rollback must preserve the table and all saved rows. Disable UI/API and ship a forward fix; do not drop the table or delete records as routine rollback.
- PITR/restore is for database incidents, not routine app rollback.

Release sequence and operational checks are maintained in [WRITTEN_CONTENT_SAVE_RELEASE.md](../WRITTEN_CONTENT_SAVE_RELEASE.md). Before applying 014 to any populated target, verify target schema/migration ledger, validate in an isolated schema clone, confirm backup/PITR and recovery, and run owner-isolation smoke tests with non-production accounts. Production schema and recovery posture must be independently verified; lab validation is not production certification.

## 9. Tests and CI

Worker feature tests are in `workers/ai-api/src/index.test.mjs`. They cover authenticated save/read flow, Workspace validation, authoritative source snapshots, document/chunk mismatch rejection before insert, owner filtering, and a draft exceeding the normal 64 KiB request size while remaining below the dedicated save cap. Migration safety contract tests inspect migration prerequisites and release safeguards.

Relevant workflows:
- `.github/workflows/ai-api-backend.yml`: Worker tests and bundle dry-run; migration 014 and release doc are included in path filters.
- `.github/workflows/ai-api-validation-tests.yml`: parser/extraction validation suite.
- Frontend CI: typecheck, tests and production build.

CI validates repository code and test contracts. It does not apply migration 014 or certify the production database schema, backup status, Worker environment, or live API configuration.

## 10. Source of truth and related files

Implementation is authoritative; update this document when behavior changes.

- Frontend routes and UI: `src/App.tsx`
- Frontend API/types: `src/lib/backend.ts`
- Worker route dispatch, auth, generation, save/list/detail: `workers/ai-api/src/index.mjs`
- Model routing: `model_route/ai-router.mjs`
- Schema: `014_saved_written_content.sql`
- Release/migration/recovery guidance: `WRITTEN_CONTENT_SAVE_RELEASE.md`
- Core schema and RLS: `001_core_schema.sql`
- Workspace/document/chunk membership and RIL constraints: migrations `007`–`013` as applicable
- Feature tests: `workers/ai-api/src/index.test.mjs`
