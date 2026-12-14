# Nodusiam — RIL Technical Specification

**Document type:** Technical specification and implementation contract  
**Project:** Nodus  
**Repository:** `raagassteven6-max/nodus`  
**Branch reviewed:** `main`  
**Repository HEAD at preparation:** `809835092afa5eb7f7bbd759069b799128c316dc0`  
**Date:** 15 December 2026  
**Status:** Owner-approved technical direction — implementation not yet authorized  
**Predecessor:** [Nodusiam — Consolidated RIL Architecture](./Nodusiam.md)

**Authored: Steven R.**  
**Co-author: GPT-6 — Author reviewed.**

---

## 1. Purpose and authority

This document translates the approved Nodusiam architecture into an implementable design for the first Relational Intelligence Layer (RIL) release and its integration with Research Mode.

It defines:
- The minimum structured data model.
- Evidence and provenance requirements.
- Scope and access-control rules.
- Candidate extraction, review, correction, and history workflows.
- Internal RIL service responsibilities.
- Proposed Worker API contracts.
- Research Mode orchestration and output rules.
- Migration, testing, rollout, and acceptance requirements.

This is a technical specification, not implementation authorization. No application code, SQL migration, database, secret, configuration, deployment, or existing production behavior may be changed solely on the basis of this document.

### 1.1 Authority order

If documents or implementation details conflict, use this order:
1. Explicit owner-approved decisions in the current conversation.
2. Nodusiam consolidated architecture.
3. This technical specification, after owner approval.
4. Existing product/master-plan documents.
5. Repository implementation as observed, which may be incomplete or inconsistent with intended behavior.

A technical design must not silently override an approved product decision.

### 1.2 Repository baseline and limitations

The inspected `main` tree contains:
- React 19, TypeScript, Vite, and React Router frontend.
- `src/lib/backend.ts` as the authenticated frontend-to-Worker client.
- Cloudflare Worker routes for upload, ingestion, conversation creation, and chat.
- Existing document extraction, chunking, embedding, verification, semantic retrieval, and keyword fallback.
- PostgreSQL tables for documents, extracted content, chunks, embeddings, Workspaces, conversations, messages, source citations, message context, processing jobs, and Forget/redaction.
- A model-first, provider-second router in `model_route/ai-router.mjs`.

The checked-in base schema inspected for this specification contains no dedicated RIL entity, claim, relationship, evidence, or review tables. The frontend has no Research route or RIL service methods in the inspected source.

**Important:** repository inspection is not a live database or deployment audit. The repository's historical staging review describes migrations 001–010 as present at that earlier inspection and identifies a Chat history/redaction mismatch. The current checked-in tree also contains `011_keyword_search_or_fallback.sql`. The actual live migration ledger, current deployed Worker bundle, and production behavior have not been freshly verified for this specification. The current project-access restriction also means the Nodus Supabase project must not be queried or modified during this work. Resolve those facts through an explicitly authorized verification step before implementation.

---

## 2. Implementation principles

1. Reuse the current Vault, extraction, chunking, embeddings, retrieval, citation lineage, authentication, and model router.
2. Do not create a second RAG pipeline, graph database, vector store, or autonomous agent network.
3. Keep the initial RIL model relational and structured-first. Graph-style traversal is an application operation over typed relational records.
4. Treat source passages as evidence, not as automatically approved knowledge.
5. Keep extracted candidates separate from approved knowledge.
6. Require explicit approval for uncertain identity resolution, relationships, cross-Workspace links, and material corrections.
7. Preserve conflicting claims and prior interpretations. Newer evidence does not automatically erase older evidence.
8. Never use an RIL relationship as an access grant.
9. Keep Chat and Research Mode as separate product experiences. Both may call the same internal RIL services directly.
10. Run reasoning progressively and on demand. Do not continuously analyze the entire Vault.
11. Avoid paid model dependencies by default. Reuse eligible existing free-first model/provider routes.
12. Do not make a generated research report authoritative knowledge merely because it was generated or saved.

---

## 3. Minimum data model

### 3.1 Model overview

The first release uses five RIL tables. These are durable records, not five separate intelligence engines.

| Table | Responsibility |
|---|---|
| `ril_entities` | Identifiable subjects: people, groups, organizations, places, events, concepts, components, institutions, and other domain-neutral subjects. |
| `ril_claims` | Assertions about a subject, state, event, property, interpretation, or proposition. |
| `ril_relationships` | Typed connections between two entities. |
| `ril_evidence` | Source-backed evidence attached to exactly one entity, claim, or relationship. |
| `ril_reviews` | Append-only record of approval, rejection, deferral, and correction decisions. |

