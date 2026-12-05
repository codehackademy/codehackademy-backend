-- Phase 3, slice A: human judging core (spec 9, 10, 16).
-- Peer links and reviews, moderator claim and review, spot checks and reviewer reliability, grade overrides, invalidation,
-- suspension, notifications. Not here: the code snapshot shown to reviewers (needs GitHub fetching, Phase 2 slice B) and
-- class links on the calendar (Phase 4).
--
-- Error convention as in the previous migration, plus TS410 for REVIEW_LINK_CLOSED (410 Gone). Writes happen only through the
-- SECURITY DEFINER functions below, each of which re-checks identity, role and cohort assignment inside.

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;      -- already present on Supabase; used for 256-bit review tokens

------------------------------------------------------------------ tables
create type public.review_type as enum ('PEER', 'MODERATOR');

alter table public.submissions
  add column claimed_by uuid references public.profiles (id) on delete set null,
  add column claim_expires_at timestamptz,
  add column spot_check boolean not null default false;                -- sampled for moderator spot check (spec 9.3)
create index submissions_review_queue_idx on public.submissions (status, queued_at) where status in ('AWAITING_REVIEW', 'IN_REVIEW');

create table public.review_links (
  id uuid primary key default gen_random_uuid(),
  submission_id uuid not null references public.submissions (id) on delete restrict,
  token_hash bytea not null unique,                                     -- SHA-256 of the token; the token itself is never stored
  link_type public.review_type not null default 'PEER',
  closed_at timestamptz,
  used_at timestamptz,
  created_by uuid not null references public.profiles (id) on delete restrict,
  created_at timestamptz not null default now()
);
create unique index review_links_one_per_submission on public.review_links (submission_id) where link_type = 'PEER';   -- generated once (spec 9.2)

create table public.reviews (
  id uuid primary key default gen_random_uuid(),
  submission_id uuid not null references public.submissions (id) on delete restrict,
  reviewer_id uuid not null references public.profiles (id) on delete restrict,
  reviewer_type public.review_type not null,
  review_link_id uuid references public.review_links (id) on delete restrict,
  overall_comment text not null default '' check (char_length(overall_comment) <= 5000),
  computed_score numeric(5,2) not null check (computed_score between 0 and 100),
  is_spot_check boolean not null default false,
  submitted_at timestamptz not null default now(),
  unique (submission_id, reviewer_id)                                   -- a reviewer reviews a submission once
);
create unique index reviews_one_counting_review on public.reviews (submission_id) where not is_spot_check;   -- the first review is final

create table public.review_scores (
  review_id uuid not null references public.reviews (id) on delete restrict,
  rubric_criterion_id uuid not null references public.rubric_criteria (id) on delete restrict,
  value numeric(5,2) not null check (value between 0 and 100),
  comment text check (char_length(comment) <= 2000),
  primary key (review_id, rubric_criterion_id)
);

create table public.grade_overrides (
  id uuid primary key default gen_random_uuid(),
  submission_id uuid not null references public.submissions (id) on delete restrict,
  previous_score numeric(5,2) not null,
  new_score numeric(5,2) not null check (new_score between 0 and 100),
  reason text not null check (char_length(btrim(reason)) >= 10),
  moderator_id uuid not null references public.profiles (id) on delete restrict,
  created_at timestamptz not null default now()
);

-- Moderator vs peer differences above 25 points, visible to moderators only (spec 9.3).
create table public.reviewer_reliability (
  id uuid primary key default gen_random_uuid(),
  submission_id uuid not null references public.submissions (id) on delete restrict,
  peer_reviewer_id uuid not null references public.profiles (id) on delete restrict,
  moderator_id uuid not null references public.profiles (id) on delete restrict,
  peer_score numeric(5,2) not null,
  moderator_score numeric(5,2) not null,
  difference numeric(5,2) not null check (difference > 25),
  created_at timestamptz not null default now(),
  unique (submission_id, moderator_id)
);

create table public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  type text not null check (char_length(type) between 1 and 80),
  payload jsonb not null default '{}'::jsonb,
  read_at timestamptz,
  created_at timestamptz not null default now()
);
create index notifications_user_idx on public.notifications (user_id, created_at desc);

