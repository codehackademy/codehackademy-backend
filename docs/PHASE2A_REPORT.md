# Phase 2, slice A: scoring core and results

Scope: everything in Phase 2 that needs no external service. Slice B (GitHub App, pgmq, Judge0, the Arbiter worker, Realtime UI) follows.

## What was built
- **shared** `src/scoring`: pure functions for spec 6.1 to 6.5 (raw score, phase, task final, best, project score, counted score at a stage, deadline stage, late-grading recount, cumulative). `src/student`: score and result view models, row mappers, `ProjectScorePanel` and `SubmissionResultView`.
- **backend** migration `20261126000100_submissions_scoring.sql`: tables, status machine trigger, recomputation functions, deadline job, entry points, RLS and grants.
- **student**: project page shows the score panel; new result page; course page shows the cumulative score; Refresh server action.

## Decisions worth knowing
1. **Two implementations, one set of vectors.** The database is the source of truth for stored scores (spec 6.6). `shared/src/scoring` is the reference used for display and tests. Both are checked against the spec 19.2 vectors.
2. **Error contract.** Database functions raise with the API error code as the message and a custom SQLSTATE: `TS400` validation, `TS403` forbidden, `TS404` not found, `TS409` conflict, `TS423` locked, `TS429` rate limited. The Edge Functions map these to HTTP.
3. **Submitting is service-only.** `create_submission` and `complete_arbiter_submission` are callable only by `service_role`. The commit SHA must come from the submit Edge Function after it asks GitHub (spec 7.2.5), never from the browser. There is deliberately no Submit button yet.
4. **Counting rule.** A project joins the cumulative score only after its `phase1_ends_at` has passed and it has been counted. The job counts at most a minute after the deadline.
5. **Task count.** `project_score` divides by the project's *published* tasks. Unpublishing a task changes live scores on the next recount.
6. **Idempotency order.** A non-terminal submission for the task is refused with `TASK_ALREADY_GRADING` even if the commit is the same. Idempotency applies to finished attempts.
7. **Raw results are private.** `submission_test_results` has no student policy; students read through `my_submission_results()`, which applies `show_test_cases` on the server.

## Verified
Shared 90 tests, backend 19, student 84, admin 3, database 279 assertions (165 existing + 114 new). Type check and lint pass in all four. Student and admin production builds pass.

## Not verified
- `pg_cron` scheduling and the Realtime publication block: skipped locally (neither extension is installed). Enable both in Supabase and confirm `select * from cron.job`.
- The new pages in a browser against a real Supabase project.
- GitHub Actions.

## Known gaps
- No UI to start a submission or watch live progress (slice B).
- "Judged by" shows "Arbiter" or "Reviewer"; reviewer names arrive with Phase 3.
- Re-grading after a test-case change and invalidation are not built.
- The admin app has no recount button or per-student score screens yet.
