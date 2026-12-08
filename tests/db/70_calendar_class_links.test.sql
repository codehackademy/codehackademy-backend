\set ON_ERROR_STOP on
-- Phase 4 slice B: class links, the student calendar and the iCal feed (spec 5.7, 10.4, 13.3).
-- Reuses the fixtures of the earlier files. Students c4..01 and c4..02 are in cohort A (course X); c4..03 is in cohort B.
-- Moderator A moderates cohort A only, Moderator B cohort B only. Every block is rolled back.

reset role;
create function test.kinds(p_items jsonb) returns text language sql stable as $$
  select coalesce(string_agg(x ->> 'kind', ',' order by x ->> 'starts_at', x ->> 'id'), '') from jsonb_array_elements(p_items) x $$;
create function test.item_count(p_items jsonb, p_kind text) returns bigint language sql stable as $$
  select count(*) from jsonb_array_elements(p_items) x where x ->> 'kind' = p_kind $$;
grant execute on all functions in schema test to public;

------------------------------------------------------------------ class links
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 2) as cp \gset
select test.mk_cp('f4000000-0000-0000-0000-000000000002', 1, 1) as other \gset

select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.add_class_link(:'cp', null, 'https://meet.example.com/abc', 'Live session', now() + interval '2 days') as l1 \gset
select public.add_class_link(:'cp', test.task(:'cp', 1), 'https://meet.example.com/task1', '', null) as l2 \gset
reset role;
select test.eq((select title || ' ' || url from public.class_links where id = :'l1'), 'Live session https://meet.example.com/abc', 'an assigned moderator adds a class link with a title');
select test.eq((select task_id from public.class_links where id = :'l2'), test.task(:'cp', 1), 'to a project or to one of its tasks');
select test.eq((select starts_at is null from public.class_links where id = :'l2'), true, 'the date and time are optional');
select test.eq((select created_by from public.class_links where id = :'l1'), 'b4000000-0000-0000-0000-000000000001'::uuid, 'and who added it is recorded');
select test.eq((select count(*) from public.audit_logs where action = 'CLASS_LINK_ADDED'), 2::bigint, 'each addition is audited');

select test.as_user('b4000000-0000-0000-0000-000000000002');
select test.throws($$select public.add_class_link('$$ || :'cp' || $$', null, 'https://x.example.com', 'No', null)$$, 'TS404', 'a moderator of another cohort cannot add one (404)');
select test.throws($$select public.update_class_link('$$ || :'l1' || $$', 'https://x.example.com', 'Hijack', null)$$, 'TS404', 'nor edit one');
select test.throws($$select public.remove_class_link('$$ || :'l1' || $$')$$, 'TS404', 'nor remove one');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.throws($$select public.add_class_link('$$ || :'cp' || $$', null, 'https://x.example.com', 'No', null)$$, 'TS404', 'a student cannot add one');
select test.throws($$insert into public.class_links (cohort_project_id, url) values ('$$ || :'cp' || $$', 'https://x.example.com')$$, '42501', 'nor write the table directly');
select test.throws($$update public.class_links set url = 'https://evil.example.com'$$, '42501', 'nor edit it');
select test.throws($$delete from public.class_links$$, '42501', 'nor delete it');
select test.as_anon();
select test.throws($$select public.add_class_link(gen_random_uuid(), null, 'https://x.example.com', '', null)$$, '42501', 'a signed-out visitor cannot call it');

