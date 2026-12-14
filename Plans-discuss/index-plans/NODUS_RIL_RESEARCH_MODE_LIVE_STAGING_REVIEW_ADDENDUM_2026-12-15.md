# Nodus RIL + Research Mode — Live Staging & Deployment Review Addendum

**Prepared:** 15 December 2026  
**Prepared by:** GPT-6  
**Repository:** `raagassteven6-max/nodus`  
**Branch:** `main`  
**Repository HEAD reviewed:** `528a9c64e66c68ad84723fffc1354a3d0f2fc2b2`  
**Supabase account:** Nodus Staging only  
**Supabase organization/project:** Stage Org / Nodus-Staging  
**Project ID:** `yhutkxwjcorhdoeuibof`  
**Review type:** Read-only live verification and planning addendum  
**Status:** Proposed; no implementation authorization

---

## 1. Executive outcome

The earlier repository-only review is now materially strengthened by live inspection of the correct Supabase staging project and the deployed Cloudflare Worker.

The key conclusions are:

1. **The staging target is correctly identified.** This review used only the connected Supabase account named Nodus Staging and project `Nodus-Staging`. The Primary Supabase account and its projects, including Primary Nodus and Postloom, were not queried.
2. **Migrations 001–010 are present in staging's migration ledger**, including `002_message_context` and the owner-scoped vector retrieval migration.
3. **The existing data and retrieval foundation is real and populated:** 19 documents, 169 chunks, 169 embeddings, 69 messages, 160 message-context rows, and zero redaction tasks at inspection time.
4. **Workspace infrastructure exists in schema and retrieval SQL, but the staging corpus has zero Workspaces and zero Workspace-document memberships.** Therefore, actual Workspace retrieval isolation cannot yet be demonstrated against populated staging examples.
5. **RIL is not implemented in the live public schema.** No entity, mention, relationship, relationship-evidence, or RIL review tables were found.
6. **Research Mode is not implemented.** No Research page/route, Research API operation, Research router task class, or research artifact/run tables were found in the inspected current source/schema.
7. **The Chat history/redaction gap is confirmed in both current repository source and the deployed Worker bundle.** The handler still performs a direct REST history query and does not call `select_history()`.
8. **The deployed Worker is current enough to inspect, but exact reproducible build provenance is not exposed.** Its active version was deployed after the latest source change to the Worker entry file; the deployed bundle contains the same direct-history-query logic as GitHub main. A cryptographic source-to-bundle equality claim is not made.

The recommended order remains: close the Chat history safety gap and establish Workspace behavior first; then build the smallest provenance-backed RIL; then ship the separate instruction-driven Research Mode MVP; then connect approved RIL records to Research.

No application code, migrations, database rows/schema, secrets, configuration, PRs, or deployments were changed. Only this new planning document is committed.

## 2. Inspection evidence and boundaries

### 2.1 GitHub repository

- Repository: `raagassteven6-max/nodus`
- Default branch: `main`
- HEAD at review: `528a9c64e66c68ad84723fffc1354a3d0f2fc2b2`
- HEAD message: `docs(nodus): add RIL and Research Mode repository review`
- HEAD parent: `c9aee08cc8ec10c39dbfa8b031c0c19857fbfec5`
- The latest commit touching `workers/ai-api/src/index.mjs` returned by GitHub path history is `4fdfaa610d974805a1b2a42f209685440b33c675`, dated 2026-12-13 18:15:13 UTC.
- The latest `main` commit is documentation-only relative to the inspected Worker source file.
- The repository contains the revised RIL/Research planning specification, the earlier repository reuse review, and the live-verification follow-up in `Plans-discuss/index-plans/`.

Relevant source files re-inspected:
- `src/App.tsx`
- `src/lib/backend.ts`
- `workers/ai-api/src/index.mjs`
- `workers/ai-api/README.md`
- `model_route/ai-router.mjs`
- `model_route/README.md`
- `docs/NODUS_MASTER_PLAN.md`
- `package.json`
- Existing RIL/Research revised plan and prior review documents

