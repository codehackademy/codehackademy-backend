\set ON_ERROR_STOP on
-- Phase 4 slice A: notification generation and the dashboard function (spec 13.1, 16.1, 5.7).
-- Reuses the fixtures and helpers of 40_submissions_scoring.test.sql and 50_human_judging.test.sql.
-- Students c4..01 and c4..02 are in cohort A (course X); c4..03 is in cohort B. Every block is rolled back.

reset role;
-- Move a cohort project's dates, in hours from now (negative = past). unlock < phase 1 end < phase 2 end must hold.
create function test.dates(p_cp uuid, p_unlock numeric, p_p1 numeric, p_p2 numeric) returns void language sql as $$
  update public.cohort_projects set unlock_at = now() + p_unlock * interval '1 hour', phase1_ends_at = now() + p_p1 * interval '1 hour',
    phase2_ends_at = now() + p_p2 * interval '1 hour' where id = p_cp $$;
create function test.notes(p_user uuid, p_type text) returns bigint language sql stable security definer as $$
  select count(*) from public.notifications where user_id = p_user and type = p_type $$;
grant execute on all functions in schema test to public;

------------------------------------------------------------------ notify: de-duplication, enrichment, privacy
begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
select public.notify('c4000000-0000-0000-0000-000000000001', 'X', '{}', 'same-key');
select public.notify('c4000000-0000-0000-0000-000000000001', 'X', '{}', 'same-key');
select public.notify('c4000000-0000-0000-0000-000000000002', 'X', '{}', 'same-key');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'X'), 1::bigint, 'the same key never notifies the same person twice');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000002', 'X'), 1::bigint, 'but another person with that key is notified');
select public.notify('c4000000-0000-0000-0000-000000000001', 'Y', '{}');
select public.notify('c4000000-0000-0000-0000-000000000001', 'Y', '{}');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'Y'), 2::bigint, 'without a key every notice is kept');

select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 4) as sub \gset
select public.notify('c4000000-0000-0000-0000-000000000001', 'LINKED', jsonb_build_object('submission_id', :'sub'));
select test.eq((select payload ->> 'cohort_course_id' from public.notifications where type = 'LINKED'), 'f4000000-0000-0000-0000-000000000001', 'a notice about a submission carries its cohort course');
select test.eq((select payload ->> 'project_id' from public.notifications where type = 'LINKED') = (select project_id::text from public.cohort_projects where id = :'cp'), true, 'and its project, so it can link straight to the page');

select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.throws($$select public.notify(auth.uid(), 'FAKE', '{}', 'k')$$, '42501', 'a student cannot call notify');
select test.throws($$select public.run_notification_jobs()$$, '42501', 'or run the notification jobs');
select test.throws($$select public.notify_event_audience(null, 'X', null)$$, '42501', 'or notify an audience');
rollback;

------------------------------------------------------------------ new project unlocked
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 2) as cp \gset
select test.dates(:'cp', -1, 23, 47);                               -- unlocked an hour ago, Phase 1 runs for a day
select test.eq(public.run_notification_jobs(), 2, 'a project that just unlocked notifies both students of the cohort course');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'PROJECT_UNLOCKED') + test.notes('c4000000-0000-0000-0000-000000000002', 'PROJECT_UNLOCKED'), 2::bigint, 'one each');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000003', 'PROJECT_UNLOCKED'), 0::bigint, 'a student of another cohort hears nothing');
select test.eq((select payload ->> 'title' from public.notifications where user_id = 'c4000000-0000-0000-0000-000000000001' and type = 'PROJECT_UNLOCKED'), (select p.title from public.projects p join public.cohort_projects cp on cp.project_id = p.id where cp.id = :'cp'), 'it names the project');
select test.eq(public.run_notification_jobs(), 0, 'running the job again notifies nobody twice');
rollback;

begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as old \gset
select test.dates(:'old', -48, -24, -1);
select test.eq(public.run_notification_jobs(), 0, 'a project that unlocked days ago is not announced now');
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as later \gset
select test.dates(:'later', 5, 29, 53);
select test.eq(public.run_notification_jobs(), 0, 'a project that has not unlocked yet is not announced');
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as draft \gset
update public.projects set status = 'DRAFT' where id = (select project_id from public.cohort_projects where id = :'draft');
select test.eq(public.run_notification_jobs(), 0, 'an unpublished project is not announced');
rollback;

------------------------------------------------------------------ deadline reminders (spec 16.1)
begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 2) as cp \gset
select test.dates(:'cp', -5, 2, 26);                                -- Phase 1 ends in 2 hours
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 4);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 2), 4);   -- Student 1 has finished everything
select public.run_notification_jobs();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000002', 'PHASE1_DEADLINE_SOON'), 1::bigint, 'a student with unfinished tasks is reminded 3 hours before Phase 1 ends');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'PHASE1_DEADLINE_SOON'), 0::bigint, 'a student who finished every task is left alone');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000003', 'PHASE1_DEADLINE_SOON'), 0::bigint, 'and so is another cohort');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000002', 'PHASE2_DEADLINE_SOON'), 0::bigint, 'no Phase 2 reminder while still in Phase 1');
select test.eq(public.run_notification_jobs(), 0, 'the reminder is sent once');
rollback;

begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.dates(:'cp', -5, 4, 28);                                -- 4 hours away: outside the 3 hour window
select public.run_notification_jobs();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000002', 'PHASE1_DEADLINE_SOON'), 0::bigint, 'no reminder when the deadline is further away than the window');
update public.settings set value = '5' where key = 'notify_phase1_hours';
select public.run_notification_jobs();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000002', 'PHASE1_DEADLINE_SOON'), 1::bigint, 'the window is a setting: with 5 hours the same project is now reminded');
rollback;

begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.dates(:'cp', -30, -6, 20);                              -- in Phase 2, which ends in 20 hours
select public.run_notification_jobs();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000002', 'PHASE2_DEADLINE_SOON'), 1::bigint, 'a student with unfinished tasks is reminded 24 hours before Phase 2 ends');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000002', 'PHASE1_DEADLINE_SOON'), 0::bigint, 'and not about a Phase 1 deadline that has passed');
select test.dates(:'cp', -60, -36, 30);
delete from public.notifications;
select public.run_notification_jobs();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000002', 'PHASE2_DEADLINE_SOON'), 0::bigint, 'nothing when Phase 2 ends in 30 hours');
rollback;

------------------------------------------------------------------ peer review still pending (spec 16.1)
begin; reset role;
update public.settings set value = '0' where key in ('submission_cooldown_seconds', 'spot_check_rate');
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'PEER') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.create_review_link(:'sub') as tok \gset
reset role;
select public.run_notification_jobs();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'PEER_REVIEW_PENDING'), 0::bigint, 'a fresh link is not nagged about');
update public.review_links set created_at = now() - interval '23 hours';
select public.run_notification_jobs();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'PEER_REVIEW_PENDING'), 0::bigint, 'nor one created 23 hours ago');
update public.review_links set created_at = now() - interval '25 hours';
select public.run_notification_jobs();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'PEER_REVIEW_PENDING'), 1::bigint, 'the author is reminded after 24 hours');
select test.eq((select payload ->> 'cohort_course_id' from public.notifications where type = 'PEER_REVIEW_PENDING'), 'f4000000-0000-0000-0000-000000000001', 'and the reminder links to the submission');
select test.eq(public.run_notification_jobs(), 0, 'once only');
rollback;

