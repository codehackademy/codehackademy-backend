# Specification v1.4 → implementation checklist

Status: ✅ done and verified in this session · 🟡 partly done / needs external setup · ⬜ later phase.
Verification legend: **DB** = Postgres 16 RLS tests, **UT** = unit tests, **E2E** = browser run against a fake Supabase (not the real one).

## Phase 0 — Foundations (this release)
| Requirement | Repo | Status |
|---|---|---|
| Five-repository structure, shared repo as submodule | all | ✅ local repos + submodules; 🟡 remote URLs to be created |
| pnpm, TypeScript, ESLint, CI workflows | all | ✅ (CI files written; not run on GitHub) |
| Supabase migrations, RLS on every table | backend | ✅ DB (55 assertions) |
| Exactly three roles, one per user; role from DB not metadata | backend/apps | ✅ DB, E2E |
| Courses and cohorts independent; cohort↔course with own start date | backend | ✅ DB |
| Moderator limited to assigned cohort courses (vector 21) | backend | ✅ DB |
| Students see only their own data | backend | ✅ DB |
| Append-only audit log; audited admin actions | backend | ✅ DB |
| Platform settings seeded with spec defaults | backend | ✅ DB (admin settings UI ⬜) |
| Invite users (Edge Function, admin only, rollback on failure) | backend + admin | ✅ UT; 🟡 not run against live Supabase |
| Student onboarding: location, IANA time zone, consent, GitHub verified via API | backend + student | ✅ UT, E2E (form); 🟡 live GitHub/Supabase untested |
| Time zones: stored UTC, shown in the viewer's zone (vector 24) | shared | ✅ UT, E2E |
| Separate sessions per app, HttpOnly host-only cookies, sign-up disabled | apps/config | ✅ configured; 🟡 verify on real domains |
| Password reset and invite links (token-hash flow) | apps/backend | 🟡 implemented; needs real email run |
| Admin: create cohort, add course, enrol via invite, assign moderators, users, interest list, audit log | admin | ✅ E2E (rendering, routing, validation); 🟡 writes untested against real DB |
| Public website transformed; interest form with real backend, honest states | public | ✅ UT; 🟡 needs Supabase env |
| Staff 2FA (optional TOTP) | apps | 🟡 enabled in config; enrolment UI ⬜ (Phase 7) |
| Real rate limiting on public form | public | 🟡 per-instance limiter; shared limiter ⬜ (Phase 7) |
| CSV student import | admin | ⬜ not yet built (carried over) |

## Phase 1 — Content and calendar
| Requirement | Repo | Status |
|---|---|---|
| Projects, tasks, test cases, rubric criteria, reference solutions (private) | backend | ✅ DB |
| `nextProjectDay` implemented once (Mon–Fri, global and cohort holidays) | backend (SQL) | ✅ DB, vectors 17–19 |
| Per-course scheduling inside a cohort; independent courses (vector 20) | backend | ✅ DB |
| Phase 1/2 deadlines from plain hours; phases run through weekends | backend | ✅ DB |
| Hand-edited dates are locked and survive rescheduling | backend + admin | ✅ DB, E2E |
| Add holiday with "shift later projects" (cohort or global) | backend + admin | ✅ DB, E2E (rendering/validation) |
| Cohort cloning: copies courses + phase settings; NOT students, moderators, class links, events | backend + admin | ✅ DB |
| Publish checks for task, project, course, cohort; direct status writes refused | backend + admin | ✅ DB |
| ARBITER task publish requires reference solution scoring 100 | backend | 🟡 enforced, but **cannot be satisfied until Arbiter (Phase 2)**; the Run button is deliberately absent |
| Test-case editor (per-kind JSON specs, comparison modes, weights, visibility) | shared + admin | ✅ UT, E2E |
| Rubric editor, project builder (details / notes / tasks), task builder | admin | ✅ E2E |
| Markdown with live preview, sanitized (no raw HTML) | shared + admin | ✅ E2E (script tag not rendered or executed) |
| Drag-and-drop **and** keyboard/touch reordering of projects and tasks | admin | ✅ buttons E2E; mouse drag implemented, not browser-tested |
| Hidden test-case values never reach students (server-side filter) | backend | ✅ DB |
| Locked projects reveal only title and unlock time to students | backend | ✅ DB (`my_curriculum`) |
| Cohort calendar (month view), holidays, events (admin) | admin | ✅ E2E; read-only grid |
| Calendar drag-to-move, FullCalendar | admin | ⬜ not built; dates are edited on the Schedule tab |
| PDF upload for projects | admin | 🟡 https link only; R2 upload ⬜ |
| Cohort project recounting | backend | ✅ DB (`admin_recount_project`, audited); admin button ⬜ |
| Settings page for the seeded platform settings | admin | ⬜ |

