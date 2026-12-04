-- Phase 2, slice A: submissions, status machine, scoring engine (spec 6, 7.2, 7.3, 8.5).
-- Reference implementation of the same formulas: codehackademy-shared/src/scoring (checked against spec 19.2 vectors).
--
-- Error convention: functions raise with MESSAGE = the API error code (spec 17) and a custom SQLSTATE the Edge Functions map
-- to HTTP: TS400 validation, TS403 forbidden, TS404 not found, TS409 conflict, TS423 locked, TS429 rate limited.
-- Writes to submissions and score tables happen only through the SECURITY DEFINER functions below (service_role or a
-- narrowly checked student/admin RPC); authenticated users have SELECT only, behind RLS.

------------------------------------------------------------------ types
create type public.submission_status as enum (
  'QUEUED', 'FETCHING', 'TESTING', 'ANALYZING', 'COMPLETED',           -- ARBITER pipeline
  'SUBMITTED', 'AWAITING_REVIEW', 'IN_REVIEW', 'REVIEWED',             -- PEER and MODERATOR
  'FETCH_FAILED', 'SYSTEM_ERROR', 'CANCELLED');
create type public.judged_by_kind as enum ('ARBITER', 'PEER', 'MODERATOR');
create type public.counted_stage as enum ('NONE', 'PHASE1', 'PHASE2', 'ALL');

------------------------------------------------------------------ tables
create table public.submissions (
  id uuid primary key default gen_random_uuid(),
  task_id uuid not null references public.tasks (id) on delete restrict,
  cohort_project_id uuid not null references public.cohort_projects (id) on delete restrict,
  student_id uuid not null references public.profiles (id) on delete restrict,
  github_username text not null,
  repo_url text not null check (repo_url ~ '^https://github\.com/[^/\s]+/[^/\s]+/?$'),
  commit_sha text not null check (commit_sha ~ '^[0-9a-f]{40}$'),
  status public.submission_status not null,
  phase smallint check (phase between 1 and 3),            -- fixed at queued_at; for PEER tasks set when the review is submitted
  raw_score numeric(5,2) check (raw_score between 0 and 100),
  phase_multiplier numeric(4,2) check (phase_multiplier in (1.00, 0.90, 0.75)),
  final_score numeric(5,2) check (final_score between 0 and 100),
  tests_passed integer check (tests_passed >= 0),
  tests_total integer check (tests_total >= 0),
  judged_by_kind public.judged_by_kind,
  judged_by_user_id uuid references public.profiles (id) on delete set null,   -- empty for Arbiter
  judged_at timestamptz,
  queued_at timestamptz not null default now(),
  started_at timestamptz,
  finished_at timestamptz,
  error_code text,
  error_message text check (char_length(error_message) <= 2000),
  attempt_no integer not null default 1 check (attempt_no >= 1),
  created_at timestamptz not null default now(),
  constraint submissions_tests_check check (tests_passed is null or tests_total is null or tests_passed <= tests_total)
);
create index submissions_student_task_idx on public.submissions (student_id, task_id, queued_at desc);
create index submissions_cp_idx on public.submissions (cohort_project_id, student_id);
-- At most one non-terminal submission per student and task (spec 7.2.1). This index is what makes concurrent submits safe.
create unique index submissions_one_active_per_task on public.submissions (student_id, task_id)
  where status in ('QUEUED', 'FETCHING', 'TESTING', 'ANALYZING', 'SUBMITTED', 'AWAITING_REVIEW', 'IN_REVIEW');

create table public.submission_test_results (
  id uuid primary key default gen_random_uuid(),
  submission_id uuid not null references public.submissions (id) on delete cascade,
  test_case_id uuid not null references public.test_cases (id) on delete restrict,
  passed boolean not null,
  actual_output text check (char_length(actual_output) <= 20000),   -- truncated by the grader
  error text check (char_length(error) <= 4000),
  runtime_ms integer check (runtime_ms >= 0),
  memory_kb integer check (memory_kb >= 0),
  unique (submission_id, test_case_id)
);

