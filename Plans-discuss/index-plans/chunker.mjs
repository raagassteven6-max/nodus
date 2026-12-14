const CHUNK_CHARS=2200, MAX_CHUNKS=1200;
function pageSegments(text) {
  const matches = [...text.matchAll(/\[\[PAGE:(\d+)\]\]\s*/g)];
  if (!matches.length) return [{ page: null, text }];
  const out = [];
  for (let i = 0; i < matches.length; i += 1) {
    const start = matches[i].index + matches[i][0].length;
    const end = i + 1 < matches.length ? matches[i + 1].index : text.length;
    out.push({ page: Number(matches[i][1]), text: text.slice(start, end) });
  }
  return out;
}
function splitIntoChunks(text, owner, doc) {
  const output = [];
  let ordinal = 0;
  for (const page of pageSegments(text)) {
    let heading = null;
    const paragraphs = page.text.split(/\n\s*\n/);
    let buffer = "";
    const push = (value) => {
      const content = value.trim();
      if (!content) return;
      output.push({
        owner_id: owner, document_id: doc, ordinal: ordinal++, content,
        page_start: page.page, page_end: page.page,
        heading_path: heading,
        token_count: content.split(/\s+/).filter(Boolean).length,
        chunker_version: "nodus-chunker-v1",
      });
    };
    for (const paragraph of paragraphs) {
      const p = paragraph.trim();
      if (!p) continue;
      const h = /^(#{1,6})\s+(.+)$/.exec(p);
      if (h) heading = h[2].slice(0, 300);
      if (buffer && buffer.length + p.length + 2 > CHUNK_CHARS) {
        push(buffer);
        const overlap = buffer.slice(-180);
        buffer = overlap ? `${overlap}\n${p}` : p;
      } else {
        buffer = buffer ? `${buffer}\n\n${p}` : p;
      }
      while (buffer.length > CHUNK_CHARS) {
        const cut = buffer.lastIndexOf(" ", CHUNK_CHARS);
        const at = cut > CHUNK_CHARS * 0.6 ? cut : CHUNK_CHARS;
        push(buffer.slice(0, at));
        buffer = buffer.slice(Math.max(0, at - 180));
      }
    }
    push(buffer);
  }
  if (!output.length) throw new Error("no_chunks_generated");
  if (output.length > MAX_CHUNKS) throw new Error("chunk_limit_exceeded");
  return output;
}

export {splitIntoChunks};