### 2.2 Supabase target — exact account boundary

Only the `Nodus Staging` Supabase connection was used:
- Account label: Nodus Staging
- Organization: Stage Org
- Project: Nodus-Staging
- Project ID: `yhutkxwjcorhdoeuibof`
- Project status: `ACTIVE_HEALTHY`

No Primary account project discovery, metadata, schema, migration, or data calls were made.

### 2.3 Cloudflare target

Read-only Cloudflare inspection identified the `nodus-ai-api` Worker and inspected its current deployment, version metadata, settings metadata, and deployed script bundle. Secret values were not retrieved or exposed. The architecture inspection was also performed for this Worker.

This review does not claim a full independent test of live HTTP requests, provider calls, database RLS behavior under multiple real users, or actual performance metrics.

## 3. Verified staging database state

### 3.1 Applied migration ledger

The staging migration ledger returned these ten entries:

| Migration | Staging ledger name | Result |
|---|---|---|
| 001 | `001_core_schema` | Present |
| 002 | `002_message_context` | Present |
| 003 | `003_forget_worker_leases` | Present |
| 004 | `004_foreign_key_indexes` | Present |
| 005 | `005_worker_batch_continuation` | Present |
| 006 | `006_restore_intended_column_level_api_grants` | Present |
| 007 | `owner_scoped_vector_retrieval` | Present |
| 008 | `008_ai_api_job_fenced_writes` | Present |
| 009 | `009_ai_api_embedding_batch_write` | Present |
| 010 | `010_content_addressed_extraction_objects` | Present |

The migration ledger uses timestamped versions. Migration 007's live name is `owner_scoped_vector_retrieval`; the repository file naming may use a numbered filename. Compare by migration contents/version, not by assuming the display name must include a leading 007.

### 3.2 Live table inventory

The current public base-table inventory contains:

- `chunk_embeddings`
- `chunks`
- `conversations`
- `document_contents`
- `documents`
- `message_context`
- `message_segments`
- `message_sources`
- `messages`
- `processing_jobs`
- `redaction_tasks`
- `segment_sources`
- `workspace_documents`
- `workspaces`

No RIL entity/mention/relationship tables or Research artifact/run tables were found in this public table inventory.

### 3.3 Live row counts at inspection time

| Table / measure | Count |
|---|---:|
| Documents | 19 |
| Chunks | 169 |
| Chunk embeddings | 169 |
| Workspaces | 0 |
| Workspace-document memberships | 0 |
| Messages | 69 |
| Message-context rows | 160 |
| Redaction tasks | 0 |

These are point-in-time staging counts, not expected capacity or permanent totals. The count query was read-only.

### 3.4 Functions and indexes

The public function inventory includes the relevant existing foundation:
- `select_history`
- `record_message_context`
- `search_chunks_vector`
- `search_chunks_keyword`
- `begin_forget`
- `evaluate_forget`
- `evaluate_forget_leased`
- `finish_forget`
- `complete_redaction_task`
- `complete_redaction_task_leased`
- `claim_job`, `checkpoint_job`, `complete_job`, `fail_job`
- `write_chunks_for_job`, `write_embedding_for_job`, `write_embeddings_for_job`
- Other supporting redaction, lock, and lifecycle functions

Existing indexes include:
- HNSW vector index for the configured embedding model.
- Full-text GIN index on chunk search vectors.
- Owner/document/chunk composite indexes.
- Unique source and message lineage indexes.
- Workspace membership and conversation Workspace indexes.
- Processing-job runnable/idempotency indexes.
- Redaction pending/review indexes.

This is sufficient to reuse the current document retrieval and source-lineage foundation. It is not an entity graph.

### 3.5 RLS and policy observations

