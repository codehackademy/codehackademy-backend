\set ON_ERROR_STOP on
-- Phase 2 slice A: submissions, status machine, scoring (spec 6, 7.2, 7.3, 8.5, 19.2, 19.3).
-- Every block runs in its own transaction and is rolled back; only the base fixtures below are kept.

------------------------------------------------------------------ fixtures
reset role;
insert into auth.users (id, email) values
  ('a4000000-0000-0000-0000-000000000001', 'x-admin@t.test'),
  ('b4000000-0000-0000-0000-000000000001', 'x-moda@t.test'),
  ('b4000000-0000-0000-0000-000000000002', 'x-modb@t.test'),
  ('c4000000-0000-0000-0000-000000000001', 'x-s1@t.test'),
  ('c4000000-0000-0000-0000-000000000002', 'x-s2@t.test'),
  ('c4000000-0000-0000-0000-000000000003', 'x-s3@t.test');
insert into public.profiles (id, role, name, email, github_username) values
  ('a4000000-0000-0000-0000-000000000001', 'ADMIN', 'X Admin', 'x-admin@t.test', null),
  ('b4000000-0000-0000-0000-000000000001', 'MODERATOR', 'X Mod A', 'x-moda@t.test', null),
  ('b4000000-0000-0000-0000-000000000002', 'MODERATOR', 'X Mod B', 'x-modb@t.test', null),
  ('c4000000-0000-0000-0000-000000000001', 'STUDENT', 'X Student One', 'x-s1@t.test', 'xstudent1'),
  ('c4000000-0000-0000-0000-000000000002', 'STUDENT', 'X Student Two', 'x-s2@t.test', 'xstudent2'),
  ('c4000000-0000-0000-0000-000000000003', 'STUDENT', 'X Student Three', 'x-s3@t.test', 'xstudent3');
insert into public.courses (id, name, slug, runtime_stack) values ('d4000000-0000-0000-0000-000000000001', 'Scoring Course', 'scoring-course', 'NODE_BACKEND');
insert into public.cohorts (id, name, start_date, status) values
  ('e4000000-0000-0000-0000-000000000001', 'Scoring Cohort A', '2026-12-01', 'ACTIVE'),
  ('e4000000-0000-0000-0000-000000000002', 'Scoring Cohort B', '2026-12-01', 'ACTIVE');
insert into public.cohort_courses (id, cohort_id, course_id, course_start_date) values
  ('f4000000-0000-0000-0000-000000000001', 'e4000000-0000-0000-0000-000000000001', 'd4000000-0000-0000-0000-000000000001', '2026-12-01'),
  ('f4000000-0000-0000-0000-000000000002', 'e4000000-0000-0000-0000-000000000002', 'd4000000-0000-0000-0000-000000000001', '2026-12-01');
insert into public.cohort_members (cohort_id, user_id, member_role) values
  ('e4000000-0000-0000-0000-000000000001', 'c4000000-0000-0000-0000-000000000001', 'STUDENT'),
  ('e4000000-0000-0000-0000-000000000001', 'c4000000-0000-0000-0000-000000000002', 'STUDENT'),
  ('e4000000-0000-0000-0000-000000000002', 'c4000000-0000-0000-0000-000000000003', 'STUDENT');
insert into public.enrollments (student_id, cohort_course_id) values
  ('c4000000-0000-0000-0000-000000000001', 'f4000000-0000-0000-0000-000000000001'),
  ('c4000000-0000-0000-0000-000000000002', 'f4000000-0000-0000-0000-000000000001'),
  ('c4000000-0000-0000-0000-000000000003', 'f4000000-0000-0000-0000-000000000002');
insert into public.moderator_assignments (moderator_id, cohort_course_id) values
  ('b4000000-0000-0000-0000-000000000001', 'f4000000-0000-0000-0000-000000000001'),   -- Mod A: cohort A only
  ('b4000000-0000-0000-0000-000000000002', 'f4000000-0000-0000-0000-000000000002');   -- Mod B: cohort B only

-- Helpers (superuser). Dates are relative to now(), which is fixed inside a transaction, so every block is deterministic.
create function test.sha() returns text language sql as $$ select substr(md5(random()::text), 1, 20) || substr(md5(random()::text), 1, 20) $$;