-- A seeded default is not an admin action, so (like the original defaults) it is not written to the audit log.
alter table public.settings disable trigger audit_settings;
insert into public.settings (key, value, description) values
  ('spot_check_rate', '0.1', 'Share of peer-judged submissions sent to moderators for a spot check (at least 10 percent)');
alter table public.settings enable trigger audit_settings;

-- Reviews and overrides are a record: nobody edits or deletes them.
create function public.append_only() returns trigger language plpgsql as $$
begin raise exception '% is append-only', tg_table_name using errcode = '42501'; end $$;
create trigger reviews_append_only before update or delete on public.reviews for each row execute function public.append_only();
create trigger review_scores_append_only before update or delete on public.review_scores for each row execute function public.append_only();
create trigger grade_overrides_append_only before update or delete on public.grade_overrides for each row execute function public.append_only();
create trigger reviewer_reliability_append_only before update or delete on public.reviewer_reliability for each row execute function public.append_only();

------------------------------------------------------------------ status machine: invalidation may cancel a graded submission (spec 10.3)
create or replace function public.submission_transition_allowed(p_mode public.judging_mode, p_from public.submission_status, p_to public.submission_status)
returns boolean language sql immutable as $$
  select case
    when p_to = 'CANCELLED' and p_from in ('COMPLETED', 'REVIEWED') then true          -- invalidate_submission only; browsers cannot write
    when public.submission_is_terminal(p_from) then false
    when p_to = 'SYSTEM_ERROR' then true
    when p_mode = 'ARBITER' then
      (p_from, p_to) in (('QUEUED', 'FETCHING'), ('QUEUED', 'CANCELLED'),
                         ('FETCHING', 'TESTING'), ('FETCHING', 'FETCH_FAILED'), ('FETCHING', 'QUEUED'),
                         ('TESTING', 'ANALYZING'), ('TESTING', 'COMPLETED'), ('TESTING', 'QUEUED'),
                         ('ANALYZING', 'COMPLETED'), ('ANALYZING', 'QUEUED'))
    else
      (p_from, p_to) in (('SUBMITTED', 'AWAITING_REVIEW'), ('SUBMITTED', 'CANCELLED'),
                         ('AWAITING_REVIEW', 'IN_REVIEW'), ('AWAITING_REVIEW', 'REVIEWED'), ('AWAITING_REVIEW', 'CANCELLED'),
                         ('IN_REVIEW', 'REVIEWED'), ('IN_REVIEW', 'AWAITING_REVIEW'), ('IN_REVIEW', 'CANCELLED'))
  end
$$;