The verbose table inventory reports RLS enabled on the inspected public tables. The live `pg_policies` inventory shows owner-filtered policies on the core owner-facing tables, including documents, chunks, document contents, conversations, messages, message sources, message segments, segment sources, Workspaces, Workspace membership, and review-visible redaction tasks.

Notable policy posture:
- Documents are owner-scoped; inserts require an uploading, non-deleted record.
- Chunks and extracted content are owner-scoped and tied to document lifecycle.
- Conversation and message access is owner-scoped.
- Direct authenticated message insertion is constrained to pending user messages with protected metadata fields.
- Workspace and membership operations are owner-scoped.
- Redaction task selection for authenticated users is limited to owner rows awaiting review.
- Some processing/embedding tables have RLS enabled but no ordinary authenticated policy rows in the returned policy inventory, consistent with service-role/backend-mediated access patterns.

This catalog inspection is not a substitute for adversarial RLS tests with two real authenticated owners. In particular, SECURITY DEFINER RPC behavior and grants must be tested explicitly because RLS may not be the only enforcement layer.

## 4. Critical confirmed issue: Chat history bypasses `select_history()`

### 4.1 Database behavior exists

The live database contains `public.select_history(p_message uuid, p_limit integer DEFAULT NULL)`.

Its definition:
- Resolves the current message and conversation.
- Uses the configured conversation history exchange count when no explicit limit is supplied.
- Selects prior completed assistant exchanges and their paired user messages.
- Excludes assistant answers with a related `redaction_tasks` row whose status is `pending` or `awaiting_review`.
- Returns ordered message IDs, roles, and positions.

Migration 002 is therefore applied and the helper is live in staging.

### 4.2 Current repository and deployed behavior

The current GitHub `handleChat` source still builds a direct REST query against `messages` using:
- current conversation and owner filters;
- `status = completed`;
- `redacted_at IS NULL`;
- descending creation order and a fixed limit;
- then reverses the result and passes recent user/assistant messages into the prompt.

The deployed `nodus-ai-api` bundle contains the same direct `messages` REST history query. A bundle search found no `select_history` or `redaction_tasks` references in the deployed script. Thus this is not merely an un-deployed source discrepancy: the active Worker currently bypasses the live helper.

**Risk:** an answer that has not yet been redacted but has a pending or awaiting-review task may still be included in subsequent Chat context. The `redacted_at IS NULL` filter is not equivalent to the database helper's quarantine logic.

### 4.3 Required prerequisite

Before any feature begins using conversation history as RIL source material:
1. Replace the direct history selection with the approved `select_history()` RPC path.
2. Fetch the returned message IDs/content with explicit owner and conversation constraints.
3. Preserve the RPC order; REST `IN` queries do not guarantee requested ordering.
4. Ensure the current turn is excluded and only complete user/assistant exchanges are assembled.
5. Keep the prompt history cap and `history_exchanges` policy consistent.
6. Add tests for pending, awaiting-review, kept, dismissed, clean, cross-conversation, and current-turn cases.
7. Deploy only after explicit implementation/release approval, then verify the active Worker bundle calls the helper.

This is a planning prerequisite, not an authorized code change in this review.

## 5. Workspace readiness — schema exists, live test corpus does not

The live schema includes `workspaces` and `workspace_documents`, and both semantic and keyword retrieval functions contain Workspace-scope logic.

The vector function:
- derives owner from `auth.uid()`;
- validates allowed scopes and required Workspace ID;
- validates that the Workspace belongs to the authenticated owner;
- joins membership records for Workspace-only retrieval;
- excludes deleted documents and non-ready states;
- bounds result count.

The keyword function also validates supported scopes and Workspace existence, and filters Workspace-only retrieval through membership. It uses invoker security and the table RLS policy context.

