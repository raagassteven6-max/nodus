# Nodus — System Architecture

<p align="center">
  <img src="https://raw.githubusercontent.com/raagassteven6-max/nodus/main/public/nodus-logo.png" alt="Nodus logo" width="112" />
</p>

<p align="center"><strong>A private, phone-first personal knowledge and intelligence system.</strong><br/>
Collect sources. Organize context. Retrieve evidence. Think across what you know.</p>

<p align="center">
  <a href="https://github.com/raagassteven6-max/nodus"><img alt="Repository" src="https://img.shields.io/badge/Repository-Nodus-181717?logo=github&logoColor=white"></a>
  <img alt="React" src="https://img.shields.io/badge/React-19-61DAFB?logo=react&logoColor=black">
  <img alt="TypeScript" src="https://img.shields.io/badge/TypeScript-5.9-3178C6?logo=typescript&logoColor=white">
  <img alt="Vite" src="https://img.shields.io/badge/Vite-6-646CFF?logo=vite&logoColor=white">
  <img alt="Cloudflare Workers" src="https://img.shields.io/badge/Cloudflare-Workers-F38020?logo=cloudflare&logoColor=white">
  <img alt="Supabase" src="https://img.shields.io/badge/Supabase-Auth%20%7C%20Postgres%20%7C%20Storage-3FCF8E?logo=supabase&logoColor=white">
  <img alt="PostgreSQL" src="https://img.shields.io/badge/PostgreSQL-15%2B-4169E1?logo=postgresql&logoColor=white">
  <img alt="pgvector" src="https://img.shields.io/badge/pgvector-Semantic%20Search-4169E1?logo=postgresql&logoColor=white">
</p>

> **Architecture reference, not a deployment certificate.** This document describes the repository at the reviewed `main` revision and links to implementation artifacts. A checked-in migration, workflow, or configuration file does not by itself prove that the same state is deployed or applied to a live database. Secrets and populated production data are intentionally outside this document.

---

## 1. At a glance

Nodus is a single-user, owner-scoped knowledge application built around a canonical Vault, project/topic Workspaces, persistent conversations, evidence-grounded retrieval, and a relational intelligence layer called **Nodusiam (RIL)**. It favors a phone-first UI, explicit user control, source provenance, free-first model choices, and recoverable background processing.

| Layer | Primary responsibility | Implementation |
|---|---|---|
| Web client | Navigation, auth session, Vault/Workspace/Chat/Lab experience, user-selected model and scope | React 19 + TypeScript + Vite |
| Identity | Sign-in, access token lifecycle, verified user identity | Supabase Auth |
| Application API | Authenticated chat, ingestion orchestration, research, writing, model catalog | Cloudflare Worker: `nodus-ai-api` |
| AI adapter | Model catalog, task ranking, provider/key eligibility, timeout and cooldown behavior | `model_route/ai-router.mjs` |
| Durable data | Documents, chunks, embeddings, conversations, jobs, Workspace relations, evidence and saved outputs | Supabase PostgreSQL + pgvector |
| Original/extracted files | Private original upload and extracted-text object storage | Supabase Storage, private `vault` bucket |
| Background processing | Ingestion job stages and Forget/redaction cleanup | AI/API Worker cron + separate Forget Worker cron |
| Intelligence | Source-grounded entity, claim and relationship candidates; user review state/history | Nodusiam relational tables/RPCs in migration 012 |
| Delivery | Frontend build/deploy and Worker validation/deploy workflows | GitHub Actions + Cloudflare Wrangler |

## 2. System topology

```mermaid
flowchart TB
  U[User / mobile browser] --> FE[React + TypeScript frontend]
  FE -->|Sign in / owner-scoped reads| AUTH[Supabase Auth + PostgREST / RLS]
  FE -->|Private upload| ST[(Supabase Storage: vault)]
  FE -->|Bearer token + API calls| API[Cloudflare Worker: nodus-ai-api]
  API -->|Validate access token| AUTH
  API -->|User JWT for scoped operations| DB[(Postgres + pgvector)]
  API -->|Service role for controlled jobs| DB
  API -->|Queue / object lifecycle| ST
  API --> ROUTER[Model-first AI router]
  ROUTER --> GOOGLE[Google Gemini API]
  ROUTER --> GROQ[Groq API · policy gated]
  ROUTER --> AWS[AWS Bedrock · credit-backed catalog]
  CRON[AI Worker scheduled trigger] --> API
  CRON --> DB
  API --> RIL[Nodusiam extraction / review RPCs]
  FORGET[Separate nodus-forget-worker cron] --> DB
  FORGET --> ST
  FORGET -->|redaction + lineage cleanup| DB
  GH[GitHub Actions] -->|build / validate / staging deploy| FE
  GH -->|validate / staging deploy| API
```

