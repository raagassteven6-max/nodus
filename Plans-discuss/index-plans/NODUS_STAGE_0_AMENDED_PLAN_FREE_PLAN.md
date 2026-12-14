# Nodus Stage 0, Amended for the Cloudflare Free Plan

**What this file is:** my amendment to GPT-6's `NODUS_STAGE_0_INDEXING_RELIABILITY_SPECIFICATION.md` and to my own earlier review. New facts changed the plan: the Worker runs on Cloudflare's **Free** plan (confirmed by the owner), and the deployed code matches the repo.
**Date:** 2026-12-14 · **Repo read:** `raagassteven6-max/nodus` `main` at `5c2909b`
**Status:** proposal for review. **Not an implementation authorization.** No repo, Supabase, Cloudflare or Gemini change was made; Cloudflare and Neon were only listed or read.

---

## 1. Decision summary

1. **On the Free plan, every Worker run gets 10 ms of CPU.** Several current pipeline steps cost more than that (§3). Whether production already fails on them is **unknown until measured** (gate G0).
2. **Recommended direction: move the CPU-heavy reading of documents into the browser.** Extraction (PDF.js, Mammoth, text) runs on the phone; the Worker keeps the keys, the writes and the embeddings. This costs nothing, adds no server component, and also solves two problems from my last review (OCR page ranges and encrypted PDFs).
3. **Fallback if the phone can't do it reliably:** Supabase Edge Functions (2 s CPU on the free plan), with caveats in §4.
4. **Keep the 0a Worker fixes** (fail-closed OCR, retry classification, heading fix, limits). They are cheap and correct on any plan.
5. **This supersedes my earlier "0b: split PDFs with pdf-lib in the Worker".** That step adds CPU to a Worker that has none to spare.

---

## 2. Facts this plan rests on

| Fact | Basis |
|---|---|
| Worker plan is Free | Owner, 2026-12-14 |
| Free plan: 10 ms CPU per HTTP request or cron run, 50 outbound calls per run, 128 MB memory. Paid: 30 s default CPU, 10,000 calls | Cloudflare limits page (tool copy dated 2026-12-14) |
| Deployed `nodus-ai-api` matches repo head for the main Worker, extractor, AI router and upload validator | I pulled the deployed bundle and compared the normalized strings and function sets: only import paths and bundler renames differ. A text comparison, not a byte-exact rebuild |
| All Stage 0 findings (accepts `MAX_TOKENS`, OCR errors treated as permanent, no-marker fallback to page 1, chunk-limit mismatch) therefore apply to production | Follows from the line above |
| Supabase free Edge Functions: 2 s CPU, 256 MB, 150 s wall | Supabase docs page (tool copy dated 2026-12-13) |
| Gemini accepts PDFs up to 50 MB or 1,000 pages inline or through its Files API; no page-range parameter | Gemini docs page (tool copy dated 2026-11-01) |
| **Unknown:** the Worker's real CPU on a PDF, any "Exceeded CPU" errors, whether PDFs ever reached `ready` | Needs the dashboard (gate G0) |

---

## 3. CPU budget: what fits in 10 ms

Measured by me in Node 22 on a 2-vCPU sandbox. **Node timings are an order-of-magnitude guide, not Worker CPU.** The Worker's own metrics are the real test.

| Step (where it runs today) | Measured CPU | Fits 10 ms? |
|---|---|---|
| Hash a 25 MB upload (`stageExtract`) | 24 ms (about 1 ms per MB) | No above about 10 MB |
| Base64 a 25 MB file for OCR (`extractPdfWithOcr`) | 30 ms | No |
| PDF.js open + read text, 60 small pages (warm / cold single run) | 33 ms / about 160 ms | No |
| Mammoth on a tiny DOCX (cold) | 6 ms | Borderline; larger files likely no |
| Chunk 1 M characters (`splitIntoChunks`) | about 12 ms | No above about 800k characters |
| Hash 50 chunks (one write batch) | 1.7 ms; 24 batches = about 41 ms in the one chunk-stage run | No for large documents |
| Parse one embedding response (32 × 768) | 1.8 ms | Yes |
| Decode 1.2 M characters of text | 1.2 ms | Yes |

**Call counts (from code, not run):** the chunk stage makes 2 calls per 50-chunk batch (lease renewal + write), so 1,200 chunks is about 48 calls plus download and claim, at or over the Free cap of 50. The embed stage is already sliced into one 32-chunk batch per job, about 7 calls each, and is the right template for slicing other stages.