Entity mentions are represented as `ril_evidence` rows with evidence kind `mention`, preserving the exact surface text and source location. This avoids a separate mention table in v1 while retaining the ability to find multiple references to an entity.

Events and concepts are represented as entities with appropriate `entity_type` values. This allows relationships to connect people, events, organizations, concepts, and other subjects through one consistent model.

### 3.2 Common ownership and scope

Every RIL record must carry:
- `id uuid primary key`.
- `owner_id uuid not null`.
- `scope_type text not null`, constrained to `vault` or `workspace`.
- `workspace_id uuid null`.
- `created_at timestamptz not null`.
- `updated_at timestamptz not null` where the row is mutable.

Scope invariant:
- `scope_type = 'vault'` requires `workspace_id IS NULL`.
- `scope_type = 'workspace'` requires a non-null Workspace owned by the same owner.
- Child records inherit the same owner and scope as their parent.
- Composite foreign keys must prevent cross-owner and cross-scope references.
- RLS must be enabled on all owner-facing RIL tables.
- Browser roles must not be able to approve, promote, merge, or create model-generated knowledge directly. Those operations go through authenticated Worker endpoints and narrowly granted database functions.

Do not store a user-supplied `owner_id` as an authority. The Worker derives the user from the verified bearer token; database functions derive the owner from `auth.uid()` or an explicitly verified backend-only call pattern already used by the project.

### 3.3 `ril_entities`

Required fields:
- `id`, `owner_id`, `scope_type`, `workspace_id`.
- `canonical_name text not null`.
- `entity_type text not null`.
- `description text null`.
- `aliases jsonb not null default '[]'`.
- `status text not null`: `proposed`, `approved`, `rejected`, `merged`, `superseded`.
- `merged_into_entity_id uuid null` for an explicitly approved merge only.
- `created_at`, `updated_at`.

Rules:
- Entity type is domain-neutral; do not hard-code a fictional, business, or technical taxonomy as the only allowed set.
- The model may propose a canonical name and aliases, but an uncertain match to an existing entity must remain a separate candidate until reviewed.
- An approved merge must preserve the losing entity's identity and review history; it must not hard-delete the source entity.
- Alias matching is a candidate-discovery aid, never proof of identity.
- Entity attributes that change over time should normally be represented by claims with temporal context, not silently overwritten in `description`.

### 3.4 `ril_claims`

Required fields:
- `id`, `owner_id`, `scope_type`, `workspace_id`.
- `subject_entity_id uuid null`.
- `claim_type text not null`.
- `claim_text text not null`.
- `status text not null`: `proposed`, `approved`, `rejected`, `disputed`, `superseded`.
- `confidence_class text not null`: `direct`, `corroborated`, `strong_inference`, `tentative`, `unresolved`.
- `time_kind text not null`: `exact`, `approximate`, `range`, `relative`, `unknown`.
- `valid_from date null`, `valid_to date null`, `time_expression text null`.
- `created_at`, `updated_at`.

Rules:
- A claim is one meaningful assertion, not a generated paragraph containing many unrelated facts.
- `subject_entity_id` is optional for general propositions; when present it must reference an entity in the same owner and scope.
- `valid_from` and `valid_to` are nullable. Never invent a date to fill them.
- If the source gives only a relative phrase (for example, “several years later”), preserve it in `time_expression`; do not fabricate a calendar date.
- `confidence_class` describes evidence support, not the model's subjective certainty or the user's approval.
- Approval changes the record's governance status; it does not upgrade its evidence strength.
- A contradiction should normally be represented as a separate claim with its own evidence and status, not by overwriting the first claim.

### 3.5 `ril_relationships`

Required fields:
- `id`, `owner_id`, `scope_type`, `workspace_id`.
- `from_entity_id uuid not null`.
- `to_entity_id uuid not null`.
- `relationship_type text not null`.
- `description text null`.
- `status text not null`: `proposed`, `approved`, `rejected`, `disputed`, `ended`, `superseded`.
- `confidence_class text not null`.
- `time_kind text not null`, `valid_from date null`, `valid_to date null`, `time_expression text null`.
- `created_at`, `updated_at`.

Rules:
- Both endpoints must be entities belonging to the same owner and scope.
- Relationship type is open vocabulary in v1, with normalization and duplicate detection in application logic. Do not make an exhaustive fixed enum of every possible relationship.
- Direction matters where the relation is directional. The UI and prompts must not silently reverse “created by” into “created”.
- A relationship may change or end. Preserve its earlier state and review history.
- Relationships between relationships are deferred. A relationship can still connect event and concept entities because those are entity types.
- A proposed relationship is not traversable as established knowledge in ordinary Chat context unless the operation explicitly asks to inspect candidates.