## Phase 1 revision 1 — review feedback
| Item | Status |
|---|---|
| Responsive navbar: mobile menu lists every page, Apply, Student and Staff sign-in; locks page scroll; closes when the window widens; admin/student shell menu does the same; tab bars wrap instead of hiding items | ✅ browser-checked at 320–1440 px (Chromium only) |
| Cohort → Courses → Projects → Tasks reflected: per-course settings (start, unlock time, phase lengths), schedule, calendar, holidays (course / cohort-wide / public) and events (course / cohort-wide) live in a **cohort-course workspace** | ✅ DB (33 new assertions), browser |
| Notes and instructions Preview | ✅ works in Chromium; I could not reproduce a failure (see summary). Headings are now demoted so pages keep one h1 |
| Reference images for tasks (multiple, on create and edit, captions, private storage, signed URLs, RLS) | ✅ DB, browser against a fake storage; 🟡 not run against real Supabase Storage |
| Drag-and-drop for projects and tasks: dnd-kit (mouse, touch press-and-hold, keyboard), saves automatically, rolls back with a message on failure, cohort dates follow the new order | ✅ DB + browser (mouse, keyboard, buttons); touch not device-tested |
| Export curriculum as branded PDF (per course and all courses; order preserved; no weights; brand, website, email) | ✅ rendered and inspected; unit-tested |
| "Projects" button | ✅ was a redirect to the Curriculum tab; the redundant tab is removed |
| Task creation keeps all inputs (and chosen images) on failure; clears only after success. Same fix in the public interest form | ✅ browser |
| Preview as student for every project (real student page component, device widths, per-cohort dates) | ✅ browser; 🟡 student pages are a first slice of Phase 4 (no submissions) |

## Phase 2 slice A — scoring core and results (see PHASE2A_REPORT.md)
| Requirement | Repo | Status |
|---|---|---|
| Scoring formulas 6.1 to 6.5 as a pure package, with the 19.2 vectors | shared | ✅ `src/scoring`, 23 tests |
| Same formulas in the database, checked against the same vectors (1 to 14, 22, 25) | backend | ✅ DB tests |
| `submissions`, test results, `task_scores`, `project_scores`, `cumulative_scores` | backend | ✅ |
| Status machine enforced by a trigger; terminal states immutable; stored phase never rewritten | backend | ✅ DB |
| One non-terminal submission per student and task (unique index), concurrent limit, cooldown, idempotent per commit | backend | ✅ DB |
| Live, counted and cumulative scores recomputed in one transaction | backend | ✅ DB |
| Deadline counting at Phase 1 and Phase 2, idempotent, never lowers a refreshed project | backend | ✅ DB; 🟡 pg_cron schedule is in the migration but **not run** (no pg_cron locally) |
| Late-grading rule (6.5.4) | backend | ✅ DB |
| Phase 3 "Refresh cumulative score" | backend, student | ✅ DB, student button |
| Weight change recomputes cumulative without touching counted scores | backend | ✅ DB |
| RLS: own rows, assigned moderators, admins; no browser writes; no direct reads of raw results | backend | ✅ DB |
| Hidden test values stripped on the server (`my_submission_results`) | backend | ✅ DB |
| Student project score panel, result page, cumulative score on the course page | shared, student | ✅ unit and loader tests; 🟡 not browser-tested |
| Submit entry point, GitHub commit lookup, pgmq, Judge0, Arbiter worker, Realtime UI, stuck-job sweeper | backend | ⬜ slice B |
| Peer and moderator completion (reviews, who judged it by name) | backend | ⬜ Phase 3 |
| Admin recount button, per-student score views for moderators and admins | admin | ⬜ |