**Reading:** PDF extraction, large-file hashing, OCR encoding and large-document chunking each need either a different place to run or slicing into small steps.

---

## 4. Options

| Option | Cost | CPU headroom | New parts | Main risks | Verdict |
|---|---|---|---|---|---|
| **A. Browser extracts** (PDF.js, Mammoth browser build, text) | $0 | No Cloudflare limit; limited only by the phone | Client extraction module, hand-off endpoints | Phone CPU, battery and memory on large PDFs; the app must stay open; the server trusts text the client produced (acceptable for one owner, but record it) | **Recommended** |
| **B. Supabase Edge Function** does extract + chunk | $0 | 2 s CPU (200 × Worker Free) | A new function; service-role and Gemini key placement decided again | PDF.js runs under Deno (I tested: same CPU as Node). **Mammoth failed on a valid DOCX under Deno 2.9.9** with `ExternalPromise.resolve is not a function`; Supabase's runtime may differ, unverified. Conflicts with the rule "provider keys only in Cloudflare Worker secrets" unless OCR stays on the Worker | Fallback |
| C. Slice everything inside the Worker | $0 | Per-run 10 ms | Window/checkpoint logic | Opening a PDF alone likely exceeds 10 ms, so slicing can't help PDF or DOCX parsing | Only for chunking (§5, step 0d) |
| D. Paid Workers plan | Not free | Large | None | Breaks the zero-cost rule | Not recommended |
| E. Do nothing, accept small text/Markdown only | $0 | n/a | None | PDF and DOCX stay unreliable | Last resort |

**Why A:** it is the only option that adds no server component and no key movement, every parser I need has a browser build, and the browser can render scanned pages to images (which replaces PDF splitting and works on encrypted PDFs that PDF.js opens).
**What would change my mind:** if G0 shows production already handles your PDFs fine, or if extraction on your phone proves slow or unreliable on a 200-page PDF, switch to B.

---

## 5. Amended Stage 0

### Gate G0, measure first (no code, owner actions)
1. Cloudflare dashboard, `nodus-ai-api` metrics: CPU time (median and 99th percentile) and any "Exceeded CPU" errors since 2026-12-12.
2. In the app, list every PDF/DOCX document with its status and error detail (`ready`, `failed`, stuck at `extracting` or `indexing`).
3. Upload three synthetic files and note what happens: a 20 KB text file, a 400 KB Markdown file, a 2 MB text-layer PDF. I can generate these if you want.
Outcome: confirms or kills §3, and tells us whether this plan is urgent or preventive.