------------------------------------------------------------------ internal helpers (not callable by browsers)
create function public.setting_numeric(p_key text, p_default numeric) returns numeric language sql stable security definer set search_path = public as $$
  select coalesce((select (value #>> '{}')::numeric from public.settings where key = p_key), p_default)
$$;

create function public.notify(p_user uuid, p_type text, p_payload jsonb) returns void language sql security definer set search_path = public as $$
  insert into public.notifications (user_id, type, payload) values (p_user, p_type, p_payload)
$$;

-- Staff access to one submission: an admin, or a moderator assigned to its cohort course (spec 10.2).
create function public.is_staff_for_submission(p_submission uuid) returns boolean language sql stable security definer set search_path = public as $$
  select public.is_admin() or exists (
    select 1 from public.submissions s join public.cohort_projects cp on cp.id = s.cohort_project_id
    where s.id = p_submission and public.moderates_cohort_course(cp.cohort_course_id))
$$;

-- Weighted mean of the rubric sliders (spec 6.1, 9.3). Every criterion of the task exactly once, each 0 to 100.
-- p_scores: [{"criterion_id": uuid, "value": 0-100, "comment": text}]
create function public.rubric_raw(p_task uuid, p_scores jsonb) returns numeric language plpgsql stable security definer set search_path = public as $$
declare v_n integer; v_total integer; v_matched integer; v_distinct integer; v_valid integer; v_raw numeric;
begin
  if jsonb_typeof(p_scores) <> 'array' then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;
  select count(*) into v_n from public.rubric_criteria where task_id = p_task;
  if v_n = 0 then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;
  with s as (select (x ->> 'criterion_id')::uuid as cid, (x ->> 'value')::numeric as val from jsonb_array_elements(p_scores) x)
  select count(*), count(c.id), count(distinct s.cid), count(*) filter (where s.val between 0 and 100),
         round(sum(s.val * c.weight) / nullif(sum(c.weight), 0), 2)
    into v_total, v_matched, v_distinct, v_valid, v_raw
  from s left join public.rubric_criteria c on c.id = s.cid and c.task_id = p_task;
  -- every criterion of this task exactly once, each value between 0 and 100
  if v_total <> v_n or v_matched <> v_n or v_distinct <> v_n or v_valid <> v_n then
    raise exception 'VALIDATION_FAILED' using errcode = 'TS400';
  end if;
  return v_raw;
exception when invalid_text_representation or numeric_value_out_of_range or invalid_parameter_value then
  raise exception 'VALIDATION_FAILED' using errcode = 'TS400';
end $$;

create function public.store_review(p_submission uuid, p_reviewer uuid, p_type public.review_type, p_link uuid, p_comment text, p_raw numeric, p_scores jsonb, p_spot boolean)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  insert into public.reviews (submission_id, reviewer_id, reviewer_type, review_link_id, overall_comment, computed_score, is_spot_check)
  values (p_submission, p_reviewer, p_type, p_link, p_comment, p_raw, p_spot) returning id into v_id;
  insert into public.review_scores (review_id, rubric_criterion_id, value, comment)
  select v_id, (x ->> 'criterion_id')::uuid, (x ->> 'value')::numeric, left(nullif(btrim(x ->> 'comment'), ''), 2000) from jsonb_array_elements(p_scores) x;
  return v_id;
end $$;

-- Spec 6.5.4: a Phase 1 or 2 submission that finishes grading after its own deadline re-counts the project at its current stage.
create function public.apply_late_grading(p_submission uuid) returns void language plpgsql security definer set search_path = public as $$
declare s public.submissions; v_cp public.cohort_projects; v_cur public.counted_stage; v_stage public.counted_stage; v_deadline timestamptz;
begin
  select * into s from public.submissions where id = p_submission;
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

-- After an override or invalidation of a Phase 1 or 2 submission, a project already counted at PHASE1 or PHASE2 is re-counted at that stage.
-- A project counted at ALL is left for the student's own Refresh, so Phase 3 work is never pulled in by a correction (spec 6.5.4).
create function public.apply_correction_recount(p_submission uuid) returns void language plpgsql security definer set search_path = public as $$
declare s public.submissions; v_cur public.counted_stage;
begin
  select * into s from public.submissions where id = p_submission;
  if s.phase is null or s.phase > 2 then return; end if;
  select counted_stage into v_cur from public.project_scores where student_id = s.student_id and cohort_project_id = s.cohort_project_id;
  if v_cur in ('PHASE1', 'PHASE2') and public.stage_rank(v_cur) >= s.phase then
    perform public.count_project(s.student_id, s.cohort_project_id, v_cur);
  end if;
end $$;

create or replace function public.complete_arbiter_submission(p_submission uuid, p_results jsonb, p_judged_at timestamptz default now()) returns void
language plpgsql security definer set search_path = public as $$
declare
  s public.submissions; v_mode public.judging_mode; v_total numeric; v_passed numeric; v_n integer; v_np integer; v_raw numeric;
  v_mult numeric;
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

  perform public.apply_late_grading(p_submission);          -- spec 6.5.4
end $$;


create or replace function public.create_submission(p_student uuid, p_task uuid, p_repo_url text, p_commit_sha text) returns uuid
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

  -- A peer-judged submission still waiting for its review is replaced by the new one: it is cancelled and its link revoked (spec 9.2).
  if v_task.judging_mode = 'PEER' then
    with c as (update public.submissions set status = 'CANCELLED'
               where student_id = p_student and task_id = p_task and status in ('SUBMITTED', 'AWAITING_REVIEW') returning id)
    update public.review_links set closed_at = coalesce(closed_at, v_now) where submission_id in (select id from c);
  end if;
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


------------------------------------------------------------------ peer review (spec 9.1, 9.2, 9.3)
-- Creates the one review link of a peer-judged submission. The token is shown once and only its SHA-256 hash is stored.
create function public.create_review_link(p_submission uuid) returns text language plpgsql security definer set search_path = public, extensions as $$
declare v_me uuid := auth.uid(); s public.submissions; v_mode public.judging_mode; v_token text;
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  select * into s from public.submissions where id = p_submission and student_id = v_me for update;
  if not found then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  select judging_mode into v_mode from public.tasks where id = s.task_id;
  if v_mode <> 'PEER' or s.status <> 'AWAITING_REVIEW' then raise exception 'CONFLICT' using errcode = 'TS409'; end if;
  if exists (select 1 from public.review_links where submission_id = p_submission and link_type = 'PEER') then
    raise exception 'CONFLICT' using errcode = 'TS409';                  -- generated once (spec 9.2)
  end if;
  v_token := encode(gen_random_bytes(32), 'hex');                         -- 256 bits
  insert into public.review_links (submission_id, token_hash, link_type, created_by)
  values (p_submission, sha256(convert_to(v_token, 'UTF8')), 'PEER', v_me);
  return v_token;
end $$;

-- Every check a reviewer must pass, in one place, so that opening and submitting cannot disagree.
create function public.check_review_access(p_token text, out o_link_id uuid, out o_sub_id uuid)
language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); v_cohort uuid; lk public.review_links; sb public.submissions;
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  if p_token is null or char_length(p_token) <> 64 then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  select * into lk from public.review_links where token_hash = sha256(convert_to(p_token, 'UTF8')) and link_type = 'PEER' for update;
  if not found then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  select * into sb from public.submissions where id = lk.submission_id for update;
  if lk.closed_at is not null or lk.used_at is not null or sb.status not in ('AWAITING_REVIEW') then
    raise exception 'REVIEW_LINK_CLOSED' using errcode = 'TS410';
  end if;
  if not exists (select 1 from public.profiles where id = v_me and role = 'STUDENT') then raise exception 'FORBIDDEN' using errcode = 'TS403'; end if;
  if exists (select 1 from public.profiles where id = v_me and status <> 'ACTIVE') then raise exception 'ACCOUNT_SUSPENDED' using errcode = 'TS403'; end if;
  if sb.student_id = v_me then raise exception 'SELF_REVIEW_NOT_ALLOWED' using errcode = 'TS403'; end if;
  select cc.cohort_id into v_cohort from public.cohort_projects cp join public.cohort_courses cc on cc.id = cp.cohort_course_id where cp.id = sb.cohort_project_id;
  if not exists (select 1 from public.enrollments e join public.cohort_courses cc on cc.id = e.cohort_course_id
                 where e.student_id = v_me and e.status = 'ACTIVE' and cc.cohort_id = v_cohort) then
    raise exception 'FORBIDDEN_COHORT' using errcode = 'TS403';          -- same cohort (spec 9.1.4)
  end if;
  if exists (select 1 from public.reviews where submission_id = sb.id and reviewer_id = v_me) then
    raise exception 'ALREADY_REVIEWED' using errcode = 'TS409';
  end if;
  o_link_id := lk.id; o_sub_id := sb.id;
end $$;

-- What the reviewer sees when opening /review/{token}. The code snapshot is added with GitHub fetching (slice B).
create function public.open_review_link(p_token text) returns jsonb language plpgsql security definer set search_path = public as $$
declare l public.review_links; s public.submissions; t public.tasks; v_author text; v_lid uuid; v_sid uuid;
begin
  select r.o_link_id, r.o_sub_id into v_lid, v_sid from public.check_review_access(p_token) r;
  select * into l from public.review_links where id = v_lid;
  select * into s from public.submissions where id = v_sid;
  select * into t from public.tasks where id = s.task_id;
  select name into v_author from public.profiles where id = s.student_id;
  return jsonb_build_object(
    'submission_id', s.id, 'task', jsonb_build_object('id', t.id, 'title', t.title, 'description_markdown', t.description_markdown),
    'author_name', v_author, 'repo_url', s.repo_url, 'commit_sha', s.commit_sha,
    'phase_now', public.phase_at(s.cohort_project_id, now()),
    'criteria', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'label', c.label, 'description', c.description, 'weight', c.weight) order by c.sort_order, c.label), '[]'::jsonb)
                 from public.rubric_criteria c where c.task_id = t.id));
