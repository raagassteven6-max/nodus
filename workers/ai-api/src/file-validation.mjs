const MAX_BYTES = 25 * 1024 * 1024;
const MIME = {
  pdf: "application/pdf",
  docx: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  txt: "text/plain",
  md: "text/markdown",
};
const decoder = new TextDecoder("utf-8", { fatal: true });
function fail(code) { throw Object.assign(new Error(code), { code }); }
function u16(b, p) { return b[p] | (b[p + 1] << 8); }
function u32(b, p) { return (b[p] | (b[p + 1] << 8) | (b[p + 2] << 16) | (b[p + 3] << 24)) >>> 0; }

function validateDocx(bytes) {
  const floor = Math.max(0, bytes.length - 22 - 65535);
  let eocd = -1;
  for (let p = bytes.length - 22; p >= floor; p--) {
    if (u32(bytes, p) === 0x06054b50) { eocd = p; break; }
  }
  if (eocd < 0 || u16(bytes, eocd + 4) !== 0 || u16(bytes, eocd + 6) !== 0) fail("invalid_docx_zip");
  const count = u16(bytes, eocd + 10), size = u32(bytes, eocd + 12), offset = u32(bytes, eocd + 16);
  if (!count || count > 2048 || offset + size > eocd) fail("invalid_docx_directory");
  const entries = new Set(); let p = offset, total = 0;
  for (let i = 0; i < count; i++) {
    if (u32(bytes, p) !== 0x02014b50 || p + 46 > bytes.length) fail("invalid_docx_entry");
    const method = u16(bytes, p + 10), compressed = u32(bytes, p + 20), uncompressed = u32(bytes, p + 24);
    const nl = u16(bytes, p + 28), el = u16(bytes, p + 30), cl = u16(bytes, p + 32);
    const end = p + 46 + nl + el + cl;
    if (end > offset + size || !nl || ![0, 8].includes(method)) fail("invalid_docx_entry");
    let name;
    try { name = decoder.decode(bytes.subarray(p + 46, p + 46 + nl)); } catch { fail("invalid_docx_name"); }
    if (name.startsWith("/") || name.includes("\\") || name.split("/").includes("..") || name.includes("\0")) fail("unsafe_docx_path");
    if (/\.(?:vbaProject\.bin|docm)$/i.test(name) || /(^|\/)embeddings\//i.test(name)) fail("active_docx_content");
    entries.add(name); total += uncompressed;
    if (total > 100 * 1024 * 1024 || (uncompressed > 0 && compressed === 0) || (compressed > 0 && uncompressed / compressed > 100)) fail("docx_expansion_limit");
    p = end;
  }
  if (p !== offset + size || !entries.has("[Content_Types].xml") || !entries.has("word/document.xml")) fail("not_a_docx_package");
}

export function validateUpload({ bytes, filename, declaredMime }) {
  if (!(bytes instanceof Uint8Array) || bytes.byteLength < 1 || bytes.byteLength > MAX_BYTES) fail("invalid_file_size");
  if (typeof filename !== "string" || filename.length > 255 || /[\\/\0]/.test(filename)) fail("invalid_filename");
  const ext = filename.split(".").pop()?.toLowerCase();
  if (!Object.hasOwn(MIME, ext)) fail("unsupported_file_type");
  if (declaredMime !== MIME[ext] && !(ext === "md" && declaredMime === "text/plain")) fail("mime_mismatch");
  if (ext === "pdf") {
    if (bytes.length < 8 || decoder.decode(bytes.subarray(0, 5)) !== "%PDF-") fail("invalid_pdf_signature");
  } else if (ext === "docx") {
    if (bytes.length < 22 || u32(bytes, 0) !== 0x04034b50) fail("invalid_docx_signature");
    validateDocx(bytes);
  } else {
    let text;
    try { text = decoder.decode(bytes); } catch { fail("invalid_utf8_text"); }
    if (text.includes("\0") || /[\u0001-\u0008\u000B\u000C\u000E-\u001F\u007F]/.test(text)) fail("binary_or_control_text");
  }
  return { extension: ext, mimeType: MIME[ext], size: bytes.byteLength };
}
export const SUPPORTED_MIME_TYPES = Object.freeze(Object.values(MIME));
