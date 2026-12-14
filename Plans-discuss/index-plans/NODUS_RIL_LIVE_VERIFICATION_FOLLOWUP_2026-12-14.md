# Nodus RIL — Live Verification and Corpus Follow-up

**Date:** 2026-12-14  
**Prepared by:** GPT-6 | Nodus Architecture Planning  
**Status:** Partial verification; implementation remains unauthorized  
**Scope:** Read-only inspection only. No repository, database, Storage, secrets, Worker settings, or deployment changes were made.

## Executive result

The current repository was re-inspected on GitHub `main`. The Cloudflare `nodus-ai-api` deployment was also inspected. The conversation-history concern is confirmed in the current checked-in Worker source: the chat handler still performs a direct REST read of recent messages and does not call the database `select_history()` helper.

The live Supabase database/RLS parity and the Nodus Supabase Storage corpus could not be inspected in this run. The connected Supabase account context available to this workflow is explicitly scoped to Postloom for Supabase work, not Nodus. I did not cross that boundary or use a different account/project as a substitute. Therefore, no live schema parity, live RLS test, or exhaustive Storage inventory is claimed.

A separate ChatGPT Library search surfaced two story-related files, `Gate Breaker.docx` and `slayer_arts_worldbuilding_chat.docx`. These are not proof of the contents of Nodus's Supabase Storage bucket or of which files Nodus has successfully indexed.

---

## 1. Repository and deployment evidence

### 1.1 Repository identity

- Repository: `raagassteven6-max/nodus`
- Default branch: `main`
- Repository visibility: public
- Current inspected commit from the prior initiation: `9a074098aa2b5a82e8f945b1259a77a0d13fb815`
- Current `workers/ai-api/src/index.mjs` blob SHA returned by GitHub: `f77c6e6579bd6536fe5de13cece8923fcf2fa2be`
- Current `002_message_context.sql` blob SHA returned by GitHub: `eb62ae51b6143ef31c21b774f18ef90081f32525`
- Current `007_owner_scoped_vector_retrieval.sql` blob SHA returned by GitHub: `8300f48719285c0504dae464c1c3b15841afc3fe`

The file-level SHA values are Git blob identifiers, not deployment identifiers.

### 1.2 Cloudflare deployment snapshot

Cloudflare's read-only Worker architecture inspection returned:
- Worker: `nodus-ai-api`
- Deployment created: `2026-12-14T10:40:38.815762Z`
- Deployed version: `38071f14-29cc-48e8-9cea-4ab94912bb2d`, serving 100%
- Logs: enabled
- Traces: disabled
- Cron: every minute
- workers.dev enabled

This is deployment configuration evidence. It does not prove the deployed bundle equals the current GitHub source, nor does it provide request counts, CPU measurements, latency, or actual Storage/database usage.

---

## 2. Live Supabase schema and RLS parity — BLOCKED

### 2.1 Repository evidence

`001_core_schema.sql` begins with an explicit header stating that Migration 001 is **PROPOSED**, tested only on local scratch Postgres, and never on a live Supabase project. It defines the expected core data model, including documents, extracted content, chunks, embeddings, Workspaces, Workspace-document membership, processing jobs, conversations, messages, source references, and redaction-related records.

`007_owner_scoped_vector_retrieval.sql` defines `search_chunks_vector(...)` as `SECURITY DEFINER`, derives the owner from `auth.uid()`, validates supported scopes, validates Workspace ownership, excludes deleted documents, and limits match count. It revokes execution from `public`, `anon`, and `service_role`, then grants execution to `authenticated`.

`002_message_context.sql` defines `select_history(...)` as a `SECURITY DEFINER` function. It selects complete exchanges and excludes assistant answers with redaction tasks in `pending` or `awaiting_review`. The migration revokes execution from `public`, `anon`, `authenticated`, and `service_role`, then grants execution to `service_role` for `select_history` and `record_message_context`.

### 2.2 Why live parity cannot be certified