end $$;

create function public.submit_peer_review(p_token text, p_scores jsonb, p_comment text) returns uuid language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); l public.review_links; s public.submissions; v_raw numeric; v_now timestamptz := now(); v_phase smallint;
        v_review uuid; v_spot boolean; v_cc uuid; m record; v_lid uuid; v_sid uuid;
begin
  select r.o_link_id, r.o_sub_id into v_lid, v_sid from public.check_review_access(p_token) r;
  select * into l from public.review_links where id = v_lid;
  select * into s from public.submissions where id = v_sid;
  if char_length(btrim(coalesce(p_comment, ''))) < 20 then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;   -- spec 9.1.6
  v_raw := public.rubric_raw(s.task_id, p_scores);
  v_phase := public.phase_at(s.cohort_project_id, v_now);                 -- phase of a peer task is decided by the review time (spec 6.2)
  v_spot := random() < public.setting_numeric('spot_check_rate', 0.1);
  v_review := public.store_review(s.id, v_me, 'PEER', l.id, btrim(p_comment), v_raw, p_scores, false);

  update public.submissions
  set phase = v_phase, raw_score = v_raw, phase_multiplier = public.phase_multiplier(v_phase), final_score = round(v_raw * public.phase_multiplier(v_phase), 2),
      judged_by_kind = 'PEER', judged_by_user_id = v_me, judged_at = v_now, status = 'REVIEWED', finished_at = v_now, spot_check = v_spot
  where id = s.id;
  update public.review_links set used_at = v_now, closed_at = v_now where id = l.id;
  perform public.recompute_live(s.student_id, s.cohort_project_id);
  perform public.notify(s.student_id, 'PEER_REVIEW_RECEIVED', jsonb_build_object('submission_id', s.id, 'task_id', s.task_id));
  if v_spot then                                                           -- a random sample goes to the moderators (spec 9.3)
    select cohort_course_id into v_cc from public.cohort_projects where id = s.cohort_project_id;
    for m in select moderator_id from public.moderator_assignments where cohort_course_id = v_cc loop
      perform public.notify(m.moderator_id, 'PENDING_QUEUE_ITEM', jsonb_build_object('submission_id', s.id, 'reason', 'SPOT_CHECK'));
    end loop;
  end if;
  return v_review;
