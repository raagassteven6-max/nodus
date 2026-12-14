# Nodus Indexing — Independent Architecture Review and Recommended Plan

**What this file is:** my independent review of the Nodus ingestion → extraction → chunking → embedding → retrieval engine, written in answer to `INDEXING_CURRENT_ARCHITECTURE_AUDIT_FOR_CLAUDE.md`, with a ranked recommendation of the best way to improve it.
**Date:** 2026-12-14 · **Repo:** `raagassteven6-max/nodus`, `main`, read at `23bc732` (the audited source `5607ae7` + the audit document only; no code differs).
**Method:** I read the code and SQL myself (not only the audit), ran the repo's own chunker on test documents, ran the repo's own SQL on a scratch Postgres 16.16 + pgvector 0.8.0, and measured vector search at 20k / 50k / 100k chunks. Nothing was deployed or run against Supabase/Cloudflare; no secrets were used. Experiments are in `indexing_experiments.zip` (§9).

---

## 1. Bottom line

**The best option is reliability first, structure second, AI vision and index tuning later.** Concretely:

1. **Fix four things that are wrong today** (small code changes, no schema change): silent truncation of long scanned PDFs, scanned pages skipped in mixed PDFs, documents that pass extraction but fail at chunking, and wrong heading labels on chunks.
2. **Build a safe way to re-index** (one SQL migration: "generations") **before** any new chunker touches existing documents. Right now re-indexing would leave stale text and wrong vectors in search. I reproduced it.
3. **Then do Structured Indexing v1** — but as *annotations over the existing extracted text* (a list of "this range is a heading / list / table"), stored in the existing `document_contents.structure` field. No new tables, no new paid parts.
4. **Defer** HNSW vector indexes (not needed yet; I measured), visual/chart AI, and any heavy parser or paid service.

**Why not start with structure, as the audit suggests?** The audit's milestone is right in direction but wrong in order. A better chunker is only useful if the documents already stored can be re-indexed safely, and today they cannot (§4, finding 3). Also, three of the problems below lose or mislabel data *now*, independent of structure.

The audit is accurate. Everything I checked held up (§3), and I found five more problems it did not list.

---

## 2. What this means in plain terms

- **Chunks** are the pieces of a document the search engine finds. **Embeddings** are number-fingerprints of each chunk used for "meaning" search. Right now chunks are cut roughly every 2,200 characters and labelled with one heading at best.
- A document's **structure** (titles, sections, lists, tables) is thrown away before chunking, so every document is searched as a flat stream of text. Better structure means better citations ("Section 3.2, page 14") and fewer answers built from half a table.
- Re-indexing a document means rebuilding its chunks and fingerprints. Today the rebuild overwrites rows **in place**, which can leave a mixture of old and new text visible to search.

---

## 3. The audit versus the code

| Audit claim | Result |
|---|---|
| Flow upload → extract → chunk → embed → verify, queue with leases and fenced writes | **Confirmed** (`index.mjs` stages; `008` RPCs check job token and lease) |
| PDF text joined with spaces; OCR only if **zero** pages have text | **Confirmed** (`extract.mjs`: `if (!readablePages) return await extractPdfWithOcr`) |
| DOCX uses `extractRawText`; headings/lists/tables lost | **Confirmed** |
| Mammoth warnings end up in `structure.warnings`, the `warnings` column gets `[]` | **Confirmed** (`stageExtract`) |
| Chunker: 2,200 chars, 180 overlap, 1,200 max, Markdown `#` headings only, heading resets per page | **Confirmed** |
| Heading edge case: buffered text can get the new heading | **Confirmed and worse than described** (§4, finding 4) |
| Re-index: `write_chunks_for_job` upserts by `(document_id, ordinal)`, no delete, embeddings not invalidated | **Confirmed by running it** (§4, finding 3) |
| `verify` checks embedding presence/metadata only, not content hash | **Confirmed** |
| HNSW index is partial on `@cf/google/embeddinggemma-2`, retrieval uses `gemini-embedding-*` | **Confirmed**; consequences measured (§6) |
| Vector search has no Workspace boost; keyword search has one | Not re-verified by me (I did not read migration 011) |
| Live deployment, cron state, CI results | **Unknown**, as the audit says |

**Not in the audit, found by me:**

