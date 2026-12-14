# Nodus Stage 0 — Architecture Decisions and Implementation Gates

**Document type:** Architecture decision record (ADR) / pre-implementation plan  
**Status:** Proposed decisions for owner review — **NOT implementation authorization**  
**Date:** 2026-12-14  
**Repository:** `raagassteven6-max/nodus`  
**Target:** `Plans-discuss/index-plans/`  
**Planning baseline:** Stage 0 specification, Claude's review, and the Cloudflare Free-plan amendment  
**Change boundary:** Documentation only. No application code, SQL, database data, Worker settings, secrets, or deployment changes are authorized by this document.

---

## 1. Purpose and decision summary

This document resolves the architectural questions left open by the Stage 0 review cycle. It is deliberately a design decision record, not a coding ticket.

The current ingestion design performs PDF.js/Mammoth extraction, hashing, OCR preparation and full-document chunking inside a Cloudflare Worker. The owner has confirmed that the Worker is on the Free plan. Claude's Node measurements are useful warnings, but they are not Cloudflare Worker measurements. The actual production CPU profile and failure history remain unknown until gate G0 is completed.

### Proposed direction

| Area | Proposed decision | Confidence / gate |
|---|---|---|
| Original-file access for browser extraction | Browser reads the already-uploaded private Storage object through the user's authenticated Supabase session. If current Storage RLS does not permit that, add a short-lived, document-scoped download grant issued by the authenticated Worker. Never expose a service-role key. | Design choice; verify current Storage policy and CORS at G0/design review |
| Extraction and OCR | Browser performs PDF/DOCX/text extraction. It renders only pages classified as needing OCR and sends bounded image batches to a JWT-authenticated Worker OCR endpoint. Worker retains Gemini credentials and returns validated OCR text. | Recommended; phone and Gemini tests required |
| Canonical page assembly | Browser assembles one ordered page record per original page, merging selectable text and OCR output into the correct page slot. Worker validates the manifest and page coverage before accepting extraction. | Required invariant |
| Extracted-text integrity | Do not assume Web Crypto `subtle.digest()` is streaming. Use a tested incremental SHA-256 implementation in the Worker's streamed hand-off path, or a bounded non-streaming path only if measured to fit. Do not accept an unverified client hash as the authoritative content hash. | Blocking technical proof before 0b |
| Chunking | Keep canonical chunk generation on the Worker, but make it incremental and checkpointed: bounded work per invocation, a small state checkpoint, and no full-document chunk-array build. Browser preflight may estimate limits but must not be the authority. | Preferred architecture; must pass Free-plan CPU/call-budget tests |
| Temporary OCR recovery | Use IndexedDB only as a same-device, best-effort cache of completed OCR page batches. Do not store the original PDF there. Define expiry, account scoping and cleanup. If cache is lost, the affected OCR pages may need to be processed again. | Recommended with explicit recovery limitation |
| Existing indexed documents | Do not bulk re-index or mutate existing chunks in Stage 0. New chunker behavior applies only to newly ingested documents after its versioned regression tests pass. Generation-safe Stage 1 remains required before re-indexing existing documents. | Hard boundary |

These are proposed technical decisions, not owner approvals. Any item that changes data handling, user-visible limits, or recovery behavior must be approved before implementation.

---

## 2. D-01 — How the browser obtains the original private file

### Problem

The amended plan moves PDF.js and Mammoth out of the Worker, but the browser needs the original PDF/DOCX bytes. A browser-held `File` object is available during the upload session, but it is not a reliable recovery mechanism after a page reload, browser restart, or device change.

### Decision

The browser must be able to retrieve the already-uploaded original object without asking the owner to upload it again.

**Preferred path:** use the authenticated Supabase client to download the document from the existing private Vault bucket, scoped to the signed-in owner and document object key. This is acceptable only if the current Storage RLS policy explicitly allows the owner to read that exact object and the deployed app's CORS configuration permits the request.

**Fallback path:** if the current Storage policy intentionally blocks browser reads, add a Worker endpoint that:
1. Requires a valid user JWT.
2. Looks up the document by both document ID and authenticated owner ID.
3. Confirms it is not deleted and its object key matches the expected owner/document path.
4. Streams the original object from private Storage to the caller.
5. Does not accept an arbitrary Storage path from the browser and does not expose a service-role credential.