-- A published project of p_ntasks ARBITER tasks with p_ncases equal-weight cases each, scheduled so that now() is in Phase 1.
create function test.mk_cp(p_cc uuid, p_weight numeric, p_ntasks int, p_ncases int default 4) returns uuid language plpgsql as $$
declare v_course uuid; v_project uuid; v_task uuid; v_cp uuid; v_seq int; i int; j int;
begin
  select course_id into v_course from public.cohort_courses where id = p_cc;
  select coalesce(max(sequence_no), 0) + 1 into v_seq from public.projects where course_id = v_course;
  insert into public.projects (course_id, title, slug, weight, sequence_no, repo_name, status)
  values (v_course, 'Project ' || v_seq, 'p' || v_seq || '-' || substr(md5(random()::text), 1, 6), p_weight, v_seq, 'repo', 'PUBLISHED') returning id into v_project;
  for i in 1..p_ntasks loop
    insert into public.tasks (project_id, title, description_markdown, sequence_no, kind, judging_mode, entry_files, language_runtime, status)
    values (v_project, 'Task ' || i, 'd', i, 'FUNCTION', 'ARBITER', array['a.js'], 'NODE', 'PUBLISHED') returning id into v_task;
    for j in 1..p_ncases loop
      insert into public.test_cases (task_id, name, kind, weight, sort_order) values (v_task, 'case ' || j, 'FUNCTION', 1, j);
    end loop;
  end loop;
  insert into public.cohort_projects (cohort_course_id, project_id, unlock_at, phase1_ends_at, phase2_ends_at)
  values (p_cc, v_project, now() - interval '1 hour', now() + interval '1 hour', now() + interval '3 hours') returning id into v_cp;
  return v_cp;
end $$;

create function test.task(p_cp uuid, p_n int) returns uuid language sql stable as $$
  select t.id from public.tasks t join public.cohort_projects cp on cp.project_id = t.project_id where cp.id = p_cp and t.sequence_no = p_n $$;

-- Moves the project's dates so that now() falls in the given phase. Stored submission phases must not change.
create function test.phase(p_cp uuid, p_phase int) returns void language sql as $$
  update public.cohort_projects set unlock_at = now() - interval '5 hours',
    phase1_ends_at = case p_phase when 1 then now() + interval '1 hour' when 2 then now() - interval '1 hour' else now() - interval '3 hours' end,
    phase2_ends_at = case p_phase when 1 then now() + interval '3 hours' when 2 then now() + interval '1 hour' else now() - interval '1 hour' end
  where id = p_cp $$;

-- Queue a submission and take it to TESTING, then complete it with the first p_npass cases passing.
create function test.start(p_student uuid, p_task uuid, p_sha text default test.sha()) returns uuid language plpgsql as $$
declare v_id uuid;
begin
  v_id := public.create_submission(p_student, p_task, 'https://github.com/stu/repo', p_sha);
  update public.submissions set status = 'FETCHING' where id = v_id;
  update public.submissions set status = 'TESTING' where id = v_id;
  return v_id;
end $$;
create function test.finish(p_id uuid, p_npass int) returns void language plpgsql as $$
declare v_results jsonb;
begin
  select jsonb_agg(jsonb_build_object('test_case_id', q.id, 'passed', q.rn <= p_npass, 'actual_output', 'out ' || q.rn, 'runtime_ms', 5) order by q.sort_order) into v_results
  from (select tc.id, tc.sort_order, row_number() over (order by tc.sort_order) rn
        from public.test_cases tc join public.submissions s on s.task_id = tc.task_id where s.id = p_id) q;
  perform public.complete_arbiter_submission(p_id, v_results);
end $$;
create function test.grade(p_student uuid, p_task uuid, p_npass int) returns uuid language plpgsql as $$
declare v_id uuid;
begin v_id := test.start(p_student, p_task); perform test.finish(v_id, p_npass); return v_id; end $$;
grant execute on all functions in schema test to public;

