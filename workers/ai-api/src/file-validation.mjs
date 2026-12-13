const MAX_BYTES = 25 * 1024 * 1024;
const MIME = {
  pdf: "application/pdf",
  docx: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  txt: "text/plain",
  md: "text/markdown",
};
const decoder = new TextDecoder("utf-8", { fatal: true });
const MAX_DOCX_EXPANDED_BYTES = 32 * 1024 * 1024;
function fail(code) { throw Object.assign(new Error(code), { code }); }
function u16(b, p) { return b[p] | (b[p + 1] << 8); }
function u32(b, p) { return (b[p] | (b[p + 1] << 8) | (b[p + 2] << 16) | (b[p + 3] << 24)) >>> 0; }

function crc32(bytes) {
  let crc = 0xffffffff;
  for (const byte of bytes) {
    crc ^= byte;
    for (let i = 0; i < 8; i += 1) crc = (crc >>> 1) ^ (crc & 1 ? 0xedb88320 : 0);
  }
  return (crc ^ 0xffffffff) >>> 0;
}
async function inflateRaw(bytes) {
  try {
    const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("deflate-raw"));
    return new Uint8Array(await new Response(stream).arrayBuffer());
  } catch {
    fail("invalid_docx_compression");
  }
}
async function validateDocx(bytes) {
  const floor = Math.max(0, bytes.length - 22 - 65535);
  let eocd = -1;
  for (let p = bytes.length - 22; p >= floor; p--) {
    if (u32(bytes, p) === 0x06054b50) { eocd = p; break; }
  }
  if (eocd < 0) fail("invalid_docx_zip");
  const disk = u16(bytes, eocd + 4), directoryDisk = u16(bytes, eocd + 6);
  const diskCount = u16(bytes, eocd + 8), count = u16(bytes, eocd + 10);
  const size = u32(bytes, eocd + 12), offset = u32(bytes, eocd + 16);
  const commentLength = u16(bytes, eocd + 20);
  if (disk !== 0 || directoryDisk !== 0 || diskCount !== count ||
      !count || count > 2048 || count === 0xffff || size === 0xffffffff ||
      offset === 0xffffffff || eocd + 22 + commentLength !== bytes.length ||
      offset + size !== eocd) fail("invalid_docx_directory");

  const entries = new Set();
  const checkedEntries = [];
  const ranges = [];
  let p = offset, total = 0;
  for (let i = 0; i < count; i++) {
    if (p + 46 > offset + size || u32(bytes, p) !== 0x02014b50) fail("invalid_docx_entry");
    const flags = u16(bytes, p + 8), method = u16(bytes, p + 10);
    const crc = u32(bytes, p + 16), compressed = u32(bytes, p + 20), uncompressed = u32(bytes, p + 24);
    const nl = u16(bytes, p + 28), el = u16(bytes, p + 30), cl = u16(bytes, p + 32);
    const external = u32(bytes, p + 38), localOffset = u32(bytes, p + 42);
    const end = p + 46 + nl + el + cl;
    if (end > offset + size || !nl || ![0, 8].includes(method) ||
        (flags & 0x0001) || (flags & 0x0040) || (flags & 0x2000) ||
        compressed === 0xffffffff || uncompressed === 0xffffffff ||
        localOffset === 0xffffffff) fail("invalid_docx_entry");
    let name;
    try { name = decoder.decode(bytes.subarray(p + 46, p + 46 + nl)); } catch { fail("invalid_docx_name"); }
    if (name.startsWith("/") || name.includes("\\") || name.split("/").includes("..") ||
        name.includes("\0") || entries.has(name)) fail("unsafe_docx_path");
    if (/\.(?:vbaProject\.bin|docm)$/i.test(name) || /(^|\/)embeddings\//i.test(name)) fail("active_docx_content");
    const unixMode = external >>> 16;
    if ((unixMode & 0xf000) === 0xa000) fail("docx_symlink_entry");

    if (localOffset + 30 > offset || u32(bytes, localOffset) !== 0x04034b50) fail("invalid_docx_local_header");
    const localFlags = u16(bytes, localOffset + 6), localMethod = u16(bytes, localOffset + 8);
    const localCrc = u32(bytes, localOffset + 14);
    const localCompressed = u32(bytes, localOffset + 18), localUncompressed = u32(bytes, localOffset + 22);
    const localNameLength = u16(bytes, localOffset + 26), localExtraLength = u16(bytes, localOffset + 28);
    const dataStart = localOffset + 30 + localNameLength + localExtraLength;
    const dataEnd = dataStart + compressed;
    if (dataStart > offset || dataEnd > offset || localMethod !== method ||
        localFlags !== flags || localNameLength !== nl ||
        decoder.decode(bytes.subarray(localOffset + 30, localOffset + 30 + localNameLength)) !== name ||
        (!(flags & 0x0008) && (localCrc !== crc || localCompressed !== compressed || localUncompressed !== uncompressed)) ||
        ((flags & 0x0008) && (localCrc !== 0 || localCompressed !== 0 || localUncompressed !== 0))) {
      fail("invalid_docx_local_header");
    }
    let dataLimit = dataEnd;
    if (flags & 0x0008) {
      if (u32(bytes, dataLimit) === 0x08074b50) dataLimit += 4;
      if (dataLimit + 12 > offset || u32(bytes, dataLimit) !== crc ||
          u32(bytes, dataLimit + 4) !== compressed || u32(bytes, dataLimit + 8) !== uncompressed) {
        fail("invalid_docx_data_descriptor");
      }
      dataLimit += 12;
    }
    ranges.push([localOffset, dataLimit]);
    checkedEntries.push({ name, crc, compressed, uncompressed, method, dataStart });
    entries.add(name);
    total += uncompressed;
    if (total > MAX_DOCX_EXPANDED_BYTES || (uncompressed > 0 && compressed === 0) ||
        (compressed > 0 && uncompressed / compressed > 100)) fail("docx_expansion_limit");
    p = end;
  }
  if (p !== offset + size || !entries.has("[Content_Types].xml") || !entries.has("word/document.xml")) {
    fail("not_a_docx_package");
  }
  ranges.sort((a, b) => a[0] - b[0]);
  for (let i = 1; i < ranges.length; i++) {
    if (ranges[i][0] < ranges[i - 1][1]) fail("overlapping_docx_entries");
  }
  for (const entry of checkedEntries) {
    const compressedData = bytes.subarray(entry.dataStart, entry.dataStart + entry.compressed);
    const content = entry.method === 0 ? compressedData : await inflateRaw(compressedData);
    if (content.byteLength !== entry.uncompressed || crc32(content) !== entry.crc) fail("invalid_docx_crc_or_size");
  }
}

export async function validateUpload({ bytes, filename, declaredMime }) {
  if (!(bytes instanceof Uint8Array) || bytes.byteLength < 1 || bytes.byteLength > MAX_BYTES) fail("invalid_file_size");
  if (typeof filename !== "string" || filename.length > 255 || /[\\/\0]/.test(filename)) fail("invalid_filename");
  const ext = filename.split(".").pop()?.toLowerCase();
  if (!Object.hasOwn(MIME, ext)) fail("unsupported_file_type");
  if (declaredMime !== MIME[ext] && !(ext === "md" && declaredMime === "text/plain")) fail("mime_mismatch");
  if (ext === "pdf") {
    if (bytes.length < 8 || decoder.decode(bytes.subarray(0, 5)) !== "%PDF-") fail("invalid_pdf_signature");
  } else if (ext === "docx") {
    if (bytes.length < 22 || u32(bytes, 0) !== 0x04034b50) fail("invalid_docx_signature");
    await validateDocx(bytes);
  } else {
    let text;
    try { text = decoder.decode(bytes); } catch { fail("invalid_utf8_text"); }
    if (text.includes("\0") || /[\u0001-\u0008\u000B\u000C\u000E-\u001F\u007F]/.test(text)) fail("binary_or_control_text");
  }
  return { extension: ext, mimeType: MIME[ext], size: bytes.byteLength };
}
export const SUPPORTED_MIME_TYPES = Object.freeze(Object.values(MIME));