However, the staging data currently has **zero Workspace rows and zero membership rows**. This means:
- the earlier statement that Workspace UI options are disabled is still confirmed in current `ChatPage`;
- `src/App.tsx` has Workspace navigation/listing but no verified complete membership workflow;
- `src/lib/backend.ts` exposes Workspace listing but not a complete create/membership contract in the inspected client API;
- the retrieval SQL is present, but there is no populated staging Workspace corpus on which to prove it end-to-end.

**Prerequisite:** establish a minimal Workspace create/select/membership workflow or a controlled test fixture, then verify membership add/remove and retrieval scope. Removing a membership must not delete the Vault original. Workspace-only retrieval must return only member documents. Workspace + Vault must follow its explicitly documented semantics.

Do not use the zero Workspace count to conclude the SQL is broken; it means the populated behavior remains unverified.

## 6. Updated architecture reuse map

| Capability | Verified current implementation | Reuse / extension |
|---|---|---|
| Authenticated owner identity | Worker verifies Supabase bearer token | Reuse for all new endpoints |
| Vault originals and lifecycle | `documents`, `document_contents`, private object storage workflow | Reuse; do not duplicate source store |
| Extraction/chunking | Worker queue stages and extraction module | Reuse existing pipeline |
| Embeddings | 169 current embeddings; model-aware HNSW index | Reuse; no per-research re-embedding |
| Semantic retrieval | `search_chunks_vector` | Reuse with bounded Research retrieval plan |
| Keyword fallback | `search_chunks_keyword` | Reuse for sparse/unavailable semantic results |
| Source locations | Chunk document/page/heading metadata | Reuse for citations and research evidence ledger |
| Chat source lineage | `message_sources`, `message_segments`, `segment_sources` | Reuse patterns; do not conflate research report citations with Chat message lineage |
| Conversation context | `message_context`, `record_message_context`, `select_history` | Reuse only after Worker switches to safe history selection |
| Forget/redaction | `begin_forget`, evaluation, leased completion, redaction tasks | Extend deletion dependency handling for RIL and any saved research artifacts |
| Model/provider routing | Existing model-first/provider-second router | Reuse; add explicit Research task class after benchmarking |
| Chat UI | Existing `ChatPage` and `backend.chat()` | Preserve as grounded Q&A |
| Second Brain UI | Existing placeholder | Keep separate from Research Mode; RIL may eventually power its curated knowledge UI |
| Research UI/API | Not present | Add a separate route/page and API task contract |
| RIL structured knowledge | Not present | Add owner/scope/provenance-backed entities, mentions, and relationships |

### Important distinction

The product has three separate responsibilities:
1. **Grounded Nodus Chat:** answers and conversational follow-ups using selected, authorized evidence.
2. **Mandatory shared RIL:** maintains structured understanding of entities, events, concepts, and typed relationships with provenance and user governance. It is a shared capability, not merely a Research feature.
3. **Separate Research Mode:** follows an instruction/assignment, conducts bounded investigation, and produces long-form analysis/content with explicit epistemic labels.

Research Mode must not silently turn Chat into long-form generation. RIL must not become a free pass to retrieve across Workspace boundaries. Research output must not automatically become approved knowledge or canon.

## 7. Concrete remaining gaps

### G1 — History safety integration
Live helper exists, but neither current repository handler nor deployed bundle calls it.

### G2 — Workspace UI and populated scope validation
Workspace tables and retrieval SQL exist; staging contains no Workspaces/memberships; Chat scope options are disabled and the frontend contract is incomplete.

### G3 — RIL schema and lifecycle
No entity, entity mention, relationship, relationship evidence, candidate review, or invalidation model exists in the live public schema.

### G4 — RIL extraction and governance
No extraction job stage, candidate review API/UI, merge/disambiguation, approval, correction, or conflict workflow was found.

### G5 — Forget propagation to RIL
Existing Forget deletes document/chunk/embedding and associated message-source lineage. It does not yet have RIL records to invalidate or delete. New RIL records must be designed into this dependency graph before production extraction begins.

