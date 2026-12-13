# Nodus AI router

The provider fallback implementation lives in ai-router.mjs and is deliberately separate from the Forget Worker. It exports chat(env, input, options), embed(env, text, options) and embedBatch(env, texts, options). It uses the Worker runtime fetch API and has no third-party runtime dependencies.

## Provider policy

- Chat: Google first; Groq second only when GROQ_ZDR_CONFIRMED=true records independently verified account-level Zero Data Retention; OpenRouter-hosted anthropic/claude-haiku-5.5 is synthetic-data-only and additionally requires ALLOW_PAID=true.
- Default Google chat chain: gemini-3.8-flash, then gemini-3.5-flash-lite.
- Embeddings: Google gemini-embedding-2, then gemini-embedding-001; fixed 768 dimensions. No paid embedding fallback.
- Stored document chunks use RETRIEVAL_DOCUMENT. User-query vectors use RETRIEVAL_QUERY.
- Ingestion uses batchEmbedContents in bounded groups of 32; interactive retrieval uses embedContent.
- Each configured model is attempted at most once per call. HTTP failures, malformed/empty/blocked responses and timeouts advance to the next model.
- Returned vectors include their exact model ID. Do not compare vectors from different model IDs in the same retrieval operation.
- If both embedding models fail, embed/embedBatch return unavailable and the caller must use keyword retrieval.
- Logs contain only provider, model and a short failure reason. Prompts, response bodies and keys are never logged.

## Dedicated AI/API Worker configuration

The router must run only inside the separate authenticated Nodus AI/API Worker. Never add AI/provider credentials to nodus-forget-worker.

Required runtime bindings for the dedicated Worker:
- SUPABASE_URL
- SUPABASE_ANON_KEY (project publishable key)
- SUPABASE_SERVICE_ROLE_KEY
- GEMINI_API_KEY

Optional credentials must remain absent until their gates are met:
- GROQ_API_KEY: do not provision or enable until account-level ZDR is confirmed.
- OPENROUTER_API_KEY: do not provision or enable for private data; synthetic-only if explicitly approved.
- GROQ_ZDR_CONFIRMED defaults false; ALLOW_PAID defaults false.

The deployment workflow pins the Nodus-Staging URL and its public publishable key. It requires the Cloudflare API token, Supabase service-role key and Gemini API key from the nodus-staging GitHub Actions environment. The Worker is not considered deployed until Wrangler reports success and a live endpoint is tested.

## Tests

Run: node --test model_route/ai-router.test.mjs

The mocked-fetch suite checks provider fallback, paid gating, Google-only embeddings, exact model identity/dimensions, batch embedding response validation, retrieval task types and timeout bounds. These are deterministic unit tests, not live provider-key tests.

## Model lifecycle note

The default chain omits retired or unsuitable IDs: Google gemini-3.6-flash and legacy Gemini 2.5 IDs are not in the default chain; unstable Gemma 4 IDs are excluded. Groq llama-3.3-70b-versatile and llama-3.1-8b-instant were shut down, and qwen/qwen3.6-27b was replaced by qwen/qwen3.8-27b. Check provider lifecycle pages before changing defaults.
