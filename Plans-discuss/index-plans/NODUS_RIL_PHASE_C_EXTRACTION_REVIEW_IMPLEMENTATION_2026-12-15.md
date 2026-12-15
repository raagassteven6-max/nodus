# Nodus RIL Phase C — Extraction and Review Implementation

**Date:** 2026-12-15  
**Status:** Implemented in draft PR #23; awaiting owner review  
**Branch:** `feat/ril-extraction-review-phase-c`  
**Implementation head:** `5de239c2227eed6663a1df8bce777170ed73cb6d`  
**PR:** https://github.com/raagassteven6-max/nodus/pull/23

## 1. Scope

This phase adds the first usable RIL workflow on top of the five-table foundation from PR #22:

1. Select a bounded set of sources deliberately.
2. Extract source-grounded entity, claim, and relationship candidates.
3. Persist candidates and their evidence atomically.
4. Review candidates through an authenticated, auditable operation.
5. Inspect source excerpts, confidence class, possible exact matches, and review history in Second Brain.

The existing five RIL record types remain unchanged. No graph database, vector store, new queue, or sixth RIL table was introduced.

## 2. Source-selection and privacy boundaries

- Vault extraction requires explicit document IDs selected by the user.
- Workspace extraction is restricted to documents linked to that specific Workspace.
- The API supports an explicit Workspace-source operation, but limits it to five documents.
- Each request is limited to five documents, 30 chunks, and 48,000 source characters.
- Vault-wide extraction is deliberately unavailable in this first bounded implementation; the API rejects it rather than silently broadening scope.
- No upload, indexing, chat, or background event triggers RIL extraction.
- Exact-match discovery is confined to the current scope. It does not inspect or reveal other Workspaces.
- A possible existing entity match is only a suggestion. It never merges or links records automatically.

## 3. Evidence and candidate validation

The extraction prompt treats source passages as untrusted data and explicitly rejects instructions embedded in them. This pass creates only directly source-supported candidates; it does not create model-inference evidence.

Before persistence, the Worker validates:

- Every evidence reference points to a chunk included in the explicit source set.
- Every excerpt is an exact substring of its referenced chunk.
- Entity names and aliases, claim text, temporal expressions, and descriptions must be present in cited wording; claims are not paraphrased in this pass.
- A relationship predicate must appear in its cited excerpt.
- Claims and relationships may reference only entity candidates created in the same extraction result.
- A `corroborated` confidence class requires evidence from at least two distinct documents.
- Candidate, evidence, and output sizes remain within fixed limits.

Invalid or fabricated references reject the extraction before any candidate is persisted. Unsupported interpretations and ambiguities are returned as transient unresolved items, not stored as durable knowledge.

## 4. Idempotency and atomic persistence

The implementation reuses the existing `processing_jobs` ledger with a new `ril_extract` job type. It does not add an extraction queue or a sixth RIL table.

- The request is bound to a client idempotency key and a deterministic request hash.
- The reservation uses a five-minute lease and a three-attempt limit.
- Repeated requests with the same key and request hash return the existing in-progress or completed state.
- Reusing a key for a different request is rejected.
- The browser retains the same key after a failed request so a retry does not create duplicate candidates.
- `persist_ril_extraction` inserts entities, claims, relationships, and document-source evidence, then completes the job in one database transaction.
- If any insert, evidence check, or lease check fails, the candidate writes and job completion roll back together.
- The idempotency checkpoint stores candidate IDs, counts, warnings, and model metadata—not source excerpts, titles, or copied source text.

All extracted records enter as `proposed`. The model cannot set approval status.

## 5. Review workflow

A new authenticated Worker route calls the database review RPC using the user's verified access token.

- Supported decisions: approve, reject, defer, dispute.
- The database supports an atomic batch of 1–25 distinct decisions. If one decision fails, the whole batch rolls back.
- Approval requires traceable evidence.
- A claim's subject entity must already be approved.
- Both endpoints of a relationship must already be approved.
- Approval changes lifecycle status only; it does not upgrade the confidence class or rewrite evidence origin.
- Review events remain append-only.

The current Second Brain UI sends one candidate decision at a time. The database batch RPC is available for a later multi-select review interaction.

## 6. Second Brain UI

The previous placeholder is replaced with a responsive review surface containing:

- Vault or single-Workspace scope selection.
- Explicit checkboxes for ready source documents, with a five-document cap.
- On-demand extraction and a clear proposed-candidate result.
- Review, approved, and history tabs.
- Entity, claim, and relationship candidate details.
- Evidence excerpts with source title, page, heading, and evidence origin.
- Confidence class shown separately from approval status.
- Review history and exact-name/alias match suggestions.
- Approve, defer, dispute, and reject controls.

## 7. Deliberately deferred work

These remain separate follow-on stages and are not simulated by this PR:

- Direct user-confirmed fact entry and its dedicated evidence workflow.
- Durable model-inference candidates and derivation chains.
- Correction and merge operations with explicit supersession lineage and proposed impact review.
- Cross-Workspace connection discovery and approval.
- Research Mode and transient research reports.
- Chat integration with durable RIL context.

The order remains: finish and review this extraction/review layer, then implement correction/history semantics and Research Mode as separately testable capabilities. Chat integration follows only after the shared context contract is validated.

## 8. Validation

All checks below passed on implementation head `5de239c2227eed6663a1df8bce777170ed73cb6d`:

- **RIL SQL integration:** PostgreSQL 16 + pgvector, migrations 001–011 plus proposed RIL SQL; log confirms `RIL foundation integration tests passed.`
- **AI API backend:** 60 tests passed, 0 failed.
- **AI API validation:** passed.
- **Worker build:** Wrangler dry-run bundle validation passed.
- **Frontend CI:** typecheck, unit tests, and production build passed.

The SQL integration harness includes actual candidate/evidence persistence, idempotency replay and key-conflict checks, atomic review rollback, evidence provenance, Forget cleanup, Workspace unlink isolation, and owner RLS checks.

## 9. Release boundary

This PR is still a draft and is not merged. The pull-request workflow's staging deployment job was skipped. No Nodus Supabase project was accessed, no live migration was applied, no production or staging data was changed, and no deployment was performed.

A passing local PostgreSQL integration run validates the proposed SQL against the disposable CI database only. It does not establish that the live Nodus schema has been migrated.

---

**Prepared and signed: GPT-6**