**Trust boundaries matter:** the browser holds the user's Supabase session and public client configuration; provider secrets and service-role credentials are Worker bindings. Database functions and RLS are the enforcement layer for owner and Workspace boundaries. The AI/API Worker and Forget Worker are separate deployments with distinct responsibilities and credentials.

## 3. Frontend

### Stack and entry points

- React 19, TypeScript 5.9, Vite 6; Tailwind CSS 4 via `@tailwindcss/vite`.
- React Router 7 for application routes.
- shadcn/ui-style local composition built with Radix Slot, CVA, clsx and tailwind-merge; Lucide icons.
- React Markdown + remark-gfm for readable generated/chat content.
- Supabase JS client for Auth and direct owner-scoped browser data access.
- Vitest, Testing Library and jsdom for frontend tests.

Sources: [package.json](package.json), [src/main.tsx](src/main.tsx), [src/App.tsx](src/App.tsx), [src/styles.css](src/styles.css), [frontend UI direction](docs/ui/FRONTEND_UI_DIRECTION.md).

### Product navigation

The app shell uses the Nodus mark and a compact **Vault | Chat | Lab** navigation. Settings are reachable from the top bar. Routes implemented in `src/App.tsx` include:

- `/vault`, `/vault/sources`, `/vault/:documentId`
- `/vault/workspaces`, `/workspaces/:id`
- `/conversations`, `/conversations/:id`
- `/lab`, `/lab/written-content`, `/lab/saved-content`, `/lab/saved-content/:id`
- `/research`, `/lab/nodusiam` (with legacy `/second-brain` redirect)
- `/settings`

The client backend adapter centralizes Supabase reads, authenticated Worker requests, Workspace membership operations, upload/ingestion, chat, research, RIL review, Forget review/status, and saved Written Content APIs. See [src/lib/backend.ts](src/lib/backend.ts).

## 4. Identity, API authentication and authorization

1. Supabase Auth establishes the browser session; the client obtains the access token for API calls.
2. Worker routes require a Bearer token. The AI/API Worker calls Supabase `/auth/v1/user` using the public API key and presented token to verify the identity.
3. Worker derives owner identity from that verified user. It does not trust a client-supplied owner ID as the authorization source.
4. For user-scoped database operations, the Worker forwards the caller's JWT to PostgREST so authenticated role permissions and RLS remain effective.
5. Privileged service-role calls are used for server-owned processing, with owner/document IDs checked against verified users and job records, and restricted RPCs designed for claim-token/live-lease writes.
6. Exact allowed origins are configured for API CORS. No wildcard is intended.

Security is defense in depth: authenticated endpoints, owner-scoped queries, composite ownership relationships, RLS, controlled grants, and validated Storage key shapes. Never place service-role/provider secrets in Vite-exposed variables.

References: [AI/API Worker](workers/ai-api/src/index.mjs), [core schema](001_core_schema.sql), [owner-scoped vector search](007_owner_scoped_vector_retrieval.sql), [Worker README/security bindings](workers/ai-api/README.md).

## 5. Data model and persistence

The database is relational PostgreSQL with pgvector (the core migration calls for PostgreSQL 15+ and pgvector 0.7+ / halfvec). Migration artifacts are ordered at repository root.

### Core domain