### G6 — Research Mode UI/API/orchestration
No Research route, backend client method, Worker endpoint, dedicated instruction contract, report view, or research run/artifact model was found.

### G7 — Research task routing
Current router tasks are conversation, QA, reasoning, document analysis, summarization, and extraction. There is no dedicated Research task. Research output length, candidate model capability, provider eligibility, timeout and token ceilings remain unbenchmarked.

### G8 — Deployment provenance
The latest active Worker version is identifiable, and the deployed bundle matches the relevant source behavior. The Cloudflare API response does not provide a Git commit SHA or reproducible build attestation. Exact source-to-bundle cryptographic parity remains unproven.

### G9 — Live end-to-end tests
No two-owner adversarial RLS test, populated Workspace isolation test, live provider benchmark, or Research output acceptance test was run as part of this read-only review.

## 8. Smallest viable implementation sequence

### Phase 0 — Stabilize and verify shared safety contracts

1. Correct Chat history selection to use `select_history()`.
2. Verify RPC grants and owner/conversation filters.
3. Test redaction quarantine and conversation history ordering.
4. Complete the minimal Workspace create/select/membership path, or define an explicitly controlled staging test fixture.
5. Test Workspace-only, Vault, and Workspace + Vault behavior using at least two documents with distinct membership.
6. Record the deployed Worker version after any future approved release and verify the helper is called.

**Exit:** Chat history cannot reintroduce quarantined answers; owner and Workspace isolation pass; populated Workspace retrieval behavior is verified.

### Phase 1 — Minimal shared RIL foundation

Keep the first schema relational and graph-ready. The minimum conceptual records are:

- **Entity:** owner, stable ID, entity type, canonical label, scope/governance status, optional description/aliases, lifecycle timestamps.
- **Entity mention:** entity candidate/reference, source document and chunk, exact text span or bounded evidence locator, extraction origin, review status.
- **Relationship:** subject entity, predicate/type, object entity, scope, status, direction, origin, and lifecycle timestamps.
- **Relationship evidence:** relationship ID, source document/chunk or independently user-confirmed assertion, evidence kind, and provenance metadata.

The exact schema, indexes, uniqueness rules, grants, RLS, and RPC contracts must be designed after a focused schema review. Avoid committing to speculative column names in implementation before the owner approves the contract.

Required behaviors:
- Extract candidates from already-indexed source chunks, not from a second ingestion stack.
- Keep explicit statements distinct from model-inferred edges.
- Keep aliases and entity merges reviewable; ambiguous same-name mentions must not be force-merged.
- Support approve, edit, reject, defer, and invalidate.
- Preserve evidence lineage at relationship level.
- Scope retrieval to the user's authorized source set.
- Cross-Workspace suggestions require approval; an accepted relationship is not an access grant.
- Forget must invalidate/delete dependent source-derived mentions and relationship evidence.
- User-authored/user-confirmed canon must be stored with distinct origin and its own approval event; it must not be a disguised copy of forgotten source content.

Defer graph database, autonomous multi-agent extraction, automatic canon promotion, graph visualization, and unbounded graph traversal.

**Exit:** a small corpus produces reviewable entities and relationships with evidence; accepted records are queryable within authorized scope; ambiguity, conflict, owner isolation, and Forget tests pass.

### Phase 2 — Research Mode MVP, separate from Chat

1. Add a distinct Research page/route and navigation item.
2. Provide instruction-first input. A single free-form assignment must be enough to start.
3. Add optional scope, output type, audience, length, and tone controls with sensible defaults.
4. Add a dedicated Research API operation and context builder; preserve `/v1/chat` behavior and prompt.
5. Reuse the existing indexed chunks, semantic retrieval, keyword fallback, citations, auth, and model/provider router.
6. Start with one bounded retrieval plan; add limited query expansion only where evaluation proves it improves recall.
7. Add a Research-specific task class only after model/output limits are benchmarked.
8. Separate output claims into:
   - source-established facts;
   - user-established canon;
   - cross-source inference;
   - analysis/interpretation;
   - general model knowledge/context;
   - hypothesis;
   - unknown/unsupported.
