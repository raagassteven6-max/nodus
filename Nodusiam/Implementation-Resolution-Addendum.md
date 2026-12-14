# Nodusiam — Implementation Resolution Addendum

**Document type:** Owner-direction implementation resolution and dependency contract  
**Project:** Nodus  
**Repository:** `raagassteven6-max/nodus`  
**Date:** 15 December 2026  
**Status:** Architecture decisions resolved; implementation remains a separate authorization  
**Applies to:** Vault, universal Chat, Workspaces, Forget, RIL, Research Mode  
**Authored: Steven R.**  
**Co-author: GPT-6 — Author reviewed.**

---

## 1. Purpose and correction to the readiness baseline

This addendum resolves the product and implementation questions that were incorrectly described as failures of existing Workspace and deletion features.

The actual product baseline is:

- Nodus currently has universal Chat. A conversation is not currently required to belong to a Workspace.
- The Workspaces navigation/tab and page exist, but they are not a functioning Workspace product. The page can list existing rows; it does not provide the complete create, rename, delete, membership, or scoped-conversation workflow.
- The Vault supports upload and indexing. The browser does not expose a working document preview/download or Forget/delete workflow.
- The database contains Workspace and Workspace-document structures and retrieval functions. Their presence is a backend substrate, not proof of a usable Workspace feature.
- The repository contains Forget-related SQL and Worker code. That is not proof that the user can delete a Vault document from the application.
- RIL and Research Mode are new capabilities and must be built on top of a real, tested source and scope lifecycle.

Accordingly, the previous readiness report's implication that a functioning Workspace feature or browser deletion flow was merely incomplete is withdrawn. These are product capabilities that have not yet been delivered.

This document resolves intended behavior and implementation order. It does not claim that any of these capabilities have already been implemented.

## 2. Locked owner-approved RIL decisions

The five previously approved RIL decisions remain unchanged:

1. **Extraction scope:** support explicitly selected documents and explicitly selected Workspace sources.
2. **Vault-wide extraction:** permitted only when the user explicitly requests Vault-wide processing. It is never the silent default.
3. **User-confirmed knowledge:** represent user-confirmed facts as a distinct evidence origin, not as document-derived evidence and not as an untraceable model assertion.
4. **Research persistence:** Research reports are not saved as permanent knowledge artifacts in v1. The user may copy or export the result; the report itself does not silently become durable RIL knowledge.
5. **Integration order:** build Research Mode as a separate experience first. Integrate the validated shared RIL context into Chat only afterward.

These decisions are final for v1 and must not be reopened as routine implementation questions.

## 3. Product model: Vault, Workspaces, and universal Chat

### 3.1 Vault is the master library

The Vault owns uploaded source documents and their ingestion lifecycle. A document is stored once.

A document may be referenced by zero, one, or many Workspaces. Workspace membership is a reference, not a copy.

Consequences:

- Uploading a document adds it to the Vault.
- Adding a document to a Workspace creates a membership/reference only.
- A document may belong to multiple Workspaces.
- Removing a document from a Workspace removes only that membership.
- Removing the final Workspace membership does not delete the Vault document.
- Forgetting a document from the Vault is the explicit destructive source-deletion operation and removes all Workspace memberships automatically.

### 3.2 Workspaces are project/topic rooms, not separate Vaults

A Workspace groups selected Vault documents and Workspace-associated conversations around a subject, project, or body of work.

A Workspace v1 contains:

- Name and optional description.
- A list of Vault document references.
- Conversations explicitly created in that Workspace.
- Workspace-scoped RIL knowledge in later phases.
- A clear overview of its source and conversation counts.

A Workspace does not own duplicate document files. It does not create a separate storage bucket, separate ingestion pipeline, or independent copy of source content.

Workspace creation must be available from the Workspaces page. The initial product should support create, list, open, rename, and delete. Do not add nested Workspaces, roles, invitations, collaboration, or complex folder hierarchies in v1.

### 3.3 Universal Chat remains the default

Do not convert Nodus into a Workspace-only chat application.

The default New conversation action continues to create a universal/Vault-level conversation with no Workspace association. This preserves the current product behavior.

A user may also start a conversation from inside a Workspace. That conversation is explicitly associated with that Workspace and uses its permitted source scope.

Rules:

- A universal conversation is not silently attached to whichever Workspace the user last viewed.
- A Workspace conversation retains its Workspace ID and is scoped to that Workspace.
- The conversation's Workspace association is established at creation. Moving an existing conversation between scopes is not a v1 feature.
- The user can see the active scope in the conversation header.
- A Workspace conversation may use only documents that are members of that Workspace.
- A universal conversation may use Vault-wide retrieval.
- A Workspace + Vault retrieval mode is not exposed in v1. It would blur project isolation and make source expectations unclear. Cross-Workspace discovery belongs to the separately governed RIL suggestion flow, not ordinary Chat retrieval.
- Chat history remains unified in the Conversations area. Each conversation shows whether it is universal or belongs to a named Workspace.

The backend must validate scope from the authenticated owner and persisted conversation association. The browser must not be trusted to grant a Workspace ID or widen a conversation's retrieval scope.

### 3.4 Workspace deletion behavior

Deleting a Workspace deletes the room and its memberships, not the Vault documents.

The deletion operation must:

1. Require explicit confirmation.
2. Remove the Workspace's document-membership rows.
3. Delete or detach the Workspace record using a transaction that preserves conversation history.
4. Preserve conversations and messages as independent records.
5. Detach preserved conversations from the deleted Workspace.
6. Set a deletion marker and show a neutral label such as **Deleted Workspace** in conversation history. Do not expose the former Workspace name as a live navigation target.
7. Ensure those detached conversations no longer retrieve Workspace documents.
8. Preserve message text and citations unless an independent document Forget operation requires their redaction.

Workspace deletion is not Forget. It must never delete Vault files or their indexing data.

## 4. Vault document deletion: Forget

### 4.1 User-facing behavior

The Vault must provide a clear **Forget document** action on each document's detail view and an equivalent action from its Vault card/menu.

The action must explain that it permanently removes the source from Nodus and removes its Workspace memberships. It must distinguish this from removing a document from one Workspace.

Require a deliberate confirmation identifying the document being forgotten. No accidental one-tap deletion. Once confirmed, the operation is not user-undoable.

The document must immediately enter a visible **Forgetting** state and become unavailable to search, retrieval, new citations, previews, and RIL extraction. The Vault list must not continue presenting it as a normal usable source.

When purge completes, remove it from the normal Vault list. If purge fails, show a safe failure/pending state and allow a retry through the idempotent Forget workflow. Do not silently restore the document to searchable status.

### 4.2 Deletion lifecycle

Use a tombstone-first, asynchronous, idempotent purge:

1. **Authorize:** derive owner identity from the verified session; confirm document ownership.
2. **Tombstone:** atomically mark the document deleted/forgetting and establish the Forget job/lease. This is the logical deletion boundary.
3. **Immediately deny use:** all Worker retrieval paths must explicitly exclude tombstoned documents because service-role calls bypass ordinary RLS.
4. **Purge source objects:** remove the original file and extracted-text objects from private Storage.
5. **Purge derived indexes:** remove chunks, embeddings, keyword-search entries, processing artifacts, and document-specific caches.
6. **Remove memberships:** delete all `workspace_documents` references.
7. **Reconcile citations and conversation context:** preserve conversations but redact forgotten-document-derived answer passages and citations. Preserve unrelated user messages, unrelated answer content, and the conversation itself.
8. **Reconcile summaries:** remove or regenerate any summary containing forgotten-source-derived content. A summary must never preserve a forgotten passage in disguised form.
9. **Reconcile RIL when it exists:** apply the evidence rules in Section 4.3.
10. **Complete:** mark storage/data purge complete only after all required purge steps have succeeded. The operation must be safe to retry after partial failure.

The existing Forget Worker and database helper contracts should be reused and extended; do not invent a second deletion engine or bypass lease fencing, idempotency, or storage-purge confirmation.

### 4.3 RIL evidence after Forget

A source deletion must not blindly delete every claim that happened to cite that source, nor may it leave forgotten content available through a paraphrased knowledge record.

For each affected RIL record:

- Remove the forgotten source's evidence row and any source locator/snippet derived from it.
- If independent remaining evidence supports the record, preserve it and reassess its evidence classification/status.
- If the record has only forgotten-document evidence, remove the source-derived record from active knowledge. Preserve only the minimum non-content audit marker required to explain that Forget invalidated it; do not retain the forgotten claim text as a shadow copy.
- If an independent user-confirmed evidence record supports the same assertion, it may survive as user-confirmed knowledge, with its distinct origin and approval history.
- If the remaining evidence is ambiguous or contradictory, mark the record for review and exclude it from authoritative retrieval until resolved.
- Recompute dependent relationships/claims where necessary. A surviving relationship must not retain a hidden dependency on the forgotten source.
- Preserve review history only to the extent that it does not reproduce forgotten source content. Historical audit metadata may identify that a source was forgotten without retaining its text.