- **Users / ownership:** records are scoped to Supabase Auth identities.
- **Documents:** canonical Vault sources with metadata, status, deletion/tombstone state, and private Storage object key.
- **Workspaces:** owner-owned project/topic containers.
- **Workspace documents:** membership links; the same source can be attached to multiple Workspaces. Unlinking a source is not the same as Forgetting it from the Vault.
- **Document contents:** extraction metadata, content hash, parser/version, warnings and extracted-text object key.
- **Chunks:** chunk text and ordinal/page/heading lineage for retrieval and citations.
- **Chunk embeddings:** model-specific vector records; current retrieval schema fixes vector dimensions at 768.
- **Conversations / messages:** persistent turns, assistant completion state, model/provider details, citations and source/context lineage.
- **Processing jobs:** queued stages, idempotency keys, checkpoints, claim tokens and lease timestamps for safe asynchronous work.
- **Forget/redaction tasks and review records:** source-dependent answer cleanup, review and auditable outcomes.
- **Nodusiam:** entities, claims, relationships, evidence and append-only review history with owner/scope/status/confidence and source anchors.
- **Saved Written Content:** standalone saved output snapshots, content type, unique display Content ID, Workspace-name snapshot, source snapshot JSON, model/provider metadata and timestamp.

### Migration map

| Migration | Purpose (repository artifact) |
|---|---|
| `001_core_schema.sql` | Core tables, lifecycle and security primitives; file labels itself proposed/local-tested in its header |
| `002_message_context.sql` | Message context/lineage extension |
| `003_forget_worker_leases.sql` | Forget job lease/checkpoint support |
| `004_foreign_key_indexes.sql` | FK-related indexes |
| `005_worker_batch_continuation.sql` | Worker batch continuation support |
| `006_restore_intended_column_level_api_grants.sql` | API grants alignment |
| `007_owner_scoped_vector_retrieval.sql` | Authenticated owner/scope-aware vector search RPC |
| `008_ai_api_job_fenced_writes.sql` | Fenced job-stage writes |
| `009_ai_api_embedding_batch_write.sql` | Batch embedding persistence |
| `010_content_addressed_extraction_objects.sql` | Hash-addressed extracted text + job-fenced write |
| `011_keyword_search_or_fallback.sql` | Full-text search and OR-term fallback |
| `012_ril_foundation.sql` | Relational intelligence/evidence/review foundation |
| `013_ril_extraction_lease_renewal.sql` | RIL extraction lease renewal |
| `014_saved_written_content.sql` | Saved output table and owner RLS |

Local-only SQL test artifacts are clearly named and should not be treated as production migrations. Migration headers and release docs are the source for the status caveats; verify the target database ledger and schema independently before any deployment or migration.

## 6. Source ingestion and indexing pipeline

Supported upload formats in the Worker: PDF, DOCX, TXT and Markdown. The client uploads the original into the private Vault Storage path under the owner/document namespace, creates/uses the document metadata row, then invokes the authenticated ingestion endpoint.

```mermaid
sequenceDiagram
  participant B as Browser
  participant S as Supabase Storage
  participant W as AI/API Worker
  participant D as Postgres
  participant Q as Cron Worker invocation
  participant E as Extractor / Embedding API
  B->>S: Upload original to owner-scoped vault path
  B->>W: POST /v1/documents/ingest (documentId + token)
  W->>D: Validate owner/document; enqueue idempotent job
  Q->>D: Claim stage with token + lease
  Q->>S: Read original object
  Q->>E: Validate file, extract text and structure
  Q->>S: Write hash-addressed extracted text
  Q->>D: Fenced extraction metadata write
  Q->>D: Chunk + enqueue embedding work
  Q->>E: Batch embeddings (up to 32 chunks per request)
  Q->>D: Fenced embedding batch write
  Q->>D: Verify coverage, set final status
```

### Reliability and validation

- Upload size limit: 25 MiB (Worker validation/config).
- Extracted text limit: 5,000,000 characters; PDF parser page ceiling: 1,000.
- DOCX validation inspects ZIP directory/header consistency, unsafe paths, duplicate entries, symlink/active content, expansion limits, decompressed lengths and CRC before Mammoth extraction.
- PDF text extraction uses PDF.js bundled for Worker execution; if no text is readable, Gemini OCR fallback is configured behind a provider key and returns page markers.
- TXT/MD decode as strict UTF-8 and reject control/binary-like text.
- Extraction objects are content-addressed; DB pointer writes are job-token/lease fenced to prevent stale workers from overwriting current results.
- Embedding requests batch 32 chunks; the current model registry exposes Google embedding options with 768-dimensional vectors.
- A verification stage checks coverage. If embeddings cannot be produced, document status can become keyword-only rather than being silently represented as fully vector-indexed.

