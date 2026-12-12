import test from "node:test";
import assert from "node:assert/strict";
import { validateUpload } from "./file-validation.mjs";
const enc = new TextEncoder();
function zipDocx() {
  const names = ["[Content_Types].xml", "word/document.xml"], local = [], central = [];
  let offset = 0;
  for (const name of names) {
    const n = enc.encode(name), data = enc.encode("<x/>");
    const l = new Uint8Array(30+n.length+data.length), lv = new DataView(l.buffer);
    lv.setUint32(0,0x04034b50,true); lv.setUint16(26,n.length,true); l.set(n,30); l.set(data,30+n.length); local.push(l);
    const c = new Uint8Array(46+n.length), cv = new DataView(c.buffer);
    cv.setUint32(0,0x02014b50,true); cv.setUint16(28,n.length,true); cv.setUint32(20,data.length,true); cv.setUint32(24,data.length,true); cv.setUint32(42,offset,true); c.set(n,46); central.push(c); offset += l.length;
  }
  const size=central.reduce((a,b)=>a+b.length,0), end=new Uint8Array(22), ev=new DataView(end.buffer);
  ev.setUint32(0,0x06054b50,true); ev.setUint16(8,2,true); ev.setUint16(10,2,true); ev.setUint32(12,size,true); ev.setUint32(16,offset,true);
  return Uint8Array.from([...local,...central,end].flatMap(x=>[...x]));
}
test("accepts UTF-8 text and markdown", () => {
  assert.equal(validateUpload({bytes:enc.encode("hello"),filename:"a.txt",declaredMime:"text/plain"}).extension,"txt");
  assert.equal(validateUpload({bytes:enc.encode("# note"),filename:"a.md",declaredMime:"text/markdown"}).extension,"md");
});
test("rejects spoofed types, binary text, unsupported files and oversized payloads", () => {
  assert.throws(()=>validateUpload({bytes:enc.encode("hi"),filename:"a.pdf",declaredMime:"application/pdf"}),/invalid_pdf_signature/);
  assert.throws(()=>validateUpload({bytes:new Uint8Array([0,1]),filename:"a.txt",declaredMime:"text/plain"}),/binary_or_control_text/);
  assert.throws(()=>validateUpload({bytes:enc.encode("hi"),filename:"a.html",declaredMime:"text/html"}),/unsupported_file_type/);
  assert.throws(()=>validateUpload({bytes:new Uint8Array(25*1024*1024+1),filename:"a.txt",declaredMime:"text/plain"}),/invalid_file_size/);
});
test("requires OOXML package entries rather than accepting arbitrary ZIP", () => {
  const mime="application/vnd.openxmlformats-officedocument.wordprocessingml.document";
  assert.equal(validateUpload({bytes:zipDocx(),filename:"a.docx",declaredMime:mime}).extension,"docx");
  assert.throws(()=>validateUpload({bytes:Uint8Array.from([0x50,0x4b,3,4,...new Array(40).fill(0)]),filename:"a.docx",declaredMime:mime}));
});
