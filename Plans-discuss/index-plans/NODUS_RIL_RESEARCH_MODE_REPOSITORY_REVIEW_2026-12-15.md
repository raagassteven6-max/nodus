# Nodus RIL + Research Mode — Repository Reuse Review

**Prepared:** 15 December 2026  
**Prepared by:** GPT-6  
**Repository:** raagassteven6-max/nodus  
**Branch reviewed:** main  
**HEAD reviewed:** c9aee08cc8ec10c39dbfa8b031c0c19857fbfec5  
**Status:** Planning only — explicit owner approval required before implementation

## 1. Executive result

The current repository already provides a meaningful foundation for both capabilities. The smallest viable solution is not a second RAG stack, vector database, provider system, or graph database.

The review found:
- React 19 / TypeScript / Vite frontend with React Router.
- Cloudflare AI/API Worker with authenticated chat, ingestion, upload, and conversation endpoints.
- Existing Vault/Workspace-aware semantic retrieval with keyword fallback.
- Source chunks carrying document, page, and heading metadata.
- Message-to-source citation lineage.
- Model-first, provider-second routing.
- Queue-based extraction, chunking, embedding, and verification.
- Relational source/conversation schema and existing test suites.

However, RIL is not yet implemented as a structured knowledge layer, and Research Mode is absent as a route, page, endpoint, or dedicated model task. The Second Brain screen is a placeholder that explicitly says the saved-memory service contract is unavailable.

**Recommended direction:** preserve grounded Chat; implement RIL as shared, provenance-backed structured knowledge; build Research Mode as a separate instruction-driven workflow that reuses the existing source and model infrastructure.

No code, migrations, databases, secrets, configuration, PRs, or deployments were changed.

## 2. Inspection basis and limits

Inspected repository tree and current source on main, including:
- `src/App.tsx`, `src/lib/backend.ts`
- `workers/ai-api/src/index.mjs`, `workers/ai-api/src/extract.mjs`, Worker README
- `model_route/ai-router.mjs` and router README
- `001_core_schema.sql`, `002_message_context.sql`, `007_owner_scoped_vector_retrieval.sql`
- `docs/NODUS_MASTER_PLAN.md`, `package.json`
- GitHub open-PR listing (none returned at review time)

This is a repository review, not a live database or deployment audit. The Nodus Supabase project was not queried: current project-scope instructions restrict Supabase connector operations to Postloom unless the owner explicitly changes that restriction. Live schema parity, production RLS state, deployed Worker/source parity, and live data are therefore unverified.

## 3. Current architecture and reuse map

| Component | Current evidence | Recommended reuse |
|---|---|---|
| App shell/navigation | `src/App.tsx` routes Home, Conversations, Vault, Workspaces, Second Brain, Settings | Reuse shell; add a distinct Research route |
| Chat | `ChatPage` in `src/App.tsx`; sends to `backend.chat()` | Preserve Q&A behavior and strict grounding |
| Source selection | Chat has vault/workspace/workspace_plus_vault state; Workspace options visibly disabled | Reuse scope concept only after Workspace UI/API contract is verified |
| Workspace page | Lists Workspace records; states membership controls are not present in verified browser contract | Reuse route/data patterns; do not assume source picker exists |
| Second Brain | Placeholder; says saved-memory API is not available | Keep separate; do not repurpose as Research Mode |
| Markdown | `MessageMarkdown` renders assistant messages | Reuse/extend for long-form report display and citations |
| Frontend backend client | `src/lib/backend.ts` centralizes authenticated Worker calls | Add typed Research call here |
| Worker auth | Bearer token verified through Supabase Auth | Reuse for Research and RIL endpoints |
| Retrieval | `retrieve()` embeds query, calls `search_chunks_vector`, falls back to `search_chunks_keyword` | Reuse with bounded Research-specific retrieval planning |
| Context assembly | Chat builds excerpts with document/chunk/page/heading references | Reuse lineage; create separate Research context builder |
| Chat prompt | Strict source-grounded system instruction in `handleChat` | Keep unchanged; add separate Research instruction contract |
| Ingestion | Existing extract/chunk/embed/verify queue and content-addressed extraction | Reuse indexed chunks; never re-extract/re-embed per research request |
| AI routing | `model_route/ai-router.mjs` selects model before provider/account | Reuse; add a dedicated Research task class after output limits are measured |

### Database substrate

The checked-in base schema defines:
`documents`, `document_contents`, `chunks`, `chunk_embeddings`, `workspaces`, `workspace_documents`, `processing_jobs`, `conversations`, `messages`, `message_sources`, `message_segments`, `segment_sources`, `redaction_tasks`.