A user-confirmed fact is not automatically true merely because the user confirmed it; the origin means the user explicitly supplied or affirmed it. Its content and lifecycle are distinct from document-derived evidence.

### 4.4 Backups and exports

Forget applies to active Nodus storage, indexes, derived records, and application-managed caches. An already downloaded user export or an external backup cannot be silently recalled.

Any future restore/import operation must check for Forget tombstones or an equivalent deletion manifest before restoring content, so old backups cannot resurrect forgotten sources. Backup retention and restore behavior must be documented before a production backup/restore feature is advertised.

## 5. Workspace implementation contract

Workspace v1 is a real feature, not a placeholder tab.

### 5.1 Frontend

Implement:

- Workspace list with empty/loading/error states.
- Create Workspace form (name required; description optional).
- Workspace overview page.
- Rename and delete controls.
- Add existing Vault documents to a Workspace.
- Remove a document from a Workspace without deleting it from the Vault.
- Display membership state and source status.
- Start a conversation in the current Workspace.
- Display Workspace conversations and return to the unified Conversations page.
- A clear active Workspace scope indicator.

The current sidebar may continue to show Personal space as the global context. Do not imply that it is a functioning Workspace selector until it actually selects and scopes a Workspace.

### 5.2 API and database

Add authenticated Worker endpoints for Workspace mutations and membership operations, using the existing auth/owner verification pattern. Read operations may use existing RLS-protected client queries where safe; all operations that affect scope, membership, deletion, or conversation association must be validated server-side.

The API contract must include create, update/rename, delete, add document, remove document, and list/detail as needed.

All operations must verify:

- Workspace belongs to authenticated owner.
- Document belongs to authenticated owner and is not tombstoned.
- Membership is idempotent.
- No cross-owner document or Workspace reference can be created.
- Removing membership does not call Forget.
- Deleting Workspace does not delete documents.
- Workspace-scoped conversation creation references an owned, live Workspace.
- Deleted Workspace IDs cannot be used for new conversations or retrieval.

Do not expose service-role credentials to the browser. Do not allow browser roles to bypass RLS.

### 5.3 Conversation scope enforcement

The Worker must load the conversation under the authenticated owner and use its persisted `workspace_id` as the authority for Workspace scope.

A client-provided scope/workspace ID may express intent but cannot override the conversation's stored scope.

For a Workspace conversation, retrieval must join through the membership table and require the same owner and active Workspace. For a universal conversation, use the Vault-wide scope. Reject mismatched scope requests rather than silently widening or falling back.

### 5.4 Workspace test fixtures

Because Workspace UI/API is not yet implemented, repository fixtures and tests must not be described as proof of a functioning product.

Create deterministic local SQL/Worker integration fixtures for:
- Owner A and Owner B.
- Two Workspaces owned by A.
- One document shared by both Workspaces.
- One document belonging to only one Workspace.
- One document in the Vault but no Workspace.
- Universal and Workspace conversations.

Verify owner isolation, membership behavior, scope boundaries, and Workspace deletion semantics.

## 6. Chat history safety

Chat history must use the repository's intended safe history-selection contract, including redaction/quarantine behavior. The Worker must not substitute a hand-written REST query that only checks `redacted_at IS NULL`.

Use `select_history()` or the reviewed equivalent database helper after confirming its migration and grants in the authorized environment. Preserve ordering and owner/conversation checks.

This is a shared safety prerequisite for both Chat and Research. Do not use quarantined or review-pending assistant content as model context.

The Nodus Supabase project is outside the current authorized connector scope. Do not query or modify it during this work. Validate SQL locally and document the exact live verification required for a later explicitly authorized release gate.

## 7. RIL and Research implementation after the foundation

### 7.1 RIL structured records

Retain the five-table v1 direction:

- `ril_entities`
- `ril_claims`
- `ril_relationships`
- `ril_evidence`
- `ril_reviews`

Do not add a graph database, second vector store, autonomous agent system, or parallel document pipeline.

Every record must have owner and explicit Vault/Workspace scope. Database constraints, not just UI checks, must prevent cross-owner and cross-scope references. A cross-Workspace suggestion is not an access grant and must not expose private source titles, snippets, aliases, descriptions, or evidence from another Workspace.

