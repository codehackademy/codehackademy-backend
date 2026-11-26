\set ON_ERROR_STOP on

create function test.cc(p_cohort uuid, p_course uuid) returns uuid language sql stable as $$
  select id from public.cohort_courses where cohort_id = p_cohort and course_id = p_course $$;
grant execute on function test.cc(uuid, uuid) to public;

-- ---------------------------------------------------------------- per-course settings
begin; reset role;
insert into public.cohorts (id, name, start_date, phase1_hours, phase2_hours, unlock_time_utc) values ('e2000000-0000-0000-0000-000000000031', 'C31', '2027-06-07', 30, 50, '06:00');
select test.as_user('a0000000-0000-0000-0000-000000000001');
select public.admin_add_course_to_cohort('e2000000-0000-0000-0000-000000000031', 'd1000000-0000-0000-0000-000000000001');
select public.admin_add_course_to_cohort('e2000000-0000-0000-0000-000000000031', 'd1000000-0000-0000-0000-000000000002');
select test.eq((select phase1_hours || '/' || phase2_hours || '/' || to_char(unlock_time_utc, 'HH24:MI') from public.cohort_courses where id = test.cc('e2000000-0000-0000-0000-000000000031', 'd1000000-0000-0000-0000-000000000001')), '30/50/06:00', 'a new cohort course inherits the cohort defaults');
select public.admin_set_course_settings(test.cc('e2000000-0000-0000-0000-000000000031', 'd1000000-0000-0000-0000-000000000001'), '2027-06-07', '07:00', 12, 36);
select test.eq((select to_char(cp.unlock_at at time zone 'UTC', 'HH24:MI') || ' ' || round(extract(epoch from cp.phase1_ends_at - cp.unlock_at) / 3600) from public.cohort_projects cp where cp.cohort_course_id = test.cc('e2000000-0000-0000-0000-000000000031', 'd1000000-0000-0000-0000-000000000001') limit 1), '07:00 12', 'a course uses its own unlock time and Phase 1 length');
select test.eq((select to_char(cp.unlock_at at time zone 'UTC', 'HH24:MI') || ' ' || round(extract(epoch from cp.phase1_ends_at - cp.unlock_at) / 3600) from public.cohort_projects cp where cp.cohort_course_id = test.cc('e2000000-0000-0000-0000-000000000031', 'd1000000-0000-0000-0000-000000000002') limit 1), '06:00 30', 'the other course in the same cohort is unaffected');
select test.throws($$select public.admin_set_course_settings(test.cc('e2000000-0000-0000-0000-000000000031', 'd1000000-0000-0000-0000-000000000001'), '2027-06-07', '07:00', 0, 36)$$, '23514', 'phase lengths must be positive');
select test.as_user('c0000000-0000-0000-0000-000000000001');
select test.throws($$select public.admin_set_course_settings(test.cc('e2000000-0000-0000-0000-000000000031', 'd1000000-0000-0000-0000-000000000001'), '2027-06-07', '07:00', 12, 36)$$, '42501', 'students cannot change course settings');
rollback;

-- ---------------------------------------------------------------- holiday scopes
begin; reset role;
insert into public.cohorts (id, name, start_date) values ('e2000000-0000-0000-0000-000000000032', 'C32', '2027-06-07');
select test.as_user('a0000000-0000-0000-0000-000000000001');
select public.admin_add_course_to_cohort('e2000000-0000-0000-0000-000000000032', 'd1000000-0000-0000-0000-000000000001');
select public.admin_add_course_to_cohort('e2000000-0000-0000-0000-000000000032', 'd1000000-0000-0000-0000-000000000002');
select test.eq(public.admin_add_holiday(null, '2027-06-08', 'Course A only', true, test.cc('e2000000-0000-0000-0000-000000000032', 'd1000000-0000-0000-0000-000000000001')), 2, 'a course holiday shifts only that course');
select test.eq(test.dates('e2000000-0000-0000-0000-000000000032', 'd1000000-0000-0000-0000-000000000001'), 'Mon 2027-06-07,Wed 2027-06-09,Thu 2027-06-10', 'the holiday moves course A projects');
select test.eq(test.dates('e2000000-0000-0000-0000-000000000032', 'd1000000-0000-0000-0000-000000000002'), 'Mon 2027-06-07,Tue 2027-06-08', 'course B keeps its own schedule');
select test.eq((select cohort_id from public.holidays where label = 'Course A only'), 'e2000000-0000-0000-0000-000000000032'::uuid, 'a course holiday records its cohort');
select public.admin_add_holiday('e2000000-0000-0000-0000-000000000032', '2027-06-14', 'Shared by both courses', true);
select test.eq(test.dates('e2000000-0000-0000-0000-000000000032', 'd1000000-0000-0000-0000-000000000002'), 'Mon 2027-06-07,Tue 2027-06-08', 'a cohort-wide holiday after the schedule leaves earlier dates alone');
select test.throws($$select public.admin_add_holiday(null, '2027-06-08', 'dup', false, test.cc('e2000000-0000-0000-0000-000000000032', 'd1000000-0000-0000-0000-000000000001'))$$, '23505', 'the same course cannot have two holidays on one date');
select public.admin_add_holiday(null, '2027-06-08', 'Same date for course B', false, test.cc('e2000000-0000-0000-0000-000000000032', 'd1000000-0000-0000-0000-000000000002'));
select test.eq(test.count('select 1 from public.holidays where date = ''2027-06-08'''), 2::bigint, 'two courses can each have a holiday on the same date');
rollback;