A short-lived signed URL may be considered instead of proxy streaming, but only if its expiry, scope, logging exposure and revocation behavior are explicitly tested. Do not make a public bucket or permanent URL.

### Required tests

- Signed-out request is rejected.
- User A cannot retrieve User B's object by changing the document ID or path.
- Deleted documents cannot be downloaded.
- A large file can be downloaded without buffering multiple full copies in the Worker.
- Browser reload can recover the original object.
- CORS works on the deployed app origin and no wildcard credentialed origin is introduced.

**Not decided by current evidence:** whether existing Storage RLS already permits this. Inspect the actual deployed policy before adding any endpoint or policy change.

---

## 3. D-02 — Streaming hand-off and authoritative content hash

### Problem

The amended plan proposes streaming extracted text into private Storage and says the hash will be computed natively. That is not yet a concrete implementation contract.

The browser's Web Crypto `crypto.subtle.digest()` API is not an incremental streaming hash interface: a normal call requires the complete input buffer. Sending a client-provided digest without server verification would make the hash a client assertion, not an integrity check.

### Decision

The authoritative extracted-text SHA-256 must be computed or verified on the server side. The implementation must prove it can do so without buffering an unbounded body or exceeding the Free Worker CPU limit.

The preferred design to test is:
1. Browser sends a bounded stream of extracted text to an authenticated Worker endpoint.
2. Worker validates the document, owner, active ingestion state, declared byte/character limits and content type before accepting the stream.
3. A reviewed incremental SHA-256 implementation consumes the same byte stream that is written to private Storage.
4. The Worker finalizes the digest only after the complete stream is received and stored successfully.
5. Only then may the Worker write the authoritative `document_contents` record and advance the job.
6. If the stream is interrupted, the object is not referenced as authoritative content. A retry uses an idempotent upload/session key and cleans up any orphaned temporary object.

If an incremental implementation cannot be demonstrated within the Free-plan budget, the fallback is a bounded complete-body path with a deliberately lower size cap, but only after Worker CPU and memory measurements prove it safe. Do not silently fall back to reading a multi-megabyte body into memory.

### Integrity and replay rules

- The authenticated JWT determines `owner_id`; never trust an owner ID from the request body.
- Bind every hand-off to one document ID, original source SHA-256, extraction pipeline version and ingestion attempt.
- Reject stale attempts, cross-document reuse, duplicate completion and replay after the document has advanced or been deleted.
- Validate the exact page manifest and extraction metadata before promotion.
- Keep the original upload hash distinct from the extracted-text hash.
- Do not write `document_contents` or enqueue chunking until validation, upload completion and hash finalization all succeed.

### Blocking proof

Before coding, run a Worker-compatible prototype in an isolated test environment and record:
- exact incremental hash package/implementation and license;
- peak memory and CPU for representative text sizes;
- whether the stream is hashed and stored without full buffering;
- behavior on interrupted upload, duplicate completion and retry;
- whether the implementation works under the deployed Worker compatibility settings.

No claim that this path is already supported is made here.

---

## 4. D-03 — Where canonical chunking runs

### Problem

The amended plan proposes a shared pure chunker but leaves two competing execution models:
- full chunking in the Worker, which may exceed the Free CPU allowance; or
- browser chunking, which moves canonical indexing behavior onto a client that can be interrupted or modified.

The current Worker builds the complete chunk array before enforcing the 1,200-chunk maximum. Claude's Node benchmark measured about 12 ms for one million characters, but that is not a Worker measurement.

### Decision

**Preferred model: server-authoritative, windowed Worker chunking.**

The Worker remains the authority for chunk boundaries and persisted chunk metadata. It must not build the complete chunk array in one invocation.