------------------------------------------------------------------ vectors 1-3: raw score and phase multiplier
begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 3) as sub \gset
select test.eq((select raw_score from public.submissions where id = :'sub'), 75::numeric, 'vector 1: 3 of 4 equal tests give raw 75');
select test.eq((select final_score from public.submissions where id = :'sub'), 75::numeric, 'vector 1: Phase 1 final is 75');
select test.eq((select status::text || ' ' || tests_passed || '/' || tests_total || ' ' || judged_by_kind::text from public.submissions where id = :'sub'), 'COMPLETED 3/4 ARBITER', 'a graded submission is COMPLETED with its counts');
select test.eq((select phase from public.submissions where id = :'sub'), 1::smallint, 'the phase is stored at queue time');
select test.phase(:'cp', 2);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 3) as sub2 \gset
select test.eq((select final_score from public.submissions where id = :'sub2'), 67.5::numeric, 'vector 2: Phase 2 final is 67.5');
select test.phase(:'cp', 3);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 3) as sub3 \gset
select test.eq((select final_score from public.submissions where id = :'sub3'), 56.25::numeric, 'vector 3: Phase 3 final is 56.25');
select test.eq((select phase from public.submissions where id = :'sub'), 1::smallint, 'vector (19.3): editing project dates never changes a stored phase');
select test.throws($$update public.submissions set phase = 3 where id = '$$ || :'sub' || $$'$$, '23514', 'a stored phase cannot be rewritten');
rollback;

------------------------------------------------------------------ vector 4: weights
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1, 2) as cp \gset
update public.test_cases set weight = 3 where task_id = test.task(:'cp', 1) and sort_order = 2;
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 0) as zero \gset
select test.eq((select raw_score from public.submissions where id = :'zero'), 0::numeric, 'no passing case gives raw 0');
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
-- only the weight-3 case passes: raw 75. test.finish passes the FIRST n cases, so flip the order.
update public.test_cases set sort_order = case sort_order when 1 then 2 else 1 end where task_id = test.task(:'cp', 1);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 1) as w \gset
select test.eq((select raw_score from public.submissions where id = :'w'), 75::numeric, 'vector 4: weights [1, 3] with only the weight-3 case passing give 75');
rollback;

------------------------------------------------------------------ vectors 5-7 and 22: project live score
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 2) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 4);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 2), 2);
select test.eq((select live_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 150::numeric, 'vector 5: task finals 100 and 50 give a live score of 150');
select test.eq((select counted_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), null::numeric, 'vector 11: nothing is counted while the project is still in Phase 1');
select test.eq((select count(*) from public.cumulative_scores where student_id = 'c4000000-0000-0000-0000-000000000001'), 0::bigint, 'vector 11: a Phase 1 project is not in the cumulative score');
rollback;

begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 3) as cp \gset
select test.phase(:'cp', 2);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', n), 4) from generate_series(1, 3) n;
select test.eq((select live_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 180::numeric, 'vector 6: perfect work in Phase 2 gives 180');
rollback;

begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 3) as cp \gset
select test.phase(:'cp', 3);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', n), 4) from generate_series(1, 3) n;
select test.eq((select live_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 150::numeric, 'vector 7: perfect work in Phase 3 gives 150');
rollback;

begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 5) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', n), 4) from generate_series(1, 2) n;
select test.phase(:'cp', 2);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', n), 4) from generate_series(3, 5) n;
select test.eq((select live_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 188::numeric, 'vector 22: 2 perfect tasks in Phase 1 and 3 in Phase 2 give 188');
rollback;

------------------------------------------------------------------ vector 9: best result is kept
begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1, 10) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 9) as first \gset
select test.phase(:'cp', 3);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 6);
select test.eq((select final_score from public.task_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and task_id = test.task(:'cp', 1)), 90::numeric, 'vector 9: a later, worse attempt does not lower the best score');
select test.eq((select best_submission_id from public.task_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and task_id = test.task(:'cp', 1)), :'first'::uuid, 'the best submission is the one that earned it');
select test.eq((select attempt_no from public.submissions order by queued_at desc, attempt_no desc limit 1), 2, 'attempts are numbered');
rollback;

