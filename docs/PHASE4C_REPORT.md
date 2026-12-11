# Phase 4, slice C: Projects, Curriculum and Settings

## What was built
- **backend** migration `20261201000100_github_username_requests.sql`: `github_username_requests` with `request_github_username_change`, `cancel_github_username_request` and `decide_github_username_change`. A student asks; an admin or a moderator of the student's course approves or declines; the student is told either way. The new error code `GITHUB_USERNAME_TAKEN` was added to the shared list.
- **shared**: Projects model and view (`toProjectRows`, filters, `countedText`), Curriculum model and view with a course switcher, settings schemas (profile, password, GitHub request), notification text for the GitHub decisions, new nav tabs and icons.
- **student**: `/projects`, `/curriculum`, `/settings`; the course page now uses the shared Curriculum view; the Refresh action can return to the Projects tab.
- **admin**: `/github-requests` for moderators and admins, in both navs.

## Decisions worth knowing
1. **The GitHub username is never editable by the student.** The database already refused direct edits; the only route is a request that a person approves. One open request per student. An approved username is checked for uniqueness (any letter case) again at approval, since someone else may have taken it in between. Submissions already made keep the username they were made with.
2. **No automatic GitHub check yet.** The spec says usernames are verified against GitHub. That needs a network call from an Edge Function (Phase 2 slice B), so for now the approver sees a link to the account and decides. The page says so.
3. **Changing the password asks for the current one**, then signs out the student's other devices. The email address comes from the signed-in profile, never from the form.
4. **Profile saves send exactly four columns** (name, country, city, time zone). A test sends a crafted form with role, status, email and GitHub username and checks none of them are sent; the database refuses them anyway.
5. **Left out on purpose:** email notification preferences (there is no email channel, so a toggle would do nothing) and the theme choice (the design system has no dark colours). Both are listed as gaps rather than shown as controls that do not work.
6. **Counted wording.** A project is "counted" once it has been counted at a stage. Phase 1 projects say they are counted when Phase 1 ends; a project past that without a count says "being counted"; a Phase 3 project with newer work says so and offers Refresh.
7. **Email address stays read-only**, with a note to contact a moderator.

## Verified
Shared 223 tests, backend 19, student 232, admin 99, database 668 assertions (610 earlier plus 58 new). Type check and lint pass in all four; student and admin production builds pass. The vendored shared copy in the backend was re-synced (9 files) because the error code list and a new schema changed.

Found by the tests: an assertion that a moderator's direct profile edit raises an error was wrong (row-level security makes it update nothing, which is the right behaviour), so it now checks the username is unchanged.

## Not verified
- The pages in a browser against a real Supabase project, including the time zone field and the password change against a real auth service (some Supabase projects require recent sign-in to change a password; the action signs in with the current password first, which satisfies that).
- GitHub Actions and the `pg_cron` jobs.

## Known gaps
- Notification preferences, theme, profile photo and email change (see decisions 5 and 7).
- Verifying a username against GitHub.
- A moderator can only reach GitHub requests from the requests page; there is no bell for staff yet, so the `GITHUB_CHANGE_REQUESTED` notice is stored but not shown.
- The Projects tab lists all projects at once; very long courses may want paging.
