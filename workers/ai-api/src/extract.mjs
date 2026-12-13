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

async function extractPdf(bytes) {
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
    const combined = boundedText(pages.map((p) => `[[PAGE:${p.page}]]\n${p.text}`).join("\n\n"));
    return { text: combined, parser: "pdfjs-dist", version: "6.5.438", structure: { page_count: pdf.numPages } };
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

export async function extractDocument(bytes, ext) {
  if (ext === "pdf") return extractPdf(bytes);
  if (ext === "docx") return extractDocx(bytes);
  if (ext === "txt" || ext === "md") return extractText(bytes, ext);
  throw new Error("unsupported_file_type");
}