### Stage 0a, Worker fixes, valid on any plan (code only, no schema change)
1. **OCR fails closed:** only an explicit `STOP` is complete. Missing finish reason, missing or malformed markers, duplicates and out-of-range pages fail. Remove the "no markers → everything is page 1" fallback.
2. **Retry classification:** OCR 429, 5xx and timeouts become retryable with bounded attempts; deterministic failures stay permanent. (Today they are permanent; I confirmed it by running the repo's own rule.)
3. **Heading and overlap fix** in the chunker: flush under the old heading first, the heading line opens the new chunk, no overlap across a heading, no mid-word starts. Build the chunker as **one pure module shared by Worker, browser and tests**.
4. **One source of truth for limits.** *Change from my last review:* do **not** run the full chunker inside the Worker's extract step (about 12 ms per million characters). Check limits in the browser extractor, and keep the Worker's final chunk-count guard.
5. Regression tests (§6).

### Stage 0b, client-side extraction (new)
1. Browser extracts by format and builds a plain extracted-text file using the same `[[PAGE:n]]` convention, plus a small structure record: parser and version, `extracted_by: "client"`, and a per-page disposition (`text` / `ocr` / `blank` / `short_text`) using the image-operator rule I tested (image paint on a page with little text means OCR; no image and no text means blank).
2. Browser checks limits (pages, characters, estimated chunks) **before** sending anything.
3. **Hand-off:** the browser sends the extracted text to a new Worker endpoint that **streams it straight into Storage** (backend-only write, no body parsing, hash computed natively). This keeps writes backend-only and needs no new Storage policy. *Design option; streaming hash support and CPU to be verified in staging.*
4. The Worker `extract` stage becomes "adopt": check size and hash, validate markers, call the existing `write_document_contents_for_job`, enqueue chunk. Small text-only files keep the current server path as a fallback.
5. Owner is taken from the verified JWT, never from the request body.

### Stage 0c, OCR through the browser (new; replaces my earlier PDF-splitting idea)
1. For pages classified `ocr`, the browser renders them to images and sends them in batches to a Worker OCR endpoint (JWT-verified, size-capped).
2. The Worker builds the Gemini request by **string concatenation, without decoding the base64** (cheap), requires `STOP`, validates one marker per page in order, and returns text. Keys stay in the Worker. Paid fallback stays off.
3. **Resume without re-paying:** the browser stores finished batches (IndexedDB) so a retry skips them. **Privacy note:** that device copy must be erased when the document finishes, fails permanently, or is forgotten; Forget today only purges the server side.
4. Failed page = document not ready (existing `failed` + `status_detail`), as in GPT-6's policy.
5. **Unknown:** Gemini's image-input cost and output ceiling for `gemini-3.8-flash`, request size, quota counting. Measure before fixing a batch size; add a "OCR N pages?" confirmation for large scans.

### Stage 0d, chunking location (decide after G0)
Recommended: **keep chunking in the Worker but in windows** (a few hundred thousand characters per run), carrying heading, buffer tail and ordinal in the job checkpoint, like the embed stage does. Alternative: the browser chunks and the Worker adopts batches of 50. I prefer the first because the server stays the authority on chunks.

### Unchanged
Stage 1 (generation-based re-index) must still precede any chunker change for stored documents. Structure v1, HNSW and visual AI stay deferred.

---

## 6. Tests and acceptance (additions to GPT-6's list and my last review)

- **Shared chunker:** identical output in Node, browser and Worker for the same fixtures; heading and overlap cases (C-01…C-10); my earlier fixtures T1–T6 as seeds.
- **Client extractor:** text, scanned, mixed, blank, short-text and rotated pages (my image-operator fixture); encrypted and owner-password-only PDFs; a DOCX with headings, list and table; limits rejected before upload.
- **OCR proxy:** `STOP` only; absent and duplicate markers fail; 429 and 5xx retried; no base64 decode in the Worker; owner derived from JWT; oversize request rejected.
- **Adopt stage:** wrong hash, oversize text and bad markers rejected; no partial extraction referenced; existing fencing, lease and retry tests (36/36 today) still pass.
- **Forget:** device-side copies cleared; any new Storage prefix included in the purge list and the orphan sweep.
- **Free-plan budgets (measured in staging, not Node):** CPU per stage, calls per invocation, on the three G0 files plus one 200-page PDF.
- **Release gate:** nothing deploys without separate approval; no SQL migration is required for 0a, and 0b/0c need none if the streaming hand-off holds.

---

## 7. Risks and owner decisions

**Risks:** phone memory and battery on large PDFs; the app must stay open during extraction; client-produced text is trusted (record `extracted_by`); the streaming hash and OCR-proxy CPU are unmeasured; Gemini quota is unknown; Free plan also caps the Worker at 50 calls per run, so slicing is needed even after PDF work moves.

**Decisions needed:**
1. Run gate G0 and report the results.
2. Approve direction A (browser extraction), with B as the fallback.
3. Mixed or scanned PDFs when OCR fails: fail clearly (my recommendation) or something else.
4. Lower the character cap (my recommendation) or raise the chunk cap.
5. Whether you allow a throwaway free Supabase project for an Edge Function spike, only if B becomes necessary.

---

## 8. Evidence and limits

`stage0_free_plan_experiments.zip`: `cpu.mjs` (per-step CPU table), `d.mjs` and `e.mjs` (PDF.js and Mammoth under Node and Deno), `chunker.mjs` (the repo's chunker, unmodified copy), plus earlier fixtures. Versions: Node 22, Deno 2.9.9, `pdfjs-dist` 6.5.438, `mammoth` 1.13.1.
**Not verified:** anything on the live Worker's real CPU, the Worker's own settings (cron, variables, `ALLOW_PAID`), real scanned documents (fixtures are synthetic), phone performance, Gemini image-input behavior and quota, streaming hash support in the Worker. Stock Deno is not Supabase's runtime. Doc facts come from public pages as returned by my fetch tool (stored copies dated as noted).

---

**Prepared by: Claude (configured model `claude-sonnet-5-5`; the serving model may differ) | Nodus Architecture Review | Stage 0 Amendment for the Cloudflare Free Plan | 2026-12-14**
**Independent verification performed:** compared the deployed Worker bundle with repo head; microbenchmarked pipeline steps; ran PDF.js and Mammoth under Node and Deno; read the embed and extract stages; read Cloudflare, Supabase and Gemini limits pages.
**Change boundary:** analysis only. No repository, database, Worker, secret or deployment was changed.