select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.add_class_link('$$ || :'cp' || $$', null, 'http://insecure.example.com', 'x', null)$$, 'TS400', 'plain http is refused');
select test.throws($$select public.add_class_link('$$ || :'cp' || $$', null, 'javascript:alert(1)', 'x', null)$$, 'TS400', 'a javascript: URL is refused');
select test.throws($$select public.add_class_link('$$ || :'cp' || $$', null, 'data:text/html,<script>1</script>', 'x', null)$$, 'TS400', 'a data: URL is refused');
select test.throws($$select public.add_class_link('$$ || :'cp' || $$', null, 'https://has space.example.com', 'x', null)$$, 'TS400', 'a URL with spaces is refused');
select test.throws($$select public.add_class_link('$$ || :'cp' || $$', null, '', 'x', null)$$, 'TS400', 'an empty URL is refused');
select test.throws($$select public.add_class_link('$$ || :'cp' || $$', null, 'https://x.example.com/' || repeat('a', 2000), 'x', null)$$, 'TS400', 'a very long URL is refused');
select test.throws($$select public.add_class_link('$$ || :'cp' || $$', test.task('$$ || :'other' || $$', 1), 'https://x.example.com', 'x', null)$$, 'TS400', 'a task of a different project is refused');
select test.throws($$select public.add_class_link('$$ || :'cp' || $$', null, 'https://x.example.com', repeat('t', 161), null)$$, 'TS400', 'a title over 160 characters is refused');

-- who can read them
select test.eq(test.count('select 1 from public.class_links'), 2::bigint, 'the assigned moderator reads them');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(test.count('select 1 from public.class_links'), 2::bigint, 'a student of the course reads them');
select test.as_user('c4000000-0000-0000-0000-000000000003');
select test.eq(test.count('select 1 from public.class_links'), 0::bigint, 'a student of another cohort does not');
select test.as_user('b4000000-0000-0000-0000-000000000002');
select test.eq(test.count('select 1 from public.class_links'), 0::bigint, 'nor a moderator of another cohort');
select test.as_user('a4000000-0000-0000-0000-000000000001');
select test.eq(test.count('select 1 from public.class_links'), 2::bigint, 'an admin reads every one');

-- edit and remove
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.update_class_link(:'l1', 'https://meet.example.com/new', 'Moved session', now() + interval '3 days');
select test.throws($$select public.update_class_link('$$ || :'l1' || $$', 'http://bad.example.com', 'x', null)$$, 'TS400', 'an edit is validated like an addition');
select test.throws($$select public.update_class_link(gen_random_uuid(), 'https://x.example.com', 'x', null)$$, 'TS404', 'editing something that does not exist is a 404');
reset role;
select test.eq((select title || ' ' || url from public.class_links where id = :'l1'), 'Moved session https://meet.example.com/new', 'the edit is saved');
select test.eq((select count(*) from public.audit_logs where action = 'CLASS_LINK_UPDATED' and before_json ->> 'url' = 'https://meet.example.com/abc'), 1::bigint, 'with the old value in the audit log');
select test.as_user('a4000000-0000-0000-0000-000000000001');
select public.remove_class_link(:'l2');
reset role;
select test.eq((select count(*) from public.class_links where id = :'l2'), 0::bigint, 'an admin removes a link');
select test.eq((select count(*) from public.audit_logs where action = 'CLASS_LINK_REMOVED'), 1::bigint, 'which is audited');
rollback;

------------------------------------------------------------------ the student calendar
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as a \gset
select test.dates(:'a', 24, 48, 96);                                  -- unlocks in a day; deadlines in 2 and 4 days
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as draft \gset
select test.dates(:'draft', 24, 48, 96);
update public.projects set status = 'DRAFT' where id = (select project_id from public.cohort_projects where id = :'draft');
select test.mk_cp('f4000000-0000-0000-0000-000000000002', 1, 1) as other \gset
select test.dates(:'other', 24, 48, 96);

insert into public.calendar_events (cohort_id, cohort_course_id, title, event_type, starts_at, ends_at) values
  ('e4000000-0000-0000-0000-000000000001', null, 'Cohort A meetup', 'MEETUP', now() + interval '3 days', now() + interval '3 days 1 hour'),
  ('e4000000-0000-0000-0000-000000000001', 'f4000000-0000-0000-0000-000000000001', 'Course X workshop', 'WORKSHOP', now() + interval '5 days', now() + interval '5 days 2 hours'),
  ('e4000000-0000-0000-0000-000000000002', null, 'Cohort B meetup', 'MEETUP', now() + interval '3 days', now() + interval '3 days 1 hour'),
  ('e4000000-0000-0000-0000-000000000001', null, 'Far away', 'OTHER', now() + interval '60 days', now() + interval '60 days 1 hour');
