import test from "node:test";
import assert from "node:assert/strict";
import { buildEvidenceContext, evidenceBudgetForModel } from "./evidence-context.mjs";

test("evidence context preserves numbered source headers and bounded excerpts", () => {
  const sources = [{ document_title: "D", document_id: "doc", chunk_id: "chunk", page_start: 4, heading_path: "Section", content: "x".repeat(3000) }];
  const built = buildEvidenceContext(sources, { maxChars: 1200, passageChars: 1000 });
  assert.match(built.text, /^\[1\] D; document doc; chunk chunk; page 4; heading Section/);
  assert.match(built.text, /passage excerpt trimmed/);
  assert.equal(built.diagnostics.truncatedPassageCount, 1);
  assert.ok(built.diagnostics.charCount <= 1200);
});

test("context budget reports omitted sources instead of silently implying full coverage", () => {
  const sources = Array.from({ length: 8 }, (_, i) => ({ document_id: String(i), chunk_id: String(i), content: "evidence ".repeat(150) }));
  const built = buildEvidenceContext(sources, { maxChars: 1400, passageChars: 900 });
  assert.ok(built.diagnostics.includedCount < sources.length);
  assert.ok(built.diagnostics.omittedCount > 0);
  assert.ok(built.diagnostics.charCount <= 1400);
});

test("empty evidence and invalid budgets are handled explicitly", () => {
  assert.equal(buildEvidenceContext([]).text, "");
  assert.throws(() => buildEvidenceContext([], { maxChars: -1 }), /invalid_context_budget/);
});

test("selected model family applies conservative evidence budgets", () => {
  assert.equal(evidenceBudgetForModel("openai/gpt-oss-120b", "chat"), 12000);
  assert.equal(evidenceBudgetForModel("aws/nova-micro", "research"), 20000);
  assert.equal(evidenceBudgetForModel("gemini-3.8-flash", "chat"), 16000);
});