Sources: [extract.mjs](workers/ai-api/src/extract.mjs), [file-validation.mjs](workers/ai-api/src/file-validation.mjs), [AI/API Worker README](workers/ai-api/README.md), migrations [008](008_ai_api_job_fenced_writes.sql), [009](009_ai_api_embedding_batch_write.sql), [010](010_content_addressed_extraction_objects.sql).

## 7. Retrieval, chat and grounded answers

The retrieval path combines semantic and keyword evidence under explicit Vault/Workspace scopes. The vector RPC validates the caller's identity, embedding model/dimension, scope and Workspace ownership; results are filtered to live, ready documents owned by that user. Keyword search uses PostgreSQL full-text search and a token-OR fallback if the initial phrase query returns no hits.

```mermaid
flowchart LR
  Q[Question / instruction] --> EMB[Query embedding]
  Q --> KW[Keyword query]
  EMB --> V[Owner-scoped vector RPC]
  KW --> F[Owner-scoped full-text RPC]
  V --> MERGE[Rank / merge / deduplicate]
  F --> MERGE
  MERGE --> CHECK[Revalidate owner, live source and scope]
  CHECK --> CONTEXT[Bounded evidence + lineage]
  CONTEXT --> MODEL[Selected model / provider adapter]
  MODEL --> ANSWER[Answer / report / draft]
  ANSWER --> CITE[Validate citations and persist source lineage]
```

Chat API is non-streaming request/response. The Worker uses conflict-safe idempotency and terminal failure recovery; assistant messages are finalized only after context/lineage persistence. Retrieval scopes include Vault, Workspace and Workspace-plus-Vault where the endpoint permits them. Research uses bounded retrieved evidence and returns a source ledger with document/chunk/page/heading references, retrieval diagnostics, model/provider and warnings.

**Grounding contract:** retrieval is evidence selection, not proof that every generated sentence is correct. The product direction is to distinguish sourced content, uncertainty and user-approved intelligence, preserve citations, and avoid silently promoting inference to established knowledge.

References: [AI/API routes and retrieval](workers/ai-api/src/index.mjs), [vector RPC](007_owner_scoped_vector_retrieval.sql), [keyword RPC](011_keyword_search_or_fallback.sql), [Research client](src/components/ResearchPage.tsx), [Research / RIL principles](docs/NODUS_MASTER_PLAN.md).

## 8. Model and provider routing

The shared router is **model-first, provider-second**:

1. Classify the operation into a task family deterministically (no extra LLM classifier call).
2. Rank eligible model IDs for that task/data class.
3. Resolve model IDs against provider bindings and policy gates.
4. Exhaust available healthy accounts for the chosen model before moving to another eligible model.
5. Apply timeouts and isolate transient model/account failures with per-isolate cooldowns.

The registry and adapters currently cover Google Gemini, Groq-compatible chat, and AWS Bedrock model invocations; embedding calls use Google. The catalog includes free-tier Google/Groq choices and credit-backed Bedrock entries. Paid use is guarded by configuration; the Worker defaults document `ALLOW_PAID=false`. Groq eligibility is tied to the configured data-use/ZDR confirmation gate. The frontend has a custom model/provider picker and Groq account aliases; Research and generation APIs carry explicit model selection rather than silently changing user choice.

Provider key names, account aliases and deployment secrets are deliberately not documented. Current model IDs, task capabilities, prices and policy gates live in [model_route/ai-router.mjs](model_route/ai-router.mjs). Router prompt notes are in [model_route/README.md](model_route/README.md).

## 9. Nodusiam — Relational Intelligence Layer (RIL)

Nodusiam is a relational, evidence-led intelligence subsystem—not a separate graph database. Migration 012 introduces relational primitives:

- **Entities** — canonical names/types, descriptions/aliases, status and confidence.
- **Claims** — supported assertions and their subject/temporal context.
- **Relationships** — directed links between entities with type and evidence.
- **Evidence** — chunk-bound quoted excerpts and source/document lineage.
- **Review history** — append-oriented user decisions, state changes and audit trail.

Scope can be Vault-global or Workspace-specific. The schema constrains ownership and Workspace membership through composite keys/foreign keys. Candidate extraction is bounded and validates model output: unique keys, allowed classes, exact chunk IDs, excerpts actually present in source text, and cross-document corroboration before a claim can be marked corroborated. Source text is treated as untrusted input, not instructions. Unsupported/ambiguous material is preserved as unresolved rather than invented.