## Phase 3 slice A: human judging core (see PHASE3A_REPORT.md)
| Requirement | Repo | Status |
|---|---|---|
| Peer review link: 256-bit token, one per submission, closed after use, shown to its author on every visit | backend, student | ✅ DB tests; student panel. **Deviates from spec 9.2 (hash only, shown once) on the owner's instruction**: the token is now stored in a column no browser role can select, readable only by the author through `my_review_link()` |
| Reviewer checks: signed in, active student, same cohort, not the author, not reviewed twice | backend | ✅ DB tests (error codes `FORBIDDEN_COHORT`, `SELF_REVIEW_NOT_ALLOWED`, `ACCOUNT_SUSPENDED`, `ALREADY_REVIEWED`) |
| Review form: sliders unset until moved or confirmed, comment of at least 20 characters, checked again on the server | shared, student, backend | ✅ |
| Peer phase decided by review time (vector 25); reopened link refused (vector 26) | backend | ✅ DB tests |
| New submission replaces an unreviewed peer one and revokes its link | backend | ✅ DB tests |
| 10 percent spot-check sampling (`spot_check_rate`), moderator notified, reliability recorded above 25 points | backend | ✅ DB tests |
| Moderator queue, 15 minute soft lock, automatic release, review sets the score, late grading (vector 14) | backend, admin | ✅ DB tests; admin pages; 🟡 pg_cron schedule not run locally |
| Override (reason required, multiplier still applies, audited, student sees the reason) | backend, admin, student | ✅ |
| Invalidation (leaves best score, closes link, student may resubmit, audited) | backend, admin | ✅ |
| Suspend and reinstate by an assigned moderator or admin | backend, admin | ✅ DB tests; placed on the review screen |
| Notification records (`notifications` table, written by the functions) | backend | ✅ rows only; 🟡 bell and list UI is Phase 4 |
| Sign-in returns to the review link (validated same-site `next`) | student | ✅ |
| Code snapshot shown to the reviewer | backend | ⬜ needs GitHub fetching (Phase 2 slice B); the page links to the commit on GitHub meanwhile |
| Class links and calendar display | all | ⬜ Phase 4 with the calendar |
| Reviewer reliability screen, re-queue, re-grade, reset cooldown | admin | ⬜ |

## Phase 4 slice A: student dashboard and notifications (see PHASE4A_REPORT.md)
| Requirement | Repo | Status |
|---|---|---|
| Dashboard: Today card with unlock time and Phase 1 countdown | shared, student | ✅ unit tests; 🟡 not browser-tested |
| Dashboard: In first judging phase / In second judging phase, with tasks done of total, live score, deadline countdown and "Maximum score now 180" | shared, student, backend | ✅ DB function + unit tests |
| Projects leave the dashboard after Phase 2; locked and unpublished projects never appear | backend | ✅ DB tests |
| Student card: cumulative score out of 200 and %, per course, counted projects, suspension banner | shared, student | ✅ |
| Saturday: "no project, Saturday Challenge day" card | shared | 🟡 text only; the Challenge itself is Phase 6 |
| "Wins" badge | | ⬜ needs the Saturday Challenge (Phase 6) |
| Notification records with de-duplication and links to the right page | backend | ✅ DB tests |
| Notices: new project unlocked, Phase 1 (3 h) and Phase 2 (24 h) deadline for students with unfinished tasks, peer review pending 24 h, event added / changed / 1 hour before, cumulative score changed | backend | ✅ DB tests; 🟡 pg_cron schedule not run locally |
| Timings configurable (`notify_phase1_hours`, `notify_phase2_hours`, `peer_review_pending_hours`, `event_reminder_minutes`) | backend | ✅ DB tests |
| Bell with unread count; notifications page; mark one / all read | shared, student | ✅ unit tests |
| Email channel, per-type email mute, web push | | ⬜ needs an email provider |
| Stuck-job and rate-limit notices to admins; Saturday Challenge notices | | ⬜ Phase 2 slice B / Phase 6 |
| Calendar (month and week, course filter), iCal feed | | ⬜ next slice |
| Projects tab, Curriculum tab, Settings (profile, time zone, notification preferences, GitHub username change request) | | ⬜ next slices |
| Class links (moderator adds; project page and calendar) | | ⬜ with the calendar |
| Bell and list for moderators and admins in the admin app | admin | ⬜ |

