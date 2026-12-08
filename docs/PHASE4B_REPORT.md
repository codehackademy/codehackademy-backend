# Phase 4, slice B: calendar, iCal feed and class links

Also in this change: the review link fix (see "Review link" below).

## What was built
- **backend** migrations `20261129000100_review_link_retrievable.sql` and `20261130000100_calendar_class_links.sql`:
  - `class_links` with `add_class_link`, `update_class_link`, `remove_class_link`: moderators of the course and admins; https only; a task must belong to the project; each change is audited. Students of the course read them.
  - `calendar_items` / `my_calendar(from, to)`: one student's unlocks, Phase 1 and Phase 2 deadlines, class links that have a time, events and holidays, scoped by cohort and course, each shown once.
  - `calendar_feeds` with `my_calendar_feed_token`, `reset_calendar_feed_token` and `calendar_feed(token)`, which can be called without signing in.
- **shared**: calendar model (month and week grids in the student's time zone, course filter, URL helpers), an RFC 5545 builder, `CalendarView`, `CalendarFeedPanel`, `ClassLinksList`, `ReviewLinkPanel`, and a Calendar nav item.
- **student**: `/calendar`, the public feed at `/calendar/feed/<token>.ics`, class links on the project page, and the always-visible review link.
- **admin**: `/class-links` for moderators and admins, in both navs.

## Review link
The link now shows whenever the submission is opened while it waits for a review. This replaces the "shown once, hash only" rule of spec 9.2 on the owner's instruction. The token is stored in a column no browser role can select and is returned only to the author by `my_review_link()`. Asking to create a link again returns the same one. Anything created before this change is replaced on the author's next request. The trade-off (tokens are visible to someone with direct database access or a backup) is described in the migration and in PHASE3A_REPORT.md.

## Decisions worth knowing
1. **The feed address is a bearer secret.** Whoever has it reads that student's schedule: unlocks, deadlines, events, holidays and class session links (which include meeting URLs). It carries no scores, names or emails. Students can replace it at any time, which kills the old address at once. Like the review link, it is stored readable (the student needs to copy it again) in a table no browser role can read.
2. **The feed endpoint uses the anon key only**, through a database function that returns nothing for a wrong or old token. All failures answer the same plain 404, so the endpoint reveals nothing about which tokens exist.
3. **Window.** The page asks for what is visible; the feed returns 60 days back to 400 days ahead. Any call is capped at 800 days.
4. **Class links without a time** appear on the project page only; with a time they also appear in the calendar. Class links belong to one cohort course, so a link added for cohort A is never seen by cohort B.
5. **Events and holidays** follow the Phase 1 scoping: global, cohort-wide or one course. A student in two courses of one cohort sees a cohort-wide event once.
6. **Dates are validated strictly.** The shared `zonedLocalToUtc` accepts impossible values and rolls them over (month 13 becomes next year, 30 February becomes 2 March, 25:00 becomes 01:00 next day). The class link form converts the result back and refuses anything that does not read as typed, which also refuses a local time that does not exist when clocks jump forward.
7. **Unlocks and deadlines are 15 minute items** in iCal (they are moments); a class session with only a start time is one hour.
8. **Week starts on Monday** (cohorts run Monday to Friday). It is a parameter in the grid code if a Sunday start is wanted.

## Verified
Shared 195 tests, backend 19, student 204, admin 88, database 610 assertions (512 before this work; the review link change added 17 net, and the calendar file 81). Two earlier assertions that stated the old once-only behaviour were deliberately replaced with ones for the new behaviour; no other existing assertion was touched. Type check and lint pass in all four; student and admin production builds pass.

Problems found and fixed on the way: admins could not read class links (the course helper does not include admins); a `"use server"` file cannot export a synchronous function (the build refused it); a date helper silently rolled impossible dates over; and several tests were wrong rather than the code (a regex escaped twice, an assertion that queried a table as an anonymous user, an injection test that counted substrings instead of lines).

## Not verified
- The feed in a real Google, Apple or Outlook calendar. The text follows RFC 5545 and is tested, but no calendar app has read it.
- The pages in a browser against a real Supabase project, including the responsive grid and agenda.
- `pg_cron` jobs and GitHub Actions.

## Findings outside this slice
- `content-actions.ts` in the admin app uses the same lenient `zonedLocalToUtc` for project schedule dates and calendar event times, so a crafted request could store a rolled-over date. Low severity (admin only). Fixing the shared helper to be strict is the clean answer, but it changes behaviour for existing screens, so it is left for your decision.
- `can_access_cohort_course` counts a student's enrolment whatever its status, so a dropped student can still read a course's class links. Consistent with other Phase 1 reads; worth tightening everywhere at once.

## Known gaps
- **No rate limiting** on the public feed endpoint (spec 17 asks for API limits). A per-IP limit belongs at the platform edge; the database function is cheap, but it is open to guessing attempts. 256-bit tokens make guessing impractical.
- Moderators cannot add calendar events yet; events and holidays are admin-managed.
- No day view and no print stylesheet.
- Saturday Challenge windows arrive with Phase 6.
