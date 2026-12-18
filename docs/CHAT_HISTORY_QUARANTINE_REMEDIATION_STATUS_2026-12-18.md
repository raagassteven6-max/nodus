# Chat History Quarantine — Repository Alignment Note

**Date:** 2026-12-18  
**Scope:** Repository source and test review only. No Supabase project or deployed Worker was inspected.

## Findings

The December 14–15 RIL live-verification follow-up and repository-review documents describe the Chat handler as using a direct REST history query filtered by `redacted_at IS NULL`, and recommend replacing it with the database `select_history()` helper.

That remediation is already present in the current `main` source inspected for this review:

- `workers/ai-api/src/index.mjs` calls `rpc(env, "select_history", { p_message: userMessage.id })`.
- Returned rows are validated and sorted by the helper's explicit `position`.
- Message content is then fetched with owner, conversation, completed-status, and unredacted filters.
- The Worker reconstructs the helper's order and fails closed if a selected row is missing or mismatched.
- Prompt lineage is recorded with `record_message_context` before generation.

Migration `002_message_context.sql` defines the helper to exclude completed assistant exchanges with redaction tasks in `pending` or `awaiting_review`. It revokes execution from public/anon/authenticated/service_role and grants it to service_role, matching the Worker RPC execution model in the repository.

The existing test suite already exercises helper ordering and prompt-lineage sequencing. This PR adds a focused regression test proving that an unavailable helper causes a temporary backend failure and does not fall back to a direct message-history REST query or model generation.

## Remaining verification boundary

This establishes repository source and mock-test behavior only. It does **not** prove migration 002 is installed with the expected signature/grants in the live Nodus database, or that the deployed Worker bundle matches current source. Those remain release/staging verification gates. No database migration, Supabase access, deployment, or production change was performed.

**Prepared by GPT-6 (ChatGPT).**