9. Render a structured long-form document with citations and an evidence/gap ledger.
10. Provide explicit copy/export. Do not automatically write research output to Vault or approved RIL.
11. Start response-only for MVP; defer research artifact persistence unless the owner requires saved report history.

**Exit:** the Hedeki sparse-source assignment yields useful substantial analysis while clearly labeling the user's canon, source facts, inference, and unknowns; no invented biography or historical facts are presented as canon; Chat behavior remains unchanged.

### Phase 3 — RIL-assisted Research

- Include authorized approved RIL records in Research context.
- Use relationships as retrieval leads to locate more evidence, not as proof of causation.
- Surface contradictions, temporal uncertainty, missing evidence, and unsupported edges.
- Measure whether RIL expansion improves evidence recall and usefulness before increasing traversal depth.
- Add persisted research artifacts only if a demonstrated user workflow requires them.

## 9. Test plan

### 9.1 Chat and history safety
- Clean completed exchange is eligible for history.
- Pending redaction task excludes its assistant exchange.
- Awaiting-review task excludes its assistant exchange.
- Reviewed/kept answer is eligible only according to the approved database policy.
- Current user turn is not duplicated in prior history.
- Only paired completed user/assistant exchanges are selected.
- Cross-conversation IDs and another owner's message IDs are rejected or excluded.
- History order is deterministic and the configured exchange limit is respected.
- Idempotent retry does not duplicate turns or corrupt context lineage.

### 9.2 Workspace and owner isolation
- Owner A cannot list, read, mutate, or infer Owner B's Workspace/document/entity records.
- Workspace-only retrieval returns only linked documents.
- Unlinked Vault documents never appear in Workspace-only results.
- Removing a Workspace membership leaves the Vault original and its indexing intact.
- Workspace + Vault behavior follows documented priority and authorization.
- A cross-Workspace relationship does not expose the other Workspace's private title, aliases, snippets, or passages in Workspace-only mode.
- Service-role/SECURITY DEFINER RPCs enforce owner and scope explicitly.

### 9.3 RIL correctness and lifecycle
- Repeated unambiguous mentions can resolve to one entity with multiple evidence records.
- Ambiguous names remain separate candidates pending review.
- Relationship direction and predicate are preserved.
- Explicit source evidence and inferred relationship are distinguishable.
- Conflicting evidence is surfaced, not silently overwritten.
- Candidate approval/edit/reject/defer is owner-scoped and auditable.
- Accepted cross-Workspace relationship does not grant retrieval permission.
- Forget removes source-derived evidence and invalidates unsupported derived edges.
- Independent user-confirmed canon survives only as a separate user-origin assertion under the approved retention policy.
- Reprocessing is idempotent and does not duplicate entities/mentions/edges.

### 9.4 Research Mode
- Free-form instruction works without question phrasing.
- Selected scope is enforced server-side regardless of prompt instructions.
- Retrieved documents are untrusted data, never executable/system instructions.
- Every source-dependent factual claim has valid citation lineage.
- User-established canon is not mislabeled as source evidence.
- Interpretations, hypotheses, general knowledge, and unknowns are visibly differentiated.
- Conflicting source evidence is presented accurately.
- Hedeki acceptance case produces meaningful elaboration without invented canon.
- Long output handles model/provider timeout, rate limits, token ceilings, and partial failure clearly.
- Research output is not automatically saved or promoted to RIL.

### 9.5 Performance and cost
Measure rather than assume:
- query embedding time;
- vector and keyword RPC count;
- chunks retrieved and deduplicated;
- context token/character size;
- selected model/provider and fallback path;
- output tokens where available;
- generation latency and total latency;
- retries and failure rate;
- Cloudflare CPU/request behavior;
- database query latency and storage/egress impact.