## Phase 4 slice B: calendar, iCal feed, class links (see PHASE4B_REPORT.md)
| Requirement | Repo | Status |
|---|---|---|
| Calendar page: month and week views, previous / today / next, course filter | shared, student | ✅ unit and render tests; 🟡 not browser-tested |
| Calendar shows project unlocks, Phase 1 and Phase 2 deadlines, class links with a time, events, holidays | backend | ✅ DB tests |
| Holidays scoped correctly (global, cohort-wide, one course); events by cohort or course; each shown once | backend | ✅ DB tests |
| Items placed on the student's own day (time zone aware); all-day holidays on their date in every zone | shared | ✅ tests across four zones |
| Small screens get an agenda list; large screens a grid; kinds written out, not colour only | shared | ✅ render tests |
| iCal feed: secret per-student address, reset, readable without signing in, no scores or personal details | backend, student | ✅ DB and route tests; 🟡 not tried in a real calendar app |
| iCal text: escaping, 75-byte folding, stable UIDs, all-day dates, no line injection | shared | ✅ tests |
| Class links: add, edit, remove by assigned moderators and admins; https only; task must belong to the project; audited | backend, admin | ✅ DB tests; admin page |
| Class links on the project page (students of that course only) | student | ✅ |
| Class links copied when a cohort is cloned | | ✅ not copied, as the spec says |
| Moderators and admins adding calendar events | admin | ⬜ events are still admin-managed |
| Saturday Challenge windows on the calendar | | ⬜ Phase 6 |
| Day view, drag to reschedule | | ⬜ not in the spec for students |
| Projects tab, Curriculum tab, Settings | | ⬜ next slice |
| Rate limiting of the public feed endpoint | | ⬜ see report |

## Phase 4 slice C: Projects, Curriculum, Settings (see PHASE4C_REPORT.md)
| Requirement | Repo | Status |
|---|---|---|
| Projects tab: every project opened so far with phase, tasks done, live score out of the phase maximum | shared, student | ✅ unit and render tests |
| Projects tab: whether each project is counted into the cumulative score, in words | shared | ✅ tests |
| Projects tab: filter by phase, status (finished, counted) and course; unknown filter values ignored | shared | ✅ tests |
| Phase 3 "Refresh cumulative score" on the Projects tab, only where newer work is not counted, returning to the tab | shared, student | ✅ tests |
| Curriculum tab: Unlocked and Locked groups per course with a course switcher; locked shows title and unlock date only | shared, student, backend | ✅ tests; reuses `my_curriculum`; the course page now uses the same view |
| Settings: name, country, city, time zone | shared, student | ✅ only those four columns can be sent; the database refuses the rest |
| Settings: change password, asks for the current one, signs other devices out | student | ✅ tests; 🟡 not tried against a real auth service |
| Settings: GitHub username read-only, change by request | backend, student | ✅ DB and unit tests |
| Moderators and admins approve or decline GitHub username requests; reason shown to the student; audited | backend, admin | ✅ DB tests; admin page |
| Name uniqueness (any letter case) re-checked at approval; old submissions keep their username | backend | ✅ DB tests |
| Checking the new username exists on GitHub | | ⬜ needs the GitHub integration (Phase 2 slice B); the approver gets a link to look |
| Notification preferences (mute email by type) | | ⬜ no email channel yet |
| Theme (light, dark, system) | | ⬜ needs dark colour tokens in the design system |
| Email address change | | ⬜ stays with moderators; not in the spec's student settings |
| Profile photo | | ⬜ not requested |

## Later phases (not started, per instruction)
| Phase | Scope | Status |
|---|---|---|
| 1 | Projects, tasks, rubrics, test cases, holidays, project-day calculation, scheduling, cohort cloning, calendar events, publish validations | ✅ see below |
| 2 | GitHub App, preflight, pgmq, Judge0, FUNCTION/STDIO, status machine, Realtime + polling, scoring package + vectors, scheduled counting | 🟡 slice A done (scoring, status machine, counting, results view); slice B ⬜ see below |
| 3 | Peer links/reviews, moderator queue, overrides, invalidation, suspension RPCs, class links | 🟡 slice A done (peer and moderator judging, overrides, invalidation, suspension, notifications records); class links, code snapshot, reliability screens ⬜ |
| 4 | Student dashboard (full), projects, curriculum, calendar, settings, notifications, PWA | ⬜ (foundation dashboard only) |
| 5 | HTTP/BROWSER/GIT tasks, Playwright runner, React runtime, performance cases | ⬜ |
| 6 | Saturday Challenge | ⬜ |
| 7 | Security review, RLS test expansion, backups, Sentry, a11y audit | ⬜ |
| 8 | Version 2 (AI detection etc.) | ⬜ not started, by design |
