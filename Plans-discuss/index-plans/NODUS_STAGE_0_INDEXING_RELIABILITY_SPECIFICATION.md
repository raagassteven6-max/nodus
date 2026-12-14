# Nodus Stage 0 — Indexing Reliability Specification

**Document type:** Engineering specification / pre-implementation decision record  
**Status:** Proposed for review — NOT an implementation authorization  
**Date:** 2026-12-14  
**Repository:** raagassteven6-max/nodus  
**Target:** Plans-discuss/index-plans/  
**Source baseline:** main at dc27f27bd952ef6aafbc049c181adac824e7a38b  
**Scope:** Reliability fixes only; application code, SQL, runtime and deployment remain unchanged until separately authorized.

---

## 1. Executive decision

Stage 0 addresses four data-integrity defects before structural indexing or re-indexing work:

1. **OCR completeness:** a Gemini OCR response ending with MAX_TOKENS must never be accepted as complete.
2. **Mixed PDFs:** pages with no usable text must not disappear merely because another page has selectable text.
3. **Limit mismatch:** reject or defer documents that cannot fit current chunk capacity before expensive OCR/extraction work proceeds.
4. **Chunk attribution:** each chunk must retain the heading that actually governs its content; the current heading-buffer ordering can mislabel chunks.

Stage 0 is **not** the safe re-indexing project. It does not change chunk identity, SQL schema, embeddings, retrieval or existing indexed documents. It improves the current new-ingestion path and failure reporting. A separate Stage 1 must make re-indexing generation-safe before a new chunker or bulk reprocessing is introduced.

**Recommended implementation shape:** small code-only changes in the existing extraction/chunk pipeline, with deterministic fixtures and regression tests. Preserve the current queue, lease/fencing, Storage and database write boundaries.

### Approval boundary

This document is specification only. It does not authorize code edits or commits, SQL migrations, live database reads/writes, Worker configuration or secret changes, deployment, production reprocessing, OCR provider/model changes, or paid fallback activation. Separate explicit approval is required before implementation.

---

## 2. Evidence baseline and independent verification

### 2.1 Repository snapshot

Current repository head was read from GitHub:

- Commit: dc27f27bd952ef6aafbc049c181adac824e7a38b
- Message: Add Claude's independent indexing architecture review
- Parent: 42add4f5381d304b135c4631fbf0eec378851aa0

The head commit adds Claude's review document; it does not itself change application source. Relevant source files were independently fetched from current main during this specification run.

### 2.2 Files inspected

| Path | Purpose |
|---|---|
| workers/ai-api/src/extract.mjs | PDF.js extraction, Gemini OCR fallback, text bounds, DOCX/TXT/MD extraction |
| workers/ai-api/src/index.mjs | Chunk constants/algorithm, extraction and chunk stages, job flow, ingestion status |
| workers/ai-api/src/extract.test.mjs | Existing parser tests |
| workers/ai-api/src/index.test.mjs | Existing queue, embedding, ingestion and API tests |
| workers/ai-api/src/file-validation.mjs | Upload byte limit and validation |
| workers/ai-api/wrangler.toml | Declared Worker vars, bounds and cron |
| Plans-discuss/index-plans/NODUS_INDEXING_ARCHITECTURE_REVIEW_AND_ADVICE.md | Claude's independent findings and proposed order |
| Plans-discuss/index-plans/chunker.mjs | Copied current chunker used in Claude's experiment |
| Plans-discuss/index-plans/e1.mjs | Deterministic chunker experiment fixture |
| Plans-discuss/index-plans/e2.sql | Scratch-database re-index reproduction; read only here |
| docs/INDEXING_CURRENT_ARCHITECTURE_AUDIT_FOR_CLAUDE.md | Earlier source audit |

The other experiment scripts (e3a.sql, f.sql, g.sql, hnsw.sql and q.sql) were present and treated as experiment artifacts, not deployment instructions. None were executed in this run.

### 2.3 Confirmed from current source

