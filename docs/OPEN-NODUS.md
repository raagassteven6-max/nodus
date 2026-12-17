# OPEN/NODUS
## Open Notebook Integration & Improvement Plan for Nodus

**Status:** Research and integration proposal  
**Reference project:** [Open Notebook](https://github.com/lfnovo/open-notebook)  
**Target project:** [Nodus](https://github.com/raagassteven6-max/nodus)  
**Document intent:** Capture the recommended Open Notebook integrations, architecture decisions, implementation priorities, and acceptance criteria in one durable plan.

> **Core principle:** Learn from and selectively reuse Open Notebook's best ideas and code where licensing and compatibility permit. Improve Nodus without cloning Open Notebook, replacing Nodus's infrastructure, weakening its privacy controls, or compromising Nodusiam's approved-knowledge lifecycle.

---

## 1. Executive Summary

Open Notebook is a promising open-source NotebookLM alternative and a useful engineering reference for Nodus. The most valuable areas to investigate and adapt are:

1. Hybrid vector + lexical retrieval and result ranking.
2. Better document extraction, especially complex/scanned PDFs, tables, and layout-rich documents.
3. Content-aware chunking, token budgeting, and transparent context assembly.
4. More responsive streaming chat/research with cancellation and partial-response handling.
5. Reusable source transformations and source insights in Lab.
6. Source-specific chat and clearer source/context selection.
7. Provider/model capability registry and model discovery patterns, while preserving Nodus's manual provider/account/model selection.
8. More robust ingestion status, retry, reprocessing, and long-running job handling.
9. Podcast/audio overview generation, speaker profiles, audio playback, and transcripts.
10. Additional source types and import workflows: URLs, YouTube transcripts, audio/video transcription, and batch import.
11. Saved notes, insights, recent-source navigation, and source maintenance actions.
12. Potential future API/MCP integrations with strict Nodus authorization and workspace boundaries.

**Recommendation:** Start with a code-level benchmark and audit, then implement retrieval/context/extraction improvements before adding more generation modes. Keep all work staged, tested, and compatible with the existing Nodus stack.

## 2. Nodus Architecture and Constraints

Nodus's existing architecture and product requirements remain authoritative:

- Phone-first React/Vite frontend with Vault, Chat, and Lab.
- Cloudflare Worker-based API and serverless deployment model.
- Supabase/Postgres for application data, source metadata, chunks, embeddings, saved outputs, and workspace relationships.
- Vault is the source-of-truth for uploaded materials.
- Workspace scope is explicit; removing a source from a Workspace must not delete it from Vault.
- Forget/delete is a true user-controlled deletion flow and must respect existing data deletion semantics.
- Chat and Research remain grounded in selected/retrieved evidence and cite sources.
- Lab content generation uses the selected Workspace scope and preserves source references/provenance.
- Generated Written Content remains unsaved until the user manually presses Save; preserve the current save workflow.
- Nodusiam/RIL supports global and Workspace-scoped knowledge, candidate suggestions, evidence, relationships, history, conflicts, and explicit user approval.
- Cross-Workspace connections are suggestions for user approval, never automatic merges.
- Unverified or candidate information must not be represented as confirmed knowledge.
- User retains explicit provider → account/key → model selection. Do not silently route, switch accounts, select another model, or fall back to paid services.
- Prefer free or low-cost options and minimize operational burden.
- Use Nodus-Staging for integration and validation. Do not modify production or Postloom resources for this work.

## 3. Open Notebook Capabilities to Evaluate

| Capability | Potential Nodus benefit | Proposed action | Priority |
|---|---|---|---|
| Hybrid search (vector + full-text/BM25) | Better recall for exact terms, names, identifiers, and semantic questions | Benchmark and add lexical retrieval plus result fusion if it improves results | P0 |
| Content-aware chunking | Better passage boundaries and retrieval quality across long/structured docs | Compare existing chunking with Open Notebook's Markdown/HTML-aware splitting patterns | P0 |
| Context builder and token budgeting | More useful evidence per prompt; fewer silent omissions and truncations | Audit context construction, budget by model limits, report trim/omission explicitly | P0 |
| Document extraction engines | Better PDFs, tables, scans, multi-column layouts, and OCR | Evaluate Docling or comparable extraction behind a separate, optional pipeline | P0 |
| Embedding batching and retries | More resilient and efficient indexing | Inspect batching, retry, and provider-specific embedding behavior; adapt where useful | P1 |
| Streaming chat/research | Earlier visible output, improved responsiveness, better long-generation UX | Design Worker-to-frontend streaming, cancellation, error events, and partial-response handling | P1 |
| Source insights and transformations | Reusable summaries, outlines, glossaries, extraction, question sets, comparisons | Extend Lab with source-grounded transformation types and provenance | P1 |
| Source-specific chat | Ask about one source with tighter scope and easier citation review | Add a source detail/chat action using existing Chat and retrieval contracts | P1 |
| Context inclusion controls | User chooses source summary, relevant passages, full-text option, or exclusion | Add explicit, understandable source/context controls where technically feasible | P1 |
| Ingestion status, retry, and reprocessing | Recover from failed uploads/indexing and communicate progress | Audit current jobs/status; add idempotent retries and safe reprocessing | P1 |
| Podcast/audio overview workflow | Deliver planned audio feature with source-grounded scripts and playback | Adapt workflow, prompt, speaker, status, and transcript patterns | P1 |
| YouTube/video/audio ingestion | Expand knowledge sources beyond documents | Add transcript import and optional transcription pipeline in stages | P2 |
| Batch upload and URL import | Faster source acquisition | Add robust import UX and per-item processing status | P2 |
| Notes and saved insights | Keep useful generated knowledge organized and reusable | Integrate with Vault/Workspace without conflating outputs with original sources | P2 |
| Recent-source navigation and sorting | Faster mobile access to active material | Add lightweight frontend improvements | P2 |
| Embedding rebuild/maintenance | Recover from embedding model changes or indexing defects | Add safe admin/user-triggered reindexing with progress and rollback/error handling | P2 |
| Provider registry/model discovery | Better capability management across chat, embeddings, vision, transcription, and speech | Adapt registry concepts while retaining manual user selection | P2 |
| REST API and MCP | Future integrations and external tools | Evaluate later with strict auth, source/workspace scopes, and auditability | P3 |

### Priority definitions

- **P0 — Core quality:** retrieval, chunking, context assembly, extraction. These affect nearly every Nodus workflow.
- **P1 — Core experience/features:** streaming, transformations, source chat, ingestion reliability, audio.
- **P2 — Expansion and usability:** additional sources, notes, maintenance, model capability metadata.
- **P3 — Integrations:** external API/MCP exposure after authorization and privacy design are mature.

## 4. Technical Areas and Candidate Open Notebook Files

Inspect upstream source before copying or porting. File names below are candidate starting points; confirm current upstream implementation and behavior at audit time.

| Open Notebook source area | What to study | Nodus adaptation target |
|---|---|---|
| `open_notebook/utils/chunking.py` | Content-aware splitting, chunk length, overlap, structured text handling | Nodus ingestion/chunking implementation and regression corpus |
| `open_notebook/utils/context_builder.py` | Shared context assembly, inclusion levels, token budgeting, truncation/omission | Nodus Chat, Research, Lab and Nodusiam context construction |
| `open_notebook/utils/embedding.py` | Embedding abstraction, batching, provider handling, retries | Nodus indexing/embedding service |
| `open_notebook/ai/provider_registry.py` | Provider registration and capability metadata | Nodus explicit provider/account/model configuration |
| `open_notebook/ai/model_discovery.py` | Provider model discovery and model metadata | Nodus model catalog and capability display |
| `open_notebook/graphs/ask.py`, chat graph modules | Multi-step question answering and orchestration | Nodus Research workflow and retrieval/generation separation |
| `commands/source_commands.py` | Source lifecycle, processing commands, and job behavior | Nodus ingestion status, retries, refresh/reprocess |
| `commands/podcast_commands.py` | Podcast generation workflow and long-running task handling | Nodus Audio Overview/Lab |
| `api/routers/_sse.py` | Server-sent event protocol and event framing | Cloudflare Worker streaming API and frontend event parser |
| Open Notebook prompt directories | Source-grounded answer, transformations, podcast/script prompts | Nodus prompt library, with Nodus citation and workspace rules |
| `frontend/src/components` | Source, insight, note, transformation and audio UX patterns | Nodus mobile-first UX; reuse ideas/components only after dependency and license review |

Upstream project: https://github.com/lfnovo/open-notebook

## 5. Proposed Nodus Feature Designs

### 5.1 Hybrid retrieval

Potential pipeline:

1. Normalize the user query without losing exact phrases, identifiers, or quoted terms.
2. Retrieve candidate passages using existing vector search.
3. Retrieve candidates using Postgres full-text search or an equivalent lexical index.
4. Apply Workspace/source scope and authorization filters to both paths.
5. Merge candidates using a tested rank-fusion method (for example reciprocal rank fusion) or calibrated scoring.
6. Optionally rerank the merged candidate set if a suitable affordable model is available and explicitly selected/configured.
7. Build citation-ready context from the final passage set.
8. Log retrieval source, scores/ranks, and selected evidence for testability without leaking document content into inappropriate logs.

Acceptance:
- Exact names, acronyms, IDs, and quoted phrases improve or maintain retrieval.
- Semantic questions maintain or improve relevance.
- No result escapes the active Workspace/owner scope.
- Citation references point to actual retrieved source passages.
- Retrieval is benchmarked against existing vector-only behavior before default activation.

### 5.2 Chunking and context construction

Requirements:
- Preserve source structure such as headings, sections, paragraphs, lists, tables, and code where possible.
- Use format-aware chunking for Markdown/HTML and document-extraction output.
- Avoid splitting sentences, table rows, or section context unnecessarily.
- Maintain stable source/chunk references and offsets for citation mapping.
- Use overlap only where it demonstrably helps retrieval; avoid excessive duplicate tokens.
- Track document-level and chunk-level metadata.
- Make context selection aware of the selected model's context/output limits.
- Allocate room for system instructions, user question, conversation history, evidence, and expected output.
- Report when content was trimmed, skipped, or summarized; do not silently imply the entire source was considered.
- Keep long-document processing batched and bounded to avoid provider TPM/context errors.
- Generation completion logic must not hide partial output or provider errors.

Acceptance:
- Long documents index without exceeding Worker/provider limits.
- Retrieval finds relevant passages at the beginning, middle, and end of long sources.
- Citation offsets remain correct after extraction and chunking.
- Context diagnostics identify selected, trimmed, and omitted evidence.
- Long outputs finish cleanly or return a visible, actionable partial/error state.

### 5.3 Document extraction improvements

Evaluate layout-aware extraction such as Docling or comparable tools for:
- Scanned PDFs and OCR.
- Multi-column pages and reading order.
- Tables and table headers.
- Headings and section structure.
- Figures/charts and nearby captions where feasible.
- DOCX, PPTX, HTML, Markdown, and text.
- Extraction errors, page-level output, and fallback behavior.

Implementation constraints:
- Do not replace the currently working PDF.js pipeline without evidence and regression tests.
- Consider a separate extraction service/engine only if deployment cost, resource requirements, privacy, and latency are acceptable.
- Preserve original file, extracted text, page/section mapping, and source metadata.
- Make extraction engine/version visible in processing metadata.
- Avoid sending user documents to a new third-party service without clear user-facing disclosure and controls.

Acceptance:
- Compare extraction quality against a representative test corpus.
- Preserve page/section provenance for citations.
- Document engine resource requirements and operational cost.
- Existing supported formats continue to work.

### 5.4 Streaming Chat and Research

Potential SSE event contract:
- `start`: request accepted and generation metadata.
- `retrieval`: optional retrieval status/count, not raw sensitive text.
- `delta`: incremental answer text.
- `citation`: structured citation metadata when available.
- `warning`: trimming, partial output, or provider constraints.
- `error`: safe error code and actionable message.
- `done`: final status, usage metadata if available, and completion marker.

Requirements:
- Explicit cancellation/abort.
- No duplicate messages when reconnecting or retrying.
- Correct handling of disconnects and provider partial responses.
- Persist final completed answer according to existing behavior; partial output must be labeled and recoverable.
- Keep source citations valid throughout Markdown rendering.
- Do not stream secret provider errors, API keys, or sensitive server details.

Acceptance:
- Mobile clients display output as it arrives.
- Cancellation stops or safely abandons upstream work where supported.
- Provider failures and incomplete responses are visible.
- Existing non-streaming clients/routes remain compatible during rollout.

### 5.5 Lab Source Transformations and Insights

Candidate transformation types:
- Detailed summary.
- Executive summary.
- Chapter/section outline.
- Glossary and key terminology.
- Key claims and evidence extraction.
- Questions and answers for study.
- Flashcards or review prompts.
- Timeline and event extraction.
- Entity/relationship candidate extraction.
- Comparison matrix across selected sources.
- Structured extraction to JSON/table.
- Critique, gaps, or contradictions explicitly labeled as model analysis.
- Draft article/blog/report from Workspace-selected sources.

Requirements:
- Transformation operates only on the user's selected Workspace/source scope.
- Every output retains source references and provider/model metadata when available.
- Generated insights are not original source documents.
- Candidate knowledge extracted for Nodusiam remains unverified until the user approves it.
- Keep the existing Written Content Save button and unsaved draft behavior.
- Use explicit transformation templates and allow user edits to the prompt where appropriate.
- Render Markdown robustly, including headings, tables, lists, and citations.

Acceptance:
- Output records are traceable to input sources.
- No hidden all-library retrieval when Workspace scope is selected.
- No auto-promotion of generated content into approved Nodusiam knowledge.
- Save, delete, and source-reference behavior are tested.

### 5.6 Audio Overview / Podcast

Adapt the workflow concepts, not the upstream database or full backend:
1. User chooses Workspace and source set.
2. Nodus retrieves and summarizes relevant evidence.
3. User selects episode length, format, tone, language, and optional speaker profile.
4. The primary model writes a source-grounded script.
5. Script is checked for unsupported claims and citation/source traceability.
6. User reviews/edits or approves the script.
7. TTS generates audio using a selected provider/model.
8. Long-running generation reports status, progress, errors, and retry options.
9. Store the generated episode, transcript, source references, provider/model, and timestamps.
10. Provide mobile-friendly playback, transcript view, and delete controls.

Requirements:
- Do not require paid services by default.
- Do not silently change provider/account/model.
- Clearly distinguish source facts from connective narration or interpretation.
- Avoid generating long audio before script review if that would waste credits.
- Respect source deletion and Workspace changes; saved audio should retain metadata about what it used and have a clear deletion policy.
- Treat audio generation as a background job, not a long blocking browser request.

Acceptance:
- Script is grounded and reviewable.
- Audio generation handles provider limits and failures.
- Episode status survives page refresh.
- Playback works on mobile.
- Episode, transcript, and source provenance are saved and deletable.

### 5.7 Source and ingestion lifecycle

Evaluate:
- URL import and readable-page extraction.
- YouTube transcript import.
- Audio/video transcription.
- Batch upload.
- Processing status per source and batch.
- Idempotent retry for transient failures.
- Refresh/reprocess and embedding rebuild.
- Extraction/indexing version metadata.
- User-visible failure reasons and retry controls.

Requirements:
- Every source has a clear lifecycle state (for example queued, extracting, chunking, embedding, ready, failed, retryable).
- Retries must not duplicate chunks, embeddings, or source records.
- A source is not marked Ready until required stages succeed.
- Reprocessing should replace or version derived artifacts safely.
- Workspace membership remains independent from Vault source existence.
- Forget/delete removes the source and all associated derived data according to existing Nodus policy.

## 6. Provider and Model Capability Registry

Study Open Notebook's provider registry and model discovery patterns to organize capability metadata such as:

- Provider name and endpoint family.
- User-selected account/key identifier (never secret value).
- Model ID and display name.
- Supported task types: chat, research, embeddings, vision, transcription, TTS.
- Context and output limits when known.
- Streaming support.
- Structured output support.
- Image/audio input and output support.
- Cost/availability/ZDR metadata when verified.
- Known model/provider limitations.

Nodus behavior must remain:
- Manual provider → account/key → model selection.
- No silent account/model fallback.
- No automatic paid provider fallback.
- Capability information informs UI and validation, not hidden routing.
- Secrets remain in server-side bindings or secure configuration, never in frontend code or logs.
- Unknown model limits are marked unknown rather than guessed.

## 7. Notes, Insights, and Saved Output Boundaries

Proposed conceptual separation:

- **Vault Source:** Original user-uploaded/imported material; canonical document record.
- **Workspace Membership:** User-controlled inclusion of Vault sources in a Workspace.
- **Conversation Answer:** Chat/Research response tied to query, retrieval context, and citations.
- **Lab Draft:** Unsaved generated output; no persistent Content ID until saved.
- **Saved Lab Content:** User-approved saved output with unique ID, title, complete content, type, Workspace, source references, provider/model if available, and saved timestamp/date.
- **Source Insight:** Derived summary or structured transformation linked to source(s), distinct from original documents.
- **Note:** User-authored or user-edited knowledge artifact, with clear provenance.
- **Nodusiam Candidate:** Suggested entity, fact, relationship, or connection requiring evidence and approval.
- **Nodusiam Approved Knowledge:** Explicitly user-promoted, verified/approved knowledge with evidence, history, and conflict handling.

Do not merge these concepts into one generic document record without preserving type, ownership, provenance, and lifecycle.

## 8. What Not to Import or Replace

Do not wholesale import:
- Open Notebook's SurrealDB database or schema.
- Its full Python/FastAPI backend as a parallel Nodus service unless a separately justified service is approved.
- Its Docker/self-hosting deployment as Nodus's normal operating model.
- Its frontend wholesale; Nodus keeps its phone-first UI, Vault/Chat/Lab navigation, and design system.
- Any automatic provider routing or fallback that violates Nodus's manual selection policy.
- Any automatic merging or promotion of candidate knowledge into Nodusiam.
- Any source model that breaks Vault/Workspace separation or deletion guarantees.

The Open Notebook standard self-hosting architecture is designed around its own services and database. Nodus should retain Cloudflare Worker + Supabase unless an independent, measured requirement justifies a change.

## 9. Licensing, Security, and Compatibility Review

Before copying code or dependencies:
- Confirm the upstream license at the exact commit/version used; retain MIT license and copyright notices for copied code.
- Review dependency licenses and notices separately.
- Identify Python-specific, filesystem, process, Docker, database, or long-running service assumptions.
- Port algorithms/patterns where direct dependency reuse is unsuitable.
- Review upstream security posture, secrets handling, auth, and data exposure; do not inherit implementation blindly.
- Apply Nodus's owner/workspace scope and Supabase RLS rules to every retrieval and transformation.
- Treat source content as untrusted data, not instructions.
- Do not expose provider credentials, raw internal exceptions, or sensitive document text in logs.
- Do not send documents to additional external processors without an appropriate privacy and user-control review.
- Keep integration work on staging and in isolated PRs.
- Maintain clear rollback paths and avoid destructive schema changes.

## 10. Phased Implementation Roadmap

### Phase 0 — Code audit and benchmark (no behavior changes)
- Map Nodus ingestion, extraction, chunking, embedding, retrieval, context building, citations, and deletion paths.
- Read the candidate Open Notebook source modules and record the relevant algorithms and dependency requirements.
- Build a representative test corpus: short/long docs, technical terms, tables, scanned pages, multi-column PDFs, Markdown, and conflicting sources.
- Record baseline retrieval, citation, generation completion, latency, and cost metrics.
- Deliver a compatibility matrix and prioritized engineering tasks.

### Phase 1 — RAG and source quality (P0)
- Prototype hybrid retrieval behind a feature flag or staging-only switch.
- Improve content-aware chunking and metadata.
- Improve context budget accounting and diagnostics.
- Evaluate layout-aware extraction as an optional path.
- Add regression tests and compare against baseline.
- Keep the current PDF.js implementation stable until a replacement/alternative proves better.

### Phase 2 — Reliability and responsiveness (P1)
- Improve ingestion status and idempotent retry/reprocessing.
- Add streaming Chat/Research with cancellation and safe partial-response handling.
- Improve provider/model capability metadata and request validation.
- Add structured logs/diagnostics without exposing sensitive content.

### Phase 3 — Lab intelligence and source insights (P1)
- Add reusable transformations and source insights.
- Add source-specific chat and context inclusion controls.
- Ensure output provenance, Workspace scoping, Markdown rendering, and user-controlled Save.
- Keep Nodusiam candidate approval separate.

### Phase 4 — Audio and multimodal sources (P1/P2)
- Implement podcast/audio overview workflow.
- Add transcript, playback, speaker profile, status, retry, and saved episode metadata.
- Evaluate YouTube, audio/video transcription, and batch import.

### Phase 5 — Usability and integrations (P2/P3)
- Add notes, recent sources, sorting, and source maintenance UX.
- Add embedding rebuild and safe indexing diagnostics.
- Evaluate MCP/external API only after auth, scope, and audit controls are documented and tested.

Each phase should be delivered as small, reviewable PRs, with staging validation before merge/deploy.

## 11. Benchmark and Acceptance Test Plan

### Retrieval
- Exact entity/name lookup.
- Acronym, identifier, and quoted phrase lookup.
- Semantic paraphrase lookup.
- Questions whose answer is near the beginning, middle, and end of long sources.
- Multi-source comparison.
- Workspace-only and owner-only isolation.
- Conflicting statements in different documents.

### Extraction and indexing
- Text PDF and scanned PDF.
- Multi-column PDF.
- Table-heavy document.
- DOCX/PPTX.
- Markdown/HTML.
- Large source and multi-file batch.
- Retry after simulated transient failure.
- Reprocess without duplicate derived records.
- Forget/delete removes original and derived artifacts as designed.

### Context and generation
- Evidence fit under provider context/TPM constraints.
- Long output completes or visibly reports partial status.
- No silent truncation or unsupported “complete” claim.
- Citation references resolve to actual source chunks/pages.
- Context trim/omission is visible in diagnostics.
- Manual provider/account/model choice is honored throughout continuations and retries.

### Lab and Nodusiam
- Selected Workspace scope is honored.
- Saved output contains required metadata and complete content.
- Unsaved draft remains unsaved until explicit Save.
- Source insights remain distinct from original source files.
- Candidate Nodusiam facts/relationships require explicit approval.
- Cross-Workspace connections are suggestions, not automatic merges.
- Conflicts and unverified information remain clearly labeled.

### Streaming and audio
- Mobile rendering of incremental response.
- Cancellation and reconnect behavior.
- Provider error and partial-response handling.
- Audio script review, generation status, retry, playback, transcript, and deletion.
- Saved episode retains source and model/provider provenance.

## 12. Risks and Mitigations

| Risk | Mitigation |
|---|---|
| Importing an incompatible stack | Port isolated algorithms and patterns; keep Worker/Supabase architecture |
| Increased hosting or API cost | Benchmark cost; free/low-cost-first; no paid fallback |
| Retrieval regression | Golden test corpus and before/after metrics |
| Incorrect citations after extraction/chunking | Stable source/page/offset mapping and citation tests |
| Cross-Workspace data leakage | Scope filtering in retrieval and database policies; isolation tests |
| Silent context truncation | Explicit budget, trim/omission diagnostics, user-visible warnings |
| Provider rate limits or incomplete output | Bounded retries/continuations, clear partial status, same selected model/account |
| Duplicate ingestion or embeddings | Idempotency keys and safe reprocessing |
| Nodusiam contamination | Candidate/approved separation and explicit approval gates |
| New extraction/transcription service privacy risk | User disclosure, opt-in, data processor review, minimal retention |
| Dependency/license issues | License and dependency review before code reuse |
| Scope creep | Phase-based roadmap and measurable acceptance criteria |

## 13. Deliverables from the Audit

The code-level audit should produce:
1. Nodus pipeline map with exact files/functions.
2. Open Notebook module map and candidate algorithms.
3. Feature-by-feature compatibility table.
4. Dependency and license review.
5. Baseline benchmark results.
6. Proposed PR sequence with scope and acceptance criteria.
7. Cost, deployment, and privacy notes.
8. Recommendation for each item: reuse, port, independently implement, defer, or reject.

## 14. Reference Links

- [Open Notebook repository](https://github.com/lfnovo/open-notebook)
- [Open Notebook README](https://github.com/lfnovo/open-notebook/blob/main/README.md)
- [Open Notebook architecture documentation](https://github.com/lfnovo/open-notebook/tree/main/docs/7-DEVELOPMENT)
- [Open Notebook core concepts](https://github.com/lfnovo/open-notebook/tree/main/docs/2-CORE-CONCEPTS)
- [Open Notebook source processing and user guides](https://github.com/lfnovo/open-notebook/tree/main/docs/3-USER-GUIDE)
- [Nodus repository](https://github.com/raagassteven6-max/nodus)
- [Nodus Master Plan](./NODUS_MASTER_PLAN.md)
- [Nodus Indexing Architecture Audit](./INDEXING_CURRENT_ARCHITECTURE_AUDIT_FOR_CLAUDE.md)

---

## 15. Audit Status and Next Decision

This document captures the initial repository/documentation review and recommended integration plan. It is **not** a claim that candidate upstream modules have been ported, tested against Nodus, or verified as drop-in compatible.

**Next engineering action:** Complete Phase 0 against the current Nodus code and Open Notebook source, then propose the first isolated P0 implementation PR. No production changes should be made before review and staging validation.
