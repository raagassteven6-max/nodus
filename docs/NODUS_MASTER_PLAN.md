# Nodus Master Plan

> Product north star and implementation roadmap. This is the product-level source of truth; implementation status must be verified against the current repository and deployed system before being marked complete.
>
> Last consolidated: 2026-12-14

## 1. Product vision

Nodus is a private, phone-first personal knowledge and intelligence system. It should help its owner collect information, organize it around projects and topics, retrieve it accurately, reason across sources, preserve approved knowledge over time, and turn that knowledge into useful work.

Nodus is not merely a document-upload chatbot. Its value comes from the combination of a durable source library, focused work environments, persistent conversations, grounded retrieval, and a user-governed memory layer.

## 2. Product principles

1. **The user remains in control.** No permanent memory, cross-workspace link, or destructive knowledge operation should be silently accepted.
2. **Sources remain authoritative.** Generated summaries and memories must retain provenance and must not be confused with original source material.
3. **One original, many contexts.** A Vault document can be referenced by multiple Workspaces without duplicating the original file.
4. **Deletion semantics must be explicit.** Removing a source from a Workspace is not Vault deletion. Forgetting a source is a Vault-level deletion with dependent-data cleanup.
5. **Ground answers in evidence.** Retrieval, citations, and uncertainty handling are core behavior, not decoration.
6. **Model choice precedes provider choice.** Select the appropriate model for the task first; then select an available provider/key capable of serving that model.
7. **Mobile-first, not mobile-only.** The application must remain comfortable on phones and capable on desktop.
8. **Reliability before expansion.** A feature is not complete because its UI renders; its data lifecycle, failure handling, security, and tests must also work.
9. **Free-first operating posture.** Prefer reliable free tiers and zero-cost approaches by default; make quotas, limits, and any paid dependency visible rather than hiding costs.

## 3. Core product model

### 3.1 Vault — the source library

The Vault is the canonical home for original user-provided material: documents, notes, references, and other supported sources.

Responsibilities:
- Upload, store, identify, preview, index, search, and organize sources.
- Preserve source metadata, processing state, and version information where supported.
- Detect duplicates where feasible.
- Support reprocessing and recoverable ingestion failures.
- Provide safe deletion and Forget semantics.
- Keep originals independent of Workspace membership.

A source may be associated with zero, one, or many Workspaces through membership records. Removing a membership must not delete the Vault source. A Forget operation must remove the original and trigger documented cleanup of derived chunks, embeddings, citations, summaries, and memory references, subject to an explicit retention policy.

### 3.2 Workspaces — focused working environments

A Workspace represents a project, topic, or sustained area of activity. It is a context boundary and organization layer, not a separate file store.

A Workspace is expected to support:
- Name, description, and user-editable instructions.
- Membership references to Vault sources.
- Workspace conversations and conversation history.
- Workspace notes, summaries, and relevant approved memories.
- Workspace-scoped retrieval and research context.
- Clear membership management without destructive effects on Vault originals.

The same Vault source may belong to multiple Workspaces. The initial product should keep membership explicit and user-controlled. Workspace deletion behavior, including treatment of conversations, notes, and memory, must be specified before implementation.

### 3.3 Conversations — persistent interaction history

Conversations are durable discussions associated with the user's personal space and, where applicable, a Workspace.

Expected behavior:
- Save conversations automatically where possible.
- Preserve messages, timestamps, model/provider metadata where safe, and source citations.
- Restore history reliably after sign-in and across supported browsers.
- Support source-aware follow-up questions.
- Make the retrieval scope visible and understandable.
- Distinguish conversation history from approved long-term memory.

### 3.4 Second Brain — curated persistent knowledge

Second Brain is the knowledge and memory layer. It is not a transcript archive and should not silently promote every chat message into permanent memory.

**Approved product decisions (2026-12-14):**
- **Structure: hybrid.** Start with structured knowledge records and provenance; design the data model so graph relationships can be added without replacing the foundation.
- **Memory organization: both.** Support global memories that can inform Nodus broadly and Workspace-scoped memories relevant to a particular Workspace.
- **Cross-Workspace connections: suggest.** Nodus may discover and propose potentially useful relationships, but the user approves them. It must not silently create cross-Workspace links or change Workspace membership.

#### 3.4.1 Initial structured knowledge model

