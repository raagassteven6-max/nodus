# Nodus AI Router — Model-First / Provider-Second Design

**Status:** Revised implementation contract, 2026-12-13  
**Purpose:** Keep model selection independent from provider credentials and account availability. The model is selected first; only then does the router resolve eligible providers and credentials capable of serving it.

## Required routing sequence

1. **Classify the request** into one task class: `conversation`, `qa`, `reasoning`, `document_analysis`, `summarization`, or `extraction`.
2. **Rank models** using task fit, capability, context needs, privacy/data class, cost policy, and current model health. This stage must not choose a provider or API key.
3. **Resolve provider/account** for the highest-ranked model. A model may have one or more provider adapters/credentials. For Gemini, iterate every configured account key for the same model before moving on.
4. **Fallback to the next model** only after all eligible accounts for the current model have failed or are cooling down.
5. Return selected task, model, provider, non-secret account alias, and sanitized fallback trace. Never return or log keys, prompts, or provider response bodies.

Do not add an LLM call just to classify every prompt. Use deterministic signals and server-supplied metadata first. Keep the classifier isolated so a future classifier can improve ranking without changing provider adapters.

## Task classification and ranking

- Conversation: fast, low-latency conversational models.
- Q&A: balanced answer quality and latency.
- Reasoning: prioritize stronger multi-step reasoning models.
- Document analysis: prioritize long-context and evidence-grounded handling.
- Summarization: prioritize coherent compression and long-input handling.
- Extraction: prioritize instruction following and structured output.

The initial deterministic classifier is a baseline, not a claim that keyword heuristics perfectly understand every prompt. Add tests for ambiguous prompts and allow trusted server-side task overrides. Never accept a client-provided data-class or privacy override.

## Provider and credential resolution

### Google Gemini

- API: `https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent`
- Read keys from Cloudflare Worker secrets named `GEMINI_API_KEY_1`, `GEMINI_API_KEY_2`, `GEMINI_API_KEY_3`, and so on.
- Keep `GEMINI_API_KEY` as a backward-compatible legacy binding.
- For a selected Gemini model, try eligible keys in deterministic order. A 429, timeout, or transient server error should cool down that account/model pair and continue to the next account.
- Do not assume two keys have independent quotas if they belong to the same Google Cloud project. Prefer separate projects when the intention is quota isolation.

### Groq

- API: `https://api.groq.com/openai/v1/chat/completions`
- Secret: `GROQ_API_KEY`
- Keep Groq disabled unless `GROQ_ZDR_CONFIRMED=true` has been independently verified by the operator. Do not infer ZDR from account tier or marketing claims.

### OpenRouter / paid emergency route

- API: `https://openrouter.ai/api/v1/chat/completions`
- Secret: `OPENROUTER_API_KEY`
- Eligible only when Worker variable `ALLOW_PAID=true` and trusted server-side `dataClass === "synthetic"`. Private Vault data must never reach this route.
- Cap output tokens and mark successful responses as paid.

## Initial model registry

The model registry is independent of provider keys. Keep task-specific ranks and eligibility metadata in one registry. Initial candidates retained from the prior implementation:

- Google: `gemini-3.8-flash`, `gemini-3.5-flash-lite`
- Groq: `openai/gpt-oss-120b`, `qwen/qwen3.8-27b`, `openai/gpt-oss-20b`, `minimaxai/minimax-m2.7`, `meta-models/muse-spark-open`
- OpenRouter (synthetic-only, paid): `anthropic/claude-haiku-5.5`

Model IDs and availability must be rechecked against the provider console before production changes. A provider outage or missing key must not change task classification or model ranking; it only affects whether that model can be served.

## Health, retries, and observability

- No duplicate attempt of the same model/account within one request.
- On 429, timeout, and transient 5xx, continue to the next account for the same model. Keep a short per-isolate cooldown to avoid repeatedly hammering a known-bad account. A future shared KV/Durable Object health store may replace isolate-local cooldowns.
- Do not blindly retry permanent 4xx errors; move on to the next eligible account/model.
- Keep per-attempt timeout bounded.
- Log provider, model, non-secret account alias, task, latency, and sanitized failure category only. Never log prompts, response bodies, authorization headers, or key material.
- Return a sanitized attempt trace for internal diagnostics. Do not expose raw provider errors to end users.

## Embeddings — separate routing domain

- Models: `gemini-embedding-2`, then `gemini-embedding-001`.
- Gemini keys use the same account pool and account cooldown logic.
- Output dimensionality remains 768 to match the existing Nodus schema.
- Stored chunks use `RETRIEVAL_DOCUMENT`; user queries use `RETRIEVAL_QUERY`.
- Store the embedding model ID with every vector. Vectors produced by different embedding models are not comparable; never mix models in one vector search.
- If every eligible account/model fails, return unavailable and use keyword retrieval. Do not send private text to a different embedding provider as an automatic fallback.

## Acceptance tests

1. Task classification ranks different models for conversation, reasoning, summarization, and extraction.
2. Selected model remains unchanged while the router rotates through Gemini account keys.
3. A 429 on Gemini key 1 causes the same selected model to be attempted with key 2 before another model is selected.
4. Only after all keys for the selected model fail does routing proceed to the next model.
5. Groq is never called unless ZDR is explicitly confirmed.
6. OpenRouter is never called for private Vault data, even when paid fallback is enabled.
7. Embeddings rotate keys while preserving model ID and 768 dimensions.
8. No duplicate model/account attempt, secret leakage, prompt logging, or provider response-body logging.
9. Existing chat, ingestion, retrieval, and keyword-fallback behavior remains compatible.

## Operator setup

Add each Gemini key as a **secret** on the Cloudflare Worker `nodus-ai-api`:

- `GEMINI_API_KEY_1` — first Google AI Studio key
- `GEMINI_API_KEY_2` — second key
- `GEMINI_API_KEY_3` — third key
- Continue numbering for additional keys.

Keep keys from separate Google projects where possible. Do not put these values in GitHub source, `wrangler.toml`, frontend environment variables, Supabase, or chat messages. The Worker reads them only from its runtime secret bindings.