### 3.6 `ril_evidence`

Required fields:
- `id`, `owner_id`, `scope_type`, `workspace_id`.
- Exactly one target: `entity_id`, `claim_id`, or `relationship_id`.
- `evidence_kind text not null`: `mention`, `supports`, `challenges`, `context`, `user_confirmation`.
- `document_id uuid null`, `chunk_id uuid null`.
- `quote text null`.
- `start_offset integer null`, `end_offset integer null`.
- `source_note text null`.
- `created_at timestamptz not null`.

Rules:
- Exactly one target foreign key must be non-null. Enforce this with a database CHECK constraint.
- Document evidence must reference a live, non-deleted document and a chunk belonging to that document and owner. Use composite foreign keys matching the existing chunk/document ownership pattern.
- A document-backed evidence row must include both `document_id` and `chunk_id`; do not store an untraceable quote.
- Quote text is a short supporting excerpt, not a replacement for the source. The original chunk remains authoritative.
- Preserve chunk page/heading metadata through the existing chunk record; do not duplicate it as independent truth.
- Evidence can support or challenge the same claim. Do not force one side to win.
- `user_confirmation` is permitted only when the user explicitly confirms a specific candidate or correction through a review action. It must not be inferred from silence, a casual follow-up, or model wording.
- Do not ingest historical assistant answers as independent source evidence.
- Until the Chat history/redaction mismatch is corrected and verified, conversation messages must not be used as durable RIL evidence or RIL retrieval context.

### 3.7 `ril_reviews`

Required fields:
- `id`, `owner_id`.
- Exactly one target: `entity_id`, `claim_id`, or `relationship_id`.
- `action text not null`: `approve`, `reject`, `defer`, `correct`, `merge`, `reopen`.
- `previous_status text null`, `new_status text null`.
- `note text null`.
- `created_at timestamptz not null`.

Rules:
- Review rows are append-only. No update/delete permission for the browser.
- A review action and the corresponding target status change must occur atomically in one database transaction.
- Rejected and deferred candidates remain inspectable; rejection is not source deletion.
- A correction creates a new version/record or a new claim and marks the prior record appropriately. It must not erase the previous interpretation.
- Merge is a distinct, explicit action. It must create an auditable mapping and retain both original entity IDs.
- No bulk “approve all” operation in v1. The UI may allow the user to approve a deliberately selected group, but each target must receive its own review event and be independently validated.

### 3.8 Why there is no separate graph database

The initial model is relational. Entity IDs and typed relationship rows provide graph-ready structure. Bounded multi-hop traversal can be performed by a Worker service using indexed SQL queries and a strict hop/result limit.

Do not add Neo4j, a graph service, a second vector store, or a graph-specific paid dependency for v1.

---

## 4. Data integrity, indexing, and security

### 4.1 Foreign keys and constraints

All RIL tables must use composite ownership references:
- `(id, owner_id)` unique keys on parent records.
- Composite foreign keys from children to parents.
- Composite scope keys or equivalent constraints to prevent a Workspace record from referencing a parent in another Workspace.
- Workspace foreign keys must verify the same owner.
- Evidence foreign keys must verify the source document and chunk belong to the same owner.
- Exactly-one-target checks on evidence and review rows.
- Non-negative source offsets and `end_offset >= start_offset` when both exist.
- Date-range checks where both dates are present.
- Merge target cannot equal the source entity.

Do not rely on RLS alone for cross-record integrity. Foreign keys and transactional functions must enforce it too.

### 4.2 RLS and grants

- Enable RLS on every RIL table.
- Authenticated users may read only their own RIL records, subject to scope policy.
- Authenticated browser writes should be limited to explicit user-facing operations that are safe to perform directly. Prefer Worker-mediated review operations.
- Revoke broad table writes from `anon` and `authenticated` by default; grant only what the existing app requires and what has been reviewed.
- Worker service-role access remains server-side only. Never expose service-role or provider keys in Vite variables.
- SECURITY DEFINER functions must set an empty or otherwise tightly controlled `search_path`, validate owner and scope, and receive explicit execute grants.
- Test two-owner isolation, Workspace isolation, cross-scope references, and direct RPC misuse.

### 4.3 Indexes

