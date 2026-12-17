# Nodus Written Content Backend v1 — Implementation Notes

**Date:** 2026-12-17  
**Repository:** raagassteven6-max/nodus  
**Specification:** [Approved architecture](NODUS_WRITTEN_CONTENT_ARCHITECTURE.md)  
**Owner:** Steven R.

## Delivered in this branch

- Authenticated `POST /v1/written-content` Worker route.
- Required owner-verified Workspace, supported format, original instruction and explicit model ID.
- Reuses the existing `retrieve` hybrid vector/keyword implementation and existing `chat` provider adapter; no second model registry or embedding store.
- Bounded request planning: original prompt plus two complementary evidence intents; three retrieval calls maximum.
- Reciprocal Rank Fusion across query result ranks, chunk deduplication, top-14 evidence budget and owner/live-document validation before evidence enters generation.
- Format-specific compact writing contract, factual-source honesty, citation validation, warning for no evidence / removed invalid citations, source lineage returned as document/chunk/page/heading metadata.
- Existing Groq account alias requirement preserved; paid fallback disabled for this generation call; selected model is not silently changed.
- Typed frontend client and existing Lab writing studio wired to generation, draft display, copy and source panel.

## API

`POST /v1/written-content` with Supabase bearer token.

```json
{
  "workspaceId": "uuid",
  "contentType": "Article",
  "instruction": "Original writing brief",
  "modelId": "explicit-catalog-model-id",
  "groqAccountId": "GQ-KEY1"
}
```

Groq account alias is required only for recognized Groq model IDs. Response includes draft, source ledger, provider/model, prompt version, retrieval diagnostics and warnings. Supported content types: Article, Blog Post, Academic Writing, Report, Journalism / News, Custom Content.

## Boundaries / follow-up

- Retrieval is Workspace-only and rejects non-owner Workspace IDs. It never invokes Vault-wide scope.
- This v1 endpoint returns generation and source lineage synchronously; it does not yet persist a separate draft record. Draft persistence/schema and lifecycle require a separately verified migration and ownership/deletion design before being claimed complete.
- Existing provider router's supported model/task constraints still apply. Failures are surfaced; no auto-model fallback is enabled by this route.
- Retrieval evaluation against real user corpora and live staging deployment remain release gates; tests/build in CI must pass before merge.

## Validation

Worker tests cover unauthenticated access and request validation. CI workflow runs Worker tests, frontend typecheck/tests/build and backend validation when pushed. Live provider and deployed Workspace data checks are not represented by local/CI test claims.

---

*Steven R.*