### 7.2 Evidence origin

Use explicit, constrained evidence origins at minimum:

- `document_source`: source chunk/document reference; must be tied to a live, owned document and valid source location.
- `user_confirmed`: user-authored or explicitly user-affirmed content; no fabricated document locator.
- `model_inference`: derived interpretation; must point to its supporting evidence and remain non-authoritative until approved.

Model-generated candidates are not approved knowledge. Approval records the user's decision; it does not convert unsupported inference into independently verified fact.

### 7.3 Research Mode

Research is a separate route and experience. It uses selected sources by default, can explicitly request a Workspace's sources, and requires an explicit user action to broaden to the Vault.

Research uses the existing indexed chunks, retrieval, citations, auth, and model/provider router. It does not re-upload, re-extract, or re-embed documents for each run.

Research output is returned to the user but not silently persisted as a permanent artifact in v1. The UI may offer copy/export. RIL candidates created during an explicitly requested extraction/review workflow are distinct from the report itself.

### 7.4 Research-to-Chat order

Research must first prove the shared RIL context contract. Only then may Chat consume approved RIL context. Until that gate passes, Chat remains its current grounded document-QA experience and does not receive speculative or unreviewed RIL suggestions as hidden context.

## 8. Corrected implementation sequence

This sequence replaces the previous Phase 0 assumption that Workspace and Forget are already usable.

### Phase 0 — Safe shared foundation

1. Align Chat history with safe redaction/quarantine selection.
2. Verify the helper's local migration dependencies, grants, owner filters, and ordering.
3. Add/complete local test coverage for the existing upload and retrieval lifecycle.
4. Do not add RIL schema yet.

**Exit gate:** history quarantine and existing source retrieval tests pass; live migration/deployment verification is explicitly deferred until authorized.

### Phase 1 — Vault Forget feature

1. Map the existing Forget SQL/Worker state machine and storage purge sequence.
2. Add the authenticated browser-facing Forget API contract.
3. Add Vault detail/card action and explicit confirmation.
4. Implement immediate tombstone/visibility behavior and asynchronous purge status.
5. Reconcile messages, citations, summaries, indexes, storage, and retry behavior.
6. Add tests for partial failure, retries, ownership, and no resurrection.

**Exit gate:** a user can forget an uploaded document end-to-end; it becomes unavailable immediately and is fully purged/reconciled after successful completion.

### Phase 2 — Functional Workspace v1

1. Add create/list/open/rename/delete API and UI.
2. Add document membership add/remove.
3. Add Workspace-scoped conversation creation.
4. Preserve universal Chat as the default.
5. Add unified conversation history with scope labels.
6. Implement Workspace deletion and detached conversation behavior.
7. Add owner-isolation and cross-scope tests.

**Exit gate:** a user can create a Workspace, add/remove Vault references, chat in it, and delete the Workspace without deleting Vault documents or losing conversations.

### Phase 3 — RIL schema and service foundation

1. Confirm migration ordering against the repository and later authorized environment ledger.
2. Implement five tables, constraints, indexes, RLS, grants, and narrowly scoped database functions.
3. Implement provenance-aware evidence and review transactions.
4. Integrate Forget propagation before enabling extraction.
5. Add entity/claim/relationship candidate extraction and approval.

**Exit gate:** owner/scope integrity, review atomicity, evidence provenance, and Forget dependency tests pass.

### Phase 4 — Research Mode

1. Add Research route and typed frontend API.
2. Add separate Research Worker orchestration and prompt contract.
3. Reuse retrieval and citation lineage.
4. Add bounded multi-step retrieval and source synthesis.
5. Keep reports transient in v1.
6. Benchmark latency, token use, citations, sparse evidence, and conflicting sources.

**Exit gate:** Research is useful and traceable without persisting reports or promoting inference automatically.

### Phase 5 — Shared intelligence in Chat

1. Validate the RIL context response contract in Research.
2. Add opt-in, scope-safe approved RIL context to Chat.
3. Preserve Chat's universal default and source-grounded behavior.
4. Keep suggestions and unapproved inferences out of authoritative Chat context.

**Exit gate:** Research and Chat consume the same approved knowledge services without crossing source or Workspace boundaries.

## 9. Migration, rollback, and release policy