Each chunk job invocation should:
1. Load the validated extracted-text object and the latest fenced job checkpoint.
2. Process a bounded text window, with a hard maximum of 50 chunk rows written by one invocation.
3. Preserve only the minimum continuation state in the checkpoint: text cursor, next ordinal, active heading, pending buffer/tail, page context, chunker version and any required page-boundary state.
4. Persist the batch through the existing fenced write path.
5. Renew the lease and enqueue the next idempotent chunk job with the next checkpoint.
6. Stop immediately when the actual chunk count exceeds the configured maximum; never truncate content to fit.
7. Enforce both a per-invocation CPU budget and a total subrequest budget below the Free-plan ceiling, with safety margin.

The window size must be measured, not guessed. A starting test range may be 100k–200k characters per invocation, but it is not an approved production constant. The implementation may use smaller windows if CPU measurements require it.

A pure chunker module may be shared by Worker code and browser-side preflight/tests. Browser preflight must be advisory only; it must not replace the Worker's authoritative chunk-count guard.

### Checkpoint constraints

- Checkpoints must be small and bounded. Do not place multi-megabyte extracted text or OCR results in `processing_jobs.checkpoint`.
- The cursor must not split a UTF-8 code point or lose text between windows.
- The pending buffer must be sufficient to preserve paragraph and chunk-boundary behavior across windows.
- Heading context must survive page boundaries.
- Overlap must not cross section transitions or create duplicate/misattributed content.
- Every batch must be idempotent under retry and fenced against a stale worker.
- A stale checkpoint from a different document, source hash or chunker version must be rejected.

### Capacity recommendation

Claude's fuzzing found a worst observed ratio of 2.17 chunks per `characters / 2,200` across its synthetic inputs. That is evidence that a simple character formula is unsafe; it is not a mathematical upper bound for all possible documents.

**Provisional recommendation for testing:** evaluate a lower extracted-text ceiling near 1.1 million characters with the existing 1,200-chunk limit. Do not adopt that number until the paragraph-length sweep, adversarial fixtures and real representative documents show the actual chunker remains within capacity. The final decision must be one coherent limits module, with boundary tests, not duplicated constants.

Do not raise the chunk maximum merely to preserve the current 5-million-character cap without measuring database writes, embedding batches, call counts and storage impact.

### Fallback

If a windowed Worker chunker cannot meet the Free-plan CPU and call budgets, pause Stage 0 implementation and produce a separate browser-chunking ADR. Do not quietly switch to client-authoritative chunks inside the same implementation.

---

## 5. D-04 — Canonical extraction and OCR page assembly

### Problem

Browser extraction and browser-rendered OCR introduce multiple partial results. Without one explicit assembly contract, a retry can duplicate text, put OCR on the wrong page, or mark a mixed PDF complete when one page is missing.

### Decision

The browser owns temporary assembly; the Worker owns acceptance.

For every original PDF page, the browser must produce exactly one ordered page record with:
- original page number;
- disposition: `text`, `ocr`, `blank`, or `failed`;
- parser/source indicator;
- extracted text (which may be empty only for an explicitly accepted blank page);
- OCR batch identity when applicable.

Classification follows the tested image-operator proposal as a heuristic:
- enough usable text: `text`;
- little/no usable text plus image-paint evidence: `ocr`;
- some short meaningful text without image evidence: retain as `text`;
- no text and no image evidence: candidate `blank`.

This heuristic is not proof that a page is blank or scanned. Vector-rendered scans, decorative images and unusual PDFs can defeat it. Such cases must be represented in the test corpus and must fail clearly if classification cannot be trusted.

For OCR pages:
1. Browser renders the original page to an image using PDF.js.
2. Browser sends a bounded batch of page images to the Worker OCR endpoint.
3. Worker derives owner/document authorization from JWT and server records, enforces request-size and page-count caps, and calls Gemini using the server-held key.
4. Worker accepts only a documented normal finish reason (`STOP` under the current contract), non-empty or explicitly blank page output, and exactly one valid marker per requested page in order.
5. Worker returns page-numbered OCR results; it does not accept arbitrary client page labels as authoritative.
6. Browser merges each accepted result into its original page slot. Digital text is never overwritten by OCR, and a page is never silently omitted.
7. Before hand-off, the complete manifest must account for every original page. Any unresolved `failed` page prevents the document from becoming ready.

