# Nodus — AI Model Router: Build Prompt for gpt6

**What this file is:** an implementation brief for gpt6. It tells gpt6 to write the AI model router (chat + embeddings) for the Nodus Cloudflare Worker: Google first, Groq second, paid Claude Haiku 5.5 last. It contains the exact model IDs, the fallback rules and implementation hints.
**Not part of:** the Forget SQL migrations (001/002). Those are paused and unchanged.
**Prepared:** 2026-12-13. Model IDs were checked against Google, Groq, Anthropic and OpenRouter pages on 2026-12-12/13. Provider model lists change often: re-check before shipping.

---

## Prompt (give everything below to gpt6)

TASK: Write a provider-fallback AI router (TypeScript, Cloudflare Worker module, no dependencies, plain fetch) for chat and embeddings. Do NOT write the rest of the app. Return code + a small mocked-fetch test file.

### Rules
- Ordered list per task. For each call: try candidates in order, ONE attempt each, no retries of the same model. On ANY failure (429, 5xx, timeout, bad/empty/blocked response, model-not-found) log it and move to the next. First success returns `{text, provider, model, skipped:[{model, reason}]}`. If all fail, throw one error listing every reason.
- Per-attempt timeout via AbortSignal (default 15s, configurable). Never log keys or prompt text.
- Keys only from Worker secrets: `GEMINI_API_KEY`, `GROQ_API_KEY`, `OPENROUTER_API_KEY` (and `ANTHROPIC_API_KEY` if direct). The paid step runs only if `env.ALLOW_PAID === "true"`.

### Chat order (free first, paid last)

**Google** (`https://generativelanguage.googleapis.com/v1beta/models/{id}:generateContent`, header `x-goog-api-key`):
1. `gemini-3.8-flash`
2. `gemini-3.5-flash-lite`

Use these two current stable models as the production default. The former `gemini-3.6-flash` was retired on 2026-11-19. Gemini 2.5 models are restricted/legacy and route to 3.5 Flash-Lite for new workloads; do not add them as independent candidates. Gemma 4 IDs are marked unstable/experimental and are not in the default fallback chain. `gemini-3.1-flash-lite` is not needed while the current recommended 3.5 Flash-Lite model is available.

**Groq** (`https://api.groq.com/openai/v1/chat/completions`, OpenAI format):
8. `openai/gpt-oss-120b`
9. `qwen/qwen3.8-27b`
10. `openai/gpt-oss-20b`
11. `minimaxai/minimax-m2.7` (enterprise-tier availability may apply)
12. `meta-models/muse-spark-open` (enterprise-tier availability may apply)

Removed from the current list: `llama-3.3-70b-versatile` and `llama-3.1-8b-instant` were shut down on 2026-08-16; `qwen/qwen3.6-27b` was replaced by `qwen/qwen3.8-27b`. Excluded: `openai/gpt-oss-safeguard-20b`, `meta-llama/llama-prompt-guard-2-*`, `whisper-*`, `canopylabs/orpheus-*` (not chat models).

**Last, paid emergency: Claude Haiku 5.5**
15. OpenRouter `https://openrouter.ai/api/v1/chat/completions`, model `anthropic/claude-haiku-5.5`.
    Direct alternative: `POST https://api.anthropic.com/v1/messages`, model `claude-haiku-5-5`, headers `x-api-key` + `anthropic-version`.
    Default to OpenRouter (the key has a spend limit). Cap `max_tokens` here and mark the result `paid: true`.

### Data-handling gates added for Nodus Vault
- Groq is eligible only after account-level Zero Data Retention has been independently verified. The Worker must keep `GROQ_ZDR_CONFIRMED=false` by default and skip Groq unless the trusted operator sets it to `true` after verification.
- OpenRouter Claude Haiku 5.5 is restricted to synthetic test data. It requires both `ALLOW_PAID=true` and a server-internal `dataClass: "synthetic"` option. Never derive that option from client input; private Vault content must not reach OpenRouter under this policy.
- Gemini free-tier use for private Vault data was explicitly accepted by the owner. Keep provider disclosures and the ability to disable Gemini use in the product design.

### Embedding order (Groq and Anthropic have no embedding models)
1. `gemini-embedding-2`
2. `gemini-embedding-001`

Google only. Fix `outputDimensionality` to 768 for both. Use `RETRIEVAL_DOCUMENT` for stored chunks and `RETRIEVAL_QUERY` for user queries. Ingestion sends bounded batches of 32 through `:batchEmbedContents`; interactive retrieval uses `:embedContent`. Return the model ID with every vector. Vectors from different models are NOT comparable: the caller must store the model ID per vector and never mix models in one search. If both fail, return `{unavailable: true}` and let the app fall back to keyword search. Never call a paid model for embeddings.

### Implementation hints
- One config array of `{provider, model, kind}`; one adapter per provider that converts a common `{system, messages:[{role, content}]}` into that API's shape and back (Gemini uses `systemInstruction` and roles `user`/`model`; Groq/OpenRouter use OpenAI chat format).
- One generic loop over the array. Adding a model must mean adding one config line.
- Optional cooldown: after a 429, remember "skip this model until X" in a module Map (or KV) so the next request skips it immediately. This is skipping, not retrying. Google daily quotas reset at midnight Pacific.
- Streaming: switch to the next model only if it fails before the first chunk.
- Free Workers allow 50 subrequests per request; this chain stays under that.
- Tests (mock fetch): first model 429 → second used; whole Google list fails → Groq used; all free fail → paid used only when `ALLOW_PAID`; paid blocked when flag off; embedding fallback keeps the model id; no model is called twice.

---

## Notes for the reviewer (not part of the prompt)

| Item | Status |
|---|---|
| Google free-tier limits | Not published in Google's docs. Third-party figures (21 Oct 2026): lite models ~500 requests/day, full flash models ~20/day, `gemini-embedding-2` ~1,000/day. Verify at aistudio.google.com/rate-limit. |
| Groq free-tier limits | Groq's limits page listed only `openai/gpt-oss-120b`, `openai/gpt-oss-20b`, `qwen/qwen3.8-27b` among the chat models. Confirm the llama and preview models in the Groq console. Preview models can be withdrawn without notice. |
| Google free status of `gemini-embedding-001`, `gemma-4-*` | Pricing page shows free-tier input as free; limits unknown. |
| Haiku route | OpenRouter assumed (owner could not get an Anthropic key without upfront credit). Direct Anthropic is the alternative. |
| Embedding fallback | Only two Google models exist for embeddings, and their vectors are not interchangeable. This ties to the data-model rule "never compare vectors from incompatible models". |
| Not verified | Behavior of every endpoint under real keys. No call to any provider was made while preparing this brief. |

**Sources:** Google AI Studio pricing and models pages; Groq models and rate-limits pages; Anthropic models overview (`claude-haiku-5-5`); OpenRouter model page (`anthropic/claude-haiku-5.5`); third-party free-tier summaries (imisofts.com, horizonlux.com) for Google limits; gemma.ai for the Gemma 4 API IDs.
