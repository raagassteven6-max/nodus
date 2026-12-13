# Nodus Indexing: Current Architecture Audit for Independent Review

**Purpose:** Give Claude an evidence-based description of the current Nodus file ingestion, extraction, chunking, embedding, and retrieval implementation so it can independently assess the design before any implementation is proposed.

**Repository:** `raagassteven6-max/nodus`  
**Branch inspected:** `main`  
**Commit inspected:** `5607ae7a90933413a4adb1f2dccdf965a40b26cb`  
**Inspection type:** Read-only source inspection through GitHub. No repository code, database, secrets, Worker configuration, or deployment was changed during the audit.  
**Important limitation:** This document describes what the inspected source code and checked-in SQL/workflows specify. It does **not** prove that the same migrations, Worker build, cron trigger, or runtime configuration are currently deployed. Live database schema, deployed Worker version, current Cloudflare cron state, and recent CI run results were not queried as part of this source audit.

---

## 1. Executive summary

Nodus currently has a functioning **text-first RAG ingestion pipeline** with four background stages:

1. Extract text from an uploaded document.
2. Split extracted text into chunks.
3. Generate embeddings for chunks.
4. Verify chunk and embedding coverage and mark the document ready.

The pipeline supports PDF, DOCX, TXT, and Markdown, stores original files and extracted text in the private Supabase Storage `vault` bucket, stores document/chunk/embedding metadata in Supabase Postgres, and uses a Cloudflare Worker with a persistent database-backed job queue.

The current implementation does **not** yet create a full document outline or structured content tree. The database already has a `document_contents.structure jsonb` field, but the current extractors populate it with limited parser metadata (such as PDF page counts or DOCX parser warnings), not a hierarchy of titles, headings, sections, paragraphs, lists, tables, or visual elements.

The current chunker is basic and mostly character-based. It recognizes only simple Markdown heading syntax for a single `heading_path` string. It does not currently implement general heading detection for PDF/DOCX/TXT, nested heading hierarchy, list-aware chunking, or structured table chunking.

**Implication:** The safest first indexing improvement is not to replace embeddings or introduce visual AI. It is to improve extraction into a consistent, inspectable document structure, then make chunking consume that structure. Before implementing re-indexing, Claude must specifically assess stale-chunk and stale-embedding safety (see Section 11).

---

## 2. Source files inspected

The following files were read from the inspected `main` commit. Blob SHAs are included to make the evidence snapshot reproducible.

| File | Blob SHA | Responsibility |
|---|---|---|
| `src/lib/backend.ts` | `07570720266a475d5243b0a2bbc5bb095dae6d20` | Browser upload, API calls, document listing, message/citation hydration |
| `src/App.tsx` | `60593458026c5e937c34bdb2999ed44ea6da86d7` | Vault upload UI and document status display |
| `workers/ai-api/src/file-validation.mjs` | `7faf2abb6bc9c0964deeb319cd28de8d54bf774d` | Upload validation and DOCX ZIP safety checks |
| `workers/ai-api/src/extract.mjs` | `184bedc65c2d1038961ca4d7b632e8b8aa2dfa7b` | PDF/DOCX/TXT/Markdown extraction |
| `workers/ai-api/src/index.mjs` | `f77c6e6579bd6536fe5de13cece8923fcf2fa2be` | Upload/ingest API, queue stages, chunking, embeddings, verification, retrieval and chat |
| `model_route/ai-router.mjs` | `df0301dcbb85661290ac307557413c372d6f431a` | Chat model routing and Google embedding model routing |
| `001_core_schema.sql` | `b9d4ba9c39c9b9101bf019039f3a324406778184` | Base document, extracted-content, chunk, and embedding schema |
| `007_owner_scoped_vector_retrieval.sql` | `8300f48719285c0504dae464c1c3b15841afc3fe` | Owner-scoped semantic retrieval |
| `008_ai_api_job_fenced_writes.sql` | `d38495ee438ee22755192f9ecb9a92751d74bbb1` | Fenced background-job writes, including chunk upsert |
| `009_ai_api_embedding_batch_write.sql` | `99c93d64f6216cf9d55c4c96151dbe9491f80705` | Atomic batch embedding writes |
| `010_content_addressed_extraction_objects.sql` | `b5b673f9a4058d269d9a580b1048db4f2e8b6434` | Content-addressed extracted-text object keys |
| `011_keyword_search_or_fallback.sql` | `7599af089772eea66581996497d5f6f2cb125b01` | Full-text keyword retrieval and OR fallback |
| `workers/ai-api/wrangler.toml` | `dc9e2e31c960517ca7ad13cece8923fcf2fa2be` | Worker configuration and cron declaration |
| `workers/ai-api/src/extract.test.mjs` | `932e16adbbda00bd40c4cbde3c41e7b3325a77cf` | Parser tests |
| `workers/ai-api/src/file-validation.test.mjs` | `7a573eebff1fd062c935932adc200f6817d3c66a` | Upload-validation tests |
| `workers/ai-api/src/index.test.mjs` | `782ae8923a89ceb2fa05ebe5518522e713e0bcdb` | API, queue, embedding, and citation tests |