The initial implementation should use explicit, queryable records rather than an opaque blob of model-generated memory. A conceptual knowledge record should include:
- Stable identifier and owner.
- Content or concise claim/summary.
- Record type (for example: fact, concept, preference, decision, procedure, insight, or summary).
- Scope: global or a specific Workspace.
- Status: candidate, approved, superseded, archived, or deleted.
- Provenance references to source documents, document locations/chunks, and/or conversation messages.
- Created/updated timestamps and, where useful, confidence or review metadata.
- Links to related records, initially represented as explicit typed relationships.

This is a conceptual product contract, not a claim that these tables or fields already exist in the database. Confirm existing schema and migrations before designing or applying database changes.

#### 3.4.2 Memory lifecycle and user control

1. Nodus can identify a possible memory from sources or conversations.
2. It creates a reviewable candidate, not an automatically approved permanent memory.
3. The user can approve, edit, reject, or defer the candidate.
4. Approved memories can be corrected, superseded, archived, or deleted.
5. Every retained memory must show where it came from.
6. Deleting or forgetting a source must identify and clean up or mark dependent memories and relationships according to the approved deletion policy.
7. Conflicting memories should be surfaced for review; do not silently choose one as truth.

#### 3.4.3 Graph-ready evolution

The first release should prioritize structured records and typed relationships. Later graph capabilities may model relationships such as supports, contradicts, elaborates, derived-from, related-to, and supersedes.

Do not introduce a graph database or complex graph infrastructure solely for appearance. Begin with relational records and relationship tables if they meet the needs. Add graph traversal or visualization only when validated use cases justify it.

#### 3.4.4 Cross-Workspace discovery

Nodus may analyze eligible knowledge to suggest that two records or sources in different Workspaces are related. Suggestions should include:
- The two items and their respective scopes.
- Why the connection may be useful.
- Evidence/provenance supporting the suggestion.
- A user action to accept, dismiss, or defer.

Approval creates an explicit relationship; it does not automatically copy documents, change Workspace membership, or broaden retrieval permissions. Discovery must respect owner isolation and Workspace privacy boundaries. A global memory may be used across Workspaces only according to the user's selected retrieval policy and the memory's scope.

## 4. Retrieval and answer behavior

Retrieval should support distinct, understandable scopes:
- **Workspace:** search sources associated with the active Workspace.
- **Vault:** search the user's entire Vault.
- **Workspace + Vault:** search broadly while giving relevant Workspace sources appropriate priority.
- **Second Brain:** retrieve approved memories whose scope and permissions match the request.

The interface should make the effective scope clear. A broad search must not silently expose unrelated private context in a way the user did not request.

The retrieval pipeline should evolve toward:
1. File parsing and structure preservation.
2. Appropriate chunking and metadata extraction.
3. Embedding generation and indexing.
4. Keyword and semantic retrieval.
5. Hybrid retrieval and metadata filtering.
6. Reranking where useful.
7. Context assembly with source locations.
8. Grounded response generation.
9. Citation validation and clear uncertainty when evidence is insufficient.

Citations should point to useful source locations (document/page/section/chunk or conversation origin) where the source format allows it.

## 5. Model and provider routing

Routing order is an approved architectural requirement:

1. **Model router first:** classify the task and choose a suitable model based on capability, context needs, quality, latency, and configured limits.
2. **Provider router second:** select an available provider and eligible key that can serve that exact model.
3. **Execution policy:** apply quotas, retries, timeouts, rate-limit handling, and safe fallback to another compatible provider/model.
4. **Observability:** record the selected model/provider, outcome, and usage metadata without logging secrets or sensitive prompt content unnecessarily.

The system should support configurable providers and multiple keys where available, including the user's planned Gemini key pool, Groq, and OpenRouter. Do not hardcode a single provider as the routing strategy. Do not assume a model is available through every provider. Keep provider credentials server-side; never expose provider keys in Vite/browser configuration.

## 6. Product capabilities beyond the foundation

These are roadmap capabilities, not claims of current implementation:
- Document previews and richer source management.
- Additional file-format support and robust direct-source ingestion.
- Workspace notes, summaries, and project instructions.
- Advanced cross-document research and comparison.
- Reusable prompts and workflow templates.
- Structured reports, study guides, flashcards, timelines, and extraction tools.
- Audio input and voice interaction.
- Workspace/source-based podcast script generation and text-to-speech.
- Usage, storage, provider health, and processing diagnostics.
- Complete export, restore, and verified backup workflows.

## 7. Roadmap and exit criteria

### Phase 0 — Reliability and security baseline
Validate authentication/session lifecycle, single-active-session behavior as currently observed, RLS isolation, storage access, ingestion lifecycle, queue retries, deletion propagation, deployment configuration, and mobile/browser regression. Exit only when core workflows pass end-to-end tests and failures are recoverable.