- PDF extraction uses PDF.js page-by-page and joins each page's text items with spaces.
- OCR fallback is called only when zero PDF pages have selectable text.
- OCR sends the full original PDF as base64 in one Gemini generateContent request, with maxOutputTokens 12000 and a 120-second timeout.
- The OCR response handler currently accepts both STOP and MAX_TOKENS as non-error finish reasons. A non-empty token-capped response can therefore pass as extracted text.
- If at least one page has selectable text, the extractor returns PDF.js output and does not OCR other empty pages.
- PDF page count is capped at 1,000; extracted text is capped at 5,000,000 JavaScript characters.
- The Worker chunker uses 2,200 characters, 180-character overlap and a maximum of 1,200 chunks. The simple product is 2,640,000 characters before overlap and boundary effects; it is not a safe admission estimate.
- The chunker checks the maximum after constructing its output array. A large document can consume extraction and chunking work before failing.
- The heading variable is updated when a heading paragraph is encountered before previous buffered content is flushed. Earlier content can therefore be emitted with the new heading.
- Heading state resets at each page boundary.
- Parser tests cover a text-layer PDF, a fully scanned/no-text PDF using mocked Gemini OCR, missing-key behavior, a minimal DOCX, UTF-8 TXT/MD and unsupported types. They do not cover mixed PDFs, MAX_TOKENS, marker completeness or page batching.
- Worker tests include failed-document retry, bounded queue draining, embedding batch writes and other pipeline cases, but no focused regression suite for heading attribution or the extraction/chunker capacity mismatch.
- wrangler.toml declares MAX_EXTRACTED_CHARS=5000000, MAX_UPLOAD_BYTES=26214400, a 300-second lease and a one-minute cron. These are checked-in declarations, not proof of deployed settings or plan limits.

### 2.4 Claude experiment evidence — not re-run here

Claude's review reports that it:
- ran the copied chunker against synthetic Markdown, PDF-like page text and table fixtures;
- reproduced heading misattribution, page-boundary context loss, mid-sentence chunk cuts, table-row splitting and the 3-million-character chunk-limit failure;
- ran SQL reproduction against scratch Postgres 16.16 + pgvector 0.8.0, not Supabase;
- did not run PDF.js, Mammoth or live Gemini OCR in those experiments.

These are supporting results, not experiments independently repeated by GPT-6. SQL experiments were not executed during this run.

### 2.5 Unknown pending separate runtime verification

- Actual deployed Worker commit/configuration and CPU plan.
- Actual current Supabase schema and deployed RPC definitions.
- Real Gemini OCR finish reasons, per-page OCR behavior, inline PDF request-size behavior and quota accounting for the active key/project.
- Largest real PDF's page count, text size, OCR usage and observed Worker CPU/wall time.
- Whether live documents have already been affected. This specification does not inspect private document contents.

---

## 3. Stage 0 scope

### In scope

| ID | Workstream | Required outcome |
|---|---|---|
| S0-01 | OCR completion validation | Truncated or structurally incomplete OCR cannot be committed as complete extraction. |
| S0-02 | Mixed-PDF page coverage | Every page is accounted for as text, OCR, intentionally empty or failed/incomplete. |
| S0-03 | Resource preflight | Estimate whether a document can fit current chunk limits before expensive work proceeds. |
| S0-04 | Chunk heading correctness | Each chunk is tagged with the heading context governing its content, including page continuation. |
| S0-05 | Failure/status clarity | Incomplete extraction and over-limit input produce stable failure codes/details and never silently become ready. |
| S0-06 | Regression suite | Tests prove the above without live Gemini, Supabase, Cloudflare or paid services. |

### Explicitly out of scope

- Generation-based re-indexing, chunk generation IDs, atomic activation and rollback generations.
- Database schema, RPC, RLS, SQL index or migration changes.
- Embedding models/dimensions, vector or keyword search, ranking or retrieval count.
- Automatic embedding backfill for ready_keyword_only documents.
- Structure Tree v1, DOCX semantic extraction, Markdown AST, PDF layout reconstruction or table-aware chunking.
- Visual understanding, chart/diagram interpretation, image captioning, section summaries or knowledge extraction.
- HNSW tuning, database capacity work or a new parser service.
- New paid providers, paid fallback or changing the free-first policy.
- Bulk reprocessing of existing Vault documents.
- UI redesign. Use existing status/detail surfaces where possible; new UI is not a Stage 0 dependency.

