# Nodus Forget Worker

Cloudflare Worker that consumes only `forget` jobs from Nodus' durable PostgreSQL job ledger.

## Runtime contract

- Scheduled execution only; there is no public HTTP handler.
- One job is claimed per scheduled invocation.
- The Worker uses the Supabase service-role key only from encrypted Worker secrets.
- Every database transition is performed through the lease-fenced RPCs in migrations 001/002/003.
- Document objects are removed through the Supabase Storage API; the Worker never deletes rows from `storage.objects`.
- Review-pending answers are intentionally left for the owner. They do not block document deletion.
- A lost/expired lease stops the Worker before any subsequent mutation. SQL RPCs independently fence every sensitive transition.

## Deploy

1. Create a Cloudflare Worker named `nodus-forget-worker`.
2. From this directory, set secrets:
   - `wrangler secret put SUPABASE_URL`
   - `wrangler secret put SUPABASE_SERVICE_ROLE_KEY`
3. Deploy with `npx wrangler deploy`.
4. Keep the cron schedule enabled only after the staging end-to-end checks pass.

The service-role key must never be committed or placed in client code. Set `WORKER_LEASE_SECONDS` as a non-secret variable only if the default five-minute lease needs adjustment (allowed range: 60–900 seconds).

## Local unit tests

Run `node --test src/cut.test.mjs`.

These tests cover deterministic citation-span cutting and offset remapping. They do not replace staging tests against Auth, RLS, Storage, or concurrent workers.

## Operational note

This Worker deliberately handles one Forget job per minute tick. Increase throughput only after measured staging tests confirm lease duration, Storage API latency, and database contention. Jobs with more than 100 evaluated redaction tasks fail closed for retry/manual follow-up rather than silently processing an incomplete set.