end $$;

------------------------------------------------------------------ moderator queue, review and spot check (spec 10.1, 10.3, 9.3)
create function public.claim_submission(p_submission uuid) returns timestamptz language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); s public.submissions; v_mode public.judging_mode; v_until timestamptz := now() + interval '15 minutes';
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  if not public.is_staff_for_submission(p_submission) then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;   -- 404, not 403: no confirming that it exists
  select * into s from public.submissions where id = p_submission for update;
  select judging_mode into v_mode from public.tasks where id = s.task_id;
  if v_mode <> 'MODERATOR' or s.status not in ('AWAITING_REVIEW', 'IN_REVIEW') then raise exception 'CONFLICT' using errcode = 'TS409'; end if;
  if s.status = 'IN_REVIEW' and s.claimed_by is distinct from v_me and s.claim_expires_at > now() then
    raise exception 'CONFLICT' using errcode = 'TS409';                  -- someone else holds the 15 minute lock
  end if;
  update public.submissions set status = 'IN_REVIEW', claimed_by = v_me, claim_expires_at = v_until where id = p_submission;
  return v_until;
end $$;

create function public.release_claim(p_submission uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  update public.submissions set status = 'AWAITING_REVIEW', claimed_by = null, claim_expires_at = null
  where id = p_submission and status = 'IN_REVIEW' and claimed_by = auth.uid();
end $$;

-- Expired locks are released automatically (spec 10.1). Run every minute by pg_cron.
create function public.release_expired_claims() returns integer language plpgsql security definer set search_path = public as $$
declare n integer;
begin
  update public.submissions set status = 'AWAITING_REVIEW', claimed_by = null, claim_expires_at = null
  where status = 'IN_REVIEW' and claim_expires_at < now();
  get diagnostics n = row_count;
  return n;
end $$;

-- The first moderator to submit a final review sets the score. The phase stays the one fixed at submission time.
create function public.submit_moderator_review(p_submission uuid, p_scores jsonb, p_comment text) returns uuid language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); s public.submissions; v_mode public.judging_mode; v_raw numeric; v_review uuid;
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  if not public.is_staff_for_submission(p_submission) then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  select * into s from public.submissions where id = p_submission for update;
  select judging_mode into v_mode from public.tasks where id = s.task_id;
  if v_mode <> 'MODERATOR' or s.status not in ('AWAITING_REVIEW', 'IN_REVIEW') then raise exception 'CONFLICT' using errcode = 'TS409'; end if;
  if s.status = 'IN_REVIEW' and s.claimed_by is distinct from v_me and s.claim_expires_at > now() then raise exception 'CONFLICT' using errcode = 'TS409'; end if;
  v_raw := public.rubric_raw(s.task_id, p_scores);
  v_review := public.store_review(s.id, v_me, 'MODERATOR', null, btrim(coalesce(p_comment, '')), v_raw, p_scores, false);
  update public.submissions
  set raw_score = v_raw, phase_multiplier = public.phase_multiplier(s.phase), final_score = round(v_raw * public.phase_multiplier(s.phase), 2),
      judged_by_kind = 'MODERATOR', judged_by_user_id = v_me, judged_at = now(), status = 'REVIEWED', finished_at = now(), claimed_by = null, claim_expires_at = null
  where id = s.id;
  perform public.recompute_live(s.student_id, s.cohort_project_id);
  perform public.apply_late_grading(s.id);                                -- vector 14
  perform public.notify(s.student_id, 'GRADING_FINISHED', jsonb_build_object('submission_id', s.id, 'task_id', s.task_id));
  return v_review;
