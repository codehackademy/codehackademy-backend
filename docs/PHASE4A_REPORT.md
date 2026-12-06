# Phase 4, slice A: student dashboard and notifications

Scope: the real dashboard (spec 13.1) and the notification system (spec 16.1) in the student app. The calendar with its iCal feed, the Projects and Curriculum tabs, settings and class links are later slices.

## What was built
- **backend** migration `20261128000100_dashboard_notifications.sql`:
  - `notifications.dedupe_key` with a unique index, so a job that runs every few minutes never notifies twice. `notify()` gained an optional key and now adds the course and project to any payload that names a submission, so every notice can link to its page.
  - `run_notification_jobs()` (every 5 minutes): new project unlocked; Phase 1 deadline within 3 hours and Phase 2 within 24 hours (only students with an unfinished task); peer review still pending after 24 hours; calendar events about to start.
  - Triggers on `calendar_events`: notice when an event is added, and when something students see changes.
  - `run_deadline_counting()` re-created to tell a student when a deadline changes their cumulative score.
  - `my_dashboard(p_include_all)`: one call returning the caller's courses, cumulative scores, counted projects and unlocked projects with phase, tasks done of total and scores.
- **shared**: dashboard model and rules (today, phase sections, countdowns), notification text and links, `CourseDashboard`, `StudentCard`, `Countdown`, `NotificationBell`, `NotificationList`, and a `headerSlot` on `AppShell`.
- **student**: the dashboard, `/notifications`, mark-read actions, and the bell in the layout.

## Decisions worth knowing
1. **`my_dashboard` uses `auth.uid()`**, never an id from the browser. A dropped student gets no courses; a moderator gets none; a suspended student still reads their dashboard.
2. **"Today" is the student's own day.** A project counts as today's when it unlocked on the student's calendar date in their time zone, not UTC's. Saturday is judged in their zone too.
3. **No Phase 2 nagging during Phase 1.** The Phase 2 reminder is only sent once Phase 1 has ended, otherwise a short Phase 1 would trigger both at once.
4. **Reminder windows are "within the next N hours"**, de-duplicated by key, so a missed run still catches the notice, and a late deploy does not flood old projects (unlock notices only cover the last 6 hours).
5. **Notices are written for every active enrolment**, including suspended students.
6. **The countdown starts from the server's clock** and ticks from the browser's clock relative to it, so a wrong device clock cannot show a wrong deadline. It ticks every second in the last hour and every 30 seconds otherwise, and is not announced on every tick.
7. **Settings.** Three were added (`notify_phase1_hours`, `notify_phase2_hours`, `peer_review_pending_hours`), seeded without an audit row like the originals. `event_reminder_minutes` already existed. The existing RLS test that counts readable settings now expects 11, not 8.
8. **Event notices carry a per-event key**, so editing an event twice notifies twice, but the 1 hour reminder is sent once.

## Verified
Shared 138 tests, backend 19, student 146, admin 45, database 512 assertions (441 earlier plus 71 new). Type check and lint pass in all four; student and admin production builds pass. The new tests found and fixed two real issues: peer-reminder notices skipped the link enrichment (so they would not have been clickable), and a drafted test had passed for the wrong reason.

## Not verified
- `pg_cron` (the 5-minute notification job): the schedule is in the migration but was skipped locally.
- The new pages in a browser against a real Supabase project; the live countdown ticking; the bell on mobile.
- GitHub Actions.

## Known gaps
- **No email.** Spec 16.1 lists email as a channel, with per-type mute. That needs an email provider and an Edge Function; only in-app notices exist.
- The bell updates when a page loads, not live (Realtime subscription is a later improvement).
- Only the latest 50 notifications are listed; there is no pagination or filter yet.
- Event notices have no page to link to until the calendar exists.
- Moderators and admins have no bell or list in the admin app; their `PENDING_QUEUE_ITEM` notices are stored but not shown.
- The "Wins" badge and the Saturday Challenge card need Phase 6.