Also inspected:
- `workers/ai-api/README.md`
- `workers/ai-api/package.json`
- `.github/workflows/ai-api-validation-tests.yml`
- `.github/workflows/ai-api-backend.yml`
- `workers/ai-api/scripts/staging-ingestion-smoke.mjs`

---

## 3. Current end-to-end file flow

### 3.1 Browser upload

The browser code in `src/lib/backend.ts`:

1. Accepts PDF, DOCX, TXT, and MD by extension.
2. Enforces a 25 MiB client-side size limit.
3. Sends the file as multipart form data to the AI/API Worker endpoint `POST /v1/documents/upload`.
4. Uses the current Supabase access token as the Bearer token.
5. After successful upload, calls `POST /v1/documents/ingest` with the returned document ID.

The Vault UI in `src/App.tsx` exposes those four formats and displays the document's status. It does not currently expose a parsed outline, extracted-content preview, or indexing report.

### 3.2 Worker upload and validation

In `workers/ai-api/src/index.mjs`, `handleUpload()` authenticates the user, reads the uploaded file, validates it, computes SHA-256, creates an owner-scoped `documents` row, and stores the original in Supabase Storage bucket `vault` under:

```text
<owner-id>/original/<document-id>.<extension>
```

The upload limit is 25 MiB.

`workers/ai-api/src/file-validation.mjs` checks:
- Supported extension and declared MIME type.
- PDF signature.
- UTF-8 validity and control/binary characters for TXT/MD.
- DOCX ZIP package structure, required OOXML entries, unsafe paths, duplicate entries, compression methods, expanded-size/ratio limits, symlink entries, CRC and local/central directory consistency.
- DOCX expanded content limit of 32 MiB.

This validation is a useful existing safety boundary and should be preserved.

### 3.3 Ingestion job

`handleIngest()` verifies document ownership and storage-key shape, then enqueues an `extract` job. The browser receives a queued response; the Worker can start a bounded queue drain immediately, and the scheduled handler drains jobs on the cron trigger.

The job queue is database-backed. The inspected code uses:
- Maximum 8 attempts per job.
- A 300-second job lease.
- Claim tokens and fenced RPC writes to prevent stale workers from writing.
- Up to 4 jobs drained per Worker invocation.
- A cron declaration of every minute in `wrangler.toml`.

These are existing reliability mechanisms. A structured-indexing change should extend the existing queue rather than bypass it.

---

## 4. Current extraction behavior by file type

Implementation: `workers/ai-api/src/extract.mjs`.

### PDF

- Uses PDF.js `getTextContent()` page by page.
- Joins extracted text items on each page with spaces.
- Adds explicit markers such as `[[PAGE:1]]`.
- Retains page count and count of pages with readable text in parser metadata.
- Does not currently retain text-item coordinates, font sizes, font weights, bounding boxes, or a layout tree.
- Does not currently identify headings, paragraph blocks, columns, list structure, or tables as typed elements.

**OCR behavior:** If **zero pages** have readable text, the extractor sends the entire PDF to Gemini for OCR/transcription. It asks for page markers and limits output to 12,000 tokens, with a 120-second timeout. The OCR model defaults to the configured `PDF_OCR_MODEL` or `gemini-3.8-flash`.

Important consequence: this is not page-by-page OCR for mixed PDFs. If even one page has extractable text, the OCR fallback is not invoked. A PDF with a digital text layer on some pages and scanned-only pages elsewhere can therefore leave those scanned pages without OCR text. The current OCR prompt requests transcription, not chart interpretation or visual analysis.

### DOCX

- Uses Mammoth `extractRawText()`.
- Returns the extracted plain text.
- Stores Mammoth parser messages (up to 50, each message shortened) inside the extractor's `structure.warnings` object.
- Does not currently produce a structured representation of Word heading styles, paragraph styles, numbering definitions, nested list relationships, table rows/cells, or embedded image references.

The DOCX validator inspects the ZIP package for safety, but that is not the same as semantically parsing Word structure.

### Markdown