RIL extraction is coordinated through Worker routes and leased database RPCs; review decisions are explicit. The product principle is **suggest, cite, review, then promote**—not silent entity merging or automatic acceptance.

References: [RIL extraction validation](workers/ai-api/src/ril-extraction.mjs), [foundation migration](012_ril_foundation.sql), [technical specification](Nodusiam/Nodusiam-Technical-Specification.md), [integration status](Nodusiam/Implementation-Status-and-Phase-D-Readiness.md).

## 10. Forget, redaction and deletion lifecycle

Forget is a source-level destructive operation, distinct from removing Workspace membership. The core schema describes a staged, resumable lifecycle: tombstone and snapshot dependencies; evaluate potentially affected answer segments; apply safe redactions or leave review-only items; purge original/extracted Storage objects; record successful purge; then remove source chunks/vectors and lineage, and complete the job.

A dedicated `nodus-forget-worker` handles queued Forget work. It claims jobs using database RPCs, validates claim-token and lease state, checkpoints progress, verifies the expected private Storage bucket and object keys, treats only known missing-object responses as idempotent absence, and applies deterministic Unicode-aware source-segment cuts. It refuses ambiguous/overlapping offsets instead of risking unrelated text removal. Limits bound per-document task and per-invocation work.

This worker has its own Wrangler configuration and minute cron trigger. It does not share the AI/API Worker's provider credentials or deployment.

References: [core lifecycle](001_core_schema.sql), [Forget Worker](workers/forget-worker/src/index.ts), [segment cutting](workers/forget-worker/src/cut.mjs), [job safety helpers](workers/forget-worker/src/job.mjs), [Forget Worker README](workers/forget-worker/README.md).

## 11. Written Content and saved output

Written Content is a Lab generation workflow using Workspace-scoped hybrid retrieval and the shared provider router. The user supplies a content format and writing brief, chooses a model, and receives a draft with verified source lineage/warnings. The backend plan is bounded (three retrieval queries maximum, reciprocal-rank fusion, deduplicated evidence and top-14 evidence budget), validates owner/live source membership, and disables paid fallback for this generation request.

Saving is a separate explicit action. Migration 014 defines a snapshot table with generated title/body, content type, unique user-visible Content ID, Workspace association/name snapshot, source snapshots, model/provider/prompt version and saved timestamp. It intentionally has no FK to Workspace/documents/chunks, so saved work is retained independently from later Workspace unlink/delete or Vault Forget. Owner-only RLS allows authenticated SELECT/INSERT; the Worker uses the user's JWT for this path.

References: [backend implementation](docs/features/WRITTEN_CONTENT_BACKEND_IMPLEMENTATION.md), [save technical design](docs/WRITTEN_CONTENT_SAVE_TECHNICAL.md), [migration 014](014_saved_written_content.sql), [release notes](WRITTEN_CONTENT_SAVE_RELEASE.md).

## 12. Runtime and deployment

### Cloudflare

- Frontend Worker `nodus` serves built Vite assets from `./dist` with SPA fallback; configuration: [wrangler.toml](wrangler.toml).
- `nodus-ai-api` is a separate Worker with Node compatibility, minute cron, request validation, provider bindings and observability sampling; configuration: [AI Worker wrangler.toml](workers/ai-api/wrangler.toml).
- `nodus-forget-worker` is a separate TypeScript Worker with minute cron and service-role database/Storage cleanup; configuration: [Forget Worker wrangler.toml](workers/forget-worker/wrangler.toml).

### GitHub Actions

| Workflow | Role |
|---|---|
| [Frontend CI](.github/workflows/frontend-ci.yml) | Node 22 install, typecheck, tests, production build |
| [Frontend build/deploy](.github/workflows/frontend-deploy.yml) | Staging environment config checks, Supabase Auth/REST/CORS diagnostics, build and Cloudflare frontend deploy |
| [AI/API validation](.github/workflows/ai-api-backend.yml) | Worker tests and Wrangler dry-run bundle validation; main-branch path can deploy AI Worker to Nodus-Staging |
| [AI/API validation tests](.github/workflows/ai-api-validation-tests.yml) | Dedicated backend validation |
| [AI router tests](.github/workflows/ai-router-tests.yml) | Shared provider/model routing tests |
| [Forget Worker tests](.github/workflows/forget-worker-tests.yml) | Forget job and deletion helper tests |
| [RIL SQL tests](.github/workflows/ril-sql-tests.yml) | Local SQL validation/test harness |

