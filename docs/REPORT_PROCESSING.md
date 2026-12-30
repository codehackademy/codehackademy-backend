# Milestone E · Report processing and current coursework scores

## Release boundary

Use the V1 cumulative backend overlay. Update the private shared repository with E and
advance the shared submodule to that reviewed commit in backend, student and admin checkouts.
No submodule SHA is fabricated in the archive. Keep the coordinated V1 runner workflows, engine and
arbiter-runner/completion webhook. No second public callback accepts scores.

Before enabling, compare the actual migration history, grants, RLS, extensions and schedules
to the snapshot. Back up the database and rehearse on a disposable restore. Pause submissions
and dispatch while coordinating migrations and clients. Do not publish the old frontend as
a current-score UI. Audit existing ALL snapshots and compare historical grades before cutover.

1. Apply 20261227000100_current_coursework.sql followed by 20261227000200_process_reports.sql.
   The first renames task_scores.best_submission_id to current_submission_id, replaces
   live and stage selectors, captures explicit Phase 3 inclusions and revokes client and
   service access to complete_arbiter_submission. The second extends D's private receipt.
   Supabase clients retain their existing RLS-filtered reads and cannot settle reports.
2. Review history with psql -X -f scripts/preview-current-results.sql against the isolated
   copy. It locks scoring tables, compares per-task, project and course changes, and rolls
   back. Its output contains private student IDs and marks. Do not upload it to public CI.
   No one-time history rewrite is in the migrations. Normal recomputation uses complete
   valid history for the affected project immediately. For an approved full backfill,
   repeat during a maintenance window with -v apply_reviewed_history=true and verify the
   diff again. Resolve the cutover policy before enabling any writers on an existing DB.
   Existing ALL rows without a snapshot are listed separately. Old counted_at values
   might be recounts. Their counted totals stay frozen until a student refreshes or an
   administrator restores a verified snapshot on a reviewed copy. Do not guess membership.
3. Deploy process-reports with supabase/config.toml. Use a dedicated Actions-read PAT
   scoped to the ten public runner repositories as ARTIFACT_PAT. Use a separate random
   REPORT_WORKER_SECRET of at least 32 characters and store the same value in Vault as
   arbiter_report_worker_secret. Reuse C's arbiter_project_url. Keep values out of source,
   client bundles, command history and logs. Configure ARBITER_REPORT_KEYS as a JSON
   object indexed by D key_id, with the following shape for each key.

   ```json
   {"release1":{"root":"<same 64 lowercase hex digits as D ARBITER_MAC_ROOT>","private_pem_b64":"<base64 PKCS8 PEM>"}}
   ```

   Use the RSA private key corresponding to D's approved public fingerprint. The private
   key and MAC roots remain in Edge secrets. Give every rotation a new key ID and retain
   old keys through settlement. Restrict access to the project and its Edge deployments.
4. In staging, set REPORTS_ENABLED=true and run scripts/schedule-reports.sql as owner
   with pg_cron, pg_net and Vault enabled. This installs a five-second check for due rows.
   Verify the arbiter-missing-reports job scheduled by the migration when pg_cron exists.
   Without pg_cron, invoke sweep_missing_reports as a trusted operator every five minutes
   and POST /functions/v1/process-reports using the independent worker bearer.
5. Before production, use the B reference gate, verified checkout and a synthetic student.
   Check the full hosted success, failed workflow, missing delivery, expired artifact,
   invalid signature, malformed ZIP, invalid report, duplicate settlement and key rotation.
   Inspect public output and database rows for leakage. Confirm archive layout, digest,
   size, redirect host and Node crypto compatibility in the actual Edge runtime.
   Keep intake off if any check fails. To pause, stop intake and dispatch, drain active
   work and disable REPORTS_ENABLED. Unschedule arbiter-report-worker. Preserve receipts,
   snapshots and keys. Restore a verified backup for schema rollback with writers paused.

## Security and recovery

D authenticates raw webhook bytes and records a unique run receipt. One worker invocation
leases at most three receipts. Each lease lasts two minutes. The handler checks a server
credential, never accepts a submission or mark from its body, and returns only a handled
count. A retried receipt counts as handled, not necessarily completed.

The GitHub list is scoped to the exact runner, run and evaluation-ATTEMPT. Require one
unexpired artifact with matching repository IDs, main branch and workflow commit. Follow
one HTTPS download redirect without credentials. Require a matching SHA-256 digest and
a single root arbiter-result-<evaluation_id>.enc in a bounded ZIP. Only stored or deflated regular files up to
512 KiB are accepted. No files are extracted onto disk. See
https://docs.github.com/en/rest/actions/artifacts for the REST contract.

Verify A1 HMAC before RSA-OAEP and AES-GCM decryption. Compare the complete binding,
schema, assignment, outcome, unique case identities, feedback types, summary, score and
phase calculation. Recompute equal or weighted scoring. Match the reference suite hash for the task.
Only the suite hash, counts, scores, timestamps, status, artifact ID and digest survive
processing. Never log raw exceptions, artifact URLs, reports, case names or diagnostics.

A failed or cancelled run and confirmed artifact expiry end without a grade. Other retrieval
and validation failures retry after one minute, doubling up to an hour. Admin notifications
start on the third failed attempt. Inspect keys and deployment mismatches immediately.
A missing completion triggers an alert after 20 minutes. Redeliver the signed GitHub event
for that exact run. Unverified results expire without a grade after the retention window.
The SQL lease token fences stale workers. A committed result remains final on replay.
A transaction failure leaves the receipt available again after the lease expires.

## Scoring contract for F

Use task_scores.current_submission_id and final_score for current marks. Submission history
and pending attempts are separate. Select only COMPLETED or REVIEWED results with marks,
ordered by queued_at, attempt_no and ID descending. Invalidation falls back to the previous
valid grade. Corrections keep acceptance order. Phase 3 contributions are captured at explicit
refresh. The existing ALL override policy waits for the student's next refresh. The project
denominator still includes ungraded published tasks. Keep course weighting and phase deadlines.
Read project_scores and cumulative_scores for dashboard totals. No browser-grade recomputation.
Use submissions.tests_passed, tests_total and final_score for safe aggregate feedback. Display
the evaluation state and submission error_message for platform failures. Do not join private
receipts or assume a test-case detail row exists for a hosted evaluation.

## Checks

Run node --experimental-strip-types --test tests/*.mjs on Node 22.18+ or 24. Run the shared
tests, check:shared, lint, typecheck, Vitest and deno check supabase/functions/process-reports/index.ts.
Run bash scripts/test-db.sh on disposable PostgreSQL 16 and repeat with REAL_PGMQ=1 on an
extension-enabled test installation. The second race in that script tests two settlements.
Never load test fixtures in a deployed database.
