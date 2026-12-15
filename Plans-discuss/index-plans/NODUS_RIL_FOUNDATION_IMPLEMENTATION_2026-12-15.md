# Nodus RIL Foundation — Implementation Report

**Date:** 2026-12-15  
**Repository:** `raagassteven6-max/nodus`  
**Base:** `main` at `6ef4052a076b9daca3313d6f7c255fb29ecf7f2e`  
**Branch:** `feat/ril-foundation-phase-a-b`  
**Implementation stage:** Relational schema and lifecycle foundation  
**Status:** Implemented on branch; CI and owner review pending  
**Prepared and signed:** GPT-6

---

## 1. Result

The first RIL foundation is implemented on a dedicated branch. It adds the five relational primitives and connects their evidence lifecycle to the existing Forget and Workspace-membership lifecycles.

This is deliberately a foundation, not the full intelligence experience. It does not yet extract candidates, perform entity resolution, expose graph traversal, or add Research Mode. No model-facing extraction route exists in this change, and the authenticated browser cannot insert or promote RIL records directly.

The SQL file is named `proposed_ril_foundation.sql` rather than assigned a numbered migration. The live Nodus migration ledger remains unverified under the current access restriction; the final migration number must be assigned only after an authorized read-only ledger check.

## 2. Files added

- `proposed_ril_foundation.sql` — five-table schema, constraints, provenance validation, review RPC, Workspace-unlink invalidation, and Forget completion integration.
- `tests/ril_foundation_local_only.sql` — disposable PostgreSQL/pgvector integration harness that applies the repository migrations and exercises RIL invariants.
- `.github/workflows/ril-sql-tests.yml` — PostgreSQL 16 + pgvector CI workflow for the local-only integration suite.

No existing application file or Worker entrypoint was changed.

## 3. Data model

The five tables are:

| Table | Responsibility |
|---|---|
| `ril_entities` | Candidate and established entities, aliases, type, lifecycle, and supersession lineage. |
| `ril_claims` | Claims and interpretations, optional subject entity, temporal expression, lifecycle, and supersession lineage. |
| `ril_relationships` | Directed entity relationships, temporal expression, lifecycle, and supersession lineage. |
| `ril_evidence` | Evidence target, evidence role, evidence origin, source locator or explicit assertion, and derivation lineage. |
| `ril_reviews` | Append-only application review events with status transitions and no copied source text. |

The schema is relational. No graph extension, graph service, entity vector index, or second retrieval store was introduced.

### Scope and ownership

- Every knowledge record carries an owner and an explicit `vault` or `workspace` scope.
- Workspace records require a real Workspace owned by the same user.
- Cross-owner and cross-Workspace references are rejected by composite foreign keys plus scope-check triggers.
- Workspace source evidence must cite a document that is currently linked to that exact Workspace.
- Workspace membership removal invalidates Workspace-derived evidence before the link is removed.
- Workspace deletion removes Workspace-scoped records through the existing Workspace lifecycle; audit events do not require the deleted Workspace row to remain.

### Evidence origin and evidence role

The implementation keeps two dimensions separate:

- `evidence_kind`: mention, supports, challenges, or context.
- `origin`: `document_source`, `user_confirmed`, or `model_inference`.

Additional guarantees:

- Document evidence must identify a live, ready document and exact chunk.
- The quoted excerpt must be an exact substring of the cited chunk.
- User-confirmed evidence has no fabricated document locator and represents a direct user-entered assertion. Approving a document-derived candidate does not rewrite its origin.
- Model-inference evidence must derive from an existing evidence row in the exact same owner and scope.
- Evidence provenance cannot be updated in place.

## 4. Review and approval

Added owner-checked RPC:

`review_ril_record(p_record_kind, p_record_id, p_action)`

Supported actions:

- approve
- reject
- defer
- dispute

The RPC locks the target, validates the current lifecycle state, updates only that record, and appends a review event in the same transaction. It does not edit evidence or improve the evidence class when a record is approved.