begin; reset role;
insert into public.cohorts (id, name, start_date, status) values ('e2000000-0000-0000-0000-000000000033', 'C33', '2027-06-07', 'ACTIVE');
insert into public.cohort_members (cohort_id, user_id, member_role) values ('e2000000-0000-0000-0000-000000000033', 'c0000000-0000-0000-0000-000000000001', 'STUDENT'), ('e2000000-0000-0000-0000-000000000033', 'c0000000-0000-0000-0000-000000000002', 'STUDENT');
select test.as_user('a0000000-0000-0000-0000-000000000001');
select public.admin_add_course_to_cohort('e2000000-0000-0000-0000-000000000033', 'd1000000-0000-0000-0000-000000000001'); select public.admin_add_course_to_cohort('e2000000-0000-0000-0000-000000000033', 'd1000000-0000-0000-0000-000000000002');
select public.admin_add_holiday(null, '2027-07-01', 'Course A holiday', false, test.cc('e2000000-0000-0000-0000-000000000033', 'd1000000-0000-0000-0000-000000000001'));
select public.admin_add_holiday('e2000000-0000-0000-0000-000000000033', '2027-07-02', 'Cohort-wide holiday', false);
select public.admin_add_holiday(null, '2027-07-03', 'Public holiday', false);
reset role;
insert into public.enrollments (student_id, cohort_course_id) values ('c0000000-0000-0000-0000-000000000001', test.cc('e2000000-0000-0000-0000-000000000033', 'd1000000-0000-0000-0000-000000000001')), ('c0000000-0000-0000-0000-000000000002', test.cc('e2000000-0000-0000-0000-000000000033', 'd1000000-0000-0000-0000-000000000002'));
select test.as_user('c0000000-0000-0000-0000-000000000001');
select test.eq(test.count($$select 1 from public.holidays where label in ('Course A holiday','Cohort-wide holiday','Public holiday')$$), 3::bigint, 'a student sees course, cohort-wide and public holidays for their own course');
select test.as_user('c0000000-0000-0000-0000-000000000002');
select test.eq(test.count($$select 1 from public.holidays where label = 'Course A holiday'$$), 0::bigint, 'a student of another course in the same cohort does not see a course-specific holiday');
select test.eq(test.count($$select 1 from public.holidays where label in ('Cohort-wide holiday','Public holiday')$$), 2::bigint, 'but does see the shared ones');
rollback;

-- ---------------------------------------------------------------- reorder re-dates cohorts
begin; reset role;
insert into public.cohorts (id, name, start_date) values ('e2000000-0000-0000-0000-000000000034', 'C34', '2027-06-07');
select test.as_user('a0000000-0000-0000-0000-000000000001');
select public.admin_add_course_to_cohort('e2000000-0000-0000-0000-000000000034', 'd1000000-0000-0000-0000-000000000001');
select test.eq(test.dates('e2000000-0000-0000-0000-000000000034', 'd1000000-0000-0000-0000-000000000001'), 'Mon 2027-06-07,Tue 2027-06-08,Wed 2027-06-09', 'baseline order P1, P2, P3');
select public.reorder_projects('d1000000-0000-0000-0000-000000000001', array['a1000000-0000-0000-0000-000000000002','a1000000-0000-0000-0000-000000000003','a1000000-0000-0000-0000-000000000001']::uuid[]);
select test.eq((select string_agg(to_char(cp.unlock_at at time zone 'UTC', 'Dy') || ':' || p.slug, ',' order by cp.unlock_at) from public.cohort_projects cp join public.projects p on p.id = cp.project_id where cp.cohort_course_id = test.cc('e2000000-0000-0000-0000-000000000034', 'd1000000-0000-0000-0000-000000000001')), 'Mon:a-two,Tue:a-three,Wed:a-one', 'reordering the curriculum re-dates a draft cohort in the new order');
select test.as_user('c0000000-0000-0000-0000-000000000001');
select test.throws($$select public.reorder_projects('d1000000-0000-0000-0000-000000000001', array['a1000000-0000-0000-0000-000000000001','a1000000-0000-0000-0000-000000000002','a1000000-0000-0000-0000-000000000003']::uuid[])$$, '42501', 'students cannot reorder');
rollback;

