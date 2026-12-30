# Milestone D deployment and handoff

Keep submissions, dispatch and all runner switches off in production. The D boundary is a
durable signed completion receipt. Started evaluations still need E to finish. Use synthetic
assignments and an isolated staging database. Preserve the B reference-pass publication gate.

## Configure staging

1. Apply the B and C changes, then 20261226000300_runner_execution.sql. Run the disposable
   database tests with PostgreSQL 16 and again with REAL_PGMQ=1 and PGMQ installed. Run
   node --experimental-strip-types --test tests/runner.mjs and deno check supabase/functions/arbiter-runner/index.ts.
2. Use the V1 engine overlay on the original snapshot. Follow HOSTED.md for build and Docker checks.
   Pin the verified private commit to ARBITER_ENGINE_SHA on each public runner. Keep the
   ten identical V1 workflows on protected main. Protect settings, require review of workflow
   changes, restrict writers and disable debug logging. A compromised trusted job can
   access private material. V1 mounts tests and student code in one restricted container.
3. Use separate read-only private repository PATs ARBITER_PAT and PROJECT_PAT on the trusted
   runner. Keep DISPATCH_PAT in the backend. Set DISPATCH_ACTOR_ID to its user ID. Set
   ARBITER_POLICY.image in Supabase to comma-separated approved image pins without spaces. Set REPORT_PUBLIC_KEY_B64 to single-line
   base64 of a public RSA SPKI PEM of at least 3072 bits. Keep the private key backend-only.
   Compute key_fingerprint with openssl pkey -pubin -in public.pem -outform DER | openssl dgst -sha256.
4. Provision Edge secrets ARBITER_CLAIMS_ENABLED=false, ARBITER_MAC_ROOT (32 random bytes
   as 64 lowercase hex digits), ARBITER_WEBHOOK_SECRET (independent random high-entropy
   string, at least 32 characters) and ARBITER_POLICY (JSON). Replace all placeholders
   below. Add one record for each approved runner through -10. IDs are decimal strings.
   Use the numeric workflow ID of evaluate.yml and the exact runner main commit, not the
   workflow file blob. Every omitted runner is denied. Keep dispatch off until all ten match.

```json
{
  "owner_id": "<codehackademy-id>",
  "actor_id": "<dispatch-user-id>",
  "engine_sha": "<40-lowercase-hex>",
  "image": "node:22-bookworm-slim@sha256:<64-lowercase-hex>",
  "key_id": "release1",
  "key_fingerprint": "<64-lowercase-hex>",
  "runners": {
    "codehackademy/arbiter-runner-1": {"id":"<repo-id>","workflow_id":"<workflow-id>","sha":"<main-commit>"}
  }
}
```

5. Deploy arbiter-runner with the supplied config. External routes perform their own authentication.
   Use https://PROJECT.supabase.co/functions/v1/arbiter-runner as ARBITER_RUNNER_API
   (runner secret, no trailing slash). Add a repository webhook on each runner for Workflow
   runs, JSON, TLS verification on, same base plus /completion. Configure its secret only
   in GitHub webhook settings and the Edge secret store. Check signed ping delivery.
6. In staging enable claims, then the ten ARBITER_ENABLED switches, then the C worker and
   synthetic submissions. Verify repository IDs, OIDC claims, private checkout, start,
   sealed upload, completion receipt and redelivery. Inspect public logs and downloads for
   leakage. No student source, raw streams, private tests, tokens, plaintext reports or
   credentials should appear. Public metadata, timing and ciphertext length are observable.
   Stop new dispatches before changing pins or keys. Drain jobs before disabling claims,
   which also blocks starts. Completion intake stays active.

## Protocol

- POST /claim accepts the eight fields in Arbiter src/actions/contract.ts. Verify GitHub RS256,
  audience codehackademy-arbiter and deployment identity before calling the service-only RPC.
  Lock the evaluation, bind its assignment and exact revisions and invalidate the dispatch
  lease. A second claim, including a workflow rerun, is rejected. The five-minute claim
  window follows C dispatch state. Only hashes of the token ID and start proof are stored.
- POST /start accepts the same fields and a one-use bearer proof within four minutes.
  The controller sends it after checkout and configuration validation. The transaction sets
  submission FETCHING then TESTING and evaluation running. Never retry by running locally.
- POST /completion verifies the raw bytes with HMAC-SHA256 before parsing. It ignores
  requested and in_progress events. Match completed deliveries to the bound run, attempt,
  workflow and SHA. A setup failure after claim uses the C system-error path. Unclaimed
  jobs are handled by the C sweep. Redeliver a missing signed webhook from GitHub after
  investigating failures. Monitor started jobs without receipts past the 15-minute job
  limit and pending receipts approaching seven days. Never manufacture a score.
- E should retrieve evaluation-<attempt> from that exact run using backend credentials,
  authenticate arbiter-result-<evaluation_id>.enc as specified in private HOSTED.md and recompute reportKey
  from the stored binding and matching root. Retain prior keys by key_id for pending work.
  Validate all identities and results before transactional finalization. Until then, pending
  receipts have null processed_at, and started evaluations remain running even on failure.