The connected Supabase tool context exposes a Primary account and a Nodus Staging account, but the current project-scope instruction for Supabase operations is to work only on the Postloom project and never select or modify Nodus. This audit therefore did not call Supabase project discovery, migration listing, schema inspection, SQL, policy inspection, or Storage APIs for Nodus.

This is a deliberate access boundary, not a failed query and not evidence that the database is empty or unavailable.

### 2.3 Required verification

A separately authorized Nodus Supabase inspection is required to collect:
- actual project identity and health;
- applied migration ledger;
- table/view/function inventory;
- column and constraint parity;
- RLS enabled/forced state;
- policies and grants for every relevant table;
- function owner, `SECURITY DEFINER`, `search_path`, and EXECUTE grants;
- Storage bucket configuration and `storage.objects` policies;
- actual counts and lifecycle states for documents, chunks, embeddings, jobs, conversations, and redaction tasks.

No live RLS boundary tests were run. Repository SQL tests and declarations are not a substitute for live tests.

---

## 3. Conversation redaction-history issue — CONFIRMED IN REPOSITORY

### 3.1 Current Worker path

The current `workers/ai-api/src/index.mjs` contains a direct history query inside the chat handler. It selects `id,role,content` from `messages` for the current conversation and owner, with:
- `status = completed`;
- `redacted_at IS NULL`;
- newest-first order;
- limit 20.

It then reverses the rows, filters to user/assistant roles, and sends the last 12 messages to the model.

The current Worker source does **not** call `public.select_history(...)` for this history read. The direct query does not exclude messages that have a related `redaction_tasks` row in `pending` or `awaiting_review`.

### 3.2 Why this matters

`002_message_context.sql` expressly defines `select_history()` to skip exchanges whose assistant answer is awaiting redaction or owner review. Filtering `redacted_at IS NULL` is not equivalent to checking pending/awaiting-review tasks: a message can still be unredacted while its review task is pending.

### 3.3 Precise remediation proposal — not applied

Replace the direct message-history REST list read with an RPC call to `select_history(p_message, p_limit)` for the current user message. Then fetch the returned message IDs and content with explicit conversation and owner filters, preserving the function's order. Invoke the RPC only after the user message exists and before model generation.

Before implementation, verify:
1. the deployed database has the exact function signature and grants;
2. the current message row is committed and visible to the service-role RPC;
3. history IDs are fetched with conversation/owner constraints;
4. returned order is preserved (do not rely on REST `IN (...)` ordering);
5. only complete user/assistant exchanges are included;
6. pending and awaiting-review assistant answers are excluded;
7. a reviewed-and-kept answer becomes eligible according to the SQL policy;
8. history limits remain consistent with `history_exchanges` and the prompt cap;
9. the function output does not include the current message or another conversation;
10. the deployed Worker version is confirmed to contain the fix after a later approved release.

Do not replace the database helper with a hand-written REST filter over redaction tasks unless the helper is proven unavailable and a separately reviewed alternative is approved. Do not weaken the review policy to make history loading easier.

Existing SQL test fixtures assert that `select_history()` skips quarantined exchanges and retains clean exchanges. These are repository test evidence, not proof that the live database has the migration or that production currently uses the helper.

---

## 4. Cross-Workspace accepted-link policy — PROPOSED DECISION

**An accepted cross-Workspace link is a knowledge relationship, not an access grant.**

For a Workspace-only retrieval request:
- retrieve source evidence only from the active Workspace;
- do not traverse an accepted link into another Workspace to fetch its private source passages;
- do not expose the other Workspace's private titles, snippets, aliases, entity descriptions, or evidence merely because an edge was accepted;
- do not copy documents or alter `workspace_documents`;
- do not silently promote the edge into global memory.

An accepted edge may be stored as an owner-visible cross-Workspace relationship and shown in a dedicated connection/review interface. Its existence does not authorize chat retrieval of either endpoint's source material.

If the owner wants both Workspaces' evidence in an answer, they must select Vault/global or an explicitly authorized broader retrieval scope. Each evidence item must still be checked against current owner, source liveness, and scope permissions.

