# Nodus AI router

The provider fallback implementation lives in `ai-router.mjs` and is deliberately separated from the Forget worker. It exports `chat(env, input, options)` and `embed(env, text, options)`; it has no third-party dependencies and uses the Worker runtime's `fetch`.

## Provider policy

- Chat: Google first; Groq second only when `GROQ_ZDR_CONFIRMED=true` records independently verified account-level Zero Data Retention; OpenRouter-hosted `anthropic/claude-haiku-5.5` is synthetic-data-only and additionally requires `ALLOW_PAID=true`.
- Embeddings: Google `gemini-embedding-2`, then `gemini-embedding-001`; fixed 768 dimensions. No paid fallback.
- Each configured model is attempted at most once per call. HTTP failures, malformed/empty/blocked responses and timeouts advance to the next model.
- The returned embedding includes its exact model ID. Do not compare vectors from different model IDs in the same retrieval operation.
- If both embedding models fail, `embed` returns `{ unavailable: true, skipped }`; the caller must use keyword retrieval.
- Logs contain only provider, model and a short failure reason. Prompts, response bodies and keys are never logged.

## Required Cloudflare Worker secrets

Set these as encrypted Worker secrets, never as plain-text variables or repository files:

- `GEMINI_API_KEY`
- `GROQ_API_KEY`
- `OPENROUTER_API_KEY`

Set `ALLOW_PAID` as a non-secret Worker variable, defaulting to `false`. The paid model is unreachable unless it is exactly the string `true`. OpenRouter calls are capped at 768 output tokens.

The existing deployed `nodus-forget-worker` currently has only its Supabase service key secret and is a scheduled Forget-only worker. Do not add AI credentials to it or change its cron behavior. The router must be wired into a separate authenticated Nodus API/ingestion Worker (or a separately reviewed HTTP entrypoint) before it can serve product traffic.

## Tests

Run:

```sh
node --test model_route/ai-router.test.mjs
```

The mocked-fetch suite checks 429 fallback, Google-to-Groq fallback, paid gating, embedding model identity/dimensions, no paid embedding route, blocked response fallback, and timeout bounds. These are deterministic unit tests, not live provider-key tests.

## Model lifecycle note

The implementation omits IDs in the supplied prompt that had already retired by 2026-12-13: Google `gemini-3.6-flash` and `gemini-2.5-flash-lite`, and Groq `llama-3.3-70b-versatile` and `llama-3.1-8b-instant`. The current stable Google `gemini-3.5-flash` is used as the fallback after `gemini-3.8-flash`. Review provider model lifecycle pages before future deployment changes.
