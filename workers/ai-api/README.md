# Nodus AI/API Worker

This is a separate Cloudflare Worker. It does not modify or replace `nodus-forget-worker`.

## Responsibilities

- Authenticated API: `GET /health`, `POST /v1/conversations`, `POST /v1/chat`, `POST /v1/documents/ingest`.
- Server-side owner verification: user JWTs are verified through Supabase Auth; all privileged service-role reads and writes use the verified user ID in every document/conversation query.
- Private document ingestion: server-side file signature, MIME, archive and SHA-256 validation; PDF/DOCX/TXT/Markdown extraction; extracted text stored privately; chunking; Google embeddings (768 dimensions); keyword-only readiness when Google embeddings are unavailable.
- Durable staged processing through the existing `processing_jobs` table and lease-token RPCs. Stages are `extract`, `chunk`, `embed`, and `verify`; each stage is idempotently enqueued and claimed by a one-minute Cron trigger.
- Retrieval: owner-scoped semantic search via migration 007, with keyword retrieval as fallback. Citation lineage is stored in `message_sources`; conversational lineage is stored through `record_message_context`.
- Chat sends private document content to Google. Groq is skipped unless `GROQ_ZDR_CONFIRMED=true`. Paid OpenRouter is not eligible for private data; the router only permits it when the trusted server caller explicitly marks synthetic test data and `ALLOW_PAID=true`.

## Required Cloudflare Worker secrets

Set these on the **`nodus-ai-api`** Worker only:

- `SUPABASE_URL`
- `SUPABASE_ANON_KEY`
- `SUPABASE_SERVICE_ROLE_KEY` (prefer the current `sb_secret_...` key format)
- `GEMINI_API_KEY`

Optional:
- `GROQ_API_KEY` (not used unless `GROQ_ZDR_CONFIRMED=true`)
- `ALLOWED_ORIGINS` (comma-separated exact origins; no wildcard)
- `GROQ_ZDR_CONFIRMED` (non-secret variable; default false and only set after account-level Zero Data Retention has been independently confirmed)
- `ALLOW_PAID` (non-secret variable; default false; OpenRouter remains synthetic-only)

Do not put any of these on `nodus-forget-worker`. Do not put secrets in repository files or logs.

## Deployment

The GitHub workflow `.github/workflows/ai-api-backend.yml` tests and bundles this Worker. Its staging deploy job runs only outside pull requests and only when the `nodus-staging` GitHub environment contains:

- `CLOUDFLARE_API_TOKEN`
- `CLOUDFLARE_ACCOUNT_ID`
- `SUPABASE_URL`
- `SUPABASE_ANON_KEY`
- `SUPABASE_SERVICE_ROLE_KEY`
- `GEMINI_API_KEY`

The workflow deploys the Worker and writes secrets to that Worker; it never changes the Forget Worker. It does not deploy from pull-request events.

## API contract

### Create a conversation

`POST /v1/conversations`

Body: `{"workspaceId":null,"title":"Optional title"}`

Returns `{"conversationId":"uuid"}`.

### Send a chat turn

`POST /v1/chat`

Headers: `Authorization: Bearer <Supabase access token>`, `Idempotency-Key: <8–128 characters>`.

Body: `{"conversationId":"uuid","message":"Question","scope":"vault"}`.

Scopes: `vault`, `workspace`, `workspace_plus_vault`. Workspace scopes require `workspaceId`.

### Enqueue document ingestion

`POST /v1/documents/ingest`

Headers: `Authorization: Bearer <Supabase access token>`.

Body: `{"documentId":"uuid"}`. The original file must already exist in the private `vault` bucket at `<owner>/original/<document>.<extension>`.

## Known release gates

- Provider calls require the secrets above. Unit tests use mocked providers; live provider calls must be verified after staging secrets are provisioned.
- Cloudflare plan CPU limits and PDF/DOCX parser execution time must be exercised against representative large documents before production use.
- No MIME allowlist is configured on the Vault bucket by this change. Keep the bucket private and its MIME allowlist unset until deployed upload validation has passed adversarial staging tests.
- The frontend is intentionally not included in this backend work.