begin; reset role;
update public.settings set value = '0' where key in ('submission_cooldown_seconds', 'spot_check_rate');
select test.mk_human('f4000000-0000-0000-0000-000000000001', 'PEER') as cp \gset
select test.submit_human('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.create_review_link(:'sub') as tok \gset
select test.as_user('c4000000-0000-0000-0000-000000000002');
select public.submit_peer_review(:'tok', test.scores(test.task(:'cp', 1), 100, 100), 'Everything works and the code reads well.');
reset role;
update public.review_links set created_at = now() - interval '48 hours';
select public.run_notification_jobs();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'PEER_REVIEW_PENDING'), 0::bigint, 'no reminder once the review has been submitted');
rollback;

------------------------------------------------------------------ calendar events (spec 5.7)
begin; reset role;
insert into public.calendar_events (id, cohort_id, cohort_course_id, title, event_type, starts_at, ends_at) values
  ('e5000000-0000-0000-0000-000000000001', 'e4000000-0000-0000-0000-000000000001', null, 'Cohort kick-off', 'MEETUP', now() + interval '3 days', now() + interval '3 days 1 hour');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'EVENT_ADDED') + test.notes('c4000000-0000-0000-0000-000000000002', 'EVENT_ADDED'), 2::bigint, 'adding a cohort-wide event notifies the cohort');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000003', 'EVENT_ADDED'), 0::bigint, 'but not another cohort');
select test.eq(test.notes('b4000000-0000-0000-0000-000000000001', 'EVENT_ADDED'), 0::bigint, 'and not moderators, who add them');
update public.calendar_events set description = 'Same as before' where id = 'e5000000-0000-0000-0000-000000000001' and false;
update public.calendar_events set created_by = null where id = 'e5000000-0000-0000-0000-000000000001';
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'EVENT_CHANGED'), 0::bigint, 'an edit that changes nothing students see is not announced');
update public.calendar_events set starts_at = starts_at + interval '1 hour', ends_at = ends_at + interval '1 hour' where id = 'e5000000-0000-0000-0000-000000000001';
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'EVENT_CHANGED'), 1::bigint, 'moving it notifies the audience');
update public.calendar_events set title = 'Cohort kick-off (new room)' where id = 'e5000000-0000-0000-0000-000000000001';
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'EVENT_CHANGED'), 2::bigint, 'and so does each later change');
select test.eq((select payload ->> 'title' from public.notifications where type = 'EVENT_CHANGED' and user_id = 'c4000000-0000-0000-0000-000000000001' order by created_at desc, id limit 1) in ('Cohort kick-off', 'Cohort kick-off (new room)'), true, 'the notice names the event');

insert into public.calendar_events (id, cohort_id, cohort_course_id, title, event_type, starts_at, ends_at) values
  ('e5000000-0000-0000-0000-000000000002', 'e4000000-0000-0000-0000-000000000002', 'f4000000-0000-0000-0000-000000000002', 'Cohort B workshop', 'WORKSHOP', now() + interval '3 days', now() + interval '3 days 1 hour');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000003', 'EVENT_ADDED'), 1::bigint, 'a course-specific event reaches that course''s students');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'EVENT_ADDED'), 1::bigint, 'and nobody else');
rollback;

begin; reset role;
insert into public.calendar_events (id, cohort_id, cohort_course_id, title, event_type, starts_at, ends_at) values
  ('e5000000-0000-0000-0000-000000000003', 'e4000000-0000-0000-0000-000000000001', null, 'Starts soon', 'CLASS', now() + interval '30 minutes', now() + interval '90 minutes'),
  ('e5000000-0000-0000-0000-000000000004', 'e4000000-0000-0000-0000-000000000001', null, 'Starts later', 'CLASS', now() + interval '3 hours', now() + interval '4 hours'),
  ('e5000000-0000-0000-0000-000000000005', 'e4000000-0000-0000-0000-000000000001', null, 'Already started', 'CLASS', now() - interval '10 minutes', now() + interval '50 minutes');
