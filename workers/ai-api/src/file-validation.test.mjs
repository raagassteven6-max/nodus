import test from "node:test";
import assert from "node:assert/strict";
import { validateUpload } from "./file-validation.mjs";
const enc = new TextEncoder();
function crc32(bytes) {
  let crc = 0xffffffff;
  for (const byte of bytes) {
    crc ^= byte;
    for (let i = 0; i < 8; i++) crc = (crc >>> 1) ^ (crc & 1 ? 0xedb88320 : 0);
  }
  return (crc ^ 0xffffffff) >>> 0;
}
async function zipDocx(method = 8) {
  const names = ["[Content_Types].xml", "word/document.xml"], local = [], central = [];
  let offset = 0;
  for (const name of names) {
    const n = enc.encode(name), data = enc.encode("<x/>");
    const compressed = method === 0 ? data : new Uint8Array(await new Response(
      new Blob([data]).stream().pipeThrough(new CompressionStream("deflate-raw")),
    ).arrayBuffer());
    const l = new Uint8Array(30+n.length+compressed.length), lv = new DataView(l.buffer);
    lv.setUint32(0,0x04034b50,true); lv.setUint16(8,method,true);
    lv.setUint32(14,crc32(data),true); lv.setUint32(18,compressed.length,true);
    lv.setUint32(22,data.length,true); lv.setUint16(26,n.length,true);
    l.set(n,30); l.set(compressed,30+n.length); local.push(l);
    const c = new Uint8Array(46+n.length), cv = new DataView(c.buffer);
    cv.setUint32(0,0x02014b50,true); cv.setUint16(10,method,true);
    cv.setUint32(16,crc32(data),true); cv.setUint32(20,compressed.length,true);
    cv.setUint32(24,data.length,true); cv.setUint16(28,n.length,true);
    cv.setUint32(42,offset,true); c.set(n,46); central.push(c); offset += l.length;
  }
  const size=central.reduce((a,b)=>a+b.length,0), end=new Uint8Array(22), ev=new DataView(end.buffer);
  ev.setUint32(0,0x06054b50,true); ev.setUint16(8,2,true); ev.setUint16(10,2,true);
  ev.setUint32(12,size,true); ev.setUint32(16,offset,true);
  return Uint8Array.from([...local,...central,end].flatMap(x=>[...x]));
}
test("accepts UTF-8 text, markdown, and a deflated DOCX with valid CRCs", async () => {
  assert.equal((await validateUpload({bytes:enc.encode("hello"),filename:"a.txt",declaredMime:"text/plain"})).extension,"txt");
  assert.equal((await validateUpload({bytes:enc.encode("# note"),filename:"a.md",declaredMime:"text/markdown"})).extension,"md");
  const mime="application/vnd.openxmlformats-officedocument.wordprocessingml.document";
  assert.equal((await validateUpload({bytes:await zipDocx(),filename:"a.docx",declaredMime:mime})).extension,"docx");
});
test("rejects spoofed types, binary text, unsupported files and oversized payloads", async () => {
  await assert.rejects(validateUpload({bytes:enc.encode("hi"),filename:"a.pdf",declaredMime:"application/pdf"}),/invalid_pdf_signature/);
  await assert.rejects(validateUpload({bytes:new Uint8Array([0,1]),filename:"a.txt",declaredMime:"text/plain"}),/binary_or_control_text/);
  await assert.rejects(validateUpload({bytes:enc.encode("hi"),filename:"a.html",declaredMime:"text/html"}),/unsupported_file_type/);
  await assert.rejects(validateUpload({bytes:new Uint8Array(25*1024*1024+1),filename:"a.txt",declaredMime:"text/plain"}),/invalid_file_size/);
});
test("requires OOXML package entries rather than accepting arbitrary ZIP", async () => {
  const mime="application/vnd.openxmlformats-officedocument.wordprocessingml.document";
  await assert.rejects(validateUpload({bytes:Uint8Array.from([0x50,0x4b,3,4,...new Array(40).fill(0)]),filename:"a.docx",declaredMime:mime}));
});
test("rejects DOCX central-directory/local-header disagreement", async () => {
  const bytes = await zipDocx();
  new DataView(bytes.buffer).setUint16(8, 0, true);
  await assert.rejects(validateUpload({
    bytes, filename: "a.docx",
    declaredMime: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  }), /invalid_docx_local_header/);
});
test("rejects a DOCX with a central-directory CRC that does not match decompressed content", async () => {
  const bytes = await zipDocx();
  const view = new DataView(bytes.buffer);
  const central = bytes.findIndex((_, i) => i + 4 <= bytes.length &&
    view.getUint32(i, true) === 0x02014b50);
  assert.ok(central > 0);
  const badCrc = view.getUint32(central + 16, true) ^ 1;
  view.setUint32(central + 16, badCrc, true);
  view.setUint32(14, badCrc, true);
  await assert.rejects(validateUpload({
    bytes, filename: "a.docx",
    declaredMime: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  }), /invalid_docx_crc_or_size/);
});
test("rejects a DOCX expansion bomb from central-directory metadata before decompression", async () => {
  const bytes = await zipDocx(0);
  const view = new DataView(bytes.buffer);
  const central = bytes.findIndex((_, i) => i + 4 <= bytes.length &&
    view.getUint32(i, true) === 0x02014b50);
  view.setUint32(central + 24, 40 * 1024 * 1024, true);
  view.setUint32(22, 40 * 1024 * 1024, true);
  await assert.rejects(validateUpload({
    bytes, filename: "a.docx",
    declaredMime: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  }), /docx_expansion_limit/);
});