insert into public.holidays (cohort_id, cohort_course_id, date, label) values
  (null, null, (now() + interval '6 days')::date, 'Public holiday'),
  ('e4000000-0000-0000-0000-000000000001', null, (now() + interval '7 days')::date, 'Cohort A break'),
  (null, 'f4000000-0000-0000-0000-000000000001', (now() + interval '8 days')::date, 'Course X day off'),
  ('e4000000-0000-0000-0000-000000000002', null, (now() + interval '9 days')::date, 'Cohort B break');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select public.add_class_link(:'a', null, 'https://meet.example.com/live', 'Live Q and A', now() + interval '1 day 2 hours');
select public.add_class_link(:'a', null, 'https://meet.example.com/notime', 'No time set', null);
reset role;

select test.as_user('c4000000-0000-0000-0000-000000000001');
select (public.my_calendar(now(), now() + interval '30 days') -> 'items') as c \gset
reset role;
select test.eq(test.item_count(:'c'::jsonb, 'UNLOCK'), 1::bigint, 'the student sees their project''s unlock');
select test.eq(test.item_count(:'c'::jsonb, 'PHASE1_DEADLINE') + test.item_count(:'c'::jsonb, 'PHASE2_DEADLINE'), 2::bigint, 'and both deadlines');
select test.eq(test.item_count(:'c'::jsonb, 'CLASS_LINK'), 1::bigint, 'a class link appears when it has a time');
select test.eq((select x ->> 'url' from jsonb_array_elements(:'c'::jsonb) x where x ->> 'kind' = 'CLASS_LINK'), 'https://meet.example.com/live', 'with its URL');
select test.eq((select x ->> 'title' from jsonb_array_elements(:'c'::jsonb) x where x ->> 'kind' = 'CLASS_LINK'), 'Live Q and A', 'and its title');
select test.eq(test.item_count(:'c'::jsonb, 'EVENT'), 2::bigint, 'the cohort-wide event and the course event, not cohort B''s, not the one 60 days away');
select test.eq((select string_agg(x ->> 'title', ',' order by x ->> 'title') from jsonb_array_elements(:'c'::jsonb) x where x ->> 'kind' = 'EVENT'), 'Cohort A meetup,Course X workshop', 'by name');
select test.eq((select string_agg(x ->> 'title', ',' order by x ->> 'title') from jsonb_array_elements(:'c'::jsonb) x where x ->> 'kind' = 'HOLIDAY'), 'Cohort A break,Course X day off,Public holiday', 'holidays: global, cohort-wide and for this course, not cohort B''s');
select test.eq((select bool_and((x ->> 'all_day')::boolean and (x ->> 'date') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$') from jsonb_array_elements(:'c'::jsonb) x where x ->> 'kind' = 'HOLIDAY'), true, 'holidays are all-day items with a date');
select test.eq((select count(*) from jsonb_array_elements(:'c'::jsonb) x where x ->> 'title' like '%Draft%' or x ->> 'project_id' in (select project_id::text from public.cohort_projects where id in (:'draft', :'other'))), 0::bigint, 'an unpublished project and another cohort''s project are never shown');
select test.eq((select count(*) from jsonb_array_elements(:'c'::jsonb) x where x ->> 'title' = 'No time set'), 0::bigint, 'a class link without a time stays off the calendar (it is on the project page)');
select test.eq((select bool_and((lag_t <= cur_t)) from (select (x ->> 'starts_at')::timestamptz cur_t, lag((x ->> 'starts_at')::timestamptz) over (order by ord) as lag_t from jsonb_array_elements(:'c'::jsonb) with ordinality t(x, ord)) q where lag_t is not null), true, 'items come in time order');
select test.eq((select x ->> 'course_name' from jsonb_array_elements(:'c'::jsonb) x where x ->> 'kind' = 'UNLOCK'), 'Scoring Course', 'items name their course');

-- the range
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(jsonb_array_length(public.my_calendar(now(), now() + interval '12 hours') -> 'items'), 0, 'a short range returns only what falls inside it');
select test.eq(test.item_count(public.my_calendar(now(), now() + interval '90 days') -> 'items', 'EVENT'), 3::bigint, 'a longer one includes the later event');
select test.throws($$select public.my_calendar(now(), now() - interval '1 day')$$, 'TS400', 'an inverted range is refused');
select test.throws($$select public.my_calendar(now(), now() + interval '900 days')$$, 'TS400', 'and so is an enormous one');
select test.throws($$select public.my_calendar(null, now())$$, 'TS400', 'and a missing bound');

-- other people
select test.as_user('c4000000-0000-0000-0000-000000000003');
select test.eq(test.item_count(public.my_calendar(now(), now() + interval '30 days') -> 'items', 'UNLOCK'), 1::bigint, 'a student of cohort B sees only cohort B''s project');
select test.eq((select string_agg(x ->> 'title', ',' order by x ->> 'title') from jsonb_array_elements(public.my_calendar(now(), now() + interval '30 days') -> 'items') x where x ->> 'kind' in ('EVENT', 'HOLIDAY')), 'Cohort B break,Cohort B meetup,Public holiday', 'and cohort B''s events and holidays');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.eq(jsonb_array_length(public.my_calendar(now(), now() + interval '30 days') -> 'items'), 0, 'a moderator has no student calendar');
select test.as_anon();
select test.throws($$select public.my_calendar(now(), now() + interval '1 day')$$, '42501', 'a signed-out visitor cannot read one');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.throws($$select public.calendar_items('c4000000-0000-0000-0000-000000000002', now(), now() + interval '1 day')$$, '42501', 'a student cannot ask for another student''s calendar directly');
reset role;
update public.enrollments set status = 'DROPPED' where student_id = 'c4000000-0000-0000-0000-000000000001';
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(jsonb_array_length(public.my_calendar(now(), now() + interval '30 days') -> 'items'), 0, 'a dropped student has an empty calendar');
rollback;

begin; reset role;
-- A student in two courses of the same cohort sees a cohort-wide event and a global holiday once, not twice.
insert into public.courses (id, name, slug, runtime_stack) values ('d4000000-0000-0000-0000-000000000002', 'Second Course', 'second-course', 'NODE_BACKEND');
insert into public.cohort_courses (id, cohort_id, course_id, course_start_date) values ('f4000000-0000-0000-0000-000000000003', 'e4000000-0000-0000-0000-000000000001', 'd4000000-0000-0000-0000-000000000002', '2026-12-01');
insert into public.enrollments (student_id, cohort_course_id) values ('c4000000-0000-0000-0000-000000000001', 'f4000000-0000-0000-0000-000000000003');
insert into public.calendar_events (cohort_id, cohort_course_id, title, event_type, starts_at, ends_at) values
  ('e4000000-0000-0000-0000-000000000001', null, 'Whole cohort', 'MEETUP', now() + interval '2 days', now() + interval '2 days 1 hour');
insert into public.holidays (cohort_id, cohort_course_id, date, label) values (null, null, (now() + interval '4 days')::date, 'Public holiday');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(test.item_count(public.my_calendar(now(), now() + interval '30 days') -> 'items', 'EVENT'), 1::bigint, 'a cohort-wide event appears once for a student in two courses');
select test.eq(test.item_count(public.my_calendar(now(), now() + interval '30 days') -> 'items', 'HOLIDAY'), 1::bigint, 'and so does a global holiday');
rollback;

------------------------------------------------------------------ the iCal feed
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as a \gset
select test.dates(:'a', 24, 48, 96);
select test.mk_cp('f4000000-0000-0000-0000-000000000002', 1, 1) as b \gset
select test.dates(:'b', 24, 48, 96);
select project_id::text as aproj from public.cohort_projects where id = :'a' \gset
select project_id::text as bproj from public.cohort_projects where id = :'b' \gset

select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.my_calendar_feed_token() as tok \gset
reset role;
select test.eq(:'tok' ~ '^[0-9a-f]{64}$', true, 'the feed token is 256 bits');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(public.my_calendar_feed_token(), :'tok', 'asking again returns the same address');
select test.throws($$select token from public.calendar_feeds$$, '42501', 'no browser role can read the token table');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.my_calendar_feed_token()$$, 'TS403', 'a moderator has no student feed');
select test.throws($$select public.reset_calendar_feed_token()$$, 'TS403', 'and cannot reset one');
select test.as_anon();
select test.throws($$select public.my_calendar_feed_token()$$, '42501', 'a signed-out visitor cannot create one');

-- reading the feed needs no session, only the token
select test.as_anon();
select test.eq(test.item_count(public.calendar_feed(:'tok') -> 'items', 'UNLOCK'), 1::bigint, 'the feed returns the token holder''s schedule without signing in');
select test.eq((select count(*) from jsonb_array_elements(public.calendar_feed(:'tok') -> 'items') x where x ->> 'project_id' = :'bproj'), 0::bigint, 'and nothing of another cohort');
select test.eq(public.calendar_feed(:'tok')::text !~* '(score|email|password|name":"X Student)', true, 'it carries no scores or personal details');
select test.eq(public.calendar_feed(repeat('0', 64)), null::jsonb, 'an unknown token returns nothing');
select test.eq(public.calendar_feed('short'), null::jsonb, 'a malformed token returns nothing');
select test.eq(public.calendar_feed(null), null::jsonb, 'so does a missing one');
select test.eq(public.calendar_feed(upper(:'tok')), null::jsonb, 'and a token with the wrong case');
select test.throws($$select token from public.calendar_feeds$$, '42501', 'a signed-out visitor cannot read the token table either');

-- another student's feed is theirs alone
select test.as_user('c4000000-0000-0000-0000-000000000003');
select public.my_calendar_feed_token() as tok3 \gset
select test.as_anon();
select test.eq(:'tok3' <> :'tok', true, 'every student has their own address');
select test.eq((select count(*) from jsonb_array_elements(public.calendar_feed(:'tok3') -> 'items') x where x ->> 'project_id' = :'aproj'), 0::bigint, 'cohort B''s feed has none of cohort A''s projects');

-- resetting the address kills the old one
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.reset_calendar_feed_token() as fresh \gset
select test.as_anon();
select test.eq(:'fresh' <> :'tok', true, 'resetting gives a new address');
select test.eq(public.calendar_feed(:'tok'), null::jsonb, 'the old address stops working at once');
select test.eq(test.item_count(public.calendar_feed(:'fresh') -> 'items', 'UNLOCK'), 1::bigint, 'and the new one works');
reset role;
select test.eq((select count(*) from public.calendar_feeds where user_id = 'c4000000-0000-0000-0000-000000000001'), 1::bigint, 'there is still one address per student');

-- the feed covers a wide window, unlike the page
select test.eq((select count(*) from public.calendar_feeds), 2::bigint, 'two students have feeds in this test');
update public.cohort_projects set unlock_at = now() - interval '30 days', phase1_ends_at = now() - interval '29 days', phase2_ends_at = now() - interval '27 days' where id = :'a';
select test.as_anon();
select test.eq(test.item_count(public.calendar_feed(:'fresh') -> 'items', 'UNLOCK'), 1::bigint, 'a project that unlocked a month ago is still in the feed (60 days back)');
select test.throws($$select public.calendar_items('c4000000-0000-0000-0000-000000000001', now(), now() + interval '1 day')$$, '42501', 'and the internal function stays out of reach');
rollback;

select 'ALL CALENDAR AND CLASS LINK DATABASE TESTS PASSED' as result;
