const KNOWN_MODEL_LABELS: Record<string, string> = {
  "openai/gpt-oss-120b": "OpenAI GPT-OSS 120B",
  "openai/gpt-oss-20b": "OpenAI GPT-OSS 20B",
  "qwen/qwen3.8-27b": "Qwen 3.8 27B",
  "minimaxai/minimax-m2.7": "MiniMax M2.7",
  "meta-models/muse-spark-open": "Meta Muse Spark Open",
  "gemini-3.8-flash": "Gemini 3.8 Flash",
  "gemini-3.5-flash-lite": "Gemini 3.5 Flash Lite",
  "amazon.nova-micro-v1:0": "Amazon Nova Micro",
  "amazon.nova-lite-v1:0": "Amazon Nova Lite",
};

export function formatModelDisplayName(id: string, name?: string): string {
  const known = KNOWN_MODEL_LABELS[id];
  if (known) return known;
  const candidate = name?.trim();
  if (candidate && candidate !== id && /[A-Z]/.test(candidate) && !candidate.includes("/")) return candidate;
  return id.split("/").map(part => part.split(/[-_.]/).filter(Boolean).map(word => {
    const upper = word.toUpperCase();
    if (["GPT", "OSS", "AI", "NVIDIA", "NV", "QWEN"].includes(upper)) return upper;
    return word[0].toUpperCase() + word.slice(1);
  }).join(" ")).join(" ");
}