end $$;

-- A moderator's own rating of a sampled peer review. It never changes the grade (overrides do); it feeds reviewer_reliability.
create function public.submit_spot_check(p_submission uuid, p_scores jsonb, p_comment text) returns uuid language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); s public.submissions; v_raw numeric; v_review uuid;
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  if not public.is_staff_for_submission(p_submission) then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  select * into s from public.submissions where id = p_submission for update;
  if s.judged_by_kind is distinct from 'PEER' or s.status <> 'REVIEWED' or not s.spot_check then raise exception 'CONFLICT' using errcode = 'TS409'; end if;
  if exists (select 1 from public.reviews where submission_id = s.id and reviewer_id = v_me) then raise exception 'ALREADY_REVIEWED' using errcode = 'TS409'; end if;
  v_raw := public.rubric_raw(s.task_id, p_scores);
  v_review := public.store_review(s.id, v_me, 'MODERATOR', null, btrim(coalesce(p_comment, '')), v_raw, p_scores, true);
  if abs(v_raw - s.raw_score) > 25 then
    insert into public.reviewer_reliability (submission_id, peer_reviewer_id, moderator_id, peer_score, moderator_score, difference)
    values (s.id, s.judged_by_user_id, v_me, s.raw_score, v_raw, abs(v_raw - s.raw_score));
  end if;
  return v_review;
end $$;

------------------------------------------------------------------ overrides, invalidation (spec 10.3, 16.2)
create function public.override_grade(p_submission uuid, p_new_raw numeric, p_reason text) returns void language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); s public.submissions;
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  if not public.is_staff_for_submission(p_submission) then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  if p_new_raw is null or p_new_raw < 0 or p_new_raw > 100 or char_length(btrim(coalesce(p_reason, ''))) < 10 then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;
  select * into s from public.submissions where id = p_submission for update;
  if s.status not in ('COMPLETED', 'REVIEWED') then raise exception 'CONFLICT' using errcode = 'TS409'; end if;
  insert into public.grade_overrides (submission_id, previous_score, new_score, reason, moderator_id) values (s.id, s.raw_score, p_new_raw, btrim(p_reason), v_me);
  update public.submissions set raw_score = p_new_raw, final_score = round(p_new_raw * phase_multiplier, 2) where id = s.id;   -- the multiplier still applies
  insert into public.audit_logs (actor_id, action, entity_type, entity_id, before_json, after_json)
  values (v_me, 'GRADE_OVERRIDE', 'submissions', s.id::text, jsonb_build_object('raw_score', s.raw_score, 'final_score', s.final_score),
          jsonb_build_object('raw_score', p_new_raw, 'reason', btrim(p_reason)));
  perform public.recompute_live(s.student_id, s.cohort_project_id);
  perform public.apply_correction_recount(s.id);
  perform public.notify(s.student_id, 'GRADE_OVERRIDDEN', jsonb_build_object('submission_id', s.id, 'task_id', s.task_id));
end $$;