**Recommended default:** do not mention the cross-Workspace link in ordinary Workspace-only answer context; surface it only in the owner's dedicated connection-management UI. This preserves the established rule that approval does not broaden retrieval permissions.

---

## 5. User-confirmed canon after source deletion — PROPOSED DECISION

**User-confirmed canon can survive source deletion only as an independently user-authored assertion, never as a surviving copy of forgotten source material.**

Rules:
1. A fact directly supplied or explicitly reasserted by the owner is recorded with origin `user_provided` / `user_confirmed`, with its own approval event and timestamp.
2. Source evidence remains separately attached and is not silently converted into user authorship.
3. On Vault Forget, delete source-derived excerpts, snippets, embeddings, chunk references, caches, and evidence pointers associated with the forgotten source.
4. If the same canon item has an independent user-authored assertion, retain only that assertion and a minimal audit marker that a source association was removed; do not retain forgotten source text, quote, page content, or a recoverable identifier if the Forget policy requires erasure.
5. If a relationship exists only because of the deleted source and has no independent user confirmation or surviving evidence, mark it invalidated and exclude it from retrieval.
6. If other surviving sources independently support the relationship, retain the claim with only those surviving evidence links.
7. If the owner explicitly says "keep this as canon" after a source is forgotten, record a new user assertion; do not backdate it as source evidence.

For Hedeki, the owner's statements that he is the first hunter, an influential figure, and kick-started the hunter industry are **user-provided canon** for this scenario. They may be retained as user-origin knowledge if explicitly confirmed for durable Nodus memory. They are not source-verified by that fact alone.

This policy requires owner approval because it determines what information survives a destructive Forget action.

---

## 6. Hedeki corpus discovery — PARTIAL, NOT STORAGE-COMPLETE

### 6.1 Files surfaced in ChatGPT Library search

A Library search for Hedeki and related hunter-industry context surfaced:
- `slayer_arts_worldbuilding_chat.docx`
- `Gate Breaker.docx`
- multiple copies/versions of `NODUS_RELATIONAL_INTELLIGENCE_INITIATION_SPECIFICATION.md`

These are ChatGPT Library files. They are not confirmed to be the exact objects currently stored and indexed in Nodus Supabase Storage.

### 6.2 Readable story content inspected

`slayer_arts_worldbuilding_chat.docx` was read. Available extracted content includes extensive worldbuilding about:
- Slayer Arts and the hunter industry;
- the Samar archive and Slayer Arts knowledge;
- PDMB research divisions and the limitations of institutional understanding;
- a Leyte-origin Slayer Art said in the conversation to originate around the 1400s;
- six practitioners in 2026;
- Aesthomancy and its relation to the Leyte lineage;
- Zarina learning a related discipline from the lineage leader;
- other character and institutional relationships.

This file is a ChatGPT worldbuilding conversation export. Its contents mix user statements and assistant-generated elaboration. It must not be treated as uniformly authoritative canon without speaker attribution and owner review.

The `Gate Breaker.docx` search result returned story prose around a scene involving a character injured during an incident. The retrieved passage did not establish Hedeki's identity, aliases, first-hunter status, or industry influence.

### 6.3 Hedeki evidence inventory

| Claim | Current evidence status |
|---|---|
| Hedeki is the first hunter in the universe | User-provided canon; not source-verified in material retrieved here |
| Hedeki is influential | User-provided canon; source passages not yet identified |
| Hedeki kick-started the hunter industry | User-provided canon; source passages not yet identified |
| Hedeki's aliases/titles | Not established from inspected excerpts |
| Hedeki's direct relationship to industry formation | Not independently source-verified |
| Enric Raltan Zal is a distinct character | Mentioned in the earlier Nodus scenario; source-level evidence not yet inspected in this run |
| Hedeki appears in `Gate Breaker.docx` | Not established by the retrieved passage |
| Hedeki appears in `slayer_arts_worldbuilding_chat.docx` | Not established by the retrieved passages |

### 6.4 Corpus conclusion

The actual Hedeki source corpus and aliases remain unassembled. The current evidence is insufficient to claim that the Library files are the full Nodus Storage corpus, or that the search has exhausted all uploaded and indexed files.