------------------------------------------------------------------ vectors 10, 12, 13, 14: deadlines, counting, refresh, late grading
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 2) as cp \gset
select test.eq(public.run_deadline_counting(), 0, 'nothing is counted before the Phase 1 deadline');
select test.phase(:'cp', 2);
select test.eq(public.run_deadline_counting(), 2, 'vector 10: the job counts every enrolled student, including those with no submissions');
select test.eq((select counted_score || ' ' || counted_stage::text from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000002' and cohort_project_id = :'cp'), '0.00 PHASE1', 'vector 10: no submissions count as 0 at the Phase 1 deadline');
select test.eq((select score_out_of_200 from public.cumulative_scores where student_id = 'c4000000-0000-0000-0000-000000000002' and cohort_course_id = 'f4000000-0000-0000-0000-000000000001'), 0::numeric, 'vector 10: and the project is in the cumulative score');
select test.eq(public.run_deadline_counting(), 0, 'the job is idempotent');
select test.eq((select count(*) from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000003'), 0::bigint, 'students of other cohorts are not touched');
rollback;

begin; reset role;
-- Vector 12: A done in Phase 1 (100), B perfect in Phase 2 (90). Counted 100 at the Phase 1 deadline, 190 at the Phase 2 deadline.
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 2) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 4);
select test.phase(:'cp', 2);
select public.run_deadline_counting();
select test.eq((select counted_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 100::numeric, 'vector 12: counted 100 at the Phase 1 deadline');
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 2), 4);
select test.eq((select live_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 190::numeric, 'vector 12: live is 190 once task B is done');
select test.eq((select counted_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 100::numeric, 'Phase 2 work does not change the counted score before the Phase 2 deadline');
select test.phase(:'cp', 3);
select public.run_deadline_counting();
select test.eq((select counted_score || ' ' || counted_stage::text from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), '190.00 PHASE2', 'vector 12: 190 at the Phase 2 deadline');
rollback;

begin; reset role;
-- Vector 13: Phase 3 work raises live but not counted until the student presses Refresh.
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 2) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 4);
select test.phase(:'cp', 3);
select public.run_deadline_counting();
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 2), 4);
select test.eq((select live_score || ' ' || counted_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), '175.00 100.00', 'vector 13: Phase 3 work raises live (175) but counted stays 100');
select test.as_user('c4000000-0000-0000-0000-000000000001');
select public.refresh_cumulative_score(:'cp');
reset role;
select test.eq((select counted_score || ' ' || counted_stage::text from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), '175.00 ALL', 'vector 13: Refresh counts everything');
select test.eq((select score_out_of_200 || ' ' || percentage from public.cumulative_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_course_id = 'f4000000-0000-0000-0000-000000000001'), '175.00 87.50', 'the cumulative score follows the refresh');
select public.run_deadline_counting();
select test.eq((select counted_stage::text from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 'ALL', 'the deadline job never moves a refreshed project back');
rollback;

begin; reset role;
-- Vector 14: a Phase 1 submission still grading when the Phase 1 deadline passes is counted automatically.
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.start('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.phase(:'cp', 2);
select public.run_deadline_counting();
select test.eq((select counted_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 0::numeric, 'the deadline counts 0 while the submission is still being graded');
select test.finish(:'sub', 4);
select test.eq((select counted_score || ' ' || counted_stage::text from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), '200.00 PHASE1', 'vector 14: finishing after the deadline re-counts at the current stage');
rollback;

begin; reset role;
-- Vector 14 (second half): a late-finishing Phase 3 submission is never included.
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 2);
select test.phase(:'cp', 3);
select public.run_deadline_counting();
select test.start('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as sub \gset
select test.finish(:'sub', 4);
select test.eq((select counted_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'cp'), 100::numeric, 'a Phase 3 submission never changes the counted score');
rollback;

------------------------------------------------------------------ vector 8: weighted cumulative, and weight changes
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 3, 2) as heavy \gset
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1, 5) as light \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'heavy', 1), 4);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'light', 1), 3);       -- 3 of 5 = 60 -> counted 120
select test.phase(:'heavy', 2);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'heavy', 2), 4);       -- 90 in Phase 2 -> counted 190
select test.phase(:'heavy', 3);
select test.phase(:'light', 3);
select test.eq(public.run_deadline_counting(), 4, 'both projects are counted for both students');
select test.eq((select score_out_of_200 || ' ' || percentage from public.cumulative_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_course_id = 'f4000000-0000-0000-0000-000000000001'), '172.50 86.25', 'vector 8: weights 3 and 1 with counted 190 and 120 give 172.5 (86.25%)');
update public.projects set weight = 1 where id = (select project_id from public.cohort_projects where id = :'heavy');
select test.eq((select score_out_of_200 from public.cumulative_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_course_id = 'f4000000-0000-0000-0000-000000000001'), 155::numeric, 'changing a weight recomputes the cumulative score (190 and 120 equally weighted)');
select test.eq((select counted_score from public.project_scores where student_id = 'c4000000-0000-0000-0000-000000000001' and cohort_project_id = :'heavy'), 190::numeric, 'and leaves the counted scores alone');
rollback;