Direct authenticated table writes are revoked. Authenticated users receive read access under RLS and execute permission only for the review RPC. The backend service role remains the only writer for candidate/evidence rows.

Correction and merge APIs are not yet exposed. Supersession references are present in the schema so future corrections can create new records without overwriting prior approved content.

## 5. Forget and Workspace unlink integration

### Vault Forget

The existing Forget Worker already completes through the lease-fenced `finish_forget()` RPC. This implementation replaces that database function without changing its signature or Worker call contract.

After the existing Worker has completed answer redaction, verified Storage deletion, and recorded the Storage-purge checkpoint, `finish_forget()` now:

1. Locks and validates the tombstoned document and active job lease using the existing lock order.
2. Finds direct evidence derived from the document and all model-inference evidence recursively derived from it.
3. Removes those evidence rows.
4. Identifies directly affected entities, claims, and relationships, plus one-hop dependent claims and relationships.
5. Scrubs source-derived names, aliases, descriptions, claim text, relationship labels, and temporal expressions.
6. Marks affected records `needs_review` if evidence remains, otherwise `invalidated`.
7. Appends non-content invalidation audit events.
8. Deletes message lineage and the document in the same transaction.

If any step fails, the transaction rolls back; the existing Forget job can retry under its lease-fenced lifecycle.

A surviving independent evidence row does not authorize retaining text that may have been copied from the forgotten source. The record is scrubbed and must be reconstructed/reviewed from surviving evidence.

### Workspace document unlink

A `BEFORE DELETE` trigger on `workspace_documents` invalidates evidence that depended on the removed Workspace membership. It removes only that Workspace's evidence; the Vault document and its other Workspace memberships remain untouched.

Workspace-scoped knowledge that loses its only evidence is invalidated. If other evidence remains, the record becomes `needs_review` and its potentially source-derived content is scrubbed.

## 6. Test coverage added

The local-only SQL harness applies the proposed repository migrations in order and tests:

- Valid Vault and Workspace record creation.
- Exact quoted-excerpt validation.
- Cross-owner reference rejection.
- Cross-Workspace reference rejection.
- Same-scope model-inference lineage.
- Owner-scoped RLS reads.
- Browser inability to insert knowledge rows directly.
- Review RPC and audit event creation.
- Workspace unlink without Vault document deletion.
- Workspace-dependent entity/claim invalidation.
- Forget through the existing `begin_forget()` and `finish_forget()` functions using a synthetic lease in the disposable database.
- Recursive model-inference evidence cleanup.
- Scrubbing of source-derived content.
- Preservation of independent user-confirmed evidence with a `needs_review` status.
- Append-only invalidation audit metadata.
- Cross-owner read isolation.

The new GitHub Actions workflow runs this against PostgreSQL 16 with pgvector. The workflow is pending execution after PR creation. It must pass before this branch is considered technically validated.

## 7. Important limits and remaining work

This change does not implement:

- Model extraction or a candidate-generation job.
- Entity duplicate/identity resolution.
- Batch review, correction, merge, or impact-review UI.
- RIL retrieval/traversal API.
- Cross-Workspace suggestions.
- Research Mode.
- Chat integration.

These remain separate steps. Extraction must not be activated until the database migration and lifecycle tests pass and the extraction endpoint validates every model-supplied source ID and quote against the exact retrieved evidence set.

## 8. Validation and release boundaries

- No Nodus Supabase access.
- No live migration-ledger query.
- No SQL applied to any live project.
- No secrets read or changed.
- No Cloudflare Worker or frontend deployment.
- No production data changes.

Local PostgreSQL execution was not available in the current implementation environment. The dedicated CI workflow is therefore the required executable validation gate; no test pass is claimed until GitHub reports it.

The proposed SQL is not approved for live application merely by being committed or merged. Before any live apply, obtain explicit authorization for a read-only migration-ledger check, assign the actual migration version, review the target schema/policies, and separately authorize the migration and deployment.

---

**Prepared and signed: GPT-6**  
**Nodus — RIL Foundation**  
**Implementation Report**  
**Date: 2026-12-15**