create function public.invalidate_submission(p_submission uuid, p_reason text) returns void language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); s public.submissions;
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  if not public.is_staff_for_submission(p_submission) then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  if char_length(btrim(coalesce(p_reason, ''))) < 10 then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;
  select * into s from public.submissions where id = p_submission for update;
  if public.submission_is_terminal(s.status) and s.status not in ('COMPLETED', 'REVIEWED') then raise exception 'CONFLICT' using errcode = 'TS409'; end if;
  if s.status in ('FETCHING', 'TESTING', 'ANALYZING') then raise exception 'CONFLICT' using errcode = 'TS409'; end if;   -- a worker owns it until it finishes
  update public.submissions set status = 'CANCELLED', error_code = 'INVALIDATED', error_message = btrim(p_reason), claimed_by = null, claim_expires_at = null where id = s.id;
  update public.review_links set closed_at = coalesce(closed_at, now()) where submission_id = s.id;
  insert into public.audit_logs (actor_id, action, entity_type, entity_id, before_json, after_json)
  values (v_me, 'SUBMISSION_INVALIDATED', 'submissions', s.id::text, jsonb_build_object('status', s.status, 'final_score', s.final_score), jsonb_build_object('reason', btrim(p_reason)));
  perform public.recompute_live(s.student_id, s.cohort_project_id);       -- out of the best-score calculation (it only counts COMPLETED or REVIEWED)
  perform public.apply_correction_recount(s.id);
  perform public.notify(s.student_id, 'SUBMISSION_INVALIDATED', jsonb_build_object('submission_id', s.id, 'task_id', s.task_id));
end $$;

------------------------------------------------------------------ suspension (spec 10.4); profile changes are already audited by trigger
create function public.set_student_suspension(p_student uuid, p_suspended boolean, p_reason text) returns void language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid();
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  if not exists (select 1 from public.profiles where id = p_student and role = 'STUDENT') then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  if not (public.is_admin() or exists (
        select 1 from public.enrollments e join public.moderator_assignments ma on ma.cohort_course_id = e.cohort_course_id
        where e.student_id = p_student and ma.moderator_id = v_me)) then
    raise exception 'NOT_FOUND' using errcode = 'TS404';                 -- a student outside the moderator's courses does not exist to them
  end if;
  if p_suspended and char_length(btrim(coalesce(p_reason, ''))) < 5 then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;
  update public.profiles set status = case when p_suspended then 'SUSPENDED' else 'ACTIVE' end::public.user_status,
         suspension_reason = case when p_suspended then btrim(p_reason) else null end where id = p_student;
  perform public.notify(p_student, case when p_suspended then 'SUSPENDED' else 'REINSTATED' end,
                        jsonb_build_object('reason', case when p_suspended then btrim(p_reason) end));
end $$;

------------------------------------------------------------------ what a student or staff member sees of a judgement (spec 9.3: never anonymous)
create function public.my_submission_review(p_submission uuid) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare s public.submissions; r public.reviews; o public.grade_overrides;
begin
  select * into s from public.submissions where id = p_submission;
  if not found or not (s.student_id = auth.uid() or public.is_staff_for_submission(p_submission)) then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  select * into r from public.reviews where submission_id = p_submission and not is_spot_check order by submitted_at limit 1;
  select * into o from public.grade_overrides where submission_id = p_submission order by created_at desc limit 1;
  return jsonb_build_object(
    'review', case when r.id is null then null else jsonb_build_object(
      'reviewer_name', (select name from public.profiles where id = r.reviewer_id), 'reviewer_type', r.reviewer_type, 'comment', r.overall_comment,
      'submitted_at', r.submitted_at, 'score', r.computed_score,
      'scores', (select coalesce(jsonb_agg(jsonb_build_object('label', c.label, 'weight', c.weight, 'value', rs.value, 'comment', rs.comment) order by c.sort_order, c.label), '[]'::jsonb)
                 from public.review_scores rs join public.rubric_criteria c on c.id = rs.rubric_criterion_id where rs.review_id = r.id)) end,
    'override', case when o.id is null then null else jsonb_build_object(
      'previous_score', o.previous_score, 'new_score', o.new_score, 'reason', o.reason, 'at', o.created_at,
      'moderator_name', (select name from public.profiles where id = o.moderator_id)) end);
