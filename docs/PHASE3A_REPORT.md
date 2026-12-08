# Phase 3, slice A: human judging core

Scope: peer review, moderator review, overrides, invalidation, suspension and notification records. Everything that needs GitHub fetching (the code snapshot reviewers read) waits for Phase 2 slice B; class links and the calendar wait for Phase 4.

## What was built
- **backend** migration `20261127000100_human_judging.sql`: `review_links`, `reviews`, `review_scores`, `grade_overrides`, `reviewer_reliability`, `notifications`; claim and sampling columns on `submissions`; the functions below; RLS and grants. It also re-creates `create_submission` (a replaced peer submission is cancelled and its link revoked) and `complete_arbiter_submission` (late grading moved into a shared helper), with all slice A tests still passing.
- **shared**: `RubricReviewForm` and `PeerReviewForm`, `ReviewLinkCreator`, `JudgementPanel`, judgement model and mapper, human-judged result view, new row types.
- **student**: `/review/[token]` and `/review/thanks`, review-link creation on the result page, feedback and "Adjusted by a moderator" on results, sign-in `next` handling.
- **admin**: `/reviews` (queue with filters) and `/reviews/[submissionId]` (claim, rubric review, spot check, override, invalidate, suspend or reinstate).

## Database functions
| Function | Who | Does |
|---|---|---|
| `create_review_link` | author | one link per submission; token returned once |
| `open_review_link`, `submit_peer_review` | peer | same access check for both; first review is final |
| `claim_submission`, `release_claim`, `release_expired_claims` | staff, cron | 15 minute soft lock |
| `submit_moderator_review` | staff | sets the score, applies late grading |
| `submit_spot_check` | staff | rates a sampled peer review, never changes the grade |
| `override_grade`, `invalidate_submission` | staff | audited; student notified |
| `set_student_suspension` | staff | scoped to the moderator's courses |
| `my_submission_review` | student, staff | who judged, scores, comment, override with reason |

Error codes follow the existing convention (`TS400` to `TS429`) plus `TS410` for `REVIEW_LINK_CLOSED`.

## Decisions worth knowing
1. **"Staff" means an admin or a moderator assigned to the submission's cohort course.** A moderator of another cohort gets `NOT_FOUND` (404), never 403, so nothing confirms that a submission exists.
2. **The review link is shown on every visit (changed after this report was first written).** Spec 9.2 said the link is shown once and only its SHA-256 is stored. On the owner's instruction the token is now kept in `review_links.token`, a column no browser role can select, and `my_review_link()` returns it to the author of the submission and nobody else. It is still one link per submission, still closed when the review is submitted or the submission is cancelled or invalidated, and `create_review_link` now returns the existing link if asked again. Trade-off: a database backup or direct database access can see tokens. A token only lets a same-cohort student other than the author review one submission once. The SHA-256 is kept for lookup. A link created before this change cannot be recovered, so the author's next request replaces it (the old URL stops working).
3. **Corrections and the counted score.** An override or invalidation of a Phase 1 or 2 submission re-counts a project already counted at PHASE1 or PHASE2. A project counted at ALL is left for the student's own Refresh, so Phase 3 work is never pulled in by a correction (spec 6.5.4).
4. **Peer-judged late grading.** A peer review is dated when it is submitted, so it never triggers the late-grading rule. Overrides and invalidations still re-count (decision 3).
5. **Invalidation is refused while a worker owns the submission** (FETCHING, TESTING, ANALYZING): `CONFLICT`. It is allowed for queued, waiting and finished work.
6. **Moderator comments have no minimum** (the spec gives none); peers need 20 characters.
7. **Moderator-task resubmission while waiting** still returns `TASK_ALREADY_GRADING`. The spec only describes replacing unreviewed *peer* submissions.
8. **Notifications are written, not yet shown.** Seven types: `PEER_REVIEW_RECEIVED`, `PENDING_QUEUE_ITEM`, `GRADING_FINISHED`, `GRADE_OVERRIDDEN`, `SUBMISSION_INVALIDATED`, `SUSPENDED`, `REINSTATED`. `SUBMISSION_INVALIDATED` is not listed in spec 16.1; it is there so a student is never left unaware.
9. **A new setting**, `spot_check_rate` (default 0.1), was seeded without an audit row, like the original defaults. The existing RLS test that counts readable settings now expects 8, not 7.

## Verified
Shared 110 tests, backend 19, student 136, admin 45, database 441 assertions (279 earlier plus 162 new). Type check and lint pass in all four; student and admin production builds pass.

## Not verified
- `pg_cron` (claim release) and the Realtime publication block: skipped locally.
- The new pages in a browser against a real Supabase project, and the PostgREST embeds the admin queue uses (`profiles!submissions_student_id_fkey`). The foreign-key names are pinned by a DB test, but the queries themselves have not run against PostgREST.
- Slider interaction (no browser DOM is available in the test setup); the Submit gate is unit tested as a pure function.
- GitHub Actions.

## Known gaps
- Reviewers read the code on GitHub; the in-app snapshot arrives with slice B.
- No class links, bell or notification list, reliability screen, re-queue, re-grade or cooldown reset.
- Per-criterion comments are stored but the forms do not collect them.
- Suspension lives on the review screen; a moderator cannot yet reach a student who has no submissions.
