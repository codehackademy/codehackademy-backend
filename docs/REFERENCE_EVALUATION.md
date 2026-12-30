# Trusted reference evaluations

## Install in staging

Use the coordinated V1 overlays on clean original snapshots. Do not apply the old calculator bridge.

1. Review and commit the engine and private projects changes independently. The task reference/ directory mirrors the submitted repository layout. Its source is the same private commit as the tests.
2. With the existing dispatch worker paused, drain pending runs and confirm that no earlier claims are outstanding. Set ARBITER_ENGINE_SHA on all ten runners and ARBITER_POLICY.engine_sha on the backend to the same full reviewed Arbiter commit. Update all ten runner workflow hashes in the policy and retain the OIDC checks, PAT scopes, report keys, signed webhook and pinned image from RUNNER_EXECUTION.md. No new secret is needed.
3. Apply supabase/migrations/20261228000100_reference_evaluation.sql after the report migration, then 20261230000100_project_driven_arbiter.sql before creating any receipts. Confirm the existing dispatch, webhook, report processing and recovery jobs are enabled as documented in SUBMISSION_QUEUE.md, RUNNER_EXECUTION.md and REPORT_PROCESSING.md. Resume dispatch. Deploy the admin changes last.
4. Using an active administrator, save a draft ARBITER task linked to calculator 1.0.0, task-0, FUNCTION, NODE and the single entry file isEven.js. Open Task settings, select Run reference solution and use Refresh status until the result arrives. A verified pass removes the reference blocker. Publish remains a separate action subject to all existing checks. No unsupported adapter can receive a pass.
5. Check the audit query below against independently recorded IDs before continuing Milestone G. Test a lower score with a deliberately incorrect reference only in an isolated test environment. Verify that a config edit invalidates an in-flight result, a duplicate click produces one job, replay cannot change the outcome, and no submission or student score appears. Inspect public logs and artifact listings privately for leaks.

## Trust and failure handling

The administrator provides only a task ID, expected configuration ID and enqueue flag. The database checks the active admin, resolves the saved draft, locks it for queueing and allows one active job per configuration. The reference evaluation row has a null submission_id and records the initiating admin. The existing two-field dispatch schema carries the same job UUID in both fields. The worker cannot select the source from the dispatch payload. Only a server-issued reference binding selects the task reference directory. No repository URL, file path, reference answer or test case appears in the dispatch.

The engine checks its revision against the claim, reads the pinned private tests, and uses the same Docker adapter, collector, score calculation and encrypted artifact as student work. Phase 1 gives the unpenalized score. A successful workflow alone cannot certify a task. The existing report processor verifies the artifact, authenticated envelope, full binding, individual results and score. Only its protected settlement RPC can record a pass through the application. As with student grading, the service-role worker and database owners are trusted. Keep those credentials off runners and out of the browser.

Settlement locks the evaluation and receipt, validates the active lease and rechecks the saved task, immutable version, folder, configuration, run and attempt. Every case must pass and the score must be 100%. The receipt includes a hash of case identities, adapter and scoring policy for subsequent submissions. The result, completion and pass commit together. A partial result fails without a pass. A missing artifact follows the existing retry and expiry schedule. Wait for terminal failure before retrying the same configuration. Inspect evaluations.last_error privately for operational failures. No reference result triggers student scoring. Existing receipts remain historical evidence. Rotating the engine alone does not invalidate past certifications for unchanged task configurations.

For recovery, hide the admin control and pause new dispatches before changing pins. Reconcile pending work, preserve receipts, and apply a reviewed forward fix. Never populate the pass table manually.

## Private verification

From the backend root, use the private sibling layout in MILESTONE_G.md with the updated Arbiter checkout.

```sh
node --experimental-strip-types --test tests/*.mjs
node --experimental-strip-types tests/integration/flow.mjs --contract
VERIFY_INTEGRATION=1 bash scripts/test-db.sh
REAL_PGMQ=1 VERIFY_INTEGRATION=1 bash scripts/test-db.sh
```

The contract test uses simulated external services and database calls. The two database commands require PostgreSQL 16, and the last also requires PGMQ. The test suite includes tests/db/98_reference.test.sql. The optional integration continuation creates a separate draft, queues the reference, checks persisted certification and publishes only in the disposable cluster. Run the complete Arbiter test suite with locked dependencies and Docker, then build the admin application with shared initialized.

For a live staging pass, use psql -X with a private read-only connection. Set task, config, evaluation, engine, projects, runner (full repository name), run, attempt, delivery and digest (including sha256 prefix) from the independent staging evidence. Expect true before publishing. The query returns no test or report contents.

```sql
begin read only;
select exists (
  select 1 from public.github_reference_passes g
  join public.tasks t on t.id=g.task_id and t.github_config_id=g.config_id
    and t.github_version_id=g.version_id and t.github_task_folder=g.task_folder
  join public.github_project_versions v on v.id=g.version_id
  join public.evaluations e on e.id=g.evaluation_id and e.reference_task_id=t.id
    and e.config_id=g.config_id and e.version_id=v.id and e.task_folder=g.task_folder
  join public.arbiter_runs r on r.evaluation_id=e.id
  join public.arbiter_completions c on c.evaluation_id=e.id
  where t.id=:'task'::uuid and g.config_id=:'config'::uuid and g.score=100
    and e.id=:'evaluation'::uuid and e.state='completed' and e.submission_id is null
    and r.binding->>'purpose'='reference' and r.binding->>'engine_sha'=:'engine'
    and r.binding->>'commit_sha'=:'projects' and v.revision=:'projects'
    and r.binding->>'projects_sha'=v.revision and r.binding->>'runner'=:'runner'
    and r.run_id=:'run' and r.attempt=:'attempt' and r.started_at is not null
    and c.delivery_id=:'delivery'::uuid and c.conclusion='success'
    and c.processed_at is not null and c.artifact_digest=:'digest'
    and not exists(select 1 from public.submissions where task_id=t.id)
) as verified;
rollback;
```