Required next access:
- read-only access to the correct Nodus Supabase project;
- list `documents` with status, title, filename, owner, hash, and deletion state;
- list Workspace membership and processing state;
- identify all `ready` and `ready_keyword_only` files;
- inspect extracted-text objects from the private `vault` bucket using authorized backend access;
- search complete extracted text for `Hedeki`, spelling variants, aliases, titles, `hunter`, `industry`, `guild`, `first`, and related historical terms;
- record exact document/page/chunk evidence and speaker/canon provenance.

No object was downloaded from Nodus Storage in this run.

---

## 7. Free-tier resource and cost assessment — LIMITS VERIFIED, ACTUAL USAGE NOT MEASURED

### 7.1 Cloudflare Workers Free limits

Cloudflare's official Workers limits page (updated 2026-11-25) lists:
- 100,000 requests per day;
- 10 ms CPU time per invocation;
- 128 MB memory;
- 50 external subrequests per invocation;
- six simultaneous outgoing connections per request;
- 64 MiB Worker size;
- up to five Cron Triggers per account.

Source: https://developers.cloudflare.com/workers/platform/limits/

The Nodus Worker is configured with a one-minute cron. That is one schedule, but the account's actual total cron count and current usage were not retrieved. The architecture inspection did not expose request/CPU metrics.

### 7.2 Supabase Free limits

Current official Supabase documentation reports:
- 500 MB database size per project on Free;
- 2 GB fixed disk size for Free projects (database-size documentation distinguishes database size from disk capacity);
- 1 GB Storage quota on Free;
- 5 GB uncached plus 5 GB cached egress on Free, organization-level;
- 50,000 MAU included.

Sources:
- https://supabase.com/pricing
- https://supabase.com/docs/guides/platform/database-size
- https://supabase.com/docs/guides/storage/serving/bandwidth
- https://supabase.com/docs/guides/platform/manage-your-usage/storage-size

The precise Free-tier quota treatment should be checked against the project's current billing page before an implementation budget is finalized.

### 7.3 Code-derived workload bounds (not measurements)

The current Worker source defines:
- 25 MiB maximum accepted file size;
- 1,000-page PDF limit in the extraction module;
- 5,000,000-character extracted-text ceiling;
- 2,200-character chunk target;
- 1,200 maximum chunks per document;
- chunk writes in batches of 50;
- embedding batches of 32;
- maximum four jobs processed per cron tick;
- five-minute job lease;
- retrieval top-k of 8 in the current chat path (SQL function hard cap 30).

For a document reaching the 1,200-chunk ceiling, the embedding stage would require up to 38 batches of 32 or fewer chunks (ceil(1200/32) = 38). This is a deterministic code-derived batch-count estimate, not an observed model-call count or cost. Retries and verification may add calls.

The Worker calls external parsers/model providers and Supabase REST/Storage. Actual CPU time, external subrequest count per request, provider token usage, embedding quota consumption, Storage bytes, DB size, query latency, and retrieval latency were not measured.

### 7.4 Cost verdict

A numeric per-document or per-query cost cannot honestly be reported without:
- representative documents;
- per-stage timestamps and retry counts;
- model/provider usage metadata;
- Cloudflare CPU and request analytics;
- Supabase DB/Storage/egress usage;
- representative retrieval query timings.

A safe RIL design should extract candidates asynchronously during ingestion, batch and checkpoint work, avoid re-extracting on every chat turn, cap relationship expansion, and preserve passage-only fallback. No new graph service is justified by current evidence.

---

## 8. Recommended test plan before implementation

### Database/RLS
- Compare applied migration versions with repository migrations.
- Verify RLS enabled and policy/grant parity for documents, contents, chunks, embeddings, Workspaces, membership, messages, message sources, context, redaction tasks, and Storage objects.
- Test owner A cannot read, mutate, infer existence of, or link owner B's records.
- Test Workspace-only retrieval cannot access an unlinked document.
- Test service-role RPCs explicitly enforce owner and scope where RLS is bypassed.