- Decodes UTF-8 and returns the original text.
- Does not run a Markdown AST/parser.
- Heading/list/table syntax remains literal text.
- The later chunker recognizes a limited Markdown heading pattern, but no general Markdown structure tree is produced.

### TXT

- Decodes UTF-8 and returns the text.
- No dedicated heading, paragraph, list, or table recognition is performed during extraction.

---

## 5. Extracted-content persistence

The base schema `001_core_schema.sql` already defines `public.document_contents` with:

- `document_id`
- `owner_id`
- `text_object_key`
- `structure jsonb`
- `content_sha256`
- `warnings jsonb`
- `parser_name`
- `parser_version`
- `extracted_at`

The extracted text itself is stored as a private Storage object. The current Worker uses a content-addressed key:

```text
<owner-id>/extracted/<document-id>/<sha256-of-extracted-text>.txt
```

Migration `010_content_addressed_extraction_objects.sql` updates the allowed key shape for this form.

**Important distinction:** the `structure` JSONB column already exists, but current values are parser metadata, not a Document Structure Tree. For example:
- PDF: page count, pages with text, and OCR metadata when OCR was used.
- DOCX: Mammoth warning messages.
- TXT/MD: empty structure object.

In `stageExtract()`, the Worker passes `extracted.structure` into the `structure` column, but passes `warnings: []` to the separate warnings column. Thus Mammoth warnings are currently nested in `structure.warnings`, not copied into the dedicated `warnings` column.

Do not assume a new database column is needed for structural indexing. First assess whether the existing JSONB field can hold a versioned structure document for v1, or whether normalized child rows are justified by query and scale requirements.

---

## 6. Current chunking behavior

Implementation: `splitIntoChunks()` in `workers/ai-api/src/index.mjs`.

Current constants:
- `CHUNK_CHARS = 2200`
- Overlap = 180 characters
- `MAX_CHUNKS = 1200`
- Chunk version written = `nodus-chunker-v1`

Current algorithm:
1. Splits extracted text into page segments using `[[PAGE:n]]` markers.
2. If no page markers exist (normal TXT/MD and current DOCX extraction), treats the whole text as one page with a null page number.
3. Resets the current heading variable for each page.
4. Splits page text on blank-line boundaries.
5. Recognizes only paragraphs matching `^(#{1,6})\\s+(.+)$` as headings.
6. Stores only the most recently detected heading's text in `heading_path`. It does not build a multi-level path or heading hierarchy.
7. Accumulates paragraphs until the character threshold is exceeded.
8. Splits oversized buffers at a nearby space (or at the character threshold), carrying a 180-character overlap.
9. Writes page_start/page_end as the same page number for each page segment.
10. Writes chunks in batches of 50.

Important limitations:
- The limit is characters, not tokens.
- No sentence-boundary-aware splitting.
- No heading-level hierarchy.
- No general PDF or DOCX heading detection.
- No list-aware or nested-list-aware chunking.
- No table-aware chunking or repeated table headers.
- No image/chart/diagram elements.
- No section-level summaries or section embeddings.
- PDF extraction has already joined text items with spaces, so the later blank-line paragraph splitter usually cannot recover the original paragraph layout from PDF text.
- For Markdown, headings are recognized only when the relevant paragraph begins with a Markdown heading line. Other heading conventions are not recognized.
- The heading variable is updated before the buffered content is pushed. If a new heading is encountered while a previous section's text remains in the buffer, the prior buffered content can be stored with the new heading value. Claude should inspect this edge case and recommend a regression test/fix.
- Because the heading variable resets per page, a section continuing across a page break loses its prior heading context unless the next page repeats a recognized Markdown heading.

The database `chunks` table already stores `page_start`, `page_end`, `heading_path`, `token_count`, `chunker_version`, and `content_sha256`. Full-text search uses a generated `tsvector` column over chunk content.

---

## 7. Embedding and indexing behavior

### Embedding generation

The Worker processes chunks in batches of 32 using `embedBatch()` in `model_route/ai-router.mjs`.

Current embedding models:
- `gemini-embedding-2`
- `gemini-embedding-001`

Both are requested through Google Gemini APIs with:
- 768 output dimensions.
- `RETRIEVAL_DOCUMENT` task type for document chunks.
- `RETRIEVAL_QUERY` task type for user queries.

The embedding table records model ID, provider, dimensions, input-format version, and a 768-dimensional `halfvec`. The database primary key is `(chunk_id, model_id)`.

If embedding is unavailable, the Worker schedules verification in keyword-only mode. The document can become `ready_keyword_only` rather than failing ingestion outright.