begin; reset role;
insert into public.cohorts (id, name, start_date, status) values ('e2000000-0000-0000-0000-000000000035', 'C35', '2027-06-07', 'ACTIVE');
select test.as_user('a0000000-0000-0000-0000-000000000001');
select public.admin_add_course_to_cohort('e2000000-0000-0000-0000-000000000035', 'd1000000-0000-0000-0000-000000000001');
reset role;
-- P1 has already unlocked in the live cohort
update public.cohort_projects set unlock_at = now() - interval '3 days', phase1_ends_at = now() - interval '2 days', phase2_ends_at = now()
  where project_id = 'a1000000-0000-0000-0000-000000000001' and cohort_course_id = test.cc('e2000000-0000-0000-0000-000000000035', 'd1000000-0000-0000-0000-000000000001');
select test.as_user('a0000000-0000-0000-0000-000000000001');
select public.reorder_projects('d1000000-0000-0000-0000-000000000001', array['a1000000-0000-0000-0000-000000000003','a1000000-0000-0000-0000-000000000001','a1000000-0000-0000-0000-000000000002']::uuid[]);
select test.eq((select unlock_at < now() from public.cohort_projects where project_id = 'a1000000-0000-0000-0000-000000000001' and cohort_course_id = test.cc('e2000000-0000-0000-0000-000000000035', 'd1000000-0000-0000-0000-000000000001')), true, 'in a live cohort an already-unlocked project keeps its date');
select test.eq((select to_char(unlock_at at time zone 'UTC', 'Dy YYYY-MM-DD') from public.cohort_projects where project_id = 'a1000000-0000-0000-0000-000000000003' and cohort_course_id = test.cc('e2000000-0000-0000-0000-000000000035', 'd1000000-0000-0000-0000-000000000001')), 'Mon 2027-06-07', 'projects that have not unlocked are re-dated in the new order');
select test.eq((select to_char(unlock_at at time zone 'UTC', 'Dy YYYY-MM-DD') from public.cohort_projects where project_id = 'a1000000-0000-0000-0000-000000000002' and cohort_course_id = test.cc('e2000000-0000-0000-0000-000000000035', 'd1000000-0000-0000-0000-000000000001')), 'Tue 2027-06-08', 'and nothing is moved into the past');
rollback;


begin; reset role;
insert into public.courses (id, name, slug, runtime_stack, status) values ('d3000000-0000-0000-0000-000000000001', 'Image Course', 'image-course', 'FRONTEND_PLAIN', 'PUBLISHED');
insert into public.projects (id, course_id, title, slug, repo_name, status) values ('a3000000-0000-0000-0000-000000000001', 'd3000000-0000-0000-0000-000000000001', 'Image project', 'image-project', 'image-project', 'PUBLISHED');
insert into public.tasks (id, project_id, title, description_markdown, kind, judging_mode, language_runtime, status) values ('a4000000-0000-0000-0000-000000000001', 'a3000000-0000-0000-0000-000000000001', 'Match the screenshot', 'Build it', 'BROWSER', 'PEER', 'BROWSER', 'PUBLISHED');
insert into public.cohorts (id, name, start_date, status) values ('e2000000-0000-0000-0000-000000000036', 'C36', '2027-06-07', 'ACTIVE'), ('e2000000-0000-0000-0000-000000000037', 'C37', '2027-06-07', 'ACTIVE');
insert into public.cohort_members (cohort_id, user_id, member_role) values ('e2000000-0000-0000-0000-000000000036', 'c0000000-0000-0000-0000-000000000001', 'STUDENT'), ('e2000000-0000-0000-0000-000000000037', 'c0000000-0000-0000-0000-000000000002', 'STUDENT');
select test.as_user('a0000000-0000-0000-0000-000000000001');
select public.admin_add_course_to_cohort('e2000000-0000-0000-0000-000000000036', 'd3000000-0000-0000-0000-000000000001'); select public.admin_add_course_to_cohort('e2000000-0000-0000-0000-000000000037', 'd3000000-0000-0000-0000-000000000001');
reset role;
insert into public.enrollments (student_id, cohort_course_id) values ('c0000000-0000-0000-0000-000000000001', test.cc('e2000000-0000-0000-0000-000000000036', 'd3000000-0000-0000-0000-000000000001')), ('c0000000-0000-0000-0000-000000000002', test.cc('e2000000-0000-0000-0000-000000000037', 'd3000000-0000-0000-0000-000000000001'));
update public.cohort_projects set unlock_at = now() - interval '1 day', phase1_ends_at = now() + interval '1 day', phase2_ends_at = now() + interval '3 days' where cohort_course_id = test.cc('e2000000-0000-0000-0000-000000000036', 'd3000000-0000-0000-0000-000000000001');
update public.cohort_projects set unlock_at = now() + interval '20 days', phase1_ends_at = now() + interval '21 days', phase2_ends_at = now() + interval '23 days' where cohort_course_id = test.cc('e2000000-0000-0000-0000-000000000037', 'd3000000-0000-0000-0000-000000000001');
insert into public.task_reference_images (id, task_id, storage_path, filename, content_type, size_bytes, caption) values
  ('f3000000-0000-0000-0000-000000000001', 'a4000000-0000-0000-0000-000000000001', 'a4000000-0000-0000-0000-000000000001/one.png', 'one.png', 'image/png', 1000, 'Header layout');
