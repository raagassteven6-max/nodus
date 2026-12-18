export function buildEvidenceContext(sources, { maxChars = 24000, passageChars = 2200 } = {}) {
  if (!Array.isArray(sources) || !Number.isInteger(maxChars) || maxChars < 0 ||
      !Number.isInteger(passageChars) || passageChars < 1) throw new TypeError("invalid_context_budget");
  const lines = [];
  let usedChars = 0;
  let included = 0;
  let truncatedPassages = 0;
  let omittedPassages = 0;
  for (let i = 0; i < sources.length; i += 1) {
    const source = sources[i] ?? {};
    const header = `[${i + 1}] ${source.document_title ?? source.document_id ?? "Unknown source"}; document ${source.document_id ?? "n/a"}; chunk ${source.chunk_id ?? "n/a"}; page ${source.page_start ?? "n/a"}; heading ${source.heading_path ?? "n/a"}`;
    const original = String(source.content ?? "");
    const content = original.length > passageChars ? original.slice(0, passageChars) : original;
    const passage = `${header}\n${content}${content.length < original.length ? "\n[passage excerpt trimmed]" : ""}`;
    const separator = lines.length ? "\n\n" : "";
    if (usedChars + separator.length + passage.length <= maxChars) {
      lines.push(passage);
      usedChars += separator.length + passage.length;
      included += 1;
      if (content.length < original.length) truncatedPassages += 1;
      continue;
    }
    const remaining = maxChars - usedChars - separator.length;
    if (remaining > 0) {
      const candidate = `${header}\n${original.slice(0, Math.min(passageChars, Math.max(0, remaining - header.length - 32)))}\n[context budget excerpt trimmed]`;
      const partial = candidate.slice(0, remaining);
      lines.push(partial);
      usedChars += separator.length + partial.length;
      included += 1;
      truncatedPassages += 1;
    } else omittedPassages += 1;
    omittedPassages += sources.length - i - 1;
    break;
  }
  return {
    text: lines.join("\n\n"),
    diagnostics: {
      sourceCount: sources.length, includedCount: included, omittedCount: omittedPassages,
      truncatedPassageCount: truncatedPassages, charCount: usedChars, maxChars,
      budgetExceeded: false,
    },
  };
}

const GROQ_CONTEXT_MODELS = new Set([
  "openai/gpt-oss-120b", "qwen/qwen3.8-27b", "openai/gpt-oss-20b",
  "minimaxai/minimax-m2.7", "meta-models/muse-spark-open",
]);

// Conservative evidence-only character budgets, not claimed model context-window sizes.
// These reserve space for system rules, chat history, user prompt and model output.
export function evidenceBudgetForModel(modelId, task = "chat") {
  const normalized = String(modelId ?? "").trim().toLowerCase();
  if (GROQ_CONTEXT_MODELS.has(normalized)) return task === "research" ? 18000 : 12000;
  if (normalized.startsWith("aws/")) return task === "research" ? 20000 : 14000;
  return task === "research" ? 24000 : 16000;
}