Minimum indexes:
- `(owner_id, scope_type, workspace_id, status)` for entities, claims, relationships.
- `(owner_id, canonical_name)` for entity lookup.
- `(owner_id, from_entity_id)` and `(owner_id, to_entity_id)` for relationship traversal.
- `(owner_id, subject_entity_id)` for claim lookup.
- `(owner_id, document_id, chunk_id)` for evidence provenance.
- `(owner_id, target_id)`-equivalent indexes for each concrete evidence target column.
- `(owner_id, created_at)` for review history.

Add indexes only after confirming actual query patterns and explain plans. Do not create speculative vector indexes for entities or claims in v1.

### 4.4 Forget and source deletion

RIL must integrate with the existing Forget lifecycle.

When a document is forgotten:
1. Existing Forget safeguards and redaction evaluation remain authoritative.
2. RIL evidence rows referencing that document/chunks must be deleted or invalidated in the same controlled cleanup lifecycle.
3. Affected entities, claims, and relationships must be marked for reassessment if their remaining evidence is insufficient.
4. No dependent record may continue to cite a deleted chunk.
5. A record supported by multiple independent sources may remain, but its evidence strength and review status must be reassessed.
6. The cleanup must be idempotent and safe after partial failure.

Do not cascade-delete an entire entity, claim, or relationship merely because one evidence row is removed. Reassess surviving evidence. The exact integration point must be designed against the existing `begin_forget` / redaction / `finish_forget` transaction and worker lifecycle before migration approval.

---

## 5. RIL service architecture

### 5.1 Internal modules

Implement RIL as modules inside the existing Cloudflare AI/API Worker, not as a separate service.

Proposed module boundaries:
- `ril/scope.mjs` — validate allowed scope and Workspace ownership.
- `ril/retrieve.mjs` — reuse existing semantic/keyword retrieval and fetch approved structured records.
- `ril/extract.mjs` — ask the selected model to extract candidate entities, claims, relationships, and source anchors.
- `ril/validate.mjs` — deterministic validation of model output, source IDs, scope, cardinality, types, and size limits.
- `ril/review.mjs` — perform approved/rejected/deferred/corrected state transitions through transactional database functions.
- `ril/discover.mjs` — bounded identity candidates, relationship traversal, multi-hop chains, gap/contradiction/dependency discovery.
- `ril/context.mjs` — build compact evidence-linked RIL context for Chat or Research.
- `ril/prompts.mjs` — versioned task instructions and JSON output contracts.

These names are proposed organization, not claims about existing files. Keep modules small and testable. Do not create an agent-per-module architecture.

### 5.2 Responsibility split

**Database and deterministic code**
- Persist records and immutable review history.
- Enforce owner/scope boundaries and foreign keys.
- Validate evidence IDs against retrieved source material.
- Enforce status transitions and approval.
- Bound traversal, output sizes, and query counts.
- Preserve history and support Forget cleanup.
- Reject malformed model output.

**AI model**
- Identify possible entities and claims from evidence.
- Suggest aliases and identity candidates.
- Propose relationship types and interpretations.
- Compare source passages, identify conflicts and gaps.
- Explain possible causal chains, patterns, and system-level interpretations.
- Produce Research Mode prose and hypotheses.

**RIL orchestration**
- Select scope and allowed retrieval set.
- Retrieve source passages and approved knowledge.
- Ask the model for a bounded task.
- Validate the response and its evidence references.
- Separate source-established claims from inference and hypothesis.
- Return reviewable candidates or a traceable reasoning result.

The database does not “reason.” The model does not get to override database rules.

### 5.3 Extraction contract

Extraction is on-demand in v1. Do not automatically run an expensive full-Vault analysis after every upload.

Input:
- Authenticated owner (derived by Worker).
- Scope: `vault` or `workspace`.
- Workspace ID when scope is Workspace.
- One or more selected ready documents, or a bounded set of retrieved chunks.
- Extraction task version.

Model output must be strict JSON with:
- `entities[]`: candidate name, type, short description, aliases, source evidence references.
- `claims[]`: claim text, optional subject entity candidate reference, claim type, temporal expression, confidence class, evidence references.
- `relationships[]`: source and target entity candidate references, relationship type, description, temporal expression, confidence class, evidence references.
- `unresolved[]`: ambiguous references, unsupported links, missing context, or source conflicts.

Validation requirements:
- Every source reference must point to a chunk included in the request's retrieved evidence set.
- Every quoted excerpt must be present in that chunk (or match a validated substring under a documented normalization rule).
- No source reference may cross owner or selected scope.
- IDs created within one response must be internally consistent.
- Unknown enum-like values are normalized or rejected; do not silently coerce them to a different meaning.
- Reject over-limit arrays, oversized text, invalid dates, and malformed JSON.
- A model response is never inserted as approved knowledge. All extracted records begin as `proposed`.