| # | New finding | Where |
|---|---|---|
| N1 | OCR treats a **truncated** answer as success (`finishReason MAX_TOKENS` is accepted; output capped at 12,000 tokens, roughly 20–30 dense pages) | `extract.mjs` |
| N2 | Extraction allows 5,000,000 characters but chunking allows at most 1,200 × 2,200 = **2,640,000**: a big document extracts, then fails at the chunk stage | `index.mjs` constants |
| N3 | **No re-index path exists at all**: ingest returns early for `ready` documents, the job-transition rules have no "re-chunk" edge, and the idempotency key `v2` would make a repeat a no-op. The master plan's Phase 1 "reprocessing" is not implemented | `handleIngest`, `enqueue_job_for_job` |
| N4 | A document that became `ready_keyword_only` (embeddings were unavailable that day) is **never back-filled**; nothing re-embeds it later | `stageEmbed`, `stageVerify` |
| N5 | OCR is a separate Gemini call outside the model router, so it spends the same small free Google quota as chat; the 180-character overlap often starts mid-word | `extract.mjs`, chunker |

Also relevant: the repo's `001`/`002` SQL has changed since the versions I delivered (e.g. `finish_forget` now takes a job id and token; review-descendant propagation was added). I did **not** re-run my Forget test suites against the repo's current files. Any migration below must be built on the repo version and re-tested with those suites.

---

## 4. Findings, ranked

### Confirmed from source (and reproduced where marked)

| Rank | Finding | Consequence today | Evidence |
|---|---|---|---|
| **P0** | N1 OCR truncation accepted as success | A long scanned PDF silently keeps only its first part and is marked ready; the user sees nothing wrong | code read; **not yet run against Gemini** |
| **P0** | Mixed PDF: scanned pages skipped when any page has text | Missing pages never indexed, no warning | code read (Observation D) |
| **P0** | N2 limit mismatch | Large documents fail late with `chunk_limit_exceeded` after spending extraction work | **reproduced** (3M chars → error) |
| **P1** | Finding 4: heading attribution bug | Every Markdown chunk can carry the wrong heading, so citations show the wrong section | **reproduced** |
| **P1** | Finding 3 / N3: no safe re-index | Cannot ship any chunker or embedding change to stored documents without corrupting search | **reproduced on the repo's real SQL** |
| **P1** | N4 no embedding back-fill | One bad quota day = permanent keyword-only documents | code read |
| **P2** | PDF reading order and layout lost | Multi-column pages, headers, footers, page numbers pollute chunks | code read; tested only on synthetic text |
| **P2** | DOCX/Markdown/TXT structure lost | No heading hierarchy, lists, tables | code read |
| **P2** | Table/list handling | Table rows cut mid-row; header row appears in only some chunks | **reproduced on text tables** |
| **P3** | Dead HNSW index definition | No effect at current scale (§6) | measured |

### Reproduction results (repo's own chunker, text fixtures)

| Test | Result |
|---|---|
| T1 Markdown: Alpha / Beta / Gamma sections | **2 of 2 chunks labelled "Gamma"**, although they hold Alpha and Beta text |
| T2 PDF-like pages (one text blob per page) | 3 of 6 chunks start or end mid-sentence; no headings possible |
| T3 section running across a page break | continuation page gets `heading = null` |
| T4 pipe-delimited table, 240 rows | header row present in **1 of 3** chunks; rows cut in half |
| T5 3,000,000-character text | `chunk_limit_exceeded` |
| T6 500,000 characters | chunking takes ~4 ms in Node, so chunking itself is not a CPU problem |

### Re-index reproduction (repo SQL 001–011 on scratch Postgres)

Index a document into 10 chunks and embed them; then "re-chunk" into 6 chunks with new text:

| After the rebuild | Result |
|---|---|
| chunk rows | **10** (should be 6) |
| old-version chunks still present | **4** (ordinals 6–9) |
| embeddings still attached to chunks whose text changed | **6** |
| `verify`'s rule ("every chunk has a valid embedding") | **passes**, document stays `ready` |
| what search can return | **mixture of new and old text** |

Cause in plain terms: the rebuild reuses each chunk's identity, so the old fingerprint stays glued to new text, and leftover old chunks are never removed.

### Likely risks needing tests / unknown until the live system is checked