insert into storage.objects (bucket_id, name) values ('task-reference-images', 'a4000000-0000-0000-0000-000000000001/one.png');

select test.as_user('c0000000-0000-0000-0000-000000000001');
select test.eq(test.count('select 1 from public.task_reference_images'), 1::bigint, 'an enrolled student with the project unlocked sees the reference image');
select test.eq(test.count($$select 1 from storage.objects where bucket_id = 'task-reference-images'$$), 1::bigint, 'and can read the image file');
select test.throws($$insert into public.task_reference_images (task_id, storage_path, filename, content_type, size_bytes) values ('a4000000-0000-0000-0000-000000000001', 'a4000000-0000-0000-0000-000000000001/x.png', 'x.png', 'image/png', 10)$$, '42501', 'students cannot add reference images');
select test.throws($$insert into storage.objects (bucket_id, name) values ('task-reference-images', 'a4000000-0000-0000-0000-000000000001/evil.png')$$, '42501', 'students cannot upload to the bucket');
select test.as_user('c0000000-0000-0000-0000-000000000002');
select test.eq(test.count('select 1 from public.task_reference_images'), 0::bigint, 'a student whose project has not unlocked cannot see the image');
select test.eq(test.count($$select 1 from storage.objects where bucket_id = 'task-reference-images'$$), 0::bigint, 'or its file');
select test.as_user('b0000000-0000-0000-0000-000000000001');
select test.eq(test.count('select 1 from public.task_reference_images'), 0::bigint, 'an unassigned moderator cannot see it');
select test.as_user('a0000000-0000-0000-0000-000000000001');
select test.eq(test.count('select 1 from public.task_reference_images'), 1::bigint, 'admins see reference images');
insert into storage.objects (bucket_id, name) values ('task-reference-images', 'a4000000-0000-0000-0000-000000000001/two.png');
select test.eq(test.count($$select 1 from storage.objects where bucket_id = 'task-reference-images'$$), 2::bigint, 'admins can upload and read files in the bucket');
select test.throws($$insert into public.task_reference_images (task_id, storage_path, filename, content_type, size_bytes) values ('a4000000-0000-0000-0000-000000000001', 'a4000000-0000-0000-0000-000000000001/s.svg', 's.svg', 'image/svg+xml', 10)$$, '23514', 'SVG and other non-raster types are refused');
select test.throws($$insert into public.task_reference_images (task_id, storage_path, filename, content_type, size_bytes) values ('a4000000-0000-0000-0000-000000000001', 'a4000000-0000-0000-0000-000000000001/big.png', 'big.png', 'image/png', 5000000)$$, '23514', 'images over 4 MB are refused');
do $$ begin
  for i in 2..8 loop
    insert into public.task_reference_images (task_id, storage_path, filename, content_type, size_bytes) values ('a4000000-0000-0000-0000-000000000001', 'a4000000-0000-0000-0000-000000000001/i' || i || '.png', 'i.png', 'image/png', 10);
  end loop;
end $$;
select test.throws($$insert into public.task_reference_images (task_id, storage_path, filename, content_type, size_bytes) values ('a4000000-0000-0000-0000-000000000001', 'a4000000-0000-0000-0000-000000000001/ninth.png', 'n.png', 'image/png', 10)$$, '23514', 'a task can have at most 8 reference images');
rollback;

\echo ALL COURSE SCOPE AND IMAGE DATABASE TESTS PASSED