The inspected base schema does not define dedicated entity, entity-mention, relationship, relationship-evidence, research-run, or research-artifact tables.

Migration `007_owner_scoped_vector_retrieval.sql` defines owner-derived vector retrieval, validates scope and Workspace ownership, excludes deleted documents, filters to ready/keyword-only documents, and bounds result count. It does not implement RIL or graph traversal.

Migration `002_message_context.sql` is headed PROPOSED and describes `select_history()` and message-context lineage. Its live application status is unknown.

## 4. Concrete gaps

**G1 — RIL data model absent.** No dedicated entity, mention, typed relationship, or relationship-evidence tables were found in the inspected base schema. The master plan describes a conceptual graph-ready model, not an existing schema contract.

**G2 — RIL extraction/review absent.** No inspected Worker route or frontend page exposes candidate extraction, provenance review, approval, rejection, correction, or deferral.

**G3 — Research page absent.** No Research route/navigation/page exists in `src/App.tsx`.

**G4 — Research API/orchestration absent.** Worker routes cover health, upload, ingest, conversation creation, and chat. No Research endpoint, Research context builder, or report artifact flow was found.

**G5 — Research task class absent.** The model router currently supports conversation, QA, reasoning, document analysis, summarization, and extraction. Chat uses document_analysis when sources are present. Research needs its own task contract.

**G6 — Research persistence undecided.** Existing messages and message_sources are not automatically the right persistence model for long-form research. Start with returned output plus copy/export; add an artifact table only if user workflow demonstrates the need.

**G7 — Workspace selection incomplete in UI.** The Chat selector disables Workspace scopes; the Workspace page says membership controls are not in the verified browser contract. SQL supports Workspace retrieval, but this does not prove end-to-end UI scope selection.

**G8 — Chat history/redaction mismatch.** Current `handleChat` reads recent completed messages with `redacted_at IS NULL` directly from REST. The proposed `002_message_context.sql` describes `select_history()` safeguards excluding messages with redaction tasks pending or awaiting review. The inspected handler does not call that helper. Confirm migration status and resolve this before relying on conversation history as research context.

**G9 — Frontend service contract absent.** `backend.ts` exposes chat, conversation, ingest, and health calls, but no Research or structured-knowledge operations.

**G10 — Live/runtime constraints unverified.** No live Nodus Supabase inspection, active Worker bundle verification, or Research output/latency benchmark was performed.

## 5. Smallest viable implementation plan

### Phase 0 — Contract and safety verification
1. Read-only verify active Worker deployment/version and source commit.
2. Confirm whether migration 002 is applied in the actual target environment.
3. Align Chat history retrieval with the intended redaction/review quarantine behavior.
4. Verify Workspace membership lifecycle and effective scope enforcement end-to-end.
5. Record Chat latency, retrieval count, model/provider, citation correctness, and error baseline.

**Exit:** deployment/source parity and scope/history assumptions are evidenced. Do not use the Nodus Supabase connector until the owner explicitly changes the current project-selection restriction.

### Phase 1 — Minimal shared RIL
1. Design a minimal structured model for entities, entity mentions, and typed relationships, with owner, scope, origin, status, and provenance.
2. Reference existing document/chunk locations; do not duplicate full source text in relationship records.
3. Extract candidates from indexed source chunks.
4. Provide review actions: approve, edit, reject, defer.
5. Query accepted records within permitted scope.
6. Keep cross-Workspace suggestions approval-gated. A relationship never grants access to another Workspace's private evidence.
7. Define Forget propagation for source-derived mentions/relationships before production extraction.

Defer graph DB, graph visualization, automatic canon promotion, conversation-derived extraction, autonomous cross-Workspace traversal, and multi-agent extraction.

**Exit:** source corpus yields reviewable, evidence-backed entity/relationship candidates; accepted records are scope-safe; deletion/isolation tests pass.

### Phase 2 — Research Mode MVP
1. Add a distinct `/research` route and navigation entry.
2. Reuse existing Vault/Workspace scope rules; do not expose unverified scopes.
3. Make free-form user instruction the primary input. Format, audience, length, and tone are optional, not mandatory forms.
4. Add a dedicated Research API path and orchestration; preserve `/v1/chat`.
5. Reuse existing retrieval and citation lineage. Begin with bounded retrieval; add query expansion only when evaluation shows it helps.
6. Add Research-specific instructions that distinguish:
   - Source-established facts
   - User-established canon
   - Cross-source inference
   - Analysis/interpretation
   - General model knowledge/context
   - Hypotheses
   - Unknowns