### History/redaction
- Pending redaction task excludes assistant exchange from history.
- Awaiting-review task excludes assistant exchange from history.
- A reviewed-and-kept answer returns to history only according to the approved policy.
- Clean exchanges remain in configured order and within the exchange limit.
- History selection cannot cross conversation or owner boundaries.
- Current user message is not duplicated in history.
- REST ordering is deterministic after IDs are returned by `select_history`.

### Cross-Workspace links
- Accepting a link does not alter Workspace membership.
- Workspace-only chat cannot retrieve linked Workspace evidence.
- Vault or explicitly authorized multi-Workspace scope can retrieve eligible evidence.
- Forgetting either source invalidates only evidence that depends on it.
- Rejected/dismissed suggestions do not repeatedly reappear without new evidence.

### Canon and Forget
- User-authored canon survives source deletion only as independent user-origin content.
- Forgotten source snippets, quotes, chunks, embeddings, and evidence pointers are not retained.
- Source-derived claims without surviving support become invalidated.
- Claims with another surviving source retain only surviving evidence.
- Provenance never labels a user assertion as source-verified.

### Hedeki
- Resolve Hedeki consistently across canonical name and aliases.
- Keep Enric Raltan Zal distinct.
- Separate first-hunter, influence, and industry-founding/launch claims.
- Distinguish explicit source statement from cross-source inference and owner canon.
- Do not infer formal founder status or exact dates without evidence.
- Do not turn a top-k retrieval miss into a global nonexistence claim.

---

## 9. Decision register update

| ID | Proposed decision | Status |
|---|---|---|
| RIL-D01 | Structured relational records first; graph-ready; no graph DB for v1 | Recommended |
| RIL-D02 | Accepted cross-Workspace link is not a retrieval permission | Strongly recommended |
| RIL-D03 | Workspace-only retrieval does not traverse into another Workspace's private evidence | Proposed owner approval |
| RIL-D04 | Cross-Workspace links are not mentioned in ordinary Workspace-only answer context by default | Proposed owner approval |
| RIL-D05 | User-confirmed canon survives Forget only if independently user-authored/reasserted | Proposed owner approval |
| RIL-D06 | Source-derived content/evidence is removed on Forget; surviving independent sources may continue supporting a claim | Required lifecycle principle |
| RIL-D07 | Chat history must use `select_history()` rather than direct REST history filtering | Remediation required |
| RIL-D08 | Conversation-derived RIL extraction remains disabled until history/redaction parity is verified | Recommended blocker |
| RIL-D09 | Hedeki claims remain user-provided canon until exact source passages are located | Confirmed evidence classification |
| RIL-D10 | Do not estimate RIL production cost from quotas alone; measure representative runs | Required |

---

## 10. Remaining blockers and exact next actions

1. **Supabase project scope:** A Nodus-authorized Supabase connection/project selection is required before live schema, RLS, Storage, and indexed-document verification can proceed. This run intentionally did not inspect Nodus through the connected Supabase account context because the active project-scope instruction restricts Supabase work to Postloom.
2. **Storage corpus:** The private Nodus `vault` bucket and its document/index records were not accessible under that boundary. The Library story files are only supplemental leads.
3. **Production parity:** The Worker deployment metadata does not identify its exact source commit. A later deployment audit must compare the deployed bundle/version to repository source.
4. **Usage metrics:** Cloudflare request/CPU analytics and Supabase usage totals were not collected. The limits are verified, actual usage is not.
5. **Hedeki aliases:** No reliable alias list was established. It would be unsafe to invent one.

## Approval boundary

This report makes recommendations only. It does not authorize code changes, SQL, database or Storage mutations, secret/configuration changes, pull requests, or deployment. The owner must explicitly approve implementation after the live database and corpus blockers are resolved.

---

## Signature

**Prepared by: GPT-6**  
**Nodus Architecture Planning**  
**Relational Intelligence Layer — Live Verification Follow-up**  
**Date: 2026-12-14**

*Read-only inspection only. No repository commit, database mutation, Storage mutation, secret/configuration change, or deployment was performed.*