-- Best result per student per task (spec 6.3).
create table public.task_scores (
  student_id uuid not null references public.profiles (id) on delete cascade,
  cohort_project_id uuid not null references public.cohort_projects (id) on delete cascade,
  task_id uuid not null references public.tasks (id) on delete cascade,
  best_submission_id uuid references public.submissions (id) on delete set null,
  final_score numeric(5,2) not null check (final_score between 0 and 100),
  updated_at timestamptz not null default now(),
  primary key (student_id, cohort_project_id, task_id)
);

create table public.project_scores (
  student_id uuid not null references public.profiles (id) on delete cascade,
  cohort_project_id uuid not null references public.cohort_projects (id) on delete cascade,
  live_score numeric(6,2) not null default 0 check (live_score between 0 and 200),
  counted_score numeric(6,2) check (counted_score between 0 and 200),     -- empty until first counted
  counted_stage public.counted_stage not null default 'NONE',
  counted_at timestamptz,
  updated_at timestamptz not null default now(),
  primary key (student_id, cohort_project_id)
);

-- One row per student per cohort course. There is deliberately no combined figure across courses (spec 6.5).
create table public.cumulative_scores (
  student_id uuid not null references public.profiles (id) on delete cascade,
  cohort_course_id uuid not null references public.cohort_courses (id) on delete cascade,
  score_out_of_200 numeric(6,2) not null default 0 check (score_out_of_200 between 0 and 200),
  percentage numeric(5,2) not null default 0 check (percentage between 0 and 100),
  updated_at timestamptz not null default now(),
  primary key (student_id, cohort_course_id)
);

------------------------------------------------------------------ small helpers
create function public.stage_rank(p_stage public.counted_stage) returns integer language sql immutable as $$
  select case p_stage when 'NONE' then 0 when 'PHASE1' then 1 when 'PHASE2' then 2 else 3 end
$$;