The final extracted text uses one canonical `[[PAGE:n]]` marker for each page, including explicitly blank pages. Literal occurrences of the marker grammar inside document text must be escaped or represented through a structured page manifest so they cannot be mistaken for page boundaries. The implementation must choose and test one unambiguous serialization; a regex over arbitrary extracted prose is not sufficient.

### OCR batching

Do not hard-code a page count per batch yet. Measure rendered image dimensions, encoded request size, Worker CPU, Gemini response size, output-token ceiling, latency and quota behavior. The browser should ask for confirmation before processing a large OCR workload, using a threshold chosen after those measurements.

---

## 6. D-05 — IndexedDB recovery, privacy and cleanup

### Decision

IndexedDB may hold only completed OCR page-batch results and the minimum resume metadata needed to avoid repeating already completed OCR on the same device. It must not be used as the canonical Vault, and the original PDF should not be copied into IndexedDB.

Each cache record must be scoped by:
- authenticated owner ID;
- document ID;
- original source SHA-256;
- extraction/OCR pipeline version;
- page range or exact page list;
- creation and last-used timestamps.

A cached batch is reusable only when all scope values match the current document and pipeline. Account switching must never make one owner's cached records visible to another owner.

### Cleanup rules

Delete temporary records:
- after successful extraction hand-off and server acceptance;
- after permanent failure;
- when the owner explicitly cancels the operation;
- when the document is forgotten/deleted;
- on sign-out or account switch;
- when the cache is stale under the documented expiry policy.

On application startup, scan and remove expired or orphaned records. Cleanup must be idempotent and must not delete a currently active batch. The implementation must tolerate browser crashes, tab closure, origin storage eviction and interrupted cleanup.

### Recovery limitation

IndexedDB is device-local and may be evicted or cleared by the browser. It does not provide cross-device recovery and cannot guarantee that an OCR batch will never need to be repeated. If the cache is lost, the browser may re-render and re-OCR the affected pages after revalidating the source file.

Do not claim durable, cross-device OCR resume unless a separate server-side checkpoint design is implemented and tested. Do not put OCR text into the existing job JSON checkpoint without a measured size limit and explicit privacy/retention design.

---

## 7. G0 — Required measurements before implementation

G0 is a measurement gate, not a coding task. It must be completed before approving the browser-extraction architecture.

### Runtime evidence

Record from the deployed `nodus-ai-api` Worker:
- CPU time distribution (at least median and p99) for relevant requests and scheduled runs;
- any CPU-limit exceptions since 2026-12-12;
- outbound subrequest counts for extract, chunk, embed and verify jobs;
- deployed compatibility date/flags and actual configured limits;
- whether the deployed bundle is byte-identical or only functionally/structurally similar to the repository build.

Claude reported a normalized-string/function-set comparison, not a byte-exact reproducible build. Treat deployed/repository equivalence as Claude-reported until a reproducible build comparison is available.

### Document evidence

Inventory existing PDF and DOCX documents by status and failure detail without exposing their contents in the report. Test synthetic files plus representative cases:
- small text-only PDF;
- mixed digital/scanned PDF;
- truly blank and short-text pages;
- rotated and encrypted PDFs;
- DOCX containing headings, lists and a table;
- a large PDF (including a 200-page case if available);
- adversarial paragraph lengths around the observed chunk-count worst case.

Synthetic files alone are insufficient to approve phone performance or real-world scan handling. Use redacted or non-sensitive representative documents where possible.

### Device evidence

On the actual Android phone/browser used for Nodus, measure:
- extraction duration and peak memory where observable;
- app/tab survival during a large extraction;
- behavior on screen lock, app backgrounding, reload and network interruption;
- IndexedDB persistence and eviction behavior;
- whether a user can safely resume without re-uploading the original file.

### Gemini evidence

Before fixing OCR batch size, measure:
- accepted image MIME types and dimensions;
- request body size and output-token behavior;
- finish reasons for normal and deliberately truncated test responses;
- 429/5xx/timeout behavior;
- quota/cost behavior for the configured model and key;
- whether the proposed page-image payload can be concatenated/forwarded within Worker limits without base64 decoding.