- **Worker CPU limits for PDFs.** `wrangler.toml` sets no CPU limit and I can't see the Cloudflare plan. The only end-to-end smoke test uses a small DOCX. A 1,000-page PDF parsed by PDF.js in a single job may exceed CPU limits (the Free plan allows 10 ms of CPU per invocation; paid is far higher). *Unknown; measure on the deployed Worker.*
- **Gemini quota behavior.** Third-party figures (Oct 2026) give gemini-embedding-2 about 1,000 requests/day and `gemini-3.8-flash` about 20/day on the free tier. Whether a batch of 32 chunks counts as 1 request or 32 decides whether one large document uses 38 or 1,200 of the daily allowance. *Unknown; measure.*
- **Gemini inline PDF size.** OCR sends the whole PDF as base64 in one request; large PDFs may exceed request limits. *Unknown.*
- **Deployed schema.** Whether migrations 001–011 match production, and the real index plan (the audit's §12 list).

---

## 5. Options compared

| Option | What it is | Impact | Risk | Cost | Verdict |
|---|---|---|---|---|---|
| **A. Structured indexing first** (audit's milestone) | Build structure + new chunker now | High | **High**: no safe way to apply to stored docs; P0 bugs remain | Free | Right goal, wrong order |
| **B. Reliability first, then structure-lite** (mine) | Fix P0/P1, add generations, then structure as annotations | High | Low–medium, staged and reversible | Free | **Best** |
| C. Heavy parser or paid service (Docling, Unstructured, LlamaParse, a server) | Better layout extraction | High on PDFs | Needs servers or money; cannot run in a Worker | Not free | Reject for now (principle: free-first) |
| D. Ask an LLM to structure every document | Gemini returns an outline | Medium | Non-deterministic; spends the scarce free chat quota; can invent structure, which breaks "sources remain authoritative" | Quota | Reject as default; allow only for scanned-page OCR |
| E. Add HNSW now | Faster vector search | None today | **Can silently break filtered (Workspace) search**; roughly doubles storage | Storage | Defer (§6) |
| F. Visual/chart AI | Describe charts and diagrams | Medium | Model-written text mixed with source text | Quota | Defer until after structure, stored separately and labelled model-generated |

---

## 6. The HNSW question (audit Observation F), measured

Setup: scratch Postgres 16.16 + pgvector 0.8.0, 2 vCPU sandbox (not Supabase), 768-dim `halfvec`, the real `search_chunks_vector` query shape (owner, status, document join, cosine order, limit 8). Data is **synthetic** (400 distinct vectors repeated), so timings are meaningful and recall is not.

| Chunks | Exact search (no usable index) | Size of embeddings + FK indexes |
|---|---|---|
| 20,000 | ~52 ms | 42 MB |
| 50,000 | ~130 ms | 104 MB |
| 100,000 | ~300 ms | 208 MB |

- The existing partial index is on `'@cf/google/embeddinggemma-2'`, so it can never match a `gemini-embedding-*` query; the planner ignores it, correctly. It is harmless and unused.
- **Exact search grows linearly (~3 ms per 1,000 chunks here) and is fine at personal scale.** For orientation, 100,000 chunks is roughly 220 MB of plain text, about 70 books.
- A real HNSW index on the same data answered in ~0.3 ms, **but** it added **194 MB** (nearly doubling the vector storage), and a query restricted to one document returned **0 rows** where the exact query returns 8. Turning on pgvector's iterative scan did not change that in my test; my duplicated synthetic vectors may be the cause, so this is a warning, not proof. Workspace-scoped search is exactly this "filtered" shape.
- **The storage cap binds first.** At roughly 5–7 KB per chunk (text + vector + full-text index), a 500 MB database holds on the order of 70–100k chunks. I did not measure real text growth.

**Advice:** do nothing to the vector index now. Revisit when live chunk count passes about 100k or p95 search passes about 500 ms. Then: read the live `EXPLAIN`, create an index whose predicate matches the model in use, and test filtered queries with real embeddings before switching. Before that, ask for live evidence: `\d+ chunk_embeddings`, row counts per model, and `EXPLAIN (ANALYZE, BUFFERS)` of the real RPC with a real JWT.

---

## 7. Recommended plan, staged

Each stage is small, testable, and leaves the live pipeline working.

### Stage 0 — Stop losing data (code only, no migration)
1. **OCR:** treat `MAX_TOKENS` as failure; OCR in page-range requests (about 10–15 pages each) so output never nears the cap; verify returned page markers match the requested pages; keep temperature 0.
2. **Mixed PDFs:** after PDF.js extraction, any page with fewer than a small number of characters (start at 20) goes to page-range OCR; record per-page `method` (`text` / `ocr` / `empty`) in `structure`. A page that stays empty is flagged, not silently dropped.
3. **Limits:** one set of limits checked at extraction (page count, characters, estimated chunks) with a clear status message, instead of failing at the chunk stage.
4. **Account for OCR quota:** count OCR calls against the same Gemini budget the chat router sees; if exhausted, retry later (the queue already backs off) rather than finishing with missing text.

### Stage 1 — Safe re-indexing: "generations" (one SQL migration)
Idea: never edit chunks in place. Each index run writes a **new set** (a generation); search only sees the **active** one; the switch happens in one step after the new set is verified.
- Add `documents.active_generation` and `chunks.generation`; change the uniqueness to `(document_id, generation, ordinal)`. New chunk rows get new ids, so no old vector can attach to new text.
- `write_chunks_for_job` / `write_embeddings_for_job` write the job's generation. A new RPC `activate_generation(document, generation)` flips the pointer atomically and only if every chunk of that generation has a valid embedding (or the document is explicitly keyword-only).
- Search functions, keyword search, and the chunk/Storage read policies filter on the active generation. Old generations are deleted after a grace period; **rollback = point back at the old generation.**
- Add `chunk_embeddings.embedded_content_sha256` and make `verify` compare it with the chunk hash (closes the freshness gap even without generations).
- Add the missing job transition (`re-index`) and a retry key that includes the generation.
- **Forget interaction (must be tested with the Forget suites):** Forget must see and delete **all** generations; overlap detection must count only the active one; the "live document" read policies must also require the active generation. A Forget that arrives mid re-index must stop it and purge both.
- **Back-fill:** the same mechanism fixes N4: re-embed a keyword-only document into a new generation, with no re-chunking.

*Alternative considered:* delete-and-reinsert in one transaction. It avoids a new column but leaves a document unsearchable for the whole rebuild and cannot hold 1,200 chunks in one 50-row RPC call. Rejected.

### Stage 2 — Structure v1: annotations, not copies (mostly code)
**Where to store it:** the existing `document_contents.structure` JSONB. No new table. The structure is a **versioned standoff layer**: a list of blocks that point at ranges of the extracted text object, which stays the single source of text.

```jsonc
{
  "schema": "nodus-structure/1",
  "parser": {"name": "...", "version": "..."},
  "stats": {"pages": 12, "blocks": 340, "ocr_pages": [3, 7]},
  "pages": [{"n": 1, "method": "text", "chars": 2810}],        // PDF only
  "outline": [{"level": 1, "title": "Introduction", "block": 4, "page": 1}],
  "blocks": [                                                   // source order
    {"t": "heading", "lvl": 2, "s": 120, "e": 148, "p": 1, "conf": 0.9},
    {"t": "para",    "s": 150, "e": 910, "p": 1},
    {"t": "list",    "s": 912, "e": 1304, "p": 1, "items": 4, "depth": 1},
    {"t": "table",   "s": 1306, "e": 1900, "p": 2, "rows": 8, "cols": 3, "header_rows": 1}
  ]
}
```
- Fields a format cannot produce are **absent**, not invented (`conf` only on heuristics).
- Size: roughly 10–15 bytes per block; a 1,000-page document with 20k blocks is a few hundred KB, acceptable for JSONB. **Cap it** (e.g. 1 MB); above the cap keep the outline and page table only.
- **Why not normalized tables:** nothing needs to query blocks across documents in SQL; chunks already carry the denormalized `heading_path`. Revisit if cross-document structural queries appear.
- **If a new Storage object is ever added** (e.g. a separate blocks file), the Forget Worker's purge list must include it, and the orphan sweep must know its path.

**Per-format extraction, reusing current dependencies:**

| Format | Approach | Can preserve | Cannot |
|---|---|---|---|
| Markdown | A small line-based block parser (headings, lists, tables, code fences). No dependency | headings, lists, tables, fences | nothing lost; HTML blocks stay raw |
| DOCX | `mammoth.convertToHtml` (already a dependency; maps Word heading styles to `h1–h6`, lists, tables), parsed with Workers' built-in `HTMLRewriter`; the plain text still comes from the same pass so offsets agree | heading styles, lists, tables, basic emphasis | documents using bold-only "fake headings", complex nesting, text boxes, images |
| PDF | PDF.js text items already carry position (`transform`), font height and `hasEOL`. Build lines by vertical position, paragraphs by vertical gap, headings by font size relative to the page's body size, drop headers/footers that repeat on more than half the pages; flag multi-column pages as low confidence instead of guessing | page lineage, paragraph breaks, likely headings, repeated header/footer removal | true tables, columns, reading order on complex layouts |
| TXT | Paragraphs; headings only by clear patterns (`1.2 Title`, ALL-CAPS line) with low confidence | paragraphs | most structure |

**Reading order:** never assume item order is right. Per page, sort by line then x within a line; if two or more clusters of x-positions split the page into columns, mark the page `layout: "multi_column"` with low confidence and fall back to item order, and record it so the UI can warn.

### Stage 3 — Structure-aware chunker `nodus-chunker-v2` (code only)
Rules, in priority order:
1. **Section boundaries first.** A heading starts a new chunk; `heading_path` is the full path ("Methods › Sampling"), carried across page breaks.
2. Never split inside a **table row**; split large tables between rows and **repeat the header row** in each chunk; store `table` in chunk metadata.
3. Keep a **list** with its introducing paragraph; split between items.
4. Fill to a **token estimate**, not just characters; break at sentence boundaries; overlap starts at a sentence boundary (no mid-word starts).
5. Keep `page_start` / `page_end` as the true span (a chunk may cross pages).
6. Record `chunker_version` and a hash of the structure it used.
7. **Fix the heading bug by construction:** decide the heading of a chunk when the chunk is *opened*, not when it is closed.
New documents use v2 immediately. Existing documents move over via Stage 1's generations.

### Stage 4 — Quality gates before and after (data-science)
- **Baseline first.** Before changing the chunker, collect about 30 real questions with the known source passage for each and record recall@8 and the cited heading/page for the current pipeline. Compare the same questions on v2. With only 30 questions the confidence interval is wide: it can detect large wins and regressions, not small ones. Report the interval, not a single number. Questions come from your own documents, so keep them private.
- Track per document: chunks produced, headings found, tables found, OCR pages, any page with zero text.

### Deferred
Chart/diagram understanding, section summaries and section embeddings, graph features, HNSW. Revisit after Stage 3 has data.

---

## 8. Answers to the 12 review questions

| # | Question | Answer |
|---|---|---|
| 1 | Is the audit accurate? | Yes; see §3. Omitted: N1–N5. |
| 2 | Is `structure jsonb` sound for v1? | Yes, as standoff annotations (§7 stage 2); cap its size. Normalize only if cross-document structural queries appear. |
| 3 | Canonical schema? | `nodus-structure/1` above; absent fields instead of invented ones; `conf` only on heuristics. |
| 4 | Per-format approach? | Table in §7 stage 2. |
| 5 | PDF reading order, scanned and mixed? | Positional lines/paragraphs with repeat-header removal; per-page OCR for pages with almost no text; multi-column flagged not solved; every page records its method. |
| 6 | Structure-aware chunking? | §7 stage 3. |
| 7 | Safe re-indexing? | §7 stage 1: generations, atomic activation, embedding content hash, rollback by pointer, Forget purges all generations. |
| 8 | HNSW discrepancy? | Harmless today; don't touch; evidence needed first (§6). |
| 9 | Staged sequence? | Stage 0 code only; Stage 1 SQL; Stage 2–3 code only (structure lives in the existing column); Stage 4 data. The live pipeline keeps working: new code writes the existing columns, and old documents stay on v1 until activated. |
| 10 | Test corpus and acceptance? | §10. |
| 11 | Limits and costs? | §11. |
| 12 | Separate confirmed / likely / unknown? | §4. |

---

## 9. Evidence and reproduction

`indexing_experiments.zip` contains: `chunker.mjs` (the repo's chunker copied verbatim from `index.mjs`), `e1.mjs` (chunker fixtures T1–T6), `e2.sql` (re-index reproduction), `e3a.sql`, `q.sql`, `hnsw.sql`, `f.sql`, `g.sql` (scale and index tests).
Run: `node e1.mjs`. For the SQL: apply the repo's `001`…`011` migrations to an empty Postgres 16 with pgvector 0.8 (with a stand-in for Supabase's `auth` and `storage` schemas), then `psql -f e2.sql`.
Limits of this evidence: the Supabase stand-in is mine; timings are from a 2-vCPU sandbox, not Supabase; the vectors are synthetic; the chunker fixtures are English text, not real PDFs; **PDF.js, Mammoth and Gemini OCR were not run in these tests.**

---

## 10. Test corpus and acceptance criteria (proposal)

**Corpus (small, committed, no private data):**
Markdown (nested headings, lists, table, fenced code); DOCX (heading styles 1–3, nested list, table with merged header, bold-only fake heading); TXT (numbered sections); PDFs: born-digital single column, two-column, with repeating header/footer, a 3-page table, scanned-only (image PDF), **mixed** (digital + scanned pages), 60-page long scanned (OCR truncation), 1,000-page generated stress file; plus a document that exceeds each limit by one unit.

**Acceptance criteria (each is a pass/fail test):**
- Heading labels: every chunk's `heading_path` equals the heading actually above its text (0 mismatches on the corpus, including across page breaks).
- No chunk splits a table row; each table chunk starts with the header row.
- List items stay with their introducing paragraph.
- Mixed PDF: every scanned page has OCR text or an explicit "failed page" flag; OCR output ending in `MAX_TOKENS` is never accepted.
- Limits: over-limit documents fail at extraction with a readable status.
- Re-index: new chunk count lower than old → no stale chunk visible; search never returns rows from two generations (two-session test); a failure mid-way leaves the old generation serving; rollback restores old results; Forget during re-index purges both generations and the Storage objects; embeddings never attach to changed text (hash check).
- Back-fill: a keyword-only document gets embeddings without re-chunking and becomes `ready`.
- All existing 237/140/256 SQL checks and the Worker tests still pass on the repo's current SQL.
- Retrieval: recall@8 on the 30-question set is no worse than baseline (report interval).
- Performance (measured on the deployed Worker, not locally): CPU and wall time per stage for the 100-page and 1,000-page PDFs.

---

## 11. Resource limits and costs

| Item | Position |
|---|---|
| Worker CPU | Unknown plan; PDF.js on large PDFs is the main risk. Measure with Workers Observability before choosing page-batch checkpointing (the queue already supports per-job checkpoints). Chunking is cheap (~4 ms per 500k chars). |
| OCR | Gemini free quota (third-party figure ~20 requests/day for `gemini-3.8-flash`), shared with chat. Page-range OCR raises requests per document; budget it, keep it to pages that need it. Cost if the free quota is exhausted: delay (retry), not money, unless the paid fallback is switched on. |
| Embeddings | Unknown whether a 32-chunk batch costs 1 or 32 quota units; one 1,200-chunk document is 38 batches. Measure before promising "upload any document any day". |
| Storage | About 5–7 KB per chunk all-in (estimate); a generation doubles a document's chunk storage until the old one is removed, so keep the grace period short and re-index one document at a time. The free database cap (500 MB) is the first real ceiling. |
| Structure JSON | A few hundred KB for the largest documents; cap at 1 MB. |
| Queue time | Up to 4 jobs per invocation per audit; large PDFs may need many ticks. Re-index jobs must be lower priority than new uploads. |

---

## 12. Decisions and next steps for you

1. Do you accept the order **0 → 1 → 2/3 → 4**? (My strong recommendation: yes. Stage 0 can start immediately and touches no schema.)
2. Approve the **generations** design in principle; I would then write the migration against the **repo's current** 001/002 and re-run the Forget suites.
3. Provide about 30 questions (with the document each should find) for the baseline.
4. Tell me which Cloudflare plan the Worker runs on, and allow a read-only check of recent Worker logs for CPU time on the largest PDF you have uploaded.
5. Confirm the paid fallback stays off for OCR.

**Not verified by me:** anything about the deployed Worker, database, cron or CI; real PDF/DOCX parser behavior on real documents; Gemini behavior (quota counting, request size, OCR page-range compliance); Workspace boost in migration 011.