- Never assume migration 012 is the next migration merely because 011 is the highest migration visible in a previous review. Inspect the actual ordered repository files and, later, the authorized environment ledger.
- Do not query or modify Nodus Supabase under the current project-scope restriction.
- Test migrations against a disposable local PostgreSQL/pgvector database using the complete migration sequence.
- Use additive schema changes wherever possible.
- Separate schema introduction from feature activation.
- Do not backfill or auto-extract the entire Vault during deployment.
- Rollback must disable new routes/features safely. Do not drop user-created approved knowledge as an automatic rollback step.
- Test a forward repair path for partial data migrations; destructive down-migrations are not the default rollback strategy.
- Keep migration application and deployment behind explicit authorization.

## 10. Mandatory test gates

### Vault and Forget
- Owner can forget own document; another owner cannot.
- Tombstoned document is excluded from every Worker retrieval path immediately.
- Original and extracted Storage objects are purged.
- Chunks, embeddings, keyword indexes, caches, and memberships are purged.
- Partial purge is retryable and idempotent.
- A completed Forget cannot be undone by a stale job or restore.
- Affected message passages/citations and summaries are redacted; unrelated conversation content survives.

### Workspace
- Create, rename, list, open, delete.
- Add one Vault document to multiple Workspaces.
- Remove from one Workspace without affecting the Vault or other Workspace.
- Delete Workspace without deleting Vault documents.
- Preserve conversations and show neutral Deleted Workspace label.
- Workspace conversation cannot retrieve non-member documents.
- Universal Chat remains Vault-wide and does not inherit a previously viewed Workspace.
- Cross-owner and deleted-Workspace requests fail closed.

### RIL
- Every evidence item has explicit origin and provenance.
- Model inference is never mistaken for user-confirmed or document-backed evidence.
- Ambiguous entity matches remain candidates.
- Cross-scope foreign keys/constraints reject invalid links.
- Review operations are atomic and append-only.
- Forget removes source-derived evidence and reassesses dependent records.
- User-confirmed independent evidence can survive source Forget under the defined policy.

### Research
- Selected-document and Workspace source modes.
- Vault-wide mode requires explicit action.
- Source citations resolve to the correct document/chunk.
- Conflicting sources remain visible as conflicts.
- Unsupported claims are qualified or omitted.
- Reports are not silently persisted.
- Quarantined Chat history is not included as context.

## 11. Resolved blockers and remaining external verification

| Previous concern | Resolution |
|---|---|
| Workspace treated as existing feature | Corrected: Workspace v1 is a prerequisite product build, not a repair to an existing complete feature. |
| Workspace membership | Defined as references to Vault documents; add/remove does not copy or delete source files. |
| Universal Chat | Preserved as default; Workspace Chat is explicit and tied to conversation scope. |
| Workspace deletion | Delete room and memberships; preserve Vault documents and conversations; detach conversations with neutral label. |
| No Vault delete UI | Forget is a required Phase 1 feature with tombstone-first purge and redaction. |
| Forget/RIL interaction | Defined evidence-removal and independent-support rules before RIL activation. |
| Chat history quarantine | Must use safe history helper; do not use direct REST approximation. |
| Cross-Workspace RIL | Suggestions only; approval does not grant access or reveal other Workspace sources. |
| Migration 011/live ledger | No assumed status. Local sequence can be tested; live ledger remains a later authorized verification gate. |
| No Research route/API | New functionality in Phase 4, after source and Workspace foundation. |

The only facts that cannot be resolved by design are environment facts: the current live migration ledger, active Worker deployment/source parity, live grants/RLS state, and live Storage behavior. They require a later explicitly authorized read-only verification. They do not prevent us from finalizing the product behavior or preparing local implementation work.

## 12. Authorization boundary

This addendum resolves intended behavior and implementation sequence. It does not itself authorize:

- Application code changes.
- SQL migration creation/application.
- Database reads or writes against Nodus Supabase.
- Secret/configuration changes.
- Branch protection changes.
- Worker or frontend deployment.
- Production data backfills.

Implementation should proceed phase by phase, with local tests and a review at each exit gate. The current Supabase project-scope restriction remains in force; Postloom is the only permitted Supabase project target unless the owner explicitly changes that instruction.

---

**Decision summary:** Vault is the master source library; Workspaces are lightweight project/topic rooms that reference Vault documents; universal Chat remains the default; Workspace Chat is explicitly scoped; Forget is the only document-level destructive deletion; Workspace deletion preserves Vault files and conversation history; RIL follows these foundations; Research Mode precedes RIL-backed Chat integration.
