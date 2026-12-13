import mammoth from "mammoth";
import { Buffer } from "node:buffer";
import * as pdfjs from "pdfjs-dist/legacy/build/pdf.mjs";
// Cloudflare Workers cannot start nested workers. Bundle PDF.js's worker module
// into this Worker and expose its handler for PDF.js's in-process fallback.
import * as pdfWorker from "pdfjs-dist/legacy/build/pdf.worker.mjs";
globalThis.pdfjsWorker = pdfWorker;

const MAX_PAGES = 1000;
const MAX_CHARS = 5_000_000;

function boundedText(value) {
  const text = String(value ?? "").replace(/\u0000/g, "").replace(/\r\n?/g, "\n").trim();
  if (!text) throw new Error("empty_extraction");
  if (text.length > MAX_CHARS) throw new Error("extracted_text_limit");
  return text;
}

async function extractPdfWithOcr(bytes, pageCount, env, fetchImpl) {
  const key = env?.GEMINI_API_KEY;
  if (!key) throw new Error("pdf_text_not_found_ocr_unavailable");
  const model = String(env.PDF_OCR_MODEL || "gemini-3.8-flash").trim();
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort("pdf OCR timeout"), 120_000);
  try {
    const response = await fetchImpl("https://generativelanguage.googleapis.com/v1beta/models/" + encodeURIComponent(model) + ":generateContent", {
      method: "POST",
      headers: { "content-type": "application/json", "x-goog-api-key": key },
      signal: controller.signal,
      body: JSON.stringify({
        contents: [{
          role: "user",
          parts: [
            { inline_data: { mime_type: "application/pdf", data: Buffer.from(bytes).toString("base64") } },
            { text: "This PDF has " + pageCount + " pages. Perform OCR and transcription only. Extract all readable text faithfully; do not summarize, interpret, infer, or add facts. Preserve the original reading order. Separate pages with the exact marker [[PAGE:1]], [[PAGE:2]], and so on. If a page contains no readable text, leave that page empty. Return only the extracted text and page markers." },
          ],
        }],
        generationConfig: { temperature: 0, maxOutputTokens: 12000 },
      }),
    });
    if (!response.ok) {
      const status = response.status;
      if (status === 408 || status === 429 || status >= 500) throw new Error("pdf_ocr_temporary_failure_" + status);
      throw new Error("pdf_ocr_provider_rejected_" + status);
    }
    const body = await response.json();
    const finish = body?.candidates?.[0]?.finishReason;
    if (finish && !["STOP", "MAX_TOKENS"].includes(finish)) throw new Error("pdf_ocr_incomplete_" + String(finish).toLowerCase());
    const text = body?.candidates?.[0]?.content?.parts?.filter((part) => typeof part.text === "string").map((part) => part.text).join("").trim();
    if (!text) throw new Error("pdf_ocr_empty_response");
    const withPages = /\[\[PAGE:\d+\]\]/.test(text) ? text : "[[PAGE:1]]\n" + text;
    return {
      text: boundedText(withPages),
      parser: "pdfjs-dist+gemini-ocr",
      version: "6.5.438",
      structure: { page_count: pageCount, ocr_fallback: true, ocr_model: model },
    };
  } catch (error) {
    if (error?.name === "AbortError") throw new Error("pdf_ocr_timeout");
    throw error;
  } finally {
    clearTimeout(timer);
  }
}

async function extractPdf(bytes, env, fetchImpl = fetch) {
  // PDF.js may transfer/detach the input buffer; retain a copy for a possible OCR fallback.
  const ocrBytes = bytes.slice();
  const task = pdfjs.getDocument({
    data: bytes,
    useWorkerFetch: false,
    isEvalSupported: false,
    disableFontFace: true,
    useSystemFonts: false,
    verbosity: 0,
  });
  const pdf = await task.promise;
  try {
    if (pdf.numPages < 1 || pdf.numPages > MAX_PAGES) throw new Error("pdf_page_limit");
    const pages = [];
    for (let pageNo = 1; pageNo <= pdf.numPages; pageNo += 1) {
      const page = await pdf.getPage(pageNo);
      const content = await page.getTextContent({ includeMarkedContent: false });
      const text = content.items
        .filter((item) => typeof item.str === "string")
        .map((item) => item.str)
        .join(" ")
        .replace(/[ \t]+/g, " ")
        .trim();
      pages.push({ page: pageNo, text });
      page.cleanup();
    }
    const readablePages = pages.filter((page) => page.text.trim()).length;
    if (!readablePages) return await extractPdfWithOcr(ocrBytes, pdf.numPages, env, fetchImpl);
    const combined = boundedText(pages.map((p) => "[[PAGE:" + p.page + "]]\n" + p.text).join("\n\n"));
    return { text: combined, parser: "pdfjs-dist", version: "6.5.438", structure: { page_count: pdf.numPages, pages_with_text: readablePages } };
  } finally {
    await task.destroy();
  }
}
async function extractDocx(bytes) {
  const input = {
    buffer: Buffer.from(bytes),
    arrayBuffer: bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength),
  };
  const result = await mammoth.extractRawText(input);
  const text = boundedText(result.value);
  return {
    text,
    parser: "mammoth",
    version: "1.13.1",
    structure: { warnings: result.messages.slice(0, 50).map((item) => ({ type: item.type, message: String(item.message).slice(0, 300) })) },
  };
}

async function extractText(bytes, ext) {
  const text = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  return { text: boundedText(text), parser: "utf8", version: "1", structure: {} };
}

export async function extractDocument(bytes, ext, env = {}, fetchImpl = fetch) {
  if (ext === "pdf") return extractPdf(bytes, env, fetchImpl);
  if (ext === "docx") return extractDocx(bytes);
  if (ext === "txt" || ext === "md") return extractText(bytes, ext);
  throw new Error("unsupported_file_type");
}
