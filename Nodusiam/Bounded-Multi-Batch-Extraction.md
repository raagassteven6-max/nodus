# Bounded RIL multi-batch extraction

Explicit user-triggered Phase C only; upload, indexing, chat and background jobs do not trigger it.

Limits: five selected ready documents in one scope; 360 original chunks; 576,000 source characters; 12 provider calls; <=30 original chunks and <=48,000 characters per call; <=30,000 characters per response; <=360,000 aggregate output; aggregate SQL caps 20 entities, 30 claims, 20 relationships, 20 unresolved items and 150 evidence rows.

The request fingerprint includes an ordered manifest of original chunk IDs, document IDs and SHA-256 content digests, plus scope, selected documents and prompt version. Every batch is validated against its original chunks. Duplicate keys and normalized entity-name collisions fail closed; no identity is merged. Evidence retains exact original chunk IDs and verbatim excerpts.

The same claim token is renewed between model calls. The service-role-only RPC rejects stale tokens and expired leases. Provider failures, invalid batches and budget breaches occur before persistence. After all batches validate, the existing transactional persistence RPC is called exactly once.

The existing private-data model router is reused; paid fallback remains ineligible and Groq requires the configured ZDR gate. More batches consume more account-specific free quota. No provider, secret or paid dependency is added. Isolated PostgreSQL 16 + pgvector CI checks renewal, stale-token rejection, expiry rejection and authenticated-role denial. No live migration or deployment is included.