### Verification

The verify stage paginates through chunks and embeddings, checks that each chunk has an accepted Google embedding model, provider, dimension, and input-format version, then sets document status to `ready` or `ready_keyword_only`.

The current verification checks embedding coverage and metadata. It does not validate that a vector was generated from the current chunk content hash.

### Router scope

The chat router is model-first/provider-second for supported chat tasks. The document OCR path is a separate Gemini call using `GEMINI_API_KEY` and `PDF_OCR_MODEL`; the embedding path is Google-only in the inspected implementation. Do not assume that the general chat model router automatically routes extraction, OCR, or embedding tasks.

---

## 8. Current retrieval behavior

Implementation: `retrieve()` in `workers/ai-api/src/index.mjs`, plus SQL functions in migrations 007 and 011.

Current sequence:
1. Embed the user's question with `RETRIEVAL_QUERY`.
2. If available, call `search_chunks_vector` for up to 8 semantic matches.
3. If semantic search returns fewer than 4 rows, or query embedding is unavailable, call `search_chunks_keyword` for up to 8 keyword matches.
4. Append semantic results first, then keyword results.
5. Deduplicate by chunk ID.
6. Return at most 8 results.

There is no separate reranking model/stage in this flow.

The vector search SQL is owner-scoped and checks document deletion/status and workspace membership. The keyword SQL uses Postgres full-text search with a fallback OR query when the initial natural-language query returns no rows.

Workspace nuance to preserve in the audit:
- The keyword SQL applies a 1.25 score multiplier to Workspace-linked documents in `workspace_plus_vault`.
- The inspected vector SQL does not apply that same 1.25 multiplier; it orders by vector distance. Do not describe both retrieval modes as having identical Workspace boosting.

The chat prompt receives each retrieved chunk with document ID, chunk ID, page number, heading_path, and content. The UI later hydrates citations using `message_sources`, `documents`, and `chunks`.

---

## 9. Current test coverage and what it does not prove

Relevant tests exist:
- Parser tests cover a small one-page PDF with a text layer, a PDF that requires OCR, a minimal DOCX with a simple paragraph, UTF-8 TXT/Markdown, and unsupported types.
- File validation tests cover MIME/signature, UTF-8/control characters, DOCX ZIP structure, CRC, and expansion limits.
- Worker tests cover authentication/ownership, queue behavior, leases/fencing, batch embedding, upload, keyword fallback, citations, and embedding verification.
- A staging smoke script performs an actual DOCX upload → ingestion → chunking → embedding coverage → keyword retrieval → chat citation flow against a configured staging environment.
- GitHub Actions workflow definitions run the Worker tests/build and conditionally deploy/smoke-test staging when required credentials are configured.

Coverage gaps relevant to structured indexing:
- No parser fixtures asserting DOCX heading-style preservation.
- No fixtures asserting nested list structure.
- No fixtures asserting DOCX table row/column extraction.
- No Markdown AST/outline assertions.
- No PDF heading/paragraph/layout assertions.
- No scanned + digital mixed-page PDF OCR test.
- No chart/diagram/image understanding tests.
- No dedicated unit tests for chunk boundaries, heading-path assignment, list preservation, table grouping, or page-crossing behavior.
- Existing staging DOCX smoke test validates that expected phrases survive into chunks and can be retrieved; it does not validate structural fidelity.

This source audit did not execute the test suite or inspect the latest Actions run status. Do not claim tests currently pass based only on the presence of test files/workflow definitions.

---

## 10. Concrete observations for Claude to assess

### Observation A — There is already a place to store structure

The `document_contents.structure jsonb` column exists. Current extractors use it only for limited parser metadata. Assess whether v1 should define a versioned JSON structure format and use this field before proposing new tables.

### Observation B — Extraction is format-asymmetric

DOCX currently loses rich structural semantics by using raw-text extraction. Markdown remains raw text. PDF extraction loses layout metadata by joining text items with spaces. A unified structure layer will require format-specific adapters, not one regex applied to all file types.

### Observation C — Chunking is currently heading-light and character-first

The existing chunker is not yet a structural chunker. Improve the source representation before changing chunk rules; otherwise the chunker will be asked to infer structure that extraction has already discarded.

### Observation D — PDF mixed-content OCR has a blind spot

OCR runs only if no page contains selectable text. A mixed PDF can have scanned pages that are skipped if any other page has a text layer. Assess a safe per-page OCR strategy and its cost/timeout implications separately from chart interpretation.

### Observation E — Re-indexing safety must be designed before changing the chunker