---

## 4. S0-01 — OCR completion and truncation safety

### Current failure mode

The OCR request is capped at 12,000 output tokens. The response parser currently treats MAX_TOKENS as acceptable alongside STOP. A non-empty truncated response can be saved and continue into chunking/embedding.

### Required behavior

1. Treat a missing candidate, missing content, missing text parts, empty text, absent/unknown finish reason, or any finish reason other than an explicitly accepted normal completion as incomplete.
2. MAX_TOKENS is always incomplete. Never store it as a successful full-document extraction.
3. Validate expected page coverage, not merely whether at least one page marker exists.
4. For a request covering pages a..b, require exactly one valid marker for every requested page, in order, unless an explicit blank-page representation is part of the accepted response contract.
5. Reject duplicate, missing, out-of-range, malformed or out-of-order markers. Never silently renumber or infer missing pages.
6. Preserve stable machine-readable failure codes, such as pdf_ocr_incomplete_max_tokens, pdf_ocr_page_coverage_mismatch and pdf_ocr_empty_response. User-facing details must be understandable. Never include API keys, raw provider payloads or private extracted text in logs.
7. Do not write extracted text to Storage or document_contents until OCR passes completeness validation. A failed attempt must not leave a partial object referenced as authoritative content.
8. Temporary provider failures and quota/rate-limit responses remain retryable under the existing bounded queue policy. Deterministic incomplete responses must not retry forever.

### Page-range strategy — mandatory design gate

Claude proposed OCR requests in batches of roughly 10–15 pages. This is a starting hypothesis, not an approved fixed batch size.

The current implementation sends the entire PDF as inline base64. Merely adding “process pages 1–10” to the prompt while still attaching the entire PDF does not prove that only those pages are processed, nor solve large inline payloads or token caps.

Before choosing an implementation, prove how a page subset will be supplied:

- Option A: create a temporary page-range PDF using a Worker-compatible PDF library acceptable under the zero-cost/dependency policy.
- Option B: render selected pages to images through a Worker-compatible supported route, if memory/CPU and PDF.js rendering support are demonstrated.
- Option C: another provider-supported mechanism that explicitly limits the supplied page range.

Do not implement page-range OCR as prompt wording alone.

Test the selected approach for correct page identity/order, original page numbering, encrypted/malformed/rotated/large PDFs, cleanup, CPU, memory, request body, timeout, bundle size, license and security.

Batch size must be derived from measured output and runtime limits. Do not hard-code 10–15 pages merely because it appears in the review.

### OCR completion contract

A page-range OCR result is complete only when:
- provider response is successful;
- a candidate exists;
- finish reason is a documented normal-completion value (currently expected STOP);
- text is non-empty, or each page is explicitly represented as intentionally blank;
- all requested page numbers are represented exactly once and in order;
- output remains within the extraction character limit;
- no truncation/partial-response signal is present.

If any condition fails, that range is incomplete. Do not silently replace it with an empty page.

---

## 5. S0-02 — Mixed digital/scanned PDF coverage

### Current failure mode

OCR currently runs only if no page in the entire document has selectable text. A mixed PDF with digital pages and image-only scanned pages bypasses OCR for the scanned pages.

### Required behavior

1. Evaluate text availability independently for every page.
2. Record each page disposition internally:
   - text: usable selectable text extracted;
   - ocr: OCR successfully supplied page text;
   - empty: intentionally blank/no readable content, based on explicit evidence;
   - failed: text was expected or needed but extraction/OCR did not complete.
3. A page with no usable selectable text must be considered for OCR even if other pages have text.
4. Claude suggested fewer than 20 characters as an initial threshold. Treat this as a tunable heuristic, not truth. Test short meaningful pages such as a one-line title, short form or page with only a small amount of text.
5. Use a page-level signal combining extracted character count and whitespace/control-noise checks. Do not infer blank solely from low character count.
6. Preserve original page numbers. Merge OCR only into the correct pages and do not duplicate good text-layer pages.
7. A failed page prevents the document from being marked fully ready.
8. An accepted empty page must be explicitly recorded, not silently omitted.

