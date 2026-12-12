# Nodus Forget Worker

Cloudflare Worker that consumes only `forget` jobs from Nodus' durable PostgreSQL job ledger.

## Runtime contract

- Scheduled execution only; there is no public HTTP handler.
- One job is claimed per scheduled invocation.
- The Worker uses the Supabase service-role key only from encrypted Worker secrets.
- Every database transition is performed through the lease-fenced RPCs in migrations 001–005.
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

Run `node --test src/*.test.mjs`.

These tests cover deterministic citation-span cutting and offset remapping. They do not replace staging tests against Auth, RLS, Storage, or concurrent workers.

## Operational note

This Worker deliberately handles one Forget job per scheduled invocation and at most 15 evaluated redaction tasks in that invocation. A document may have up to 100 evaluated pending tasks; larger workloads fail closed before redaction. When more than 15 remain, the Worker records a retryable batch continuation with no exponential delay, releases its lease, and resumes on the next scheduled invocation. Storage deletion and finalization are deferred until every pending task is complete. The 15-task slice keeps the Worker within Cloudflare's 50-external-subrequest Free-plan limit with room for the surrounding lease, evaluation, checkpoint, and finalization calls. Increase the slice only after measured staging tests confirm the deployed account's subrequest budget, lease duration, Storage API latency, and database contention.