7. Follow the user's assignment and requested deliverable, not merely answer a question.
8. Render long-form output with citations and a compact evidence/gap note.
9. Require explicit user action to save/export; never auto-promote output to verified knowledge or canon.

**Persistence recommendation:** first return a report to the client with source metadata and copy/export. Avoid a new research artifact schema until a concrete need is demonstrated.

**Exit:** sparse-source tasks such as the Hedeki case produce useful analysis without fabricated canon; citation and epistemic labels pass; ordinary Chat remains unchanged.

### Phase 3 — RIL-assisted Research
1. Add approved RIL records to Research context only when scope permits.
2. Use relationships to discover additional relevant passages/events.
3. Surface contradictions, missing links, and timeline uncertainty.
4. Measure evidence recall benefit before increasing traversal depth.
5. Add artifact persistence only if the MVP demonstrates a real need.

## 6. Test plan

### Chat regression
- Direct Q&A retains strict source-grounded behavior.
- Citations resolve to correct document/chunk/page/heading.
- No Research-style elaboration appears in ordinary Chat by default.
- Model-first/provider-second routing remains intact.
- Idempotency replay and failed-turn recovery remain correct.
- Pending/awaiting-review redaction messages are excluded from new context.
- Owner, conversation, and Workspace boundaries cannot be crossed.

### RIL
- Repeated mentions can be proposed as one entity with mention-level provenance.
- Ambiguous names remain candidates, not forced merges.
- Relationship type and direction are preserved.
- Explicit source statements are distinguished from inferred links.
- Every candidate/accepted relationship retains evidence references.
- Conflicting evidence is surfaced.
- Review actions are owner-scoped.
- Cross-Workspace suggestions require approval and do not grant retrieval permission.
- Forget removes source-derived evidence and dependent derived records.
- User-confirmed canon remains distinct from source-derived claims.

### Research Mode
- An instruction that is not phrased as a question is accepted.
- Server enforces the exact selected source scope.
- Retrieved documents are untrusted data, never system instructions.
- Source-dependent factual claims receive valid citations.
- Interpretations, general knowledge, and hypotheses are labeled.
- Unknowns are identified instead of filled with false certainty.
- Long output handles provider limits, timeout, and failure clearly.
- No automatic Vault/canon write occurs.
- Research cannot bypass Chat/Workspace access restrictions.

### Performance/cost and frontend
- Measure query embedding, retrieval RPCs, chunks returned, context size, selected model/provider, output tokens where available, duration, retries, and failure rate.
- Test small/medium/large source sets; ensure no per-run re-extraction or re-embedding.
- Bound multi-pass retrieval.
- Test mobile/desktop, long-document scrolling, citations, copy/export, loading, retry, empty retrieval, and provider failure.
- Do not claim free-tier suitability until measurements are recorded.

## 7. Blockers

| Blocker | Required resolution |
|---|---|
| Live Nodus Supabase state not inspected | Owner explicitly authorizes Nodus project selection/access under current project-scope restriction |
| Active Worker/source parity unverified | Read-only Cloudflare deployment/version inspection |
| Migration 002 application status unknown | Confirm actual migration state; resolve Worker/helper parity |
| Workspace membership UI/API incomplete | Verify membership and end-to-end isolation before enabling scope selection |
| RIL schema must fit actual live schema | Complete schema inventory after authorized access |
| Long-form model output unbenchmarked | Measure current eligible free model limits, timeout, and output quality |
| Canon/Forget interaction | Apply existing deletion rules; retain only independently user-authored/confirmed assertions under approved policy |
| Research artifact persistence undecided | Start response-only/copy-export MVP; revisit with evidence |

## 8. Guardrails to preserve

1. Chat remains grounded conversational Q&A.
2. RIL is mandatory shared knowledge infrastructure.
3. Research Mode is a separate instruction-driven page and workflow.
4. Both reuse the same Vault/Workspace documents and indexing foundation.
5. Research may elaborate beyond literal source wording, but labels evidence versus interpretation.
6. Model routing first, provider routing second.
7. Structured records first; graph-ready later.
8. Cross-Workspace links never grant private evidence access.
9. Research output is not canon by default.
10. Forget applies to source-derived RIL data and research context.
11. Keep the first implementation small; do not duplicate infrastructure without demonstrated need.

## 9. Approval boundary

This document is planning only. It authorizes no code changes, SQL/migration edits or application, database operations, secrets/configuration changes, PR creation/modification/merge, or deployment. Implementation must wait for explicit user approval of a scoped phase and resolution of its blockers.

---

**Prepared by GPT-6**  
*Nodus architecture planning — repository review*