end $$;

-- Moderators are told when a moderator-judged submission reaches the queue (spec 16.1).
create function public.notify_moderators_of_queue_item() returns trigger language plpgsql security definer set search_path = public as $$
declare m record; v_cc uuid;
begin
  if new.status = 'AWAITING_REVIEW' and old.status = 'SUBMITTED' and (select judging_mode from public.tasks where id = new.task_id) = 'MODERATOR' then
    select cohort_course_id into v_cc from public.cohort_projects where id = new.cohort_project_id;
    for m in select moderator_id from public.moderator_assignments where cohort_course_id = v_cc loop
      perform public.notify(m.moderator_id, 'PENDING_QUEUE_ITEM', jsonb_build_object('submission_id', new.id, 'reason', 'MODERATOR_TASK'));
    end loop;
  end if;
  return null;
end $$;
create trigger submissions_notify_queue after update of status on public.submissions for each row execute function public.notify_moderators_of_queue_item();

------------------------------------------------------------------ row level security
alter table public.review_links enable row level security;
alter table public.reviews enable row level security;
alter table public.review_scores enable row level security;
alter table public.grade_overrides enable row level security;
alter table public.reviewer_reliability enable row level security;
alter table public.notifications enable row level security;

-- review_links: the author may see that a link exists and whether it is closed; never the token hash (column grant below).
create policy review_links_select on public.review_links for select to authenticated using (
  created_by = auth.uid() or public.is_staff_for_submission(submission_id));
-- reviews: the author, the reviewer and staff. Reviews are never anonymous, so the author reads who judged.
create policy reviews_select on public.reviews for select to authenticated using (
  reviewer_id = auth.uid() or public.is_staff_for_submission(submission_id)
  or exists (select 1 from public.submissions s where s.id = submission_id and s.student_id = auth.uid() and not is_spot_check));
create policy review_scores_select on public.review_scores for select to authenticated using (
  exists (select 1 from public.reviews r where r.id = review_id));       -- reuses the reviews policy
create policy grade_overrides_select on public.grade_overrides for select to authenticated using (
  public.is_staff_for_submission(submission_id)
  or exists (select 1 from public.submissions s where s.id = submission_id and s.student_id = auth.uid()));
create policy reviewer_reliability_select on public.reviewer_reliability for select to authenticated using (public.is_staff_for_submission(submission_id));
create policy notifications_select on public.notifications for select to authenticated using (user_id = auth.uid());
create policy notifications_mark_read on public.notifications for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

------------------------------------------------------------------ grants
revoke all on all functions in schema public from public;
grant select (id, submission_id, link_type, closed_at, used_at, created_by, created_at) on public.review_links to authenticated;
grant select on public.reviews, public.review_scores, public.grade_overrides, public.reviewer_reliability, public.notifications to authenticated;
grant update (read_at) on public.notifications to authenticated;
grant all on public.review_links, public.reviews, public.review_scores, public.grade_overrides, public.reviewer_reliability, public.notifications to service_role;
-- Used inside RLS expressions.
grant execute on function public.is_staff_for_submission(uuid), public.setting_numeric(text, numeric) to authenticated, service_role;
-- Signed-in users; each function re-checks who they are, their role and their assignment.
grant execute on function public.create_review_link(uuid), public.open_review_link(text), public.submit_peer_review(text, jsonb, text),
  public.claim_submission(uuid), public.release_claim(uuid), public.submit_moderator_review(uuid, jsonb, text), public.submit_spot_check(uuid, jsonb, text),
  public.override_grade(uuid, numeric, text), public.invalidate_submission(uuid, text), public.set_student_suspension(uuid, boolean, text),
  public.my_submission_review(uuid) to authenticated, service_role;
-- Trusted services only.
grant execute on function public.release_expired_claims(), public.notify(uuid, text, jsonb), public.apply_late_grading(uuid), public.apply_correction_recount(uuid),
  public.rubric_raw(uuid, jsonb), public.store_review(uuid, uuid, public.review_type, uuid, text, numeric, jsonb, boolean),
  public.check_review_access(text) to service_role;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('release-expired-claims', '* * * * *', 'select public.release_expired_claims()');   -- spec 10.1
  end if;
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.notifications;                                       -- bell icon, spec 16.1
  end if;
end $$;
