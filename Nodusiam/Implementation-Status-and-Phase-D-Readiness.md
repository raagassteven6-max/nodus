# Nodusiam — Implementation Status and Phase D Readiness

**Date:** 15 December 2026  
**Repository baseline:** `main` at merge commit `448467254d1c51e6ace365666fe5c9153ff60a28` (PR #24)  
**Purpose:** Reconcile the technical specification with merged implementation and define the next safe implementation gate.  
**Status:** Repository audit completed; Phase D implementation is not started by this document.

## 1. Executive result

The repository has progressed beyond the baseline recorded in the original Nodusiam technical specification. The specification's repository-baseline section and blanket statement that implementation is not authorized are historical and must not be read as a description of current main.

The merged implementation now includes Workspace v1, the five-table RIL foundation, bounded selected-source extraction, auditable candidate review, and improved extraction-error guidance. This does not establish that the live Nodus Supabase database has the proposed RIL schema or that the currently deployed Worker matches main.

**Next safe phase: Phase D — correction, merge, reopening, and historical interpretation.** Before implementing it, resolve the live-schema/deployment gate and complete a contract-to-schema reconciliation. Do not begin Research Mode or Chat integration ahead of this work.

## 2. Verified merged pull requests

| PR | Merged result | Important boundary |
|---|---|---|
| #21 | Workspace v1: workspace CRUD, Vault membership links, scoped conversations and detached conversation history. | Repository-level behavior; live database grants/triggers were not verified by the PR. |
| #22 | Five relational RIL tables, owner/scope integrity, evidence origin/role separation, review RPC, supersession references, Forget-safe invalidation and local PostgreSQL/pgvector harness. | SQL remains `proposed_ril_foundation.sql`; no live migration or migration number was assigned. |
| #23 | Selected-source extraction, exact chunk/excerpt validation, candidate persistence, evidence display, approve/reject/defer/dispute review and review history. | No correction/merge/reopen, Research Mode, durable model-inference workflow or Chat RIL integration. |
| #24 | Actionable frontend messages for missing RIL schema/RPC and combined extraction budget; source-picker limit guidance and regression tests. | UI/client guidance only. It does not repair missing live tables/RPCs, apply SQL, or deploy a Worker. |

## 3. Extraction pipeline and reported errors

### 3.1 `supabase_http_404`

PR #24 maps missing RIL table/RPC responses to a readiness message advising that migration/deployment compatibility must be verified and that repeated retries are not useful. This is diagnostic UX, not a backend repair.

The likely failure class is a mismatch between the repository's RIL-dependent frontend/Worker and the connected Supabase REST schema or RPC availability. A generic HTTP 404 alone does not identify the missing object. Do not claim the exact cause until the live schema cache, required tables/functions, migration ledger and deployed Worker version have been checked.

### 3.2 `ril_source_budget_exceeded_select_fewer_sources`

The request has two independent bounds: up to five documents, and a combined maximum of 30 chunks / 48,000 source characters. Five checked documents can therefore exceed the combined budget. PR #24 now communicates both limits. Do not increase or bypass the budget without a separately tested resource and abuse analysis.

### 3.3 Required end-to-end verification

Use disposable test data and a verified environment only:

1. Confirm the live migration ledger and presence/signatures of the five RIL tables and required RPCs.
2. Confirm deployed Worker version and route contract match the checked-in main branch.
3. Test one small source, multiple sources below budget, exactly-at-budget input, and over-budget input.
4. Confirm an over-budget request fails before any partial candidate persistence.
5. Confirm a missing schema/RPC produces an actionable error and leaves no partial extraction state.
6. Confirm retry/idempotency does not duplicate extraction runs, candidates, or evidence.
7. Confirm every persisted quote maps to an allowed chunk and exact source excerpt; confirm evidence origin and evidence role remain distinct.
8. Confirm owner and Workspace isolation, review transaction atomicity, and Forget invalidation.

The current project-access restriction prohibits querying or modifying the Nodus Supabase project during this audit. No live verification, migration, data change, secret change or deployment was performed.

## 4. Current implementation versus Nodusiam contract

| Capability | Repository state on audited main |
|---|---|
| Workspace/Vault scope substrate | Implemented in PR #21; live parity unverified. |
| Five-table relational RIL foundation | Proposed SQL and local integration harness merged in PR #22; live migration unverified. |
| Exact source-bound extraction | Implemented in PR #23. |
| Proposed candidate persistence and review | Implemented for approve, reject, defer and dispute. |
| Evidence origin versus evidence role | Represented separately in the foundation. |
| Forget propagation | Implemented in proposed SQL transaction; live parity unverified. |
| Correct / merge / reopen actions | Not implemented as complete application workflows. |
| Durable model-inference lineage | Not implemented as a complete reviewed workflow. |
| Research Mode | Not implemented as a product route/endpoint. |
| RIL context in ordinary Chat | Not implemented; must remain deferred. |

Important contract distinction: the technical specification describes review actions including `correct`, `merge`, and `reopen`, but the currently implemented Worker review validator accepts only `approve`, `reject`, `defer`, and `dispute`. The SQL review function and UI must be treated as the narrower implemented contract, not assumed to support the full specification.

The extraction validator currently enforces direct source-grounded candidates and exact evidence references. It must not be described as a general-purpose inference engine. Approval changes governance status; it does not increase evidence strength.

## 5. Phase D — required design and implementation order

### D0. Environment readiness gate

Before enabling or relying on the RIL against live data, obtain explicit authorization for read-only verification of the Nodus Supabase environment and verify:

- Actual migration ledger; do not infer the next migration number from filenames.
- Presence, definitions and execute grants for every RIL RPC called by the Worker.
- RLS policies, table grants and two-owner / cross-Workspace isolation.
- Deployed Worker route/version parity with repository main.
- Forget completion path and RIL cleanup behavior.
- Schema-cache refresh behavior after migration, if applicable.

Do not apply a migration until the ledger and migration ordering are verified. Do not use the Postloom Supabase project for Nodus.

### D1. Correction semantics

A correction must create a new auditable interpretation/version or claim and link it to the superseded record. It must not overwrite the old claim text or erase prior evidence/review events. The correction event must atomically record actor, target, previous state, new state, and a bounded reason. Evidence supporting the new interpretation must be attached independently.

### D2. Merge semantics

Entity merge must be an explicit user action. Preserve both entity IDs, source aliases, evidence, and review history. Record a canonical survivor and a durable merge mapping. Prevent self-merge, cross-owner merge, cross-scope merge, cycles, and ambiguous duplicate resolution. Repointing relationships must be transactional and must not silently change their direction or meaning. Merge must not grant access across Workspaces.

### D3. Reopen semantics

Reopen is an append-only review event that returns a previously resolved record to a reviewable state without deleting prior decisions. It must not silently restore forgotten evidence or reinstate content whose source was deleted. Reopened records remain excluded from authoritative retrieval until the applicable approval gate is satisfied.

### D4. Historical interpretation

Represent changing facts with temporal claims and explicit valid-time expressions; preserve original source wording and uncertainty. A later claim must not automatically supersede an earlier claim. Conflicts remain visible as competing claims with their own evidence and review state. Distinguish event time, assertion time, and review time where the implementation can do so reliably.

### D5. Acceptance tests

Required local PostgreSQL/pgvector and Worker tests:

- Correction creates a new version and preserves old evidence/reviews.
- Failed correction rolls back both status and review event.
- Merge preserves both IDs and all provenance while maintaining relationship direction.
- Merge rejects cycles, self-merge, cross-owner and cross-scope operations.
- Reopen preserves previous review events and cannot restore forgotten content.
- Conflicting temporal claims coexist and remain separately citable.
- Approved status never upgrades confidence/evidence classification.
- RLS and Worker authorization prevent cross-owner and cross-Workspace disclosure.
- Existing extraction, idempotency, review, Workspace, Forget and Chat regression suites remain green.

## 6. Research Mode dependency order

Research Mode remains the next major product capability after Phase D and the environment gate. It must be a separate route and endpoint, instruction-driven, source-scoped, and transient in v1 (copy/export only). Outputs must distinguish source-established facts, inference, interpretation, general context, hypotheses and unknowns. Do not persist reports as durable RIL knowledge merely because they were generated. Do not integrate RIL context into Chat until Research validates the shared context contract and regression tests pass.

## 7. Changes made in this audit

- Read the current main tree and recent commit history.
- Verified PR #21–#24 merge state and reviewed the PR #22 and PR #24 contracts/diffs.
- Inspected the Nodusiam technical specification, implementation-resolution addendum, Phase C implementation report, and prior readiness report.
- Identified stale repository-baseline/status statements in the technical specification and narrowed implementation-vs-spec gaps.
- No application code, SQL, database, credentials, deployment, or production data were changed.

## 8. Decision

Proceed with Phase D design and local implementation only after the environment gate is explicitly resolved or the owner authorizes a strictly isolated local-only implementation path. Keep Research Mode and Chat integration deferred. Preserve all evidence, provenance, owner/scope, approval, and Forget boundaries.