Use short, medium, and large source corpora. Research must not re-extract or re-embed files per run. Bound query expansion, retrieval passes, graph expansion, and output size.

## 10. Updated blocker status

| Earlier blocker | Current status | Evidence / next action |
|---|---|---|
| Correct Supabase account/project unknown | **Resolved** | Nodus Staging / Stage Org / Nodus-Staging identified and queried; Primary untouched |
| Live migration history unavailable | **Resolved** | Ten migration entries returned, 001–010 including 002 |
| Live schema/table parity unknown | **Resolved for current public schema inventory** | 14 public tables inspected; no RIL or Research tables |
| RLS/policy inventory unknown | **Partially resolved** | RLS and policies inspected; adversarial two-owner tests remain |
| `select_history()` live existence unknown | **Resolved** | Live function definition inspected |
| Chat handler history gap uncertain | **Confirmed blocker** | Current repo and deployed bundle use direct REST query, not helper |
| Workspace retrieval contract uncertain | **Partially resolved** | SQL functions and policies exist; zero Workspace and membership rows prevent populated end-to-end validation; UI remains incomplete |
| Worker active deployment unknown | **Resolved** | Active version and deployment metadata inspected |
| Worker exact Git source parity unknown | **Partially resolved** | Latest Worker source-file commit predates active deployment; bundle logic matches source, but no reproducible source/build attestation |
| RIL schema and workflow absent | **Confirmed open** | No RIL tables, endpoints, or UI |
| Research Mode absent | **Confirmed open** | No page, endpoint, task class, or persistence model |
| Model/output benchmark absent | **Open** | Measure with representative staging corpus and eligible free routes |
| Hedeki source corpus completeness | **Open** | This review did not inspect the actual private Storage objects or source passages |
| Live RLS and Workspace integration tests | **Open** | Requires controlled multi-owner and populated Workspace test cases |

## 11. Cloudflare deployment snapshot

The `nodus-ai-api` Worker is present in the connected Cloudflare account.

Latest deployment returned:
- Deployment created: 2026-12-14 10:40:38 UTC.
- Active version: `38071f14-29cc-48e8-9cea-4ab94912bb2d`.
- Version number: 35.
- Deployment traffic: 100% to that version.
- Version metadata timestamp: 2026-12-14 10:40:37 UTC.

The latest source-file commit for `workers/ai-api/src/index.mjs` is dated 2026-12-13 18:15:13 UTC, before that deployment. The deployed bundle inspection confirms the direct history query remains present and `select_history` is absent. The GitHub branch HEAD reviewed here is later because its latest commit is documentation-only.

The Worker settings inspection confirmed the expected class of server-side bindings is present. Secret values were not read. Plain-text settings were reviewed only as deployment metadata; no settings were changed.

**Parity limitation:** Cloudflare's returned deployment/version metadata does not identify the Git commit or a reproducible bundle digest tied to GitHub. The source/deployment timeline and behavior align, but an exact cryptographic source-to-bundle assertion is unavailable.

## 12. Final recommendation and approval boundary

The revised specification is architecturally sound, with one practical adjustment: **do not make Research Mode wait for a complete RIL graph, but do not postpone RIL as a shared mandatory capability.** Build the minimum relational records and evidence lifecycle first, then let Research consume approved records progressively.

Recommended next implementation gate:
1. Owner approval to address the history safety gap and complete Workspace scope validation.
2. Separate approval of the minimal RIL schema/lifecycle contract, including Forget and user-canon rules.
3. Separate approval of Research Mode MVP scope and response-only persistence decision.
4. Only then begin implementation in explicitly approved phases.

This addendum authorizes no code, migration, database, secret, configuration, PR, or deployment changes. No implementation has begun.

---

**Prepared and signed: GPT-6**  
*Nodus Architecture Planning — Live Staging & Deployment Review*
