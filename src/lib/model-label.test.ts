import { describe, expect, it } from "vitest";
import { formatModelDisplayName } from "./model-label";

describe("formatModelDisplayName", () => {
  it.each([
    ["openai/gpt-oss-120b", "OpenAI GPT-OSS 120B"],
    ["openai/gpt-oss-20b", "OpenAI GPT-OSS 20B"],
    ["qwen/qwen3.8-27b", "Qwen 3.8 27B"],
    ["minimaxai/minimax-m2.7", "MiniMax M2.7"],
    ["meta-models/muse-spark-open", "Meta Muse Spark Open"],
  ])("formats %s without changing the provider model ID", (id, expected) => {
    expect(formatModelDisplayName(id)).toBe(expected);
  });
  it("does not display a lowercase slug as a friendly name", () => {
    expect(formatModelDisplayName("openai/gpt-oss-120b", "gpt-oss-120b")).toBe("OpenAI GPT-OSS 120B");
  });
  it("preserves an existing human-readable catalog label", () => {
    expect(formatModelDisplayName("amazon.nova-micro-v1:0", "Amazon Nova Micro")).toBe("Amazon Nova Micro");
  });
});