delete from public.notifications;
select public.run_notification_jobs();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'EVENT_SOON'), 1::bigint, 'an event about to start sends a reminder');
select test.eq((select payload ->> 'title' from public.notifications where type = 'EVENT_SOON' and user_id = 'c4000000-0000-0000-0000-000000000001'), 'Starts soon', 'only for the event that is about to start');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000003', 'EVENT_SOON'), 0::bigint, 'and only to its audience');
select public.run_notification_jobs();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'EVENT_SOON'), 1::bigint, 'the reminder is sent once');
update public.settings set value = '240' where key = 'event_reminder_minutes';
select public.run_notification_jobs();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'EVENT_SOON'), 2::bigint, 'the lead time is a setting: with 4 hours the later event is reminded too');
rollback;

------------------------------------------------------------------ cumulative score changes after a deadline (spec 16.1)
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 4);
select test.phase(:'cp', 2);
select public.run_deadline_counting();
select test.eq((select (payload ->> 'previous')::numeric || ' -> ' || (payload ->> 'score')::numeric from public.notifications where user_id = 'c4000000-0000-0000-0000-000000000001' and type = 'CUMULATIVE_UPDATED'), '0 -> 200.00', 'a student whose cumulative score moves at the deadline is told, with the old and new values');
select test.eq(test.notes('c4000000-0000-0000-0000-000000000002', 'CUMULATIVE_UPDATED'), 0::bigint, 'a student whose score stays at 0 is not');
select public.run_deadline_counting();
select test.eq(test.notes('c4000000-0000-0000-0000-000000000001', 'CUMULATIVE_UPDATED'), 1::bigint, 'and not twice');
select test.eq((select payload ->> 'cohort_course_id' from public.notifications where type = 'CUMULATIVE_UPDATED' and user_id = 'c4000000-0000-0000-0000-000000000001'), 'f4000000-0000-0000-0000-000000000001', 'the notice names the course');
rollback;

------------------------------------------------------------------ the dashboard function (spec 13.1)
begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
-- Phase 1 now
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 2) as p1 \gset
-- Phase 2 now
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as p2 \gset
select test.dates(:'p2', -30, -6, 20);
-- Phase 3 now
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as p3 \gset
select test.dates(:'p3', -80, -56, -8);
-- not unlocked yet
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as locked \gset
select test.dates(:'locked', 5, 29, 53);
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as draft \gset
update public.projects set status = 'DRAFT' where id = (select project_id from public.cohort_projects where id = :'draft');
-- cohort B's own project
select test.mk_cp('f4000000-0000-0000-0000-000000000002', 1, 1) as other \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'p1', 1), 2);       -- 50 of 100 on one of two tasks

select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.my_dashboard() as d \gset
reset role;
select test.eq(jsonb_array_length(:'d'::jsonb -> 'courses'), 1, 'a student sees their one active course');
select test.eq((select count(*) from jsonb_array_elements(:'d'::jsonb -> 'courses' -> 0 -> 'projects')), 2::bigint, 'the dashboard lists only projects still in Phase 1 or Phase 2');
select test.eq((select string_agg((x ->> 'phase'), ',' order by (x ->> 'phase')) from jsonb_array_elements(:'d'::jsonb -> 'courses' -> 0 -> 'projects') x), '1,2', 'one in each phase');
select test.eq((select x ->> 'tasks_total' || '/' || (x ->> 'tasks_done') || ' live ' || (x ->> 'live_score') from jsonb_array_elements(:'d'::jsonb -> 'courses' -> 0 -> 'projects') x where x ->> 'cohort_project_id' = :'p1'), '2/1 live 50.00', 'tasks done out of total, and the live score');
select test.eq((select (x -> 'counted_score') from jsonb_array_elements(:'d'::jsonb -> 'courses' -> 0 -> 'projects') x where x ->> 'cohort_project_id' = :'p1'), 'null'::jsonb, 'nothing is counted while the project is in Phase 1');
select test.eq(:'d'::jsonb -> 'courses' -> 0 -> 'cumulative', 'null'::jsonb, 'there is no cumulative score before the first deadline');
select test.eq((:'d'::jsonb -> 'courses' -> 0 ->> 'counted_projects')::int, 0, 'and no counted projects');
select test.eq(:'d'::jsonb -> 'courses' -> 0 ->> 'cohort_name', 'Scoring Cohort A', 'it names the cohort and course');
select test.eq(:'d'::jsonb -> 'courses' -> 0 ->> 'unlock_time_utc', (select substr(unlock_time_utc::text, 1, 5) from public.cohorts where id = 'e4000000-0000-0000-0000-000000000001'), 'and the daily unlock time');
select test.eq((select count(*) from jsonb_array_elements(:'d'::jsonb -> 'courses' -> 0 -> 'projects') x where x ->> 'cohort_project_id' in (:'locked', :'draft', :'other')), 0::bigint, 'locked, unpublished and other cohorts'' projects are never returned');