GitHub environment secrets are consumed by workflows/Workers; they should not be echoed into build logs or documentation. The AI/API deployment workflow pins its staging Supabase target and Cloudflare account, and deploys only the staging Worker. Frontend configuration is checked and redacted before publishing.

## 13. Operational constraints and known verification gaps

- **Database migration state:** this architecture review inspected repository SQL and release notes, not a live production schema or migration ledger. Migration files 012–014 explicitly carry ordered/repository-only or not-applied caveats. Do not infer live application from their presence.
- **Staging validation:** repository docs report migrations 008–010 applied only to Nodus-Staging; verify the current staging ledger and runtime before relying on that report. No production Supabase was accessed for this documentation.
- **Live end-to-end ingestion:** CI tests and dry-run builds are not substitutes for real authenticated uploads, representative large PDF/DOCX extraction, Worker CPU/runtime checks, live embeddings, citations, retries and cross-user isolation tests.
- **Provider compliance/availability:** Groq ZDR, quotas, current provider model availability, AWS credits/region and external pricing are operational settings that can change; check account/provider dashboards and Worker bindings. The source registry is authoritative for code-level model options, not for live availability.
- **Retrieval quality:** hybrid search, rank fusion, and source validation reduce risk but require corpus-based evaluation for recall, precision, citation fidelity and answer faithfulness.
- **RIL rollout:** relational schema and extraction/review code are repository architecture; live schema exposure, grants, RPC deployment and end-to-end user review need independent verification.
- **Private Storage configuration:** the Worker validates uploads, but the AI Worker README calls out that bucket MIME allowlisting is intentionally not enabled until deployed adversarial validation passes.
- **Frontend/feature contracts:** route presence and UI rendering do not certify every action or API contract. Use current tests and live feature verification before marking an entire product area complete.
- **No production operations performed for this document:** no production Supabase access, migration, data change, secret read, or deployment.

## 14. Repository map

```text
/
├── src/                         React frontend, client API adapter, UI tests
├── public/nodus-logo.png        Existing Nodus brand mark
├── workers/ai-api/              Authenticated API, ingestion, retrieval, RIL, content
├── workers/forget-worker/        Dedicated Forget/redaction cleanup Worker
├── model_route/                  Shared model/provider router + tests
├── *.sql                         Ordered schema and migration artifacts
├── tests/                        Local-only SQL / Worker tests
├── Nodusiam/                     RIL specs, integration and readiness documents
├── docs/                         Product, indexing, UI and feature architecture
├── Plans-discuss/index-plans/     Design reviews and implementation plans
├── .github/workflows/             CI, validation and staging deployment automation
├── wrangler.toml                 Frontend Worker asset configuration
└── README.md                      Frontend project quick-start
```

## 15. Architecture source index

- [Frontend quick-start README](README.md) — local development and client overview.
- [Nodus Master Plan](docs/NODUS_MASTER_PLAN.md) — product principles and expected behavior.
- [Indexing current architecture audit](docs/INDEXING_CURRENT_ARCHITECTURE_AUDIT_FOR_CLAUDE.md) — ingestion/indexing review notes.
- [Written Content feature architecture](docs/features/NODUS_WRITTEN_CONTENT_ARCHITECTURE.md) — feature contract and UI/backend boundaries.
- [Written Content save technical document](docs/WRITTEN_CONTENT_SAVE_TECHNICAL.md) — persistence, API and migration details.
- [Nodusiam technical specification](Nodusiam/Nodusiam-Technical-Specification.md) — relational intelligence model.
- [Production database deployment plan](for-prod-deployment/PRODUCTION_DATABASE_DEPLOYMENT_PLAN.md) — production migration/recovery planning.
- [AI/API Worker README](workers/ai-api/README.md) — API contract, bindings and release gates.
- [Forget Worker README](workers/forget-worker/README.md) — deletion processor responsibilities.

---

<p align="center"><sub>Architecture documentation maintained with the code. Re-check implementation and deployment evidence as the system evolves.</sub></p>