create function public.setting_int(p_key text, p_default integer) returns integer language sql stable security definer set search_path = public as $$
  select coalesce((select (value #>> '{}')::integer from public.settings where key = p_key), p_default)
$$;

create function public.cohort_course_of_project(p_cp uuid) returns uuid language sql stable security definer set search_path = public as $$
  select cohort_course_id from public.cohort_projects where id = p_cp
$$;

-- Phase of an instant for a cohort project (spec 6.2): up to and including each deadline.
create function public.phase_at(p_cp uuid, p_at timestamptz) returns smallint language sql stable security definer set search_path = public as $$
  select (case when p_at <= phase1_ends_at then 1 when p_at <= phase2_ends_at then 2 else 3 end)::smallint
  from public.cohort_projects where id = p_cp
$$;

create function public.phase_multiplier(p_phase smallint) returns numeric language sql immutable as $$
  select case p_phase when 1 then 1.00 when 2 then 0.90 else 0.75 end
$$;

------------------------------------------------------------------ status machine (spec 7.3)
create function public.submission_is_terminal(p_status public.submission_status) returns boolean language sql immutable as $$
  select p_status in ('COMPLETED', 'FETCH_FAILED', 'REVIEWED', 'SYSTEM_ERROR', 'CANCELLED')
$$;

create function public.submission_transition_allowed(p_mode public.judging_mode, p_from public.submission_status, p_to public.submission_status)
returns boolean language sql immutable as $$
  select case
    when public.submission_is_terminal(p_from) then false
    when p_to = 'SYSTEM_ERROR' then true                              -- any non-terminal state (platform fault)
    when p_mode = 'ARBITER' then
      (p_from, p_to) in (('QUEUED', 'FETCHING'), ('QUEUED', 'CANCELLED'),
                         ('FETCHING', 'TESTING'), ('FETCHING', 'FETCH_FAILED'), ('FETCHING', 'QUEUED'),
                         ('TESTING', 'ANALYZING'), ('TESTING', 'COMPLETED'), ('TESTING', 'QUEUED'),
                         ('ANALYZING', 'COMPLETED'), ('ANALYZING', 'QUEUED'))   -- back to QUEUED: stuck-job sweeper / retry
    else
      (p_from, p_to) in (('SUBMITTED', 'AWAITING_REVIEW'), ('SUBMITTED', 'CANCELLED'),
                         ('AWAITING_REVIEW', 'IN_REVIEW'), ('AWAITING_REVIEW', 'REVIEWED'), ('AWAITING_REVIEW', 'CANCELLED'),
                         ('IN_REVIEW', 'REVIEWED'), ('IN_REVIEW', 'AWAITING_REVIEW'), ('IN_REVIEW', 'CANCELLED'))
  end
$$;

create function public.submissions_guard() returns trigger language plpgsql security definer set search_path = public as $$
declare v_mode public.judging_mode;
begin
  if new.student_id <> old.student_id or new.task_id <> old.task_id or new.cohort_project_id <> old.cohort_project_id
     or new.queued_at <> old.queued_at or new.commit_sha <> old.commit_sha or new.repo_url <> old.repo_url then
    raise exception 'submission identity, commit and queue time are immutable' using errcode = '23514';
  end if;
  if old.phase is not null and new.phase is distinct from old.phase then
    raise exception 'the phase of a submission is fixed once decided' using errcode = '23514';   -- spec 19.3: date edits never change it
  end if;
  if new.status <> old.status then
    select judging_mode into v_mode from public.tasks where id = new.task_id;
    if not public.submission_transition_allowed(v_mode, old.status, new.status) then
      raise exception 'illegal status transition % -> % for % task', old.status, new.status, v_mode using errcode = '23514';
    end if;
    if new.status = 'FETCHING' and new.started_at is null then new.started_at := now(); end if;
    if public.submission_is_terminal(new.status) and new.finished_at is null then new.finished_at := now(); end if;
  end if;
  return new;
end $$;
create trigger submissions_guard before update on public.submissions for each row execute function public.submissions_guard();

create function public.submissions_no_delete() returns trigger language plpgsql as $$
begin raise exception 'submissions are never deleted (they are the audit trail of grading)' using errcode = '42501'; end $$;
create trigger submissions_no_delete before delete on public.submissions for each row execute function public.submissions_no_delete();

------------------------------------------------------------------ recomputation (spec 6.6)
-- Live level: task_scores, then project_scores.live_score. Never incremented by hand; always recomputed from submissions.
create function public.recompute_live(p_student uuid, p_cp uuid) returns void language plpgsql security definer set search_path = public as $$
declare v_project uuid; v_n integer; v_sum numeric;
begin
  select project_id into v_project from public.cohort_projects where id = p_cp;
  if not found then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;

  with best as (
    select distinct on (s.task_id) s.task_id, s.id as submission_id, s.final_score
    from public.submissions s join public.tasks t on t.id = s.task_id
    where s.student_id = p_student and s.cohort_project_id = p_cp and t.status = 'PUBLISHED'
      and s.status in ('COMPLETED', 'REVIEWED') and s.final_score is not null
    order by s.task_id, s.final_score desc, s.finished_at asc nulls last, s.id),
  gone as (
    delete from public.task_scores ts
    where ts.student_id = p_student and ts.cohort_project_id = p_cp and not exists (select 1 from best b where b.task_id = ts.task_id))
  insert into public.task_scores (student_id, cohort_project_id, task_id, best_submission_id, final_score, updated_at)
  select p_student, p_cp, b.task_id, b.submission_id, b.final_score, now() from best b
  on conflict (student_id, cohort_project_id, task_id)
  do update set best_submission_id = excluded.best_submission_id, final_score = excluded.final_score, updated_at = now();

  select count(*) into v_n from public.tasks where project_id = v_project and status = 'PUBLISHED';
  select coalesce(sum(ts.final_score), 0) into v_sum
  from public.task_scores ts join public.tasks t on t.id = ts.task_id
  where ts.student_id = p_student and ts.cohort_project_id = p_cp and t.status = 'PUBLISHED';

  insert into public.project_scores (student_id, cohort_project_id, live_score, updated_at)
  values (p_student, p_cp, case when v_n = 0 then 0 else round(2 * v_sum / v_n, 2) end, now())
  on conflict (student_id, cohort_project_id)
  do update set live_score = excluded.live_score, updated_at = now();     -- counted_* is untouched at this level
end $$;

-- cumulative = sum(counted * weight) / sum(weight) over counted projects whose phase1_ends_at has passed (spec 6.5).
create function public.recompute_cumulative(p_student uuid, p_cc uuid) returns void language plpgsql security definer set search_path = public as $$
declare v_score numeric;
begin
  select coalesce(round(sum(ps.counted_score * p.weight) / nullif(sum(p.weight), 0), 2), 0) into v_score
  from public.cohort_projects cp
  join public.projects p on p.id = cp.project_id
  join public.project_scores ps on ps.cohort_project_id = cp.id and ps.student_id = p_student
  where cp.cohort_course_id = p_cc and ps.counted_score is not null and cp.phase1_ends_at < now();

  insert into public.cumulative_scores (student_id, cohort_course_id, score_out_of_200, percentage, updated_at)
  values (p_student, p_cc, v_score, round(v_score / 2, 2), now())
  on conflict (student_id, cohort_course_id)
  do update set score_out_of_200 = excluded.score_out_of_200, percentage = excluded.percentage, updated_at = now();
end $$;

-- Counted level: counted_score at a stage, then the cumulative score, in the caller's transaction (spec 6.5, 6.6).
create function public.count_project(p_student uuid, p_cp uuid, p_stage public.counted_stage) returns void language plpgsql security definer set search_path = public as $$
declare v_project uuid; v_cc uuid; v_n integer; v_sum numeric; v_max smallint;
begin
  if p_stage = 'NONE' then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;
  select project_id, cohort_course_id into v_project, v_cc from public.cohort_projects where id = p_cp;
  if not found then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  v_max := case p_stage when 'PHASE1' then 1 when 'PHASE2' then 2 else 3 end;

  perform public.recompute_live(p_student, p_cp);       -- guarantees the project_scores row exists and is current
  select count(*) into v_n from public.tasks where project_id = v_project and status = 'PUBLISHED';
  select coalesce(sum(best), 0) into v_sum from (
    select max(s.final_score) as best
    from public.submissions s join public.tasks t on t.id = s.task_id
    where s.student_id = p_student and s.cohort_project_id = p_cp and t.status = 'PUBLISHED'
      and s.status in ('COMPLETED', 'REVIEWED') and s.final_score is not null and s.phase <= v_max
    group by s.task_id) b;

  update public.project_scores
  set counted_score = case when v_n = 0 then 0 else round(2 * v_sum / v_n, 2) end,
      counted_stage = p_stage, counted_at = now(), updated_at = now()
  where student_id = p_student and cohort_project_id = p_cp;
  perform public.recompute_cumulative(p_student, v_cc);
end $$;

-- Deadline counting (spec 6.5.1-2, 6.6). Idempotent: only students whose counted stage is below the stage now due are
-- touched, and a student already at ALL (Phase 3 refresh) is never moved back. Reads the dates every run, so editing
-- a date needs no re-scheduling. Scheduled every minute by pg_cron (below).
create function public.run_deadline_counting() returns integer language plpgsql security definer set search_path = public as $$
declare r record; n integer := 0;
begin
  for r in
    select cp.id as cp_id, e.student_id,
           (case when cp.phase2_ends_at < now() then 'PHASE2' else 'PHASE1' end)::public.counted_stage as target
    from public.cohort_projects cp
    join public.cohort_courses cc on cc.id = cp.cohort_course_id
    join public.cohorts co on co.id = cc.cohort_id and co.status <> 'DRAFT'
    join public.enrollments e on e.cohort_course_id = cc.id and e.status = 'ACTIVE'
    left join public.project_scores ps on ps.student_id = e.student_id and ps.cohort_project_id = cp.id
    where cp.phase1_ends_at < now()
      and public.stage_rank(coalesce(ps.counted_stage, 'NONE')) < (case when cp.phase2_ends_at < now() then 2 else 1 end)
    order by cp.id, e.student_id
  loop
    perform public.count_project(r.student_id, r.cp_id, r.target);
    n := n + 1;
  end loop;
  return n;
end $$;

------------------------------------------------------------------ creating a submission (spec 7.2)
-- Called by the submit Edge Function (service_role) after it has resolved the latest commit on GitHub (spec 7.2.5), so
-- the graded SHA is never taken from the browser. Idempotent per commit (7.3.1) unless the earlier attempt failed.
create function public.create_submission(p_student uuid, p_task uuid, p_repo_url text, p_commit_sha text) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_profile public.profiles; v_task public.tasks; v_cp public.cohort_projects; v_status public.submission_status;
  v_id uuid; v_now timestamptz := now(); v_attempt integer;
begin
  select * into v_profile from public.profiles where id = p_student and role = 'STUDENT';
  if not found then raise exception 'FORBIDDEN' using errcode = 'TS403'; end if;
  if v_profile.status <> 'ACTIVE' then raise exception 'ACCOUNT_SUSPENDED' using errcode = 'TS403'; end if;
  if v_profile.github_username is null then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;

  select t.* into v_task from public.tasks t join public.projects p on p.id = t.project_id
  where t.id = p_task and t.status = 'PUBLISHED' and p.status = 'PUBLISHED';
  if not found then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;

  -- The student's own cohort project for this task: active enrolment in an active cohort running the course.
  select cp.* into v_cp
  from public.cohort_projects cp
  join public.cohort_courses cc on cc.id = cp.cohort_course_id
  join public.cohorts co on co.id = cc.cohort_id and co.status = 'ACTIVE'
  join public.enrollments e on e.cohort_course_id = cc.id and e.student_id = p_student and e.status = 'ACTIVE'
  where cp.project_id = v_task.project_id
  limit 1;
  if not found then raise exception 'FORBIDDEN_COHORT' using errcode = 'TS403'; end if;
  if v_cp.unlock_at > v_now then raise exception 'PROJECT_LOCKED' using errcode = 'TS423'; end if;

  perform pg_advisory_xact_lock(hashtextextended(p_student::text || p_task::text, 0));   -- serialises this student's submits for this task

  if exists (select 1 from public.submissions where student_id = p_student and task_id = p_task
             and not public.submission_is_terminal(status)) then
    raise exception 'TASK_ALREADY_GRADING' using errcode = 'TS409';
  end if;
  -- Same commit as an earlier real attempt: return it instead of creating a new job (FETCH_FAILED, SYSTEM_ERROR and CANCELLED do not count).
  select id into v_id from public.submissions
  where student_id = p_student and task_id = p_task and commit_sha = p_commit_sha and status in ('COMPLETED', 'REVIEWED')
  order by queued_at desc limit 1;
  if found then return v_id; end if;

  if (select count(*) from public.submissions where student_id = p_student and not public.submission_is_terminal(status))
       >= public.setting_int('max_concurrent_submissions', 3) then
    raise exception 'TOO_MANY_ACTIVE_SUBMISSIONS' using errcode = 'TS429';
  end if;
  if exists (select 1 from public.submissions where student_id = p_student and task_id = p_task
             and queued_at > v_now - make_interval(secs => public.setting_int('submission_cooldown_seconds', 30))) then
    raise exception 'COOLDOWN_ACTIVE' using errcode = 'TS429';
  end if;

  select count(*) + 1 into v_attempt from public.submissions
  where student_id = p_student and task_id = p_task and status not in ('FETCH_FAILED', 'SYSTEM_ERROR', 'CANCELLED');
  v_status := case when v_task.judging_mode = 'ARBITER' then 'QUEUED' else 'SUBMITTED' end;

  insert into public.submissions (task_id, cohort_project_id, student_id, github_username, repo_url, commit_sha, status, phase, queued_at, attempt_no)
  values (p_task, v_cp.id, p_student, v_profile.github_username, p_repo_url, p_commit_sha, v_status,
          case when v_task.judging_mode = 'PEER' then null else public.phase_at(v_cp.id, v_now) end,   -- spec 6.2: peer phase is decided at review time
          v_now, v_attempt)
  returning id into v_id;
  return v_id;
exception when unique_violation then
  raise exception 'TASK_ALREADY_GRADING' using errcode = 'TS409';
end $$;

------------------------------------------------------------------ completing an ARBITER submission (spec 6.1, 6.3, 6.5.4)
-- p_results: [{"test_case_id": uuid, "passed": bool, "actual_output": text, "error": text, "runtime_ms": int, "memory_kb": int}]
-- One entry per test case of the task. Score, phase multiplier, task and project scores are all set in one transaction.
create function public.complete_arbiter_submission(p_submission uuid, p_results jsonb, p_judged_at timestamptz default now()) returns void
language plpgsql security definer set search_path = public as $$
declare
  s public.submissions; v_mode public.judging_mode; v_total numeric; v_passed numeric; v_n integer; v_np integer; v_raw numeric;
  v_mult numeric; v_stage public.counted_stage; v_cur public.counted_stage; v_deadline timestamptz; v_cp public.cohort_projects;
begin
  select * into s from public.submissions where id = p_submission for update;
  if not found then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  select judging_mode into v_mode from public.tasks where id = s.task_id;
  if v_mode <> 'ARBITER' or s.status not in ('TESTING', 'ANALYZING') then
    raise exception 'CONFLICT' using errcode = 'TS409';
  end if;
  if jsonb_typeof(p_results) <> 'array' then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;

  create temp table if not exists _res (test_case_id uuid, passed boolean, actual_output text, error text, runtime_ms integer, memory_kb integer) on commit drop;
  truncate _res;
  insert into _res select (x ->> 'test_case_id')::uuid, (x ->> 'passed')::boolean, left(x ->> 'actual_output', 20000), left(x ->> 'error', 4000),
                          (x ->> 'runtime_ms')::integer, (x ->> 'memory_kb')::integer
  from jsonb_array_elements(p_results) x;

  select count(*), coalesce(sum(tc.weight), 0) into v_n, v_total from public.test_cases tc where tc.task_id = s.task_id;
  if v_n = 0 then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;       -- spec 6.1: no test cases, no score
  if (select count(*) from _res) <> v_n or (select count(distinct r.test_case_id) from _res r join public.test_cases tc on tc.id = r.test_case_id and tc.task_id = s.task_id) <> v_n then
    raise exception 'VALIDATION_FAILED' using errcode = 'TS400';                                -- every case of this task, exactly once
  end if;

  insert into public.submission_test_results (submission_id, test_case_id, passed, actual_output, error, runtime_ms, memory_kb)
  select p_submission, test_case_id, passed, actual_output, error, runtime_ms, memory_kb from _res;

  select coalesce(sum(tc.weight) filter (where r.passed), 0), count(*) filter (where r.passed) into v_passed, v_np
  from _res r join public.test_cases tc on tc.id = r.test_case_id;
  v_raw := round(100 * v_passed / v_total, 2);
  v_mult := public.phase_multiplier(s.phase);

  update public.submissions
  set raw_score = v_raw, phase_multiplier = v_mult, final_score = round(v_raw * v_mult, 2), tests_passed = v_np, tests_total = v_n,
      judged_by_kind = 'ARBITER', judged_by_user_id = null, judged_at = p_judged_at, status = 'COMPLETED', finished_at = now()
  where id = p_submission;

  perform public.recompute_live(s.student_id, s.cohort_project_id);

  -- Late grading (6.5.4): a Phase 1 or 2 submission finishing after its own deadline re-counts the project at its current stage.
  select * into v_cp from public.cohort_projects where id = s.cohort_project_id;
  if s.phase in (1, 2) then
    v_deadline := case s.phase when 1 then v_cp.phase1_ends_at else v_cp.phase2_ends_at end;
    if now() > v_deadline then
      select counted_stage into v_cur from public.project_scores where student_id = s.student_id and cohort_project_id = s.cohort_project_id;
      v_stage := (case when now() > v_cp.phase2_ends_at then 'PHASE2' else 'PHASE1' end)::public.counted_stage;
      if public.stage_rank(coalesce(v_cur, 'NONE')) > public.stage_rank(v_stage) then v_stage := v_cur; end if;
      perform public.count_project(s.student_id, s.cohort_project_id, v_stage);
    end if;
  end if;
end $$;

------------------------------------------------------------------ student, moderator and admin entry points
-- Test results with the server-side visibility rules of spec 8.5. Hidden expected values never leave the database.
create function public.my_submission_results(p_submission uuid)
returns table (test_case_id uuid, name text, passed boolean, is_visible boolean, input_spec jsonb, expected_spec jsonb, actual_output text, error text, runtime_ms integer)
language plpgsql stable security definer set search_path = public as $$
declare s public.submissions; v_show public.show_test_cases;
begin
  select * into s from public.submissions where id = p_submission;
  if not found or not (s.student_id = auth.uid() or public.is_admin() or public.moderates_cohort_course(public.cohort_course_of_project(s.cohort_project_id))) then
    raise exception 'NOT_FOUND' using errcode = 'TS404';       -- no difference between "missing" and "not yours"
  end if;
  select show_test_cases into v_show from public.tasks where id = s.task_id;
  -- Staff see everything; the student's own view follows the task setting.
  if s.student_id = auth.uid() and not public.is_admin() and not public.moderates_cohort_course(public.cohort_course_of_project(s.cohort_project_id)) then
    if v_show = 'NONE' then return; end if;
    return query
      select tc.id, tc.name, r.passed, tc.is_visible,
             case when v_show = 'ALL' or tc.is_visible then tc.input_spec end,
             case when v_show = 'ALL' or tc.is_visible then tc.expected_spec end,
             case when v_show = 'ALL' or tc.is_visible then r.actual_output end,
             case when v_show = 'ALL' or tc.is_visible then r.error end,
             case when v_show = 'ALL' or tc.is_visible then r.runtime_ms end
      from public.submission_test_results r join public.test_cases tc on tc.id = r.test_case_id
      where r.submission_id = p_submission order by tc.sort_order, tc.name;
  else
    return query
      select tc.id, tc.name, r.passed, tc.is_visible, tc.input_spec, tc.expected_spec, r.actual_output, r.error, r.runtime_ms
      from public.submission_test_results r join public.test_cases tc on tc.id = r.test_case_id
      where r.submission_id = p_submission order by tc.sort_order, tc.name;
  end if;
end $$;

-- "Refresh cumulative score" (spec 6.5.3): Phase 3 only, counts every submission (stage ALL).
create function public.refresh_cumulative_score(p_cp uuid) returns void language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); v_cp public.cohort_projects;
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  select * into v_cp from public.cohort_projects where id = p_cp;
  if not found or not exists (
      select 1 from public.enrollments e join public.cohort_courses cc on cc.id = e.cohort_course_id join public.cohorts co on co.id = cc.cohort_id
      where e.student_id = v_me and e.cohort_course_id = v_cp.cohort_course_id and e.status = 'ACTIVE' and co.status = 'ACTIVE') then
    raise exception 'NOT_FOUND' using errcode = 'TS404';
  end if;
  if now() <= v_cp.phase2_ends_at then raise exception 'CONFLICT' using errcode = 'TS409'; end if;   -- Phases 1 and 2 are counted by the deadline job
  perform public.count_project(v_me, p_cp, 'ALL');
end $$;

-- Admin "Recount" (spec 6.6): recompute live and counted scores for every enrolled student at their current stage.
create function public.admin_recount_project(p_cp uuid) returns integer language plpgsql security definer set search_path = public as $$
declare v_cp public.cohort_projects; r record; v_stage public.counted_stage; n integer := 0;
begin
  perform public.require_admin();
  select * into v_cp from public.cohort_projects where id = p_cp;
  if not found then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  for r in
    select e.student_id, coalesce(ps.counted_stage, 'NONE') as cur
    from public.enrollments e left join public.project_scores ps on ps.student_id = e.student_id and ps.cohort_project_id = p_cp
    where e.cohort_course_id = v_cp.cohort_course_id and e.status = 'ACTIVE' order by e.student_id
  loop
    v_stage := (case when now() > v_cp.phase2_ends_at then 'PHASE2' when now() > v_cp.phase1_ends_at then 'PHASE1' else 'NONE' end)::public.counted_stage;
    if public.stage_rank(r.cur) > public.stage_rank(v_stage) then v_stage := r.cur; end if;
    if v_stage = 'NONE' then perform public.recompute_live(r.student_id, p_cp);
    else perform public.count_project(r.student_id, p_cp, v_stage); end if;
    n := n + 1;
  end loop;
  insert into public.audit_logs (actor_id, action, entity_type, entity_id, after_json)
  values (auth.uid(), 'PROJECT_RECOUNT', 'cohort_projects', p_cp::text, jsonb_build_object('students', n));
  return n;
end $$;

-- Changing a project weight recomputes the cumulative score from existing counted scores; no counted_score changes (spec 6.6, 6.7).
create function public.projects_weight_changed() returns trigger language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if new.weight is distinct from old.weight then
    for r in select distinct e.student_id, cc.id as cc_id
             from public.cohort_courses cc join public.enrollments e on e.cohort_course_id = cc.id and e.status = 'ACTIVE'
             where cc.course_id = new.course_id loop
      perform public.recompute_cumulative(r.student_id, r.cc_id);
    end loop;
  end if;
  return null;
end $$;
create trigger projects_weight_changed after update of weight on public.projects for each row execute function public.projects_weight_changed();

------------------------------------------------------------------ row level security
alter table public.submissions enable row level security;
alter table public.submission_test_results enable row level security;
alter table public.task_scores enable row level security;
alter table public.project_scores enable row level security;
alter table public.cumulative_scores enable row level security;

-- Own rows; moderators only for cohort courses they are assigned to; admins everything. No write policies exist.
create policy submissions_select on public.submissions for select to authenticated using (
  student_id = auth.uid() or public.is_admin() or public.moderates_cohort_course(public.cohort_course_of_project(cohort_project_id)));
create policy task_scores_select on public.task_scores for select to authenticated using (
  student_id = auth.uid() or public.is_admin() or public.moderates_cohort_course(public.cohort_course_of_project(cohort_project_id)));
create policy project_scores_select on public.project_scores for select to authenticated using (
  student_id = auth.uid() or public.is_admin() or public.moderates_cohort_course(public.cohort_course_of_project(cohort_project_id)));
create policy cumulative_scores_select on public.cumulative_scores for select to authenticated using (
  student_id = auth.uid() or public.is_admin() or public.moderates_cohort_course(cohort_course_id));
-- Raw per-case results hold expected/actual values of hidden cases: staff only. Students use my_submission_results().
create policy submission_results_staff_select on public.submission_test_results for select to authenticated using (
  public.is_admin() or exists (select 1 from public.submissions s
    where s.id = submission_id and public.moderates_cohort_course(public.cohort_course_of_project(s.cohort_project_id))));

------------------------------------------------------------------ grants
revoke all on all functions in schema public from public;
grant select on public.submissions, public.submission_test_results, public.task_scores, public.project_scores, public.cumulative_scores to authenticated;
grant all on public.submissions, public.submission_test_results, public.task_scores, public.project_scores, public.cumulative_scores to service_role;
-- Pure helpers and the policy helpers used inside RLS expressions.
grant execute on function public.stage_rank(public.counted_stage), public.setting_int(text, integer), public.cohort_course_of_project(uuid),
  public.phase_at(uuid, timestamptz), public.phase_multiplier(smallint), public.submission_is_terminal(public.submission_status),
  public.submission_transition_allowed(public.judging_mode, public.submission_status, public.submission_status) to authenticated, service_role;
-- Callable by signed-in users, each re-checking identity and role inside.
grant execute on function public.my_submission_results(uuid), public.refresh_cumulative_score(uuid), public.admin_recount_project(uuid) to authenticated, service_role;
-- Trusted services only: the submit and grading Edge Functions and the cron job. Never callable from a browser.
grant execute on function public.create_submission(uuid, uuid, text, text), public.complete_arbiter_submission(uuid, jsonb, timestamptz),
  public.recompute_live(uuid, uuid), public.recompute_cumulative(uuid, uuid), public.count_project(uuid, uuid, public.counted_stage),
  public.run_deadline_counting() to service_role;

------------------------------------------------------------------ scheduling (only where the extensions exist)
-- Local test databases have neither; Supabase has both (enable pg_cron and Realtime in the project).
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('count-deadlines', '* * * * *', 'select public.run_deadline_counting()');   -- spec 6.6: every minute, idempotent
  end if;
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.submissions;                                  -- spec 7.3.1: live status, RLS applies
  end if;
end $$;