select test.as_user('c4000000-0000-0000-0000-000000000001');
select (public.my_dashboard(true)) as d_all \gset
reset role;
select test.eq((select count(*) from jsonb_array_elements(:'d_all'::jsonb -> 'courses' -> 0 -> 'projects')), 3::bigint, 'the all-projects view adds the Phase 3 project (still no locked or draft ones)');
select test.eq((select x ->> 'phase' from jsonb_array_elements(:'d_all'::jsonb -> 'courses' -> 0 -> 'projects') x where x ->> 'cohort_project_id' = :'p3'), '3', 'which is in Phase 3');

-- another student of the same course sees their own scores, not Student 1's
select test.as_user('c4000000-0000-0000-0000-000000000002');
select public.my_dashboard() as d2 \gset
reset role;
select test.eq((select x ->> 'live_score' from jsonb_array_elements(:'d2'::jsonb -> 'courses' -> 0 -> 'projects') x where x ->> 'cohort_project_id' = :'p1'), '0', 'another student never sees someone else''s score');

-- a student of cohort B sees cohort B only
select test.as_user('c4000000-0000-0000-0000-000000000003');
select public.my_dashboard() as d3 \gset
reset role;
select test.eq((select x ->> 'cohort_project_id' from jsonb_array_elements(:'d3'::jsonb -> 'courses' -> 0 -> 'projects') x), :'other', 'a student of another cohort sees only their own cohort''s project');
select test.eq(jsonb_array_length(:'d3'::jsonb -> 'courses'), 1, 'and one course');

-- after the deadline job the counted score and cumulative appear
select test.phase(:'p1', 2);
select public.run_deadline_counting();
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.my_dashboard() as d4 \gset
reset role;
select test.eq((:'d4'::jsonb -> 'courses' -> 0 ->> 'counted_projects')::int >= 1, true, 'counted projects are reported');
select test.eq(:'d4'::jsonb -> 'courses' -> 0 -> 'cumulative' is not null, true, 'the cumulative score appears once something is counted');

-- people without an active enrolment
update public.enrollments set status = 'DROPPED' where student_id = 'c4000000-0000-0000-0000-000000000002';
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.eq(jsonb_array_length(public.my_dashboard() -> 'courses'), 0, 'a dropped student has no courses');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.eq(jsonb_array_length(public.my_dashboard() -> 'courses'), 0, 'a moderator has no student dashboard');
select test.as_anon();
select test.throws($$select public.my_dashboard()$$, '42501', 'a signed-out visitor cannot call it');
rollback;

begin; reset role;
update public.profiles set status = 'SUSPENDED', suspension_reason = 'test' where id = 'c4000000-0000-0000-0000-000000000001';
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1);
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(jsonb_array_length(public.my_dashboard() -> 'courses'), 1, 'a suspended student can still read their dashboard');
rollback;

select 'ALL DASHBOARD AND NOTIFICATION DATABASE TESTS PASSED' as result;