Do not infer remaining free quota from router cooldown state. OCR currently uses a direct Gemini call path, separate from the chat/model router.

---

## 8. Implementation sequence after approval

1. **G0 evidence report.** No code changes.
2. **Architecture sign-off.** Owner approves browser extraction, OCR failure policy, provisional limits direction, local-cache recovery limitation and chunking model.
3. **0a isolated correctness fixes.** OCR fail-closed behavior, retry classification, marker validation, heading/overlap correction and deterministic tests. Keep the implementation limited to the approved scope.
4. **0b extraction hand-off prototype.** Prove original-file retrieval, incremental server-side hashing, streaming Storage write, JWT/ownership binding, manifest validation and failure cleanup in an isolated environment.
5. **0c browser OCR prototype.** Prove page rendering, image batch limits, Worker OCR proxy, exact page coverage, transient retry and local cache lifecycle.
6. **0d windowed chunking prototype.** Prove checkpoint fencing, deterministic continuation, chunk-count guard, CPU and outbound-call budgets under the Free plan.
7. **Staging acceptance.** Run the committed synthetic and representative fixtures; compare parser output and chunk output; verify no partial content promotion.
8. **Separate release approval.** No production deployment, SQL change, re-index, secret change or Cloudflare configuration change is authorized by this document.

If a gate fails, stop and amend the ADR. Do not bypass a failed gate by silently increasing limits, switching providers, introducing paid services or moving credentials.

---

## 9. Explicit non-goals and invariants

- No public Storage bucket and no browser-visible service-role key.
- No new paid provider, paid fallback, or automatic paid upgrade.
- No silent partial indexing or silent page omission.
- No acceptance of OCR `MAX_TOKENS`, missing finish reason, missing markers, duplicate markers or out-of-order markers.
- No user-supplied owner ID as an authorization source.
- No authoritative content hash supplied only by the client.
- No unbounded in-memory chunk array in a Free Worker invocation.
- No multi-megabyte OCR payloads in job JSON checkpoints.
- No automatic re-indexing of existing documents in Stage 0.
- No schema migration unless a later, separately reviewed design proves it necessary.
- No deployment or production mutation without explicit approval.

---

## 10. Source basis and verification limits

This ADR is based on the repository documents and source reviewed for this planning cycle:
- `NODUS_STAGE_0_INDEXING_RELIABILITY_SPECIFICATION.md`
- `CLAUDE_REVIEW_OF_GPT6_STAGE0_SPEC.md`
- `NODUS_STAGE_0_AMENDED_PLAN_FREE_PLAN.md`
- `workers/ai-api/src/extract.mjs`
- `workers/ai-api/src/index.mjs`

Confirmed in the inspected source:
- OCR currently sends the full PDF to Gemini and accepts `MAX_TOKENS` as a non-error finish reason.
- Missing page markers currently fall back to prepending page 1.
- OCR transient HTTP failures/timeouts are thrown as ordinary errors in the extractor.
- PDF OCR fallback currently runs only when no page has selectable text.
- The current chunker builds the full output array before enforcing the 1,200-chunk maximum.
- The current chunk stage writes batches of 50, while the embedding stage already uses checkpointed batches.
- Extraction completes before the extracted-text object is uploaded and referenced, preserving the no-partial-authoritative-object boundary for extraction failures.

Claude's Node/Deno measurements, PDF experiments, Free-plan limits research, deployed-bundle comparison and 36/36 test result are reported by Claude in its review/amendment. They were not independently reproduced by GPT-6 in this ADR. The deployed Worker CPU profile, exact deployed build equivalence, current Storage read policy, actual phone performance and Gemini OCR quota/output behavior remain unverified.

---

**Prepared by: GPT-6 | Nodus Architecture Planning | Stage 0 Architecture Decisions | 2026-12-14**  
**Independent review performed:** re-read the Stage 0 specification, Claude's review and Free-plan amendment; re-fetched the current extraction and chunking source files; reconciled the proposed browser hand-off, hashing, chunking, OCR assembly and IndexedDB recovery boundaries.  
**Change boundary:** planning document only. No application code, SQL, database data, Worker configuration, secrets or deployment changed.
