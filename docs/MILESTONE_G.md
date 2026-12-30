# Calculator integration verification

Run in a private workspace. Apply the cumulative V1 backend overlay. Initialize shared at F in the backend. Check out the V1 engine as sibling directory arbiter and the V1 codehackademy-projects checkout as sibling directory projects. Preserve original bytes. Use Node 24 and Python 3. Run from the backend root.

## Local checks

```sh
node scripts/sync-shared.mjs --check
node --experimental-strip-types --test tests/*.mjs
node --experimental-strip-types tests/integration/flow.mjs --contract
VERIFY_INTEGRATION=1 bash scripts/test-db.sh
```

Contract mode simulates the session, repository API, OIDC verifier, webhook sender, artifact server and database. The handlers, signed webhook verification, encrypted envelope, ZIP parser, report validation and settlement arguments run locally. Temporary keys are generated in memory. The fixture executes only pinned trusted inputs and a built-in zero case. It supplies equal-weight metadata to the compiled report builder. Never point this probe at student code. Run the full engine and Docker suites independently.

The last command needs PostgreSQL 16 binaries. Set PGBIN if installed elsewhere. Use a non-root user and an absolute temporary directory. Repeat with REAL_PGMQ=1 where the extension is installed. The harness creates and removes a Unix-socket-only cluster, runs migrations, permission tests and races, then uses service_role for the RPCs. It uses the disposable race fixture's simulated certification and disables its cooldown. Never copy fixture setup to a hosted service.

A successful database run must read back these values through new connections. The isolated course has one project with one graded task. The race fixture starts at 75.

| Case | Submission | Current | Live / 200 | Counted and course / 200 |
|---|---:|---:|---:|---:|
| Phase 1 correct | 100 | 100 | 200 | Before deadline |
| Phase 1 lower, settled after deadline | 31.25 | 31.25 | 62.5 | 62.5 |
| Phase 2 workflow failure after start | null | 31.25 | 62.5 | 62.5 |
| Phase 2 earned zero | 0 | 0 | 0 | 62.5 |

Each step also checks history, processed receipts, the effective submission and the student score projection. Replays of the first and current receipt must produce no additional work.

## Staging acceptance

1. Use an isolated deployment with an authorized synthetic student, a second account and a certified calculator task. Confirm the exact pinned project version, configuration and trusted 100% reference receipt. Stop if absent. Never insert a pass manually.
2. Follow the queue, runner and report deployment guides. Confirm the real scheduled workers, protected runner workflows, pinned runtime, OIDC policy, webhook and key configuration. Keep credentials in approved secret stores. Run the full engine tests, Docker sandbox checks, application builds and actual browser flows.
3. Use separate commits in a public synthetic student repository. Submit through the student UI, double-click and refresh. Check one permanent receipt, queued and running transitions, exact submitted commit and one matching GitHub run. Include a lower replacement and an earned zero. Use a controlled post-start failure on staging to verify the previous grade survives. Respect cooldowns and actual phase boundaries.
4. Collect the submission and evaluation IDs from the receipt, SHA from GitHub, runner number, run ID and attempt from Actions, delivery UUID from the webhook and artifact ID and sha256-prefixed ZIP digest from GitHub. Independently calculate expected marks and aggregates. Run the following from a fresh connection with a preconfigured read-only staging service. Supply values privately through shell variables. Use none for an absent counted or course score, and 0 for a recorded zero. For a workflow failure use failure for PASSED and none for RESULT, ARTIFACT and DIGEST.

```sh
PGSERVICE=staging_readonly psql -X -v evaluation="$EVALUATION" -v submission="$SUBMISSION" \
  -v sha="$SHA" -v runner="$RUNNER" -v run_id="$RUN_ID" -v attempt="$ATTEMPT" \
  -v delivery="$DELIVERY" -v artifact="$ARTIFACT" -v digest="$DIGEST" \
  -v passed="$PASSED" -v result="$RESULT" -v current_id="$CURRENT_ID" -v mark="$MARK" \
  -v live="$LIVE" -v counted="$COUNTED" -v course="$COURSE" -f scripts/verify-staging.sql
```

5. Redeliver the earlier completion after a newer grade. Check the original delivery and historical result with the newer current ID and aggregates. Verify the same grade after sign-out and sign-in. Confirm the second student cannot access the submission or feedback. Compare student and staff timelines.
6. Inspect public logs, summaries, caches and artifact listings for disclosures. Expect only the sealed evaluation file on success. Keep evidence private and record only sanitized status, timing and pass/fail results. Any mismatch, missing stage or disclosure blocks release.