### 5.4 Duplicate and identity candidate handling

Before inserting proposed entities:
1. Normalize candidate names for comparison only (case, whitespace, punctuation, Unicode normalization).
2. Search existing entities within the permitted owner/scope.
3. Compare canonical names, aliases, and relevant evidence context.
4. If identity is clear from exact approved alias or exact source reference, attach a mention to the existing entity only when the matching rule is deterministic and previously approved.
5. Otherwise create a separate proposed entity and present a possible-match suggestion.
6. Never merge two approved entities solely because the model says they are the same.

Fuzzy similarity is a discovery signal, not an identity decision.

### 5.5 Multi-hop discovery

Initial limits:
- Maximum hop depth: 3.
- Maximum candidate nodes returned: 30.
- Maximum evidence passages assembled: 20.
- Maximum relationships per node expanded: 10.
- Only approved relationships participate in ordinary established-knowledge traversal.
- Proposed/disputed relationships may be inspected in a dedicated “include suggestions” operation and must be visibly labeled.
- Every returned path includes the ordered relationship IDs, entity IDs, evidence IDs, and source citations.
- Stop traversal when the budget is exhausted; return a partial result with a limit notice rather than silently omitting that a bound was reached.

These are conservative starting limits and must be benchmarked. They are not a promise of unlimited graph analysis.

### 5.6 Confidence and epistemic labels

Use explainable qualitative classes:
- **Direct:** explicit source support.
- **Corroborated:** supported by multiple sufficiently independent sources.
- **Strong inference:** not stated directly, but supported by a clear evidence chain.
- **Tentative:** plausible but incomplete or weakly supported.
- **Unresolved:** evidence conflicts or is insufficient.

The model may recommend a class; deterministic validation checks evidence references and the number/source independence of evidence records where feasible. Do not calculate arbitrary percentage confidence in v1. Do not treat repeated copies of one source as independent corroboration.

---

## 6. Worker API contracts

All endpoints require the existing bearer-token authentication pattern. The Worker derives the owner from the verified token. Never accept `owner_id` from request JSON.

### 6.1 `POST /v1/ril/extract`

Purpose: create proposed structured knowledge from a bounded source selection.

Request:
```json
{
  "scope": "vault",
  "workspaceId": null,
  "documentIds": ["uuid"],
  "mode": "document"
}
```

Rules:
- `scope` is `vault` or `workspace`.
- Workspace scope requires a valid Workspace ID.
- Document IDs must be owned by the caller, ready, non-deleted, and within the selected scope.
- Maximum document count and chunk budget must be configurable constants with conservative defaults.
- Repeated requests with the same idempotency key and same payload must not create duplicate candidates.
- Return proposed candidate IDs, counts, warnings, and a traceable source list.
- Do not return or write approved records from this endpoint.

Response shape:
```json
{
  "status": "completed",
  "candidateCounts": {
    "entities": 0,
    "claims": 0,
    "relationships": 0
  },
  "candidates": [],
  "warnings": [],
  "sources": []
}
```

### 6.2 `POST /v1/ril/review`

Purpose: record an explicit user decision on one or a deliberately selected set of candidates.

Request:
```json
{
  "decisions": [
    {
      "kind": "entity",
      "id": "uuid",
      "action": "approve",
      "note": null
    }
  ]
}
```

Allowed actions: `approve`, `reject`, `defer`, `correct`, `merge`, `reopen`.

Rules:
- Every target must be owned by the caller and visible in the selected scope.
- Merge requires a source entity ID and target entity ID, with both entities owned by the caller and scope-compatible.
- Correction payloads must be validated against the target kind and must preserve prior content/history.
- A batch is atomic by default. If any decision fails validation, no decision in that batch is applied. The UI should encourage small selected batches.
- The database writes a review event and updates target status transactionally.
- No “approve everything” shortcut.

### 6.3 `POST /v1/research`

Purpose: run a distinct instruction-driven research task using existing retrieval and shared RIL services.

Request:
```json
{
  "instruction": "Investigate the subject and explain its significance.",
  "scope": "vault",
  "workspaceId": null,
  "format": "analytical_report",
  "length": "long",
  "audience": null,
  "tone": null,
  "includeSuggestions": false
}
```

Required:
- `instruction` (non-empty, bounded).
- `scope`.
- `workspaceId` when Workspace scope is selected.

Optional fields have safe defaults. The user must be able to submit a useful research task without filling out a long form.