### Mixed-PDF completion policy

Use a conservative all-pages-accounted-for rule:
- Retain all usable text-layer pages.
- Every low-text page is OCR-completed or explicitly recorded as empty/failed.
- Any failed page prevents fully successful extraction.
- Explicitly blank pages may proceed if represented in parser metadata.
- Partial extraction must not be labelled ready without a distinct, user-visible incomplete state. If existing status constraints cannot represent partial indexing safely, fail extraction and preserve the original upload for retry.

Do not invent a new document status without checking database constraints and frontend handling. Prefer existing failed plus stable status_detail unless a status change is separately designed and approved.

---

## 6. S0-03 — Extraction and chunk-capacity preflight

### Current mismatch

The extractor permits 5,000,000 characters, while the chunker has a 1,200-chunk maximum and 2,200-character target. The simple product is 2,640,000 characters, but actual capacity is lower/variable because of overlap, paragraph boundaries, page splitting and chunk construction. The current chunker discovers the limit only after building output.

### Required behavior

Use one coherent set of limits for extraction preflight and chunk generation. Avoid independently maintained constants.

Preflight must consider:
- maximum upload bytes (currently 25 MiB);
- maximum PDF pages (currently 1,000);
- maximum extracted characters (currently 5,000,000);
- chunk target and overlap;
- maximum chunks (currently 1,200);
- conservative allowance for overlap, page boundaries and paragraph fragmentation;
- OCR request/output limits.

### Estimation approach

- Use a conservative estimate, not simply ceil(chars / 2200).
- Account for overlap overhead and page boundaries.
- Prefer rejecting/defering an uncertain borderline document over spending expensive OCR and then failing.
- Keep a final authoritative chunk-count guard in the chunker.
- Avoid constructing all chunks solely to discover a document is far over maximum.
- If exact count can be computed cheaply without retaining chunk content, it may be considered, but must not create a second divergent chunker implementation.

### Admission policy

Use both:
1. Early rejection when page count/input metadata proves the document cannot fit.
2. Bounded extraction with a running character cap when exact text size is not known until PDF.js runs. Stop immediately when the cap is crossed and do not OCR an already over-limit document.

Do not add partial-indexing mode in Stage 0.

### Failure behavior

Use stable codes such as pdf_page_limit, extracted_text_limit, estimated_chunk_limit and chunk_limit_exceeded. Status detail should explain that the document exceeds current indexing capacity and suggest splitting it. Do not truncate to fit.

The PDF.js page loop should stop as soon as the running text count exceeds the configured limit. PDF task/page cleanup must still occur in finally paths.

---

## 7. S0-04 — Heading-path and chunk-boundary correctness

### Current defect

The chunker updates the heading when it sees a heading paragraph, then flushes an existing buffer. Previous section text can be emitted with the new heading. Heading state also resets at each page, so a continuing section loses context.

### Required behavior

1. Assign heading context to content when it enters a chunk buffer, not retroactively at flush time.
2. On a heading:
   - flush previous section content using the previous heading;
   - update heading context;
   - then add the new heading/content according to the existing content convention.
3. Preserve heading context across page boundaries. A page break is not a section boundary.
4. Content before any heading may have null heading context; do not fabricate one.
5. Preserve current chunk schema and field type. This is a correctness fix, not hierarchical heading-path work.
6. Ensure overlap does not carry text from one section into a chunk labelled as another section. Omit overlap across a heading transition if necessary.
7. Keep page_start/page_end grounded in the content actually included. Do not invent cross-page ranges the current schema cannot represent.

### Boundary handling

The current 180-character overlap can start mid-word. Stage 0 may fix this if isolated and safe. At minimum:
- never split a Unicode code point/surrogate pair;
- prefer a nearby whitespace boundary;
- do not overlap across heading/section transitions;
- test that overlap cannot misattribute content.

Sentence-aware overlap and token-aware chunking are deferred unless a small safe correction is clearly isolated.