### Phase 1 — Vault completeness
Verify supported file formats, upload paths, processing status, previews, metadata, search, duplicate handling, reprocessing, version behavior, and Forget cleanup. Exit when each supported format has repeatable upload-to-retrieval and deletion tests.

### Phase 2 — Workspace implementation
Verify creation/editing/deletion, source membership, multi-Workspace references, Workspace conversations/context, instructions, scoped retrieval, and deletion semantics. Exit when membership changes never destroy Vault originals and scope isolation is tested.

### Phase 3 — Model-first/provider-second routing
Implement task-aware model selection followed by provider/key selection, compatible fallback, quotas, usage records, and safe secret handling. Exit with deterministic routing tests and simulated provider failures/rate limits.

### Phase 4 — RAG quality
Improve parsing, chunking, hybrid retrieval, metadata filtering, reranking, source locations, citations, and insufficient-evidence behavior. Exit with a representative retrieval evaluation set and citation checks.

### Phase 5 — Second Brain
Implement candidate extraction, approval/edit/reject lifecycle, global and Workspace scopes, provenance, conflict handling, deletion propagation, and explicit typed relationships. Exit when every approved memory can be traced to origins and user controls work end-to-end.

### Phase 6 — Cross-Workspace discovery and graph evolution
Generate explainable connection suggestions, review/approval/dismissal, and graph-ready relationship queries or visualization when justified. Exit when suggestions respect scope and never mutate membership without approval.

### Phase 7 — Advanced interaction and productivity
Add audio, podcast generation, research artifacts, and reusable workflows incrementally, each with clear source attribution and tests.

### Phase 8 — Resilience and portability
Complete export/restore, backups, auditability, queue monitoring, retry/recovery, retention controls, and operational diagnostics. Exit only after a restoration drill succeeds.

### Phase 9 — Product-wide validation
Run end-to-end, mobile/desktop/browser, performance, security, isolation, failure/recovery, deletion, and restore testing. Sign off only against recorded evidence.

## 8. Current implementation notes — verify before changing

The repository README currently documents:
- React 19 + TypeScript + Vite frontend.
- Supabase Auth and owner-scoped RLS reads for documents, conversations, messages, and Workspaces.
- Upload flow to the private Vault bucket followed by an authenticated Worker ingestion call.
- Non-streaming Worker chat.
- Routes for Home, Conversations, Vault, Workspaces, Second Brain, and Settings.
- Document preview, Workspace membership editing, saved-memory operations, and Forget were described as not wired because verified browser-facing contracts had not been found.

The user has since confirmed that the deployed Vault renders correctly in Mozilla and Chrome mobile and that Markdown rendering is working. The user also observed that signing into another browser/session requires signing out of the first; treat this as observed behavior, not yet a verified security guarantee.

The user reported that importing/uploading directly from Google Drive currently fails with a fetch error, while downloading the file to the device and uploading it from the device works. Track this as an ingestion-source issue for later investigation; do not assume its cause.

The latest frontend configuration correction was reported as commit `0a9908e3680005ff9df167086d9858d34c2dd783`; verify that it remains on the current main branch before relying on it. Do not modify the Supabase Nodus project as part of GitHub/Cloudflare-only work unless the user explicitly changes that boundary.

## 9. Project operating rules

- Before each development session, inspect the current `main` branch and this plan.
- Keep a separate build-status record with commit, workflow run, deployment version, test evidence, and remaining blockers.
- Distinguish verified implementation from planned, partially implemented, observed, and unverified behavior.
- Inspect existing schema, APIs, Worker routes, and UI before designing changes. Do not invent contracts.
- Prefer the smallest safe change; avoid unrelated refactors.
- Preserve existing secrets, tokens, permissions, and working flows.
- Never print secret values in logs, commits, reports, or browser bundles unless explicitly public configuration is intended.
- Do not claim a fix is complete until tests and the relevant deployed workflow are verified.
- Update this plan when product decisions change; record the decision and date.
- Keep the default operating posture free-first and phone-friendly.

## 10. Immediate next planning sequence

1. Audit the current repository and deployed behavior against this plan.
2. Create/maintain an implementation matrix: feature, current state, evidence, dependencies, tests, and next action.
3. Reconcile existing Workspace and Second Brain schema/API contracts before implementation.
4. Finish Phase 0 reliability and security validation.
5. Proceed through Vault and Workspace foundations before implementing advanced Second Brain automation.