Response:
- Structured Markdown or a typed block list for rendering.
- Source ledger containing the exact documents/chunks used.
- Separate arrays/sections for documented facts, inferences, interpretations, general context, hypotheses, and unknowns.
- Warnings for insufficient evidence, incomplete retrieval, or generation limits.
- Model/provider metadata safe for display.
- No automatic database promotion or permanent save.

### 6.4 Existing Chat endpoint

Do not route Chat through Research Mode. Preserve the existing `POST /v1/chat` product contract and normal concise Q&A behavior.

RIL context may be added to Chat only after:
- Approved RIL records exist.
- The records are filtered to the exact requested scope.
- Every added assertion retains its evidence IDs and source citations.
- Candidate/disputed records are excluded by default.
- The existing Chat history/redaction safety mismatch has been corrected and verified before conversation history is used as RIL material.

---

## 7. Research Mode orchestration

### 7.1 Research pipeline

1. Authenticate user and validate scope.
2. Parse instruction into a bounded task type: investigate, compare, synthesize, explain, timeline, dossier, or create an editorial/analytical artifact.
3. Build a retrieval plan from instruction terms, named entities, related terms, and approved RIL context.
4. Reuse existing vector retrieval and keyword fallback. Do not re-embed Vault documents.
5. Optionally run bounded second-pass retrieval when the first pass reveals a clear evidence gap.
6. Assemble a source ledger with document, chunk, page, heading, and exact citation identifiers.
7. Retrieve approved entities, claims, and relationships only from the selected scope.
8. Run bounded RIL discovery when it materially helps answer the instruction.
9. Generate the research output using the dedicated Research task instruction.
10. Validate cited source IDs, evidence labels, scope, response size, and required output sections.
11. Return the artifact and source ledger. User chooses whether to copy/export it.

### 7.2 Required epistemic distinctions

Every substantial research output must distinguish:
- **Source-established:** directly supported by selected Nodus source passages.
- **User-established:** explicitly confirmed by the user; identify as user-provided rather than document evidence.
- **Cross-source inference:** conclusion derived by connecting multiple source details; show the chain.
- **Analytical interpretation:** reasoned reading or explanation; label it and explain the basis.
- **General context:** model knowledge not established by selected Nodus sources; label clearly.
- **Hypothesis:** plausible possibility requiring confirmation; state what evidence could test it.
- **Unknown / unsupported:** the selected material does not establish the point.

A source citation must never be attached to a claim that the cited passage does not support. General model knowledge must not receive fabricated Nodus citations.

### 7.3 Research model routing

Extend the existing model-first/provider-second router with a dedicated task class such as `research` and, if needed, `knowledge_extraction`.

Requirements:
- Reuse the current model registry and provider credential handling.
- Keep free-first and data-class restrictions intact.
- Do not introduce a paid fallback for personal Vault data.
- Give Research a separate generation budget and task prompt; do not silently change Chat routing.
- Record model/provider, prompt version, retrieval limits, and failure reason in safe operational metadata.
- Respect provider timeouts and output-token limits. If the provider cannot complete the requested length, return an explicit partial/limit result rather than claiming a complete report.
- Multi-stage generation may be introduced only if a single bounded request proves insufficient. Do not add autonomous agent orchestration.

### 7.4 Persistence

For the first usable release, Research output is returned to the user and can be copied/exported. Do not add a research-run/artifact table unless implementation demonstrates a real need for:
- Resume after interruption.
- Durable report history.
- User-requested saved artifacts.
- Reliable long-running/background work.

If persistence is later approved, it must be an explicit user action and the artifact must retain its source ledger, prompt/task version, model metadata, and generated timestamp. Saving a report does not approve its claims as knowledge.

---

## 8. Frontend integration

### 8.1 Research page

Add a dedicated route and navigation entry, separate from Chat and Second Brain.

Proposed route: `/research`.

Minimum UI:
- Instruction-first text area.
- Scope selector: Vault or one selected Workspace.
- Optional compact controls for format, length, tone, and audience.
- Run action and visible progress/error state.
- Structured report renderer with citations.
- Clear visual separation between documented evidence and interpretation.
- Copy/export action.
- No automatic “save to knowledge” or “approve all” action.

Do not turn Research into a long mandatory wizard.

### 8.2 RIL review surface

The first review surface can live within the existing Second Brain area, but it must not imply that Research reports themselves are approved knowledge.

