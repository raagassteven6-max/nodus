# Nodus AI/API Worker

This is a dedicated Cloudflare Worker, separate from nodus-forget-worker. It must never share the Forget Worker's deployment or AI/provider credentials.

## Responsibilities

- Authenticated API: GET /health, POST /v1/conversations, POST /v1/chat, POST /v1/documents/ingest, POST /v1/research, POST /v1/written-content.
- User identity is verified through Supabase Auth. Privileged database access is scoped by the verified owner ID and workspace.
- JSON request bodies are read as streams and capped at 64 KiB. The private Vault upload limit remains 25 MiB.
- Supported ingestion: PDF, DOCX, TXT and Markdown. DOCX ZIP structure, local/central header agreement, path safety, expansion size/ratio, decompressed size and CRC32 are checked before extraction.
- Extracted text is stored under content-addressed object keys. Database pointers and subsequent chunks/embeddings/status/next-job writes are protected by atomic claim-token and live-lease RPCs.
- Queue stages: extract, chunk, embed, verify. Cron drains up to four jobs per invocation. Google batch embeddings process 32 chunks per request, fixed 768 dimensions.
- Embedding coverage verification paginates and checks every chunk. If Google embeddings are unavailable, the document becomes keyword-only and retrieval falls back to owner-scoped keyword search.
- Chat uses conflict-safe idempotency, terminal failure recovery, source citation lineage and message-context lineage. Assistant messages complete only after lineage persistence.

## Staging migrations

Applied only to Nodus-Staging:
- 008_ai_api_job_fenced_writes
- 009_ai_api_embedding_batch_write
- 010_content_addressed_extraction_objects

The fenced RPCs are SECURITY INVOKER and executable by service_role only. The Vault bucket remains private with its MIME allowlist unset until deployed upload validation passes adversarial tests.

## Required runtime bindings on nodus-ai-api only

- SUPABASE_URL (pinned to the Nodus-Staging project URL by the workflow)
- SUPABASE_ANON_KEY (the Nodus-Staging publishable key, pinned by the workflow)
- SUPABASE_SERVICE_ROLE_KEY
- GEMINI_API_KEY

The nodus-staging GitHub Actions environment must provide these three secrets:
- CLOUDFLARE_API_TOKEN
- SUPABASE_SERVICE_ROLE_KEY
- GEMINI_API_KEY

The Cloudflare account ID is pinned in the workflow; no account-ID secret is required.

Optional gates:
- GROQ_API_KEY must remain absent/disabled until account-level ZDR is independently confirmed.
- OPENROUTER_API_KEY must remain absent/disabled for private data; synthetic-only if explicitly approved.
- GROQ_ZDR_CONFIRMED defaults false; ALLOW_PAID defaults false.
- ALLOWED_ORIGINS may be set to comma-separated exact origins; never use a wildcard.

Do not add AI credentials to nodus-forget-worker. The AI/API Worker is not considered deployed until Wrangler reports a successful deployment and a live endpoint is tested.

## API contract

### Create a conversation

POST /v1/conversations

Body: {"workspaceId":null,"title":"Optional title"}

Returns: {"conversationId":"uuid"}.

### Send a chat turn

POST /v1/chat

Headers: Authorization: Bearer <Supabase access token>; Idempotency-Key: <8–128 characters>.

Body: {"conversationId":"uuid","message":"Question","scope":"vault"}.

Scopes: vault, workspace, workspace_plus_vault. Workspace scopes require workspaceId.

### Enqueue document ingestion

POST /v1/documents/ingest

Headers: Authorization: Bearer <Supabase access token>.

Body: {"documentId":"uuid"}. The original file must already exist in the private vault bucket at <owner>/original/<document>.<extension>.

## Written Content API (v1)\n\nPOST /v1/written-content accepts an explicit owner Workspace, one of Article / Blog Post / Academic Writing / Report / Journalism-News / Custom Content, the original writing instruction, and a manually selected model ID (plus Groq account alias when applicable). It reuses Workspace-scoped hybrid retrieval and the shared provider adapter. Retrieval uses a bounded three-query planner, RRF and deduplication, validates live owner documents, then returns the draft with verified document/chunk/page/heading lineage and warnings. Paid fallback is disabled for the request. See [implementation notes](../../docs/features/WRITTEN_CONTENT_BACKEND_IMPLEMENTATION.md). This synchronous v1 does not yet persist standalone draft records.\n\n## Release gates

- Live provider calls require the Gemini key. Groq remains off until account-level ZDR is confirmed; paid OpenRouter remains off for private data.
- Live authenticated upload, storage, extraction, chunking, embedding, retrieval, citation, cross-user, retry and expired-lease tests are still required after staging deployment.
- Representative large PDF/DOCX files and Cloudflare runtime CPU limits must be tested against the deployed Worker.
- Do not set the Vault MIME allowlist until deployed upload validation has passed adversarial staging tests.
- Frontend work is out of scope.