Migration 008's `write_chunks_for_job()` upserts rows by `(document_id, ordinal)`. It updates existing chunk content/metadata but does not delete trailing old chunks when a new chunking run produces fewer chunks. Existing embedding rows reference chunk IDs and are not explicitly invalidated by the chunk upsert.

This means a future re-index with changed chunk boundaries/counts needs an explicit generation/versioning or transactional replacement strategy. Otherwise stale trailing chunks/embeddings can remain and be retrieved. The current verify stage checks embedding presence/metadata, not whether an embedding corresponds to the current chunk content hash.

Do not propose a new chunker deployment without a safe old-index/new-index transition plan, rollback path, and tests for a document whose new chunk count is lower than its previous count.

### Observation F — The initial vector index definition deserves verification

In `001_core_schema.sql`, the HNSW partial index is filtered on model ID `@cf/google/embeddinggemma-2`, while the current router and retrieval functions use `gemini-embedding-2` and `gemini-embedding-001`. The inspected migrations 007–011 do not visibly replace that index definition.

This is a repository-level discrepancy to investigate, not proof of the deployed database's current index state or query plan. Ask for live schema/index inspection and `EXPLAIN` evidence before making a performance claim or changing it.

### Observation G — Pipeline and chunker versions are separate

The queue idempotency key uses a pipeline key (default `v2`), while chunks are written with `chunker_version = 'nodus-chunker-v1'`. Clarify the intended relationship between pipeline version, extractor version, structure schema version, chunker version, and embedding input-format version before designing migrations.

---

## 11. Requested independent review from Claude

**Claude: this is an analysis-only request. Do not edit files, commit, deploy, run migrations, change Worker settings, or access/modify the live Nodus database.**

Please independently inspect the cited code and answer the following:

1. Is this description of the current upload → extraction → chunking → embedding → verification → retrieval flow accurate? Identify any inaccuracies or omitted code paths.
2. Is the current `document_contents.structure jsonb` field a sound place for a versioned Document Structure Tree in v1, or is there a concrete reason to introduce normalized structure tables? Compare query needs, size, RLS, migrations, and maintenance cost.
3. Recommend a canonical structure schema that can represent document title, heading hierarchy, sections, paragraphs, lists/nested lists, tables/rows/cells, captions, page references, source order, and parser confidence without forcing every file format to fabricate unsupported data.
4. Recommend format-specific extraction approaches for PDF, DOCX, Markdown, and TXT, reusing current dependencies where sensible. Be explicit about what each parser can and cannot preserve.
5. Recommend how to improve PDF reading order and page-level structure without assuming text-item order is always correct. Consider scanned-only and mixed digital/scanned PDFs.
6. Recommend structure-aware chunking rules and metadata. Explain how to preserve heading context, list groups, table headers, page lineage, and citations.
7. Design a safe re-indexing model that prevents stale chunks and stale embeddings, supports retries, avoids partial visibility, and permits rollback. Specifically address the current ordinal upsert behavior and content-hash/embedding freshness gap.
8. Review the vector HNSW index model-filter discrepancy. State what live DB evidence and query-plan evidence are needed before fixing it.
9. Propose a staged implementation sequence with small, independently testable changes. Identify which stages need SQL migrations, which can be code-only, and how to keep the existing live indexing pipeline working during rollout.
10. Propose a representative test corpus and explicit acceptance criteria. Include regression tests for all identified edge cases.
11. Identify resource limits, Cloudflare Worker constraints, OCR/model costs, storage growth, queue duration, and any risk of exceeding current limits.
12. Separate findings into: confirmed from source, likely risks requiring tests, and unknown until live environment verification.

**Do not produce implementation code yet.** Deliver an independent architecture review and a risk-ranked plan. Flag any recommendation that assumes deployed database state not proven by the repository.

---

## 12. Audit boundary and next step

This audit is a source-code snapshot, not a production runtime audit. Before implementation, a separate read-only verification should confirm:
- Actual deployed AI/API Worker version and bindings (without exposing secret values).
- Actual cron trigger state.
- Actual deployed Supabase schema/migrations, relevant indexes, constraints, and RPC definitions.
- Current document/chunk/embedding counts and representative metadata, without reading private document content unnecessarily.
- Recent GitHub Actions results for the relevant workflows.

Only after reconciling the repository and runtime should the implementation plan be finalized.

**Recommended first engineering milestone:** Structured Indexing v1 — define the structure representation, add format-specific structural extraction, add fixtures, and inspect extracted outlines. Do not change embeddings, retrieval ranking, visual AI, or permanent Second Brain behavior in this first milestone.