Minimum review capabilities:
- List proposed entities, claims, and relationships.
- Show exact source excerpts and source locations.
- Show possible duplicate/identity matches without merging them.
- Show uncertainty and conflicts.
- Approve, reject, defer, correct, or merge where applicable.
- Show review history and current status.
- Allow a selected group to be reviewed as individual decisions.
- Make scope visible.

### 8.3 Frontend service layer

Extend `src/lib/backend.ts` with typed methods for:
- `extractRilCandidates(...)`
- `reviewRilCandidates(...)`
- `runResearch(...)`

Use the existing authenticated `apiPost` pattern and idempotency-key behavior where the operation is retryable. Do not call the model provider directly from the browser.

### 8.4 Chat integration

Do not redesign Chat as part of the Research release. Its scope selector currently exposes Vault and disabled Workspace options in the inspected UI; Workspace scope must not be marked usable until the end-to-end UI, conversation binding, retrieval, and isolation tests pass.

---

## 9. Migration and rollout plan

### Phase 0 — pre-implementation verification

Must happen before SQL or code work:
1. Confirm the owner-authorized target project and environment. Do not access Nodus Supabase until the owner explicitly restores that permission.
2. Read the actual migration ledger and compare migration contents with repository files when authorized.
3. Confirm whether migration 011 is applied and reconcile its repository/live naming.
4. Reconfirm the current deployed Worker version and source parity when authorized.
5. Resolve the known Chat history/redaction mismatch before conversation history is considered RIL evidence.
6. Establish populated Workspace test fixtures in an authorized non-production environment.
7. Confirm current Forget transaction and worker cleanup boundaries for evidence deletion.
8. Benchmark existing retrieval and model limits; do not assume provider output capacity.

Exit condition: implementation target, migration baseline, and critical safety prerequisites are documented and approved.

### Phase 1 — RIL schema foundation

Proposed next migration number: **012**, only if the actual migration ledger confirms 011 is already applied and no newer migration exists. The number is provisional; never choose it from repository filename alone.

Create the five RIL tables, constraints, RLS, grants, indexes, and narrowly scoped transactional review functions.

Do not create:
- Graph database.
- Entity embedding table.
- Separate RIL vector index.
- Research artifact table.
- Background autonomous research queue.

Tests must pass locally before any authorized staging application.

### Phase 2 — extraction and review

Implement extraction, strict output validation, evidence insertion, duplicate suggestions, and review workflows.

Initial extraction should be user-triggered for selected documents or a bounded Workspace/Vault operation. It must not run on every upload by default.

### Phase 3 — Research Mode MVP

Implement Research route, typed frontend service, dedicated Worker endpoint, Research task prompt, evidence ledger, epistemic labels, and copy/export.

Initially Research may work from source retrieval without requiring a populated RIL. It must degrade gracefully when no approved structured knowledge exists.

### Phase 4 — shared RIL context and discovery

Add approved RIL records to Research context, then add opt-in RIL context to Chat. Implement bounded multi-hop discovery and candidate review.

Do not make Chat dependent on Research Mode.

### Phase 5 — refinement

Only after actual use:
- Add durable research artifact history if needed.
- Add more sophisticated temporal comparison.
- Add broader dependency-impact review.
- Add cross-Workspace discovery after access behavior is verified.
- Tune traversal and retrieval limits from measured usage.

---

## 10. Test specification

### 10.1 Database and authorization

- Owner A cannot read, insert, update, review, or link Owner B's RIL records.
- A Workspace-scoped row cannot reference another Workspace's entity or claim.
- Vault and Workspace scope constraints reject malformed combinations.
- Authenticated browser cannot directly approve, merge, or promote model-generated records.
- Evidence cannot reference a chunk from another document or owner.
- Evidence cannot cite a deleted or deleting document.
- Review event and target status update are atomic.
- Review history cannot be edited or deleted by the browser.
- Merge retains the original entity and records the approved target.
- Forget removes evidence for deleted source material and triggers reassessment without deleting unrelated surviving knowledge.
- Repeated cleanup is safe and idempotent.

### 10.2 Extraction and validation

- Model output with unknown chunk IDs is rejected.
- A quote not present in the referenced chunk is rejected.
- Cross-owner and out-of-scope source references are rejected.
- Duplicate names create candidate matches, not silent merges.
- Uncertain identity remains proposed.
- Multiple source perspectives are retained.
- Conflicting claims remain separately inspectable.
- Invalid JSON, oversized arrays, invalid date ranges, and missing required fields fail safely.
- Retrying the same idempotent request does not duplicate candidates.

### 10.3 Review workflow

