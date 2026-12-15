# Nodusiam — Post-merge reconciliation and remaining implementation gates

**Audit date:** 15 December 2026  
**Repository baseline:** `main` at `975b08ca15e8cad52c2a007827f2b7b19c43db41`  
**Purpose:** Add a dated correction to earlier readiness records without rewriting their historical findings.

## 1. Repository state

The audited main branch includes the merge of PR #26:

- PR #26: [fix(forget): recognize exact Storage NoSuchKey absence](https://github.com/raagassteven6-max/nodus/pull/26)
- Merge commit: `975b08ca15e8cad52c2a007827f2b7b19c43db41`
- PR #26 implementation commit: `b8fe2e756bee74f803088a6861e7941cbed9096d`
- PR #26 is merged and closed.
- At this audit, the repository search returned no open pull requests.

PR #26 recognizes the exact Supabase Storage HTTP 400 JSON response with `statusCode: 404` and `code: NoSuchKey` as an already-absent object, after verifying the expected `vault` bucket identity. Its regression suite passed in [Forget Worker CI](https://github.com/raagassteven6-max/nodus/actions/runs/49489836359): 12 tests passed and the Worker bundle succeeded.

Merged PRs #21–#25 remain part of main. Their implementation reports are historical records; a report saying a PR was open at the time of writing does not mean it remains open now.

## 2. Forget incident chronology correction

The prior diagnostic must not imply that the source object disappeared independently or that the original upload was necessarily incomplete.

The owner's clarified chronology is:

1. The document failed earlier.
2. It was not successfully retried and remained present because the Forget/deletion function had not yet been implemented.
3. After the deletion function became available, the owner deleted the document.
4. The deletion workflow then encountered the Storage missing-object response addressed by PR #26.

The currently observed absence of the object is therefore interpreted in the context of that deletion sequence. Do not invent an earlier object-loss event or attribute the original indexing failure to a proven upload defect.

PR #26 fixes the Storage response interpretation only. It does not add a permanent-failure job recovery/requeue mechanism. The existing failed job has not been retried or modified.

## 3. RIL evidence invalidation — correction still required

The current `proposed_ril_foundation.sql` recursively removes document-source evidence and model-inference evidence derived from it. However, its invalidation routine then scrubs the affected entity, claim, and relationship content even when independent evidence remains. It marks such records `needs_review`, but does not preserve their existing content.

That behavior does not satisfy the approved requirement:

- Remove evidence originating from the forgotten source.
- Recursively remove model-inference evidence whose derivation depends on removed evidence.
- Preserve content only where genuinely independent evidence supports it, and mark that record `needs_review`.
- Redact content and invalidate the record when no independent support remains.
- If dependency or support is ambiguous, retain no automatic authority: mark for review and do not promote, merge, or reconstruct content automatically.

The current routine also derives an impact set from directly affected entities, claims, and relationships, but the propagation of record-level dependencies must be tested as a graph/fixed-point operation. A one-hop impact expansion must not be described as complete recursive dependent-record invalidation.

This is a repository SQL correction still outstanding. The proposed SQL has not been applied to a live database.

## 4. Migration 011 and ordering

The repository contains `011_keyword_search_or_fallback.sql`. The earlier read-only Nodus-Staging ledger review reported that the live ledger recorded migrations 001–010, while the live `search_chunks_keyword()` function existed and matched the checked-in function definition. The observed execute ACL allowed `postgres` and `authenticated`, not `anon` or `service_role`.

Therefore:

- Do not blindly replay migration 011 or use a duplicate DDL run to repair migration history.
- Reconcile the migration ledger deliberately using a reviewed, non-destructive procedure.
- Make the intended keyword function ACL explicit in the migration: revoke execute from `PUBLIC`, `anon`, and `service_role`; grant execute only to the intended authenticated caller role, subject to the final caller-path review.
- Verify the actual function signature and owner/RLS behavior before selecting grants.
- Only after this reconciliation should the RIL foundation be assigned migration 012.

The five-table RIL foundation currently remains in `proposed_ril_foundation.sql`. It must not be treated as migration 012 until its DDL, policies, grants, function signatures, invalidation semantics, and integration tests are corrected and validated. No migration has been applied by this reconciliation.

## 5. Long-document extraction — current behavior and target

The merged Phase C extraction contract is bounded to at most five selected documents, 30 chunks, and 48,000 source characters per request. The current validator also has per-response candidate limits (20 entities, 30 claims, 20 relationships, 20 unresolved items) and a 30,000-character model-output limit.

