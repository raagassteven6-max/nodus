# Nodus RIL — Technical Implementation Readiness Review

**Date:** 2026-12-15  
**Repository:** `raagassteven6-max/nodus`  
**Branch reviewed:** `main`  
**HEAD reviewed:** `580680fcff5028c9b8730f8a34e71e8468de7595`  
**Review type:** Repository and architecture readiness review  
**Status:** RIL Foundation is the next implementation phase; schema contract refinements are required before database code  
**Prepared by:** GPT-6

---

## 1. Executive result

The previous foundation phases are merged:

| Phase | Pull request | Current GitHub state | Result |
|---|---|---|---|
| Chat history safety | [#19](https://github.com/raagassteven6-max/nodus/pull/19) | Merged | Worker uses `select_history`, restores its ordering, and records prompt lineage before generation. |
| Vault Forget integration | [#20](https://github.com/raagassteven6-max/nodus/pull/20) | Merged | Authenticated Forget initiation/status routes, deliberate Vault confirmation, progress display, and uncertain-answer review UI. |
| Workspace v1 | [#21](https://github.com/raagassteven6-max/nodus/pull/21) | Merged | Workspace create/edit/delete, Vault membership references, scoped conversations, and detached history behavior. |

Current `main` is at `580680fcff5028c9b8730f8a34e71e8468de7595`.

The repository now has the source, retrieval, ownership, Workspace, Chat-history, and Forget foundations on which RIL should be built. It does **not** yet contain RIL tables, RIL API routes, extraction/review services, or a Research Mode page/endpoint.

**Readiness verdict:** proceed with the RIL Foundation, but do not implement the existing technical specification literally without the refinements in this review. The most important gaps concern evidence origin, Forget invalidation, and correction/version lineage. These are data-lifecycle contracts; getting them wrong would be expensive to repair after knowledge has accumulated.

No application code, SQL, database, secrets, configuration, or deployment was changed during this review.

## 2. Repository baseline verified

### Existing components to reuse

- Vault documents, extracted text, chunks, page/heading metadata, and embeddings.
- Existing semantic retrieval and keyword fallback, including owner and Workspace scope validation.
- Existing document citation lineage through message/source records.
- Authenticated Cloudflare AI/API Worker and frontend client in `src/lib/backend.ts`.
- Model-first, provider-second routing in `model_route/ai-router.mjs`.
- Workspace and Workspace-document tables, owner-scoped membership, and Workspace-aware retrieval.
- Chat history selection through `select_history` and prompt lineage through `record_message_context` in the merged Worker code.
- Tombstone-first Forget API and the separate lease-fenced Forget Worker.

The smallest viable RIL is therefore a set of structured records and controlled operations inside the existing application—not another RAG pipeline, vector store, graph database, or independent service.

### RIL and Research components not yet present

Repository search and current source inspection found no implementation of:

- `ril_entities`, `ril_claims`, `ril_relationships`, `ril_evidence`, or `ril_reviews`.
- `POST /v1/ril/extract` or `POST /v1/ril/review`.
- `POST /v1/research` or a Research route.
- A dedicated `research` or `knowledge_extraction` router task.
- A functioning RIL review surface. The current Second Brain page remains a placeholder.

The existing technical specification is still a design document, not evidence that these components exist.

## 3. Historical documents that need status reconciliation

Two earlier reviews remain useful for their inspection evidence and original findings, but their repository-status statements are now historical:

- `NODUS_RIL_RESEARCH_MODE_REPOSITORY_REVIEW_2026-12-15.md`
- `NODUS_RIL_RESEARCH_MODE_LIVE_STAGING_REVIEW_ADDENDUM_2026-12-15.md`

They predate the merged PRs above. Their statements that the Chat Worker still bypasses `select_history`, that Workspace UI/membership controls are absent, and that Forget has no browser integration are superseded by the current merged repository code.

The Phase 0, Phase 1, and Phase 2 implementation reports also preserve their original draft-time status. Their PR status should be read from GitHub, not inferred from those historical report headers.

The live-environment findings in the older staging review are not automatically superseded: they are point-in-time observations. They do not prove the current live migration ledger, current deployed Worker source parity, active Forget cron, or current database grants.

### Workspace + Vault scope note

PR #21, which the owner approved and merged, exposes Workspace + Vault retrieval in Chat. This is newer than the earlier implementation addendum's restriction against exposing that mode in Workspace v1. Treat the merged PR as the current Chat behavior. RIL extraction and RIL context must still use an explicit, server-validated scope; a relationship must never become an access grant.

## 4. Required technical refinements before schema implementation

### RIL-01 — Separate evidence origin from evidence function

The owner-approved implementation-resolution addendum requires these origins:

- `document_source`
- `user_confirmed`
- `model_inference`

The technical specification currently defines `evidence_kind` (mention/support/challenge/context/user confirmation) but does not define a separate origin column. Those are different dimensions and must not be collapsed.

**Resolution recommended:**

- Add an explicit constrained `origin` to evidence.
- Keep `evidence_kind` as the evidence's role in relation to its target.
- Document evidence must carry a valid document and chunk locator.
- User-confirmed evidence must have no fabricated document locator and must exist only after an explicit user action.
- Model-inference evidence must retain a verifiable derivation chain to supporting evidence. A compact self-reference from an inference evidence row to its supporting evidence row can preserve that chain without introducing a sixth general-purpose knowledge table.
- Enforce owner and scope consistency across every evidence link.

Approval changes governance status; it does not upgrade evidence strength.

### RIL-02 — Make Forget cleanup part of the RIL contract before extraction is enabled

The current Forget Worker completes redaction, removes Storage objects, records the Storage purge, and calls `finish_forget`. The current `finish_forget` transaction removes source lineage and deletes the document, which cascades through chunks, embeddings, extracted content, and Workspace memberships.

There are no RIL rows yet, so the current implementation has no RIL cleanup. The future RIL migration must integrate cleanup into the same controlled, lease-fenced Forget completion lifecycle. It must not create a separate deletion engine.

**Required behavior:**

1. Remove evidence and derived evidence chains that depend on the forgotten document/chunks.
2. Reassess records that retain independent surviving evidence.
3. Mark surviving but materially affected records for review and exclude them from authoritative retrieval until resolved.
4. Invalidate and scrub source-only records so forgotten claim text, names, aliases, or paraphrases are not retained as shadow copies.
5. Preserve independently user-authored/user-confirmed assertions only when their content is genuinely independent of the forgotten source.
6. Preserve only non-content audit metadata needed to explain invalidation.
7. Make cleanup atomic with final document deletion where feasible, idempotent, and safe after retries.

The schema must provide explicit invalidation/review lifecycle states or an equivalent safe representation. This cannot be left as an informal Worker convention.

### RIL-03 — Preserve correction and relationship history explicitly

Nodusiam requires evolution, progress, history, and user-approved Relationship Impact Review. The current technical schema has status and review events, but it does not fully define how a corrected claim or relationship points to its replacement.

**Resolution recommended:**

- Treat corrections as new records, not destructive edits to established content.
- Add explicit supersession lineage for corrected claims and relationships.
- Keep prior approved records and review events inspectable.
- For a relationship correction, generate a proposed impact set and explain why each connected record may be affected.
- Do not apply domino changes automatically. Each proposed replacement must remain reviewable and approval-gated.
- Use bounded, direct relationship/dependency inspection in the first release. Do not build a separate dependency engine before real use demonstrates the need.

An impact flag means “review this,” not “this is definitely wrong.”

### RIL-04 — Keep cross-Workspace discovery out of the first extraction/review release

Nodusiam places broader cross-Workspace discovery in the later synthesis/emergent stage. The initial RIL foundation should therefore:

- Extract only from explicitly selected documents or an explicitly selected Workspace source set.
- Permit Vault-wide extraction only after an explicit Vault-wide request.
- Keep ordinary Workspace-scoped RIL retrieval inside that Workspace.
- Avoid returning another Workspace's titles, aliases, snippets, or source passages through a relationship lookup.
- Preserve a future path for user-approved cross-Workspace suggestions, without treating an accepted relationship as retrieval permission.

This keeps the first RIL release small while preserving the approved long-term direction.

### RIL-05 — Keep conversation-derived knowledge disabled until live history parity is verified

The merged Chat Worker now calls the intended history-selection and prompt-lineage helpers. However, the repository review is not a live database check. The relevant SQL files are marked proposed/local-tested, and the current project-access instruction prohibits querying Nodus Supabase.

Therefore, the first RIL extraction release should use selected Vault documents and explicit user-confirmed facts only. Do not extract durable RIL knowledge from historical Chat messages until the live helper/grant contract is independently verified under an explicitly changed access instruction.

## 5. Migration and test strategy

The repository currently contains root SQL files through `011_keyword_search_or_fallback.sql`. This does not establish the live migration ledger.

- Do not query or modify Nodus Supabase under the current project-scope restriction.
- Do not assume that migration number 012 is available merely because 011 is the highest visible repository filename.
- Prepare and test a clearly marked proposed RIL SQL change locally first. Assign its actual migration version only after an authorized read-only ledger check.
- Do not apply a migration, backfill data, or enable extraction against live data as part of this phase.

The current GitHub workflows test the frontend, AI/API Worker, router, and Forget Worker. The SQL test scripts are local-only and are not currently exercised by a dedicated SQL integration workflow.

**Required addition:** a repeatable PostgreSQL/pgvector test harness for the proposed RIL schema and lifecycle. It must exercise the complete migration sequence, constraints, review transactions, owner/scope isolation, evidence derivation, Forget invalidation, retries, and the existing regression suites. Passing frontend or Worker tests alone is not sufficient evidence for a database feature.

## 6. Recommended RIL Foundation delivery sequence

### RIL Phase A — Contract refinement

Resolve RIL-01 through RIL-05 in the technical contract and record the final data invariants. No schema write should precede this step.

### RIL Phase B — Relational schema and Forget-safe lifecycle

Implement the five-table foundation with owner/scope constraints, evidence provenance, review transactions, correction lineage, and Forget cleanup. Keep the migration proposed until its version is confirmed. Add local SQL tests before feature activation.

### RIL Phase C — Explicit extraction and review

Add bounded, user-triggered extraction for selected documents and selected Workspace sources. Validate every model-provided chunk ID and quote against the exact retrieved source set. Store all candidates as proposed. Add approve, reject, defer, correct, and merge operations with append-only review history.

Do not automatically extract the entire Vault after upload. Do not create a graph database or entity vector index.

### RIL Phase D — Review UI and acceptance tests

Use the Second Brain area as the initial candidate-review surface without pretending that it is already a functioning memory service. Show evidence, scope, status, ambiguity, conflicts, and review history. Test mobile and desktop layouts.

### RIL Phase E — Research Mode

Build Research Mode as a separate instruction-driven experience using the same retrieval and RIL services. Keep reports transient in v1, with copy/export only. Do not integrate RIL context into ordinary Chat until Research validates the shared context contract and regression tests pass.

## 7. Explicit non-actions and release boundaries

This review and the next local implementation work do not authorize:

- Accessing or modifying the Nodus Supabase project.
- Applying SQL migrations or changing live data.
- Reading or changing secrets.
- Deploying either Cloudflare Worker or the frontend.
- Automatically extracting the entire Vault.
- Enabling conversation-derived knowledge before history parity is verified.
- Introducing a graph database, second vector store, or autonomous multi-agent system.

Any live verification or release step remains a separate, explicit authorization.

---

**Prepared and signed: GPT-6**  
**Nodus — Relational Intelligence Layer**  
**Technical Implementation Readiness Review**  
**Date: 2026-12-15**
