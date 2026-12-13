import test from "node:test";
import assert from "node:assert/strict";
import { extractDocument } from "./extract.mjs";
const encoder = new TextEncoder();
function crc32(bytes) {
  let crc = 0xffffffff;
  for (const byte of bytes) {
    crc ^= byte;
    for (let i = 0; i < 8; i++) crc = (crc >>> 1) ^ (crc & 1 ? 0xedb88320 : 0);
  }
  return (crc ^ 0xffffffff) >>> 0;
}
function makePdf(stream = "BT /F1 12 Tf 72 720 Td (Nodus parser test) Tj ET") {
  const objects = [
    "<< /Type /Catalog /Pages 2 0 R >>",
    "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>",
    "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    "<< /Length " + encoder.encode(stream).length + " >>\nstream\n" + stream + "\nendstream",
  ];
  let source = "%PDF-1.4\n";
  const offsets = [0];
  for (let i = 0; i < objects.length; i++) {
    offsets.push(encoder.encode(source).length);
    source += String(i + 1) + " 0 obj\n" + objects[i] + "\nendobj\n";
  }
  const xref = encoder.encode(source).length;
  source += "xref\n0 " + String(objects.length + 1) + "\n0000000000 65535 f \n";
  for (const offset of offsets.slice(1)) source += String(offset).padStart(10, "0") + " 00000 n \n";
  source += "trailer\n<< /Size " + String(objects.length + 1) + " /Root 1 0 R >>\nstartxref\n" + String(xref) + "\n%%EOF";
  return encoder.encode(source);
}
async function makeDocx() {
  const files = [
    ["[Content_Types].xml", '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>'],
    ["_rels/.rels", '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>'],
    ["word/document.xml", '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>Nodus DOCX parser test</w:t></w:r></w:p></w:body></w:document>'],
  ];
  const local = [], central = [];
  let offset = 0;
  for (const [name, value] of files) {
    const nameBytes = encoder.encode(name), data = encoder.encode(value);
    const compressed = new Uint8Array(await new Response(new Blob([data]).stream().pipeThrough(new CompressionStream("deflate-raw"))).arrayBuffer());
    const localEntry = new Uint8Array(30 + nameBytes.length + compressed.length), lv = new DataView(localEntry.buffer);
    lv.setUint32(0,0x04034b50,true); lv.setUint16(8,8,true);
    lv.setUint32(14,crc32(data),true); lv.setUint32(18,compressed.length,true); lv.setUint32(22,data.length,true);
    lv.setUint16(26,nameBytes.length,true); localEntry.set(nameBytes,30); localEntry.set(compressed,30+nameBytes.length);
    local.push(localEntry);
    const centralEntry = new Uint8Array(46 + nameBytes.length), cv = new DataView(centralEntry.buffer);
    cv.setUint32(0,0x02014b50,true); cv.setUint16(10,8,true);
    cv.setUint32(16,crc32(data),true); cv.setUint32(20,compressed.length,true); cv.setUint32(24,data.length,true);
    cv.setUint16(28,nameBytes.length,true); cv.setUint32(42,offset,true); centralEntry.set(nameBytes,46);
    central.push(centralEntry); offset += localEntry.length;
  }
  const centralSize=central.reduce((sum,item)=>sum+item.length,0), end=new Uint8Array(22), ev=new DataView(end.buffer);
  ev.setUint32(0,0x06054b50,true); ev.setUint16(8,files.length,true); ev.setUint16(10,files.length,true);
  ev.setUint32(12,centralSize,true); ev.setUint32(16,offset,true);
  return Uint8Array.from([...local,...central,end].flatMap((item)=>[...item]));
}
test("extracts a real one-page PDF and preserves page lineage", async () => {
  const result = await extractDocument(makePdf(), "pdf");
  assert.match(result.text, /Nodus parser test/);
  assert.match(result.text, /\[\[PAGE:1\]\]/);
  assert.equal(result.structure.page_count, 1);
  assert.equal(result.parser, "pdfjs-dist");
});

test("uses Gemini OCR when a PDF has pages but no extractable text layer", async () => {
  const calls = [];
  const fetchImpl = async (url, init) => {
    calls.push({ url, body: JSON.parse(init.body) });
    return new Response(JSON.stringify({
      candidates: [{ finishReason: "STOP", content: { parts: [{ text: "[[PAGE:1]]\nOCR recovered Nodus content." }] } }],
    }), { status: 200, headers: { "content-type": "application/json" } });
  };
  const result = await extractDocument(makePdf("q Q"), "pdf", { GEMINI_API_KEY: "test-key" }, fetchImpl);
  assert.match(result.text, /OCR recovered Nodus content/);
  assert.equal(result.parser, "pdfjs-dist+gemini-ocr");
  assert.equal(result.structure.ocr_fallback, true);
  assert.equal(calls.length, 1);
  assert.match(calls[0].url, /gemini-3\.8-flash:generateContent$/);
  assert.equal(calls[0].body.contents[0].parts[0].inline_data.mime_type, "application/pdf");
  assert.ok(calls[0].body.contents[0].parts[0].inline_data.data.length > 0);
});
test("reports a clear OCR-required error when a PDF has no text and Gemini is not configured", async () => {
  await assert.rejects(extractDocument(makePdf("q Q"), "pdf"), /pdf_text_not_found_ocr_unavailable/);
});

test("extracts a deflated DOCX through Mammoth after ZIP integrity validation", async () => {
  const result = await extractDocument(await makeDocx(), "docx");
  assert.match(result.text, /Nodus DOCX parser test/);
  assert.equal(result.parser, "mammoth");
});
test("extracts UTF-8 TXT and Markdown without losing content", async () => {
  const txt = await extractDocument(encoder.encode("Plain text body"), "txt");
  const md = await extractDocument(encoder.encode("# Heading\n\nMarkdown body"), "md");
  assert.equal(txt.text, "Plain text body");
  assert.match(md.text, /Markdown body/);
});
test("rejects unsupported parser types", async () => {
  await assert.rejects(extractDocument(encoder.encode("text"), "html"), /unsupported_file_type/);
});
