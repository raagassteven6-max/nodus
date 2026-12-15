# Nodus Phase 2 — Workspace v1 Implementation Report

**Date:** 2026-12-15  
**Repository:** `raagassteven6-max/nodus`  
**Base commit:** `7de11b2179315335fe42037ca5361999834c64b6`  
**Implementation branch:** `feat/workspaces-v1-phase-2`  
**Pull request:** [#21 — feat(workspaces): deliver Workspace v1](https://github.com/raagassteven6-max/nodus/pull/21)  
**Status:** Draft PR; not merged; not deployed.

**Authored: GPT-6**  
**Co-review: Steven R. — owner approval required before merge and release.**

---

## 1. Objective

Turn the existing nonfunctional Workspaces route into a usable first version, without changing the established Vault, Forget, or conversation-history safety boundaries.

Workspace v1 is a project-room feature. It organizes references and conversations; it is not a second document store and does not take ownership away from the Vault.

## 2. Repository contracts verified

The implementation reuses existing contracts in the repository:

- `workspaces` stores owner-scoped workspace records.
- `workspace_documents` stores owner-scoped links between workspaces and Vault documents. Its composite primary key permits one document to belong to multiple workspaces.
- RLS policies grant authenticated owners workspace create/update/delete and membership insert/delete access, while reads are owner-scoped.
- The `assert_document_live` trigger rejects attaching a document that is already tombstoned or being forgotten.
- Conversations already have nullable `workspace_id` and an owner-scoped composite foreign key to `workspaces`.
- The workspace-delete trigger records `former_workspace_name` and `workspace_deleted_at`; the FK then detaches conversations by setting only `workspace_id` to null. Conversation rows and their messages remain.
- The AI API already supports authenticated workspace conversation creation and checks that the workspace belongs to the authenticated owner.
- The Chat API already validates that workspace-scoped requests use the workspace attached to the conversation.
- Existing keyword and vector retrieval functions already implement workspace-only, whole-Vault, and workspace-plus-Vault scope behavior. The vector RPC checks `auth.uid()`; the keyword RPC runs under caller RLS.

These are repository-level facts. The live database's migration state and grants have not been verified in this phase.

## 3. Implemented product behavior

### Workspace management

- Create a workspace with a required name and optional description.
- Edit the workspace name and description.
- Delete a workspace only after an explicit confirmation.
- The workspace list and detail view are usable on desktop and mobile.

### Vault membership

- Add an existing Vault document to a workspace.
- A document can be linked to multiple workspaces.
- Remove a document's workspace link without deleting the underlying Vault document or its Storage objects.
- The database's existing live-document guard prevents adding a source that is already being forgotten.

### Workspace conversations

- Start a conversation from a workspace.
- List conversations associated with that workspace.
- New workspace conversations default to workspace-only retrieval.
- Chat lets the user choose:
  - Entire Vault
  - Workspace only
  - Workspace + Vault
- The current conversation's workspace is fetched by its ID independently of the 50-item recent-conversation list, preventing an older workspace conversation from silently falling back to Vault scope.
- The composer remains disabled until the existing conversation's scope is known.

### Workspace deletion and conversation history

Deleting a workspace:
- Removes workspace-document links through the existing cascade.
- Does not delete any Vault document.
- Does not invoke Forget or redact conversation content.
- Detaches conversations into global conversation history.
- Preserves messages, citations, and conversation identity.
- Preserves the former workspace name and deletion timestamp for clear UI labeling.
- Detached conversations continue with Vault retrieval scope; they no longer have a workspace to search.

## 4. Changes made

- `src/lib/backend.ts`: owner-scoped workspace CRUD, document membership operations, workspace conversation listing, and direct conversation lookup.
- `src/App.tsx`: functional Workspace page, workspace-scoped Chat controls, detached-history labeling, and a guard against sending before conversation scope is resolved.
- `src/styles.css`: responsive workspace management, source membership, and form styles.
- `workers/ai-api/src/index.test.mjs`: tests for owner-scoped workspace conversation creation and rejection of a workspace not owned by the authenticated user.

No SQL migration or API route change was needed: the existing repository schema, RLS, triggers, and API contracts already cover these behaviors.

## 5. Validation

All CI workflows for the final application-code head `a02b15a3a3f7660c2742e4b0f1f7c2a17fa56a81` passed:

- AI API tests: **42 passed, 0 failed**.
- Frontend TypeScript typecheck: **PASS**.
- Frontend tests: **PASS**.
- Frontend production build: **PASS**.
- Parser validation: **PASS**.
- Staging upload smoke-script syntax: **PASS**.
- Wrangler Worker bundle dry-run: **PASS**.
- Staging deployment job: **SKIPPED**; no deployment occurred.

The implementation report is maintained as a documentation-only commit after the validated application-code head. The final UI-only change also labels detached conversations in the global Conversations index; it passed the same full CI suite.

## 6. Safety and release boundary

- No Nodus Supabase access or live database inspection.
- No SQL execution or migration application.
- No secrets or deployment configuration changes.
- No Worker or frontend deployment.
- No production data changes.

Before release, verify that the live project has the compatible schema and policies represented by the repository's migrations, particularly the workspace tables, RLS grants, document-live trigger, conversation foreign key, and workspace-delete trigger. Then test create/edit/link/unlink/delete and workspace retrieval using a disposable owner account and disposable documents.

Do not test workspace deletion using important production conversations until the detachment behavior has been verified against the live schema.

## 7. Rollback

Before merge, close the PR or discard the branch; no runtime behavior changes.

After deployment, application rollback removes the UI operations but does not restore a workspace or reattach conversations after a workspace has been deleted. Workspace deletion is intentionally destructive to the workspace container and its membership links, while preserving Vault documents and conversation history.

---

**GPT-6 — Nodus implementation note.**