The current implementation is a single-request extraction flow. It does not yet implement the approved multi-batch coordinator for one long document.

The future bounded coordinator must:

- Keep each model call at or below 30 original chunks and 48,000 source characters.
- Preserve the original chunk UUIDs, document IDs, page/heading metadata, and exact excerpts; never invent synthetic source IDs.
- Use a deterministic manifest over ordered original chunk IDs and content digests as part of the request fingerprint.
- Apply explicit global ceilings for batch count, total source characters, aggregate entities/claims/relationships/unresolved items, evidence rows, and aggregate output.
- Reject duplicate candidate keys and ambiguous identity collisions across batches. A possible match is a suggestion only; no silent merge or identity consolidation.
- Renew the same extraction lease safely between batches, with claim-token fencing and explicit failure on lease loss.
- Aggregate and validate all batches before calling the existing transactional persistence RPC once. No partial candidate persistence is permitted.
- Preserve idempotency across replay and reject reuse of an idempotency key for a different manifest or scope.
- Report the additional model calls and provider-token/free-quota consumption honestly. No paid provider may be added as a fallback.

The current Phase C code does not satisfy this multi-batch contract. Do not claim that long-document extraction is implemented until the coordinator and regression tests are merged.

## 6. Forget retry/requeue — separate gated implementation

The existing Forget Worker uses service-role RPCs and lease-fenced job transitions. A recovery path for a specific permanent-failure Forget job is not present in PR #26.

Any proposed requeue RPC must be service-role-only and validate the exact job ID, job type, owner, target document, tombstone state, absence of an active lease, and permitted failure state. It must preserve attempt history and return the job to the ordinary claim/lease path; it must not bypass fencing or permit arbitrary job reactivation.

The recovery path must have tests for wrong owner, wrong target, wrong job type, non-tombstoned document, active lease, completed job, and repeated requeue. The existing incident job must not be invoked as a test fixture or changed during implementation review.

## 7. Nodusiam Phase D, Research Mode, and Phase E boundaries

### Phase D — correction, merge, reopening, and history

The full Phase D workflows remain unimplemented. Their acceptance contract remains:

- Correction creates a new auditable version/claim and preserves the old record, evidence, and review history.
- Merge is explicit and preserves both identities, aliases, provenance, review history, and relationship direction. Reject self-merge, cycles, cross-owner and cross-scope merges.
- Reopening appends a review event and preserves prior decisions. It cannot restore forgotten evidence or content.
- Temporal conflicts coexist with explicit uncertainty; later assertions do not automatically overwrite earlier claims.
- User confirmation is a distinct origin and event, not inferred from model approval or candidate review.
- Approval does not increase confidence or transform document evidence into user-confirmed evidence.

### Research Mode

Research Mode is not implemented as a product route/endpoint. Its approved source ledger must keep separate, visible categories for:

1. Source-established facts, with exact source citations.
2. User-established canon, with origin and confirmation history.
3. Cross-source inference, with the supporting source chain and uncertainty.
4. Interpretation or analysis, explicitly labelled as such.
5. Hypotheses, explicitly provisional.
6. Unknown or unsupported points, rather than filling gaps with invented certainty.
7. General context, kept distinct from claims established by the selected sources.

Research output remains separate from durable RIL records unless the user explicitly confirms or approves a proposed action. Research Mode remains separate from ordinary Chat until its own source, scope, and safety contract is validated.

### Phase E — bounded traversal and suggestions

Phase E is not implemented. Its eventual temporal/relationship traversal must enforce explicit bounds for depth, candidate frontier, total records, query budget, and owner/scope. Cross-Workspace connection discovery may produce suggestions only. A suggestion must never grant access to another Workspace, expose its source content, or create a cross-Workspace relationship automatically. Approval must occur within the user's authorized scope and must not weaken RLS.

## 8. Validation and release boundaries

This document is a repository documentation correction. It does not claim that the remaining implementation tasks have passed tests.

Before code/SQL changes are considered ready, run the actual Forget Worker, AI API, and PostgreSQL 16 + pgvector RIL integration suites on the proposed branch. The RIL SQL harness currently applies the provisional RIL SQL to a disposable CI database; that is not evidence of live migration state.

No live migration, staging schema/data mutation, Forget retry, document reprocessing, OCR, Worker deployment, secret/configuration change, PDF.js change, or production access is authorized by this document.

---

**Status:** PR #26 merged. Remaining Forget recovery, RIL invalidation correction, migration reconciliation, migration 012, multi-batch extraction, Phase D workflows, Research Mode, and Phase E traversal remain pending implementation and validation.