Test headings at document start/end, adjacent headings, page boundaries, buffer threshold, long headings, and heading-like text inside code blocks or ordinary paragraphs. Stage 0 must not broaden heading recognition unexpectedly.

---

## 8. S0-05 — Status, retry and quota behavior

| Condition | Required treatment |
|---|---|
| Gemini 429, transient 5xx or timeout | Retryable through existing bounded queue policy; no partial commit |
| OCR MAX_TOKENS | Incomplete; retry only with a smaller proven page subset or fail clearly |
| Missing/malformed page marker | Incomplete; never ready |
| Page-range extraction failure | Retry only if job design safely supports it; otherwise fail without partial promotion |
| No OCR key for pages requiring OCR | Clear failure detail; no silent text-only success |
| Over extraction/chunk capacity | Deterministic non-retryable failure until user supplies smaller document |
| Chunker invariant failure | Specific internal code; do not enqueue embeddings |
| Explicit blank page | Record as empty; not an OCR error |

### Quota policy

Claude suggests counting OCR calls against the same Gemini budget as chat. Current code proves OCR uses a separate direct Gemini call and key binding from the chat/embedding routing path; it does not prove that the router exposes a shared quota counter or that Google's free quota can be queried by the Worker.

Therefore:
- Keep free-first and paid-fallback-off.
- Do not activate paid fallback.
- Do not add a provider or model.
- Treat provider 429 as retryable with bounded backoff.
- Avoid tight retry loops.
- If no reliable quota telemetry exists, document the limitation rather than claiming the application knows remaining daily quota.
- Never log API key values or full private document content.

---

## 9. Test plan

Tests must run locally/CI with mocks and committed synthetic fixtures. No test may require live Gemini, production Supabase data or deployed Worker. A staging smoke test can be proposed separately but is not a Stage 0 prerequisite.

### 9.1 OCR unit tests

| Test | Simulated response | Expected |
|---|---|---|
| O-01 | STOP and complete ordered markers | Success |
| O-02 | Non-empty MAX_TOKENS response | Incomplete; no extracted object write |
| O-03 | Missing finishReason | Incomplete |
| O-04 | Missing candidate or text part | Incomplete |
| O-05 | Empty text | Incomplete |
| O-06 | Requested pages 1–5; page 3 omitted | Coverage mismatch |
| O-07 | Duplicate marker | Coverage mismatch |
| O-08 | Out-of-order markers | Coverage mismatch |
| O-09 | Marker outside requested range | Coverage mismatch |
| O-10 | Explicit blank page representation | Accepted only under defined blank-page contract |
| O-11 | HTTP 429/500/timeout | Retryable; no partial write |
| O-12 | Output exceeds character cap | Deterministic over-limit failure |

### 9.2 PDF coverage tests

| Test | Fixture | Expected |
|---|---|---|
| P-01 | Fully digital PDF | No OCR; all pages text |
| P-02 | Fully scanned PDF | OCR all eligible pages |
| P-03 | Digital/scanned/digital mixed PDF | OCR only scanned/low-text pages; preserve page numbers |
| P-04 | One page OCR failure | Document not fully ready |
| P-05 | Short meaningful text page | Not incorrectly classified blank |
| P-06 | Truly blank page | Explicit empty disposition |
| P-07 | Missing OCR page marker | Incomplete |
| P-08 | More than 1,000 pages | Reject before OCR |
| P-09 | Text crosses 5M cap | Stop promptly; cleanup; no partial commit |
| P-10 | Rotated/unusual geometry | Correct association or explicit unsupported/failure |

### 9.3 Preflight/chunk capacity tests

| Test | Input | Expected |
|---|---|---|
| L-01 | Clearly under conservative capacity | Admitted |
| L-02 | Exactly at threshold | Deterministic boundary decision |
| L-03 | One over page limit | Rejected before OCR |
| L-04 | One over extracted-character cap | Rejected before Storage write |
| L-05 | Under 5M chars but estimated chunks over 1,200 | Rejected before chunk array construction |
| L-06 | Actual chunks exceed estimate | Final guard rejects safely |
| L-07 | Very large input | No unbounded chunk-array allocation |
| L-08 | Empty/whitespace-only extraction | Stable empty-extraction error |

