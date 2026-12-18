import { readdir, readFile, mkdir, writeFile } from "node:fs/promises";
import path from "node:path";
import { extractDocument } from "../src/extract.mjs";

const root = path.resolve(process.cwd(), "../../docs-for-tests");
const reportDir = path.resolve(process.cwd(), "../../benchmark-report");
await mkdir(reportDir, { recursive: true });
const groups = [["docx", "docx-files"], ["pdf", "pdf-files"]];
const report = { generatedAt: new Date().toISOString(), corpus: [], summary: { files: 0, extracted: 0, failed: 0, chars: 0, pagesWithText: 0 } };
const golden = { methodology: "Production-parser corpus-derived exact phrase/location benchmark; no external model calls.", cases: [] };
for (const [ext, folder] of groups) {
  const dir = path.join(root, folder);
  const entries = await readdir(dir, { withFileTypes: true });
  for (const entry of entries.filter(item => item.isFile() && item.name.toLowerCase().endsWith("." + ext)).sort((a, b) => a.name.localeCompare(b.name))) {
    const file = path.join(dir, entry.name);
    const bytes = await readFile(file);
    const item = { file: folder + "/" + entry.name, extension: ext, bytes: bytes.byteLength };
    try {
      const result = await extractDocument(new Uint8Array(bytes), ext, {});
      item.status = "extracted";
      item.parser = result.parser;
      item.parserVersion = result.version;
      item.chars = result.text.length;
      item.pagesWithText = Number(result.structure?.pages_with_text ?? result.structure?.page_count ?? 0);
      item.pageMarkers = (result.text.match(/\[\[PAGE:\d+\]\]/g) ?? []).length;
      const clean = result.text.replace(/\[\[PAGE:\d+\]\]/g, " ").replace(/\s+/g, " ").trim();
      const positions = [0, Math.floor(clean.length / 2), Math.max(0, clean.length - 240)];
      for (const [index, position] of positions.entries()) {
        const excerpt = clean.slice(position, position + 180).trim();
        const phrase = excerpt.split(/(?<=[.!?])\s+/)[0].slice(0, 100).trim() || excerpt.slice(0, 90);
        if (phrase.length >= 35) golden.cases.push({
          id: folder + "/" + entry.name + ":segment-" + ["start", "middle", "end"][index],
          queryType: "exact_phrase",
          query: phrase,
          expectedDocument: folder + "/" + entry.name,
          expectedEvidence: excerpt.slice(0, 180),
          expectedPage: (() => { const rawIndex = result.text.indexOf(phrase); const before = rawIndex >= 0 ? result.text.slice(0, rawIndex) : ""; const marker = [...before.matchAll(/\\[\\[PAGE:(\\d+)\\]\\]/g)].at(-1); return marker ? Number(marker[1]) : null; })(),
          location: ["start", "middle", "end"][index],
        });
      }
      report.summary.extracted += 1;
      report.summary.chars += item.chars;
      report.summary.pagesWithText += item.pagesWithText;
    } catch (error) {
      item.status = "failed";
      item.error = String(error?.message ?? error).slice(0, 180);
      report.summary.failed += 1;
    }
    report.summary.files += 1;
    report.corpus.push(item);
  }
}
await writeFile(path.join(reportDir, "extraction-report.json"), JSON.stringify(report, null, 2));
await writeFile(path.join(reportDir, "golden-benchmark.json"), JSON.stringify(golden, null, 2));
console.log(JSON.stringify({ ...report.summary, goldenCases: golden.cases.length }));