- Approve changes only the selected target and creates one review event.
- Reject/defer preserves the candidate and evidence.
- Correct preserves prior content/history.
- Merge requires explicit source and target selection.
- Batch review is atomic.
- A rejected candidate cannot appear as established knowledge in ordinary Chat context.
- Approval does not increase confidence class.

### 10.4 Retrieval and RIL reasoning

- Vault scope sees only the owner's Vault-eligible records.
- Workspace scope sees only records and source evidence permitted by that Workspace.
- Cross-Workspace suggestions do not expose private source excerpts outside the selected/authorized scope.
- Multi-hop path returns every intermediate edge and evidence reference.
- Proposed/disputed edges are excluded by default.
- Hop, node, relationship, and evidence limits are enforced.
- Traversal reports when a limit truncates results.
- Repeated copies of one source do not count as independent corroboration.

### 10.5 Research Mode

- A simple instruction works without optional controls.
- Source-established facts have valid citations.
- General context is not presented as Nodus source evidence.
- Inferences show their evidence chain.
- Hypotheses and unknowns are labeled.
- Research cannot retrieve outside the selected scope.
- Research failure does not create a completed artifact.
- Partial provider output is labeled partial.
- Chat behavior and Chat endpoint remain independent.
- Research output is not automatically promoted to RIL.

### 10.6 Regression

Run the existing repository commands:
- `npm run typecheck`
- `npm test`
- `npm run build`

Run existing SQL core, policy, repair, concurrency, mutation, and Forget tests in the supported local Postgres environment. Add RIL tests without weakening or deleting existing assertions.

A passing local test suite is not proof of live deployment correctness.

---

## 11. Operational budgets and failure behavior

Initial conservative defaults, subject to measurement:
- Extraction: selected documents only; cap total chunks and text size per request.
- Research retrieval: maximum 20 evidence passages in the final context, with bounded second-pass retrieval.
- Multi-hop traversal: depth 3, 30 nodes, 10 outgoing candidate relationships per node.
- Research response: use the provider's safe output limit; never promise a word count the selected model cannot reliably produce.
- Request retries: retry only safe/idempotent operations; do not duplicate candidate rows or review actions.
- Timeouts: return a clear retryable error or explicit partial result; never report success for incomplete work.
- Logging: record operation type, duration, model/provider, scope category, counts, and sanitized error code. Do not log source text, user prompts, access tokens, or secrets by default.

Do not introduce a paid queue, graph service, or new storage product to meet these initial budgets.

---

## 12. Owner decisions — approved

**Owner approval recorded: 15 December 2026.** The owner explicitly agreed with all five proposed decisions below. These are now settled product/technical decisions for the implementation plan; they do not authorize implementation by themselves.

1. **Extraction scope — approved:** Support both selected-document extraction and an explicitly requested Workspace-level extraction. Keep each operation bounded and make its scope visible.
2. **Vault-wide knowledge — approved:** Initial extraction is anchored to selected documents. Vault-wide scope is used only when explicitly requested; do not silently sweep the entire Vault.
3. **User-confirmed facts — approved:** Allow explicit user-confirmed facts in the review UI. Store them as user-confirmation evidence, distinct from document-backed evidence.
4. **Research persistence — approved:** Do not persist Research reports as durable artifacts in v1. Provide copy/export first. A future persistence feature requires a separate product decision.
5. **Chat integration — approved:** Research Mode comes first. Integrate approved RIL context into Chat only after Research Mode validates the shared context format and regression tests pass. Chat and Research remain separate experiences and both call shared RIL services directly.

These decisions close the five open product questions from the original draft. Remaining implementation details, repository/live-environment verification, migration review, and release authorization are still required before coding or deployment.

---

## 13. Definition of done

The first RIL + Research release is acceptable only when:
- The five-table RIL foundation is installed through a reviewed migration on the explicitly authorized target.
- Owner and Workspace isolation are proven by tests.
- Source evidence is traceable to exact chunks and citations.
- Proposed knowledge remains separate from approved knowledge.
- Review decisions are auditable and reversible through new review events, not destructive edits.
- Forget removes invalid evidence and triggers targeted reassessment.
- Research Mode is a separate route and endpoint.
- Research outputs distinguish evidence, inference, interpretation, general context, hypotheses, and unknowns.
- Research and Chat use shared RIL services directly without routing through one another.
- Existing Chat, retrieval, ingestion, and Forget regression suites pass.
- Deployment and live behavior are independently verified after explicit release approval.

**Final status:** Technical design drafted. No code, schema, database, configuration, or deployment changes authorized.

**Authored: Steven R.**  
**Co-author: GPT-6 — Author reviewed.**