### 9.4 Heading tests

| Test | Input | Expected |
|---|---|---|
| C-01 | Section A fills buffer; heading B arrives | A chunk labelled A; B content labelled B |
| C-02 | Three headings with body text | No prior content receives future heading |
| C-03 | Section continues on next page | Heading context carries across page marker |
| C-04 | New heading at next page start | Prior content keeps old heading; new content gets new heading |
| C-05 | Heading at end | No empty chunk; prior label remains correct |
| C-06 | Adjacent headings without body | No phantom content chunk |
| C-07 | Overlap at section transition | No cross-section misattribution |
| C-08 | Overlap at word boundary | No split Unicode code point or mid-word prefix |
| C-09 | Heading-like code/paragraph line | No unintended broader heading recognition |
| C-10 | Page with no new heading | Prior heading retained |

### 9.5 Pipeline integration tests

- Incomplete OCR stops before extracted-text Storage upload and before write_document_contents_for_job.
- Mixed-PDF page failure stops before chunk/embed/verify enqueue.
- Over-limit preflight stops before OCR wherever limit is knowable.
- Successful extraction writes one authoritative extracted object and complete parser metadata.
- Failed attempts leave no referenced partial extraction.
- Existing retry/fencing tests continue to pass.
- Existing parser, Worker, security and validation tests continue to pass unless a change is explicitly explained.

---

## 10. Acceptance criteria and release gates

Stage 0 is complete only when all criteria below are demonstrated.

### Data completeness
- No MAX_TOKENS OCR response is accepted.
- Every PDF page has a disposition: text, OCR, empty or failed.
- No page requiring OCR is skipped because another page has selectable text.
- Missing, duplicate or out-of-range page markers fail closed.
- Failed/incomplete pages cannot produce a fully ready document.

### Chunk correctness
- Zero heading misattributions across committed regression fixtures.
- Heading context survives page boundaries.
- Overlap does not cross section boundaries in a way that changes attribution.
- Final hard chunk maximum remains enforced.

### Limits/resources
- Clearly over-capacity documents are rejected before unnecessary OCR.
- Text-cap crossing stops promptly and cleans up PDF resources.
- Predicted chunk overflow fails before full chunk-array construction.
- Limits have one documented source of truth and boundary tests.

### Pipeline integrity
- Failed extraction never writes partial text as authoritative content.
- Failed extraction does not enqueue downstream chunk/embed/verify.
- Queue leases, fencing and retry behavior remain intact.
- Upload validation and private Storage boundaries remain intact.

### Regression/compatibility
- All new tests pass.
- Existing Worker/parser tests pass.
- Applicable build and lint checks pass.
- No SQL migration is required.
- No retrieval, embedding, chunk schema or database constraint change is made.

### Runtime validation
Before production rollout, a separately approved staging test must use synthetic fixtures and a non-production environment to measure PDF.js CPU/wall time, page-subset OCR request size/token output/timeout, memory and bundle overhead of any new dependency, and quota/rate-limit behavior.

Local tests alone do not prove production safety for 1,000-page PDFs.

---

## 11. Resource, quota and cost constraints

| Resource | Current evidence | Stage 0 rule |
|---|---|---|
| Upload size | 25 MiB in validator/config | Do not increase |
| PDF pages | 1,000 in extractor | Keep cap absent separate evidence/approval |
| Extracted text | 5,000,000 chars in extractor/config | Keep or lower to chunk-compatible safe bound; do not increase |
| Chunk capacity | 1,200 × 2,200 target chars, 180 overlap | Conservative preflight and final guard; no silent truncation |
| OCR output | 12,000 tokens per current request | Hard completeness boundary; page segmentation must be validated |
| OCR timeout | 120 seconds currently | Do not increase without runtime evidence |
| Job lease | 300 seconds declared | Work must fit/renew under existing fencing mechanics |
| Queue throughput | Up to four jobs per scheduled invocation in reviewed source | Avoid queue monopolization or unbounded page jobs |
| Gemini quota | Actual current quota unknown | No hard-coded third-party quota claims; handle 429; paid fallback off |
| Cloudflare CPU/memory | Deployed plan/runtime unknown | Measure in staging; Node timings are not Worker CPU evidence |
| Storage/database | Production size/quota unknown | No new tables or permanent per-page Storage objects in Stage 0 |