------------------------------------------------------------------ admin recount
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 4);
select test.phase(:'cp', 2);
select public.run_deadline_counting();
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.throws($$select public.admin_recount_project('$$ || :'cp' || $$')$$, '42501', 'students cannot trigger a recount');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.throws($$select public.admin_recount_project('$$ || :'cp' || $$')$$, '42501', 'moderators cannot trigger a recount');
select test.as_user('a4000000-0000-0000-0000-000000000001');
select test.eq(public.admin_recount_project(:'cp'), 2, 'an admin recount covers every enrolled student');
reset role;
select test.eq((select count(*) from public.audit_logs where action = 'PROJECT_RECOUNT'), 1::bigint, 'a recount is written to the audit log');
rollback;

------------------------------------------------------------------ creating submissions: rules of spec 7.2
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 4) as cp \gset
select test.start('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as a \gset
select test.eq((select status::text from public.submissions where id = :'a'), 'TESTING', 'a started submission moves through the pipeline');
select test.throws($$select public.create_submission('c4000000-0000-0000-0000-000000000001', '$$ || test.task(:'cp', 1) || $$', 'https://github.com/x/y', '$$ || test.sha() || $$')$$, 'TS409', 'a second submission while one is grading is refused (TASK_ALREADY_GRADING)');
select test.start('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 2));
select test.start('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 3));
select test.throws($$select public.create_submission('c4000000-0000-0000-0000-000000000001', '$$ || test.task(:'cp', 4) || $$', 'https://github.com/x/y', '$$ || test.sha() || $$')$$, 'TS429', 'a fourth concurrent submission is refused (TOO_MANY_ACTIVE_SUBMISSIONS)');
select test.eq((select count(*) from public.submissions where student_id = 'c4000000-0000-0000-0000-000000000002'), 0::bigint, 'another student is not affected by the limit');
select test.finish(:'a', 4);
select test.throws($$select public.create_submission('c4000000-0000-0000-0000-000000000001', '$$ || test.task(:'cp', 1) || $$', 'https://github.com/x/y', '$$ || test.sha() || $$')$$, 'TS429', 'resubmitting the same task inside the cooldown is refused (COOLDOWN_ACTIVE)');
rollback;

begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 4) as done \gset
select test.sha() as same \gset
-- Idempotency: the same commit as a finished attempt returns that attempt instead of a new job (7.3.1).
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 2) as other \gset
select test.eq((select count(*) from public.submissions), 2::bigint, 'two different commits are two submissions');
select test.eq(public.create_submission('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 'https://github.com/x/y', (select commit_sha from public.submissions where id = :'done')), :'done'::uuid, 'the same commit returns the existing result');
select test.eq((select count(*) from public.submissions), 2::bigint, 'and creates no new job');
-- FETCH_FAILED and SYSTEM_ERROR are not attempts.
select test.start('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as failing \gset
update public.submissions set status = 'QUEUED' where id = :'failing';
update public.submissions set status = 'FETCHING' where id = :'failing';
update public.submissions set status = 'FETCH_FAILED', error_code = 'REPO_NOT_FOUND' where id = :'failing';
select test.eq((select attempt_no from public.submissions where id = :'failing'), 3, 'the failing attempt had its own number');
select test.start('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as retry \gset
select test.eq((select attempt_no from public.submissions where id = :'retry'), 3, 'a fetch failure does not use up an attempt');
rollback;

begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
update public.profiles set status = 'SUSPENDED', suspension_reason = 'test' where id = 'c4000000-0000-0000-0000-000000000002';
select test.throws($$select test.start('c4000000-0000-0000-0000-000000000002', '$$ || test.task(:'cp', 1) || $$')$$, 'TS403', 'a suspended student cannot submit (ACCOUNT_SUSPENDED)');
select test.throws($$select test.start('c4000000-0000-0000-0000-000000000003', '$$ || test.task(:'cp', 1) || $$')$$, 'TS403', 'a student of another cohort cannot submit (FORBIDDEN_COHORT)');
select test.throws($$select test.start('b4000000-0000-0000-0000-000000000001', '$$ || test.task(:'cp', 1) || $$')$$, 'TS403', 'a moderator cannot submit');
update public.cohort_projects set unlock_at = now() + interval '1 day', phase1_ends_at = now() + interval '2 days', phase2_ends_at = now() + interval '3 days' where id = :'cp';
select test.throws($$select test.start('c4000000-0000-0000-0000-000000000001', '$$ || test.task(:'cp', 1) || $$')$$, 'TS423', 'a locked project cannot be submitted to (PROJECT_LOCKED)');
update public.cohort_projects set unlock_at = now() - interval '1 hour', phase1_ends_at = now() + interval '1 hour' where id = :'cp';
update public.tasks set status = 'DRAFT' where id = test.task(:'cp', 1);
select test.throws($$select test.start('c4000000-0000-0000-0000-000000000001', '$$ || test.task(:'cp', 1) || $$')$$, 'TS404', 'an unpublished task cannot be submitted to');
update public.tasks set status = 'PUBLISHED' where id = test.task(:'cp', 1);
update public.enrollments set status = 'DROPPED' where student_id = 'c4000000-0000-0000-0000-000000000001';
select test.throws($$select test.start('c4000000-0000-0000-0000-000000000001', '$$ || test.task(:'cp', 1) || $$')$$, 'TS403', 'a dropped student cannot submit');
rollback;

begin; reset role;
-- Peer tasks are queued for review and have no phase until their review is submitted (6.2, vector 25).
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
update public.tasks set judging_mode = 'PEER' where id = test.task(:'cp', 1);
select public.create_submission('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 'https://github.com/x/y', test.sha()) as peer \gset
select test.eq((select status::text || ' ' || coalesce(phase::text, 'no phase') from public.submissions where id = :'peer'), 'SUBMITTED no phase', 'a peer submission starts as SUBMITTED with no phase');
update public.submissions set status = 'AWAITING_REVIEW' where id = :'peer';
select test.throws($$select public.complete_arbiter_submission('$$ || :'peer' || $$', '[]')$$, 'TS409', 'only ARBITER submissions are completed by the grader');
rollback;

------------------------------------------------------------------ status machine
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select public.create_submission('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 'https://github.com/x/y', test.sha()) as s \gset
select test.throws($$update public.submissions set status = 'COMPLETED' where id = '$$ || :'s' || $$'$$, '23514', 'QUEUED cannot jump to COMPLETED');
select test.throws($$update public.submissions set status = 'IN_REVIEW' where id = '$$ || :'s' || $$'$$, '23514', 'an Arbiter submission cannot enter review states');
update public.submissions set status = 'FETCHING' where id = :'s';
select test.eq((select started_at is not null from public.submissions where id = :'s'), true, 'started_at is set on FETCHING');
update public.submissions set status = 'SYSTEM_ERROR' where id = :'s';
select test.eq((select finished_at is not null from public.submissions where id = :'s'), true, 'finished_at is set on a terminal state');
select test.throws($$update public.submissions set status = 'QUEUED' where id = '$$ || :'s' || $$'$$, '23514', 'a terminal submission can never change state');
select test.throws($$update public.submissions set commit_sha = '$$ || test.sha() || $$' where id = '$$ || :'s' || $$'$$, '23514', 'the graded commit is immutable');
select test.throws($$delete from public.submissions where id = '$$ || :'s' || $$'$$, '42501', 'submissions are never deleted');
select test.eq(public.submission_transition_allowed('ARBITER', 'TESTING', 'QUEUED'), true, 'a stuck job can return to QUEUED');
select test.eq(public.submission_transition_allowed('MODERATOR', 'SUBMITTED', 'AWAITING_REVIEW'), true, 'moderator tasks follow the review path');
select test.eq(public.submission_transition_allowed('PEER', 'REVIEWED', 'IN_REVIEW'), false, 'a reviewed submission cannot be reopened');
rollback;

------------------------------------------------------------------ grader validation
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cp \gset
select test.start('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1)) as s \gset
select test.throws($$select public.complete_arbiter_submission('$$ || :'s' || $$', '[]')$$, 'TS400', 'results must cover every test case');
select test.throws($$select public.complete_arbiter_submission('$$ || :'s' || $$', '{"a":1}')$$, 'TS400', 'results must be an array');
select test.eq((select status::text from public.submissions where id = :'s'), 'TESTING', 'a rejected result leaves the submission untouched');
select test.finish(:'s', 4);
select test.throws($$select public.complete_arbiter_submission('$$ || :'s' || $$', '[]')$$, 'TS409', 'a finished submission cannot be graded twice');
rollback;

------------------------------------------------------------------ isolation and privacy (RLS)
begin; reset role;
update public.settings set value = '0' where key = 'submission_cooldown_seconds';
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1) as cpa \gset
select test.mk_cp('f4000000-0000-0000-0000-000000000002', 1, 1) as cpb \gset
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cpa', 1), 4) as s1 \gset
select test.grade('c4000000-0000-0000-0000-000000000002', test.task(:'cpa', 1), 2) as s2 \gset
select test.grade('c4000000-0000-0000-0000-000000000003', test.task(:'cpb', 1), 3) as s3 \gset
select test.phase(:'cpa', 2);
select public.run_deadline_counting();

select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(test.count('select 1 from public.submissions'), 1::bigint, 'a student sees only their own submissions');
select test.eq(test.count('select 1 from public.task_scores'), 1::bigint, 'a student sees only their own task scores');
select test.eq(test.count('select 1 from public.project_scores'), 1::bigint, 'a student sees only their own project scores');
select test.eq(test.count('select 1 from public.cumulative_scores'), 1::bigint, 'a student sees only their own cumulative score');
select test.eq(test.count('select 1 from public.submission_test_results'), 0::bigint, 'a student cannot read raw test results directly');
select test.throws($$insert into public.submissions (task_id, cohort_project_id, student_id, github_username, repo_url, commit_sha, status) values (gen_random_uuid(), gen_random_uuid(), 'c4000000-0000-0000-0000-000000000001', 'x', 'https://github.com/a/b', '0000000000000000000000000000000000000000', 'QUEUED')$$, '42501', 'a student cannot insert submissions');
select test.throws($$update public.submissions set final_score = 100$$, '42501', 'a student cannot edit a score');
select test.throws($$delete from public.task_scores$$, '42501', 'a student cannot delete scores');
select test.throws($$update public.cumulative_scores set score_out_of_200 = 200$$, '42501', 'a student cannot raise their own cumulative score');
select test.throws($$select public.create_submission('c4000000-0000-0000-0000-000000000001', gen_random_uuid(), 'https://github.com/a/b', '0000000000000000000000000000000000000000')$$, '42501', 'a student cannot call the service-only submit function');
select test.throws($$select public.complete_arbiter_submission(gen_random_uuid(), '[]')$$, '42501', 'a student cannot grade');
select test.throws($$select public.count_project('c4000000-0000-0000-0000-000000000001', gen_random_uuid(), 'ALL')$$, '42501', 'a student cannot count a project directly');
select test.throws($$select public.run_deadline_counting()$$, '42501', 'a student cannot run the deadline job');
select test.throws($$select * from public.my_submission_results('$$ || :'s2' || $$')$$, 'TS404', 'a student cannot read another student''s results');
select test.throws($$select * from public.my_submission_results('$$ || :'s3' || $$')$$, 'TS404', 'a student cannot read results from another cohort');
select test.throws($$select public.refresh_cumulative_score('$$ || :'cpb' || $$')$$, 'TS404', 'a student cannot refresh a project of another cohort');
select test.throws($$select public.refresh_cumulative_score('$$ || :'cpa' || $$')$$, 'TS409', 'Refresh is refused before Phase 3');

select test.as_user('c4000000-0000-0000-0000-000000000003');
select test.eq(test.count('select 1 from public.submissions'), 1::bigint, 'a student of the other cohort sees only their own');
select test.eq(test.count($$select 1 from public.submissions where student_id <> 'c4000000-0000-0000-0000-000000000003'$$), 0::bigint, 'and none of cohort A');

select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.eq(test.count('select 1 from public.submissions'), 2::bigint, 'Moderator A sees both students of cohort A');
select test.eq(test.count('select 1 from public.project_scores'), 2::bigint, 'Moderator A sees cohort A project scores');
select test.eq(test.count('select 1 from public.cumulative_scores'), 2::bigint, 'Moderator A sees cohort A cumulative scores');
select test.eq(test.count($$select 1 from public.submissions where student_id = 'c4000000-0000-0000-0000-000000000003'$$), 0::bigint, 'Moderator A cannot see cohort B');
select test.eq(test.count('select 1 from public.submission_test_results'), 8::bigint, 'Moderator A reads raw results for their cohort course');

select test.as_user('b4000000-0000-0000-0000-000000000002');
select test.eq(test.count('select 1 from public.submissions'), 1::bigint, 'Moderator B sees only cohort B');
select test.throws($$select * from public.my_submission_results('$$ || :'s1' || $$')$$, 'TS404', 'a moderator cannot read results of a cohort they are not assigned to');

select test.as_user('a4000000-0000-0000-0000-000000000001');
select test.eq(test.count('select 1 from public.submissions'), 3::bigint, 'an admin sees every submission');
select test.eq(test.count('select 1 from public.cumulative_scores'), 2::bigint, 'an admin sees every cumulative score (cohort B is still in Phase 1, so it has none)');

select test.as_anon();
select test.throws($$select 1 from public.submissions$$, '42501', 'anonymous users cannot read submissions');
select test.throws($$select 1 from public.cumulative_scores$$, '42501', 'anonymous users cannot read scores');
select test.throws($$select public.refresh_cumulative_score(gen_random_uuid())$$, '42501', 'anonymous users cannot call Refresh');
rollback;

------------------------------------------------------------------ hidden test cases never leave the database (spec 8.5)
begin; reset role;
select test.mk_cp('f4000000-0000-0000-0000-000000000001', 1, 1, 2) as cp \gset
update public.test_cases set is_visible = (sort_order = 1), input_spec = '{"in": "secret"}', expected_spec = '{"out": "secret"}' where task_id = test.task(:'cp', 1);
select test.grade('c4000000-0000-0000-0000-000000000001', test.task(:'cp', 1), 1) as s \gset

update public.tasks set show_test_cases = 'ALL' where id = test.task(:'cp', 1);
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(test.count($$select 1 from public.my_submission_results('$$ || :'s' || $$') where expected_spec is not null$$), 2::bigint, 'ALL shows every case with its details');
reset role;

update public.tasks set show_test_cases = 'SAMPLES_ONLY' where id = test.task(:'cp', 1);
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(test.count($$select 1 from public.my_submission_results('$$ || :'s' || $$')$$), 2::bigint, 'SAMPLES_ONLY still lists every case with pass or fail');
select test.eq(test.count($$select 1 from public.my_submission_results('$$ || :'s' || $$') where expected_spec is not null or input_spec is not null or actual_output is not null$$), 1::bigint, 'SAMPLES_ONLY gives details for the visible case only');
select test.eq(test.count($$select 1 from public.my_submission_results('$$ || :'s' || $$') where not is_visible and (expected_spec is not null or input_spec is not null or actual_output is not null or error is not null or runtime_ms is not null)$$), 0::bigint, 'a hidden case reveals nothing but its name and result');
reset role;

update public.tasks set show_test_cases = 'NONE' where id = test.task(:'cp', 1);
select test.as_user('c4000000-0000-0000-0000-000000000001');
select test.eq(test.count($$select 1 from public.my_submission_results('$$ || :'s' || $$')$$), 0::bigint, 'NONE shows no per-case results');
select test.eq((select tests_passed || '/' || tests_total from public.submissions where id = :'s'), '1/2', 'but the student still sees how many passed');
select test.as_user('b4000000-0000-0000-0000-000000000001');
select test.eq(test.count($$select 1 from public.my_submission_results('$$ || :'s' || $$') where expected_spec is not null$$), 2::bigint, 'staff always see full results');
rollback;

select 'ALL SUBMISSION AND SCORING DATABASE TESTS PASSED' as result;