### Cost controls

- No paid OCR service or paid fallback.
- OCR only pages that require it.
- Never retry a deterministic MAX_TOKENS result with the same full-document request.
- Do not resend a large PDF after a known size/page/capacity rejection.
- Keep page-range OCR bounded and idempotent.
- Do not persist temporary page-split PDFs or rendered images beyond processing.
- Justify any dependency against Worker bundle size, maintenance, security and license requirements.

---

## 12. Rollout and rollback

### Pre-implementation
1. Confirm branch and source commit.
2. Create regression fixtures first.
3. Implement each workstream behind tests in a feature branch.
4. Review error codes and frontend status compatibility.
5. Confirm no migration is needed.

### Staging
1. Deploy only to an approved staging Worker/environment.
2. Use synthetic digital, scanned, mixed, long OCR, blank-page and malformed PDFs.
3. Verify incomplete extraction never becomes authoritative Storage/database content.
4. Verify ordinary PDF, DOCX, TXT and MD ingestion still works.
5. Inspect CPU/wall time and OCR request behavior.
6. Do not use private production documents as test fixtures without explicit approval.

### Production
- Requires separate explicit approval.
- Deploy code-only change after staging acceptance.
- Do not automatically reprocess existing documents.
- New uploads use safer extraction after deployment.
- Existing indexed documents remain unchanged until a later generation-based re-index plan.

### Rollback
- Revert Stage 0 Worker code to last known-good commit if regressions occur.
- No database rollback should be needed because Stage 0 has no migration.
- Preserve original uploaded files.
- Do not repair old indexed records by overwriting chunks in place.
- Review failed-attempt extracted objects under existing orphan-cleanup policy; do not introduce destructive cleanup in this stage.

---

## 13. Decisions required before coding

The implementation author must answer these in a short design review:

1. How will true page-range OCR be supplied? Prompt wording alone is insufficient if the entire PDF is still attached.
2. How will blank pages be distinguished from low-text pages? Define threshold and tests.
3. How will OCR results be merged? Define marker grammar, page identity, duplicate/missing behavior and blank representation.
4. What is the conservative chunk-capacity estimator? Show why it will not routinely admit documents that the chunker rejects.
5. What is the heading flush order? Provide tests proving prior content is flushed under prior heading.
6. Can existing status fields represent failures safely? Check constraints and UI handling; do not invent a status.
7. How will temporary splits/renders be cleaned up without permanent Storage growth?
8. What Worker resource evidence is available? Confirm actual plan/runtime limits in staging.
9. What retry policy applies to OCR failures? Bound attempts and avoid repeating identical token-capped work.
10. How will implementation guarantee no partial extracted object is referenced?

Unknowns must be documented, not silently guessed.

---

## 14. Definition of done

Stage 0 may be proposed for merge only when:
- every acceptance gate in Section 10 is green;
- new tests and existing Worker tests pass;
- staging confirms page-range OCR feasibility and resource behavior;
- no schema, secret, production config or live-data changes were required;
- an implementation report identifies changed files, tests, known limits and rollback commit;
- separate approval is obtained before production deployment.

Stage 0 does not authorize Stage 1. Generation-based re-indexing remains a prerequisite before changing chunker semantics for existing documents or starting bulk re-indexing.

---

## 15. Provenance and signature

**Prepared by: GPT-6 | Nodus Architecture Planning | Stage 0 Specification | Date: 2026-12-14**

**Independent verification performed:** Read-only inspection of current GitHub main at dc27f27bd952ef6aafbc049c181adac824e7a38b; fetched current extraction, chunking, ingestion, validation, test and Worker configuration files; read Claude's architecture review, earlier source audit and stored experiment artifacts. Source findings are distinguished from Claude's reported scratch experiments and unknown live-runtime behavior.

**Change boundary:** Planning material only. No application code, SQL migration, database content, secrets, Worker configuration or deployment was changed or executed while preparing this document.
