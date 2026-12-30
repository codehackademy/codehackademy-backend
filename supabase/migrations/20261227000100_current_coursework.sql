-- Current coursework results. Original migrations and all submissions remain intact.
alter table public.task_scores rename column best_submission_id to current_submission_id;
alter table public.task_scores rename constraint task_scores_best_submission_id_fkey to task_scores_current_submission_id_fkey;
create index submission_current_order on public.submissions
 (student_id,cohort_project_id,task_id,queued_at desc,attempt_no desc,id desc)
 where status in ('COMPLETED','REVIEWED') and final_score is not null;

-- Remember precisely which Phase 3 results were available at the student's explicit refresh.
-- Neither a later admin recount nor a late Phase 1 grade can advance this boundary.
create table public.phase3_snapshots (
 student_id uuid not null, cohort_project_id uuid not null,
 included uuid[] not null, refreshed_at timestamptz not null default clock_timestamp(),
 primary key(student_id,cohort_project_id),
 foreign key(student_id,cohort_project_id) references public.project_scores on delete cascade
);
alter table public.phase3_snapshots enable row level security;
revoke all on public.phase3_snapshots from public,anon,authenticated,service_role;
grant select on public.phase3_snapshots to service_role;

-- Serialize recomputations across projects contributing to one student's course.
create function public.lock_course_scores(p_student uuid,p_cc uuid) returns void
language sql security definer set search_path=public as $$
 select pg_advisory_xact_lock(hashtextextended(p_student::text||':'||p_cc::text,7821))
$$;
revoke execute on function public.lock_course_scores(uuid,uuid) from public,anon,authenticated,service_role;

create or replace function public.recompute_live(p_student uuid, p_cp uuid) returns void language plpgsql security definer set search_path = public as $$
declare v_project uuid; v_n integer; v_sum numeric;
begin
  select project_id into v_project from public.cohort_projects where id = p_cp;
  if not found then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;

  perform public.lock_course_scores(p_student,public.cohort_course_of_project(p_cp));
  with latest as (
    select distinct on (s.task_id) s.task_id, s.id as submission_id, s.final_score
    from public.submissions s join public.tasks t on t.id = s.task_id
    where s.student_id = p_student and s.cohort_project_id = p_cp and t.status = 'PUBLISHED'
      and s.status in ('COMPLETED', 'REVIEWED') and s.final_score is not null
    order by s.task_id, s.queued_at desc, s.attempt_no desc, s.id desc),
  gone as (
    delete from public.task_scores ts
    where ts.student_id = p_student and ts.cohort_project_id = p_cp and not exists (select 1 from latest b where b.task_id = ts.task_id))
  insert into public.task_scores (student_id, cohort_project_id, task_id, current_submission_id, final_score, updated_at)
  select p_student, p_cp, b.task_id, b.submission_id, b.final_score, now() from latest b
  on conflict (student_id, cohort_project_id, task_id)
  do update set current_submission_id = excluded.current_submission_id, final_score = excluded.final_score, updated_at = now();

  select count(*) into v_n from public.tasks where project_id = v_project and status = 'PUBLISHED';
  select coalesce(sum(ts.final_score), 0) into v_sum
  from public.task_scores ts join public.tasks t on t.id = ts.task_id
  where ts.student_id = p_student and ts.cohort_project_id = p_cp and t.status = 'PUBLISHED';

  insert into public.project_scores (student_id, cohort_project_id, live_score, updated_at)
  values (p_student, p_cp, case when v_n = 0 then 0 else round(2 * v_sum / v_n, 2) end, now())
  on conflict (student_id, cohort_project_id)
  do update set live_score = excluded.live_score, updated_at = now();     -- counted_* is untouched at this level
end $$;

create or replace function public.recompute_cumulative(p_student uuid, p_cc uuid) returns void language plpgsql security definer set search_path = public as $$
declare v_score numeric;
begin
  perform public.lock_course_scores(p_student,p_cc);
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

create or replace function public.count_project(p_student uuid, p_cp uuid, p_stage public.counted_stage) returns void language plpgsql security definer set search_path = public as $$
declare v_project uuid; v_cc uuid; v_n integer; v_sum numeric; v_max smallint; v_cur public.counted_stage; v_included uuid[];
begin
  if p_stage = 'NONE' then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;
  select project_id, cohort_course_id into v_project, v_cc from public.cohort_projects where id = p_cp;
  if not found then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  perform public.lock_course_scores(p_student,v_cc);
  select counted_stage into v_cur from public.project_scores where student_id=p_student and cohort_project_id=p_cp;
  if v_cur is not null and public.stage_rank(v_cur)>public.stage_rank(p_stage) then p_stage:=v_cur; end if;
  v_max := case p_stage when 'PHASE1' then 1 when 'PHASE2' then 2 else 3 end;

  perform public.recompute_live(p_student, p_cp);       -- guarantees the project_scores row exists and is current
  if p_stage='ALL' then
    select included into v_included from public.phase3_snapshots where student_id=p_student and cohort_project_id=p_cp;
    -- A legacy ALL total cannot prove the old refresh boundary. Preserve until reviewed or refreshed.
    if not found then return; end if;
  end if;
  select count(*) into v_n from public.tasks where project_id = v_project and status = 'PUBLISHED';
  select coalesce(sum(latest), 0) into v_sum from (
    select distinct on (s.task_id) s.final_score as latest
    from public.submissions s join public.tasks t on t.id = s.task_id
    where s.student_id = p_student and s.cohort_project_id = p_cp and t.status = 'PUBLISHED'
      and s.status in ('COMPLETED', 'REVIEWED') and s.final_score is not null and s.phase <= v_max
      and (s.phase<3 or s.id=any(v_included))
    order by s.task_id, s.queued_at desc, s.attempt_no desc, s.id desc) b;

  update public.project_scores
  set counted_score = case when v_n = 0 then 0 else round(2 * v_sum / v_n, 2) end,
      counted_stage = p_stage, counted_at = now(), updated_at = now()
  where student_id = p_student and cohort_project_id = p_cp;
  perform public.recompute_cumulative(p_student, v_cc);
end $$;

create or replace function public.refresh_cumulative_score(p_cp uuid) returns void language plpgsql security definer set search_path = public as $$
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
  perform public.recompute_live(v_me,p_cp);
  insert into public.phase3_snapshots(student_id,cohort_project_id,included)
  select v_me,p_cp,array(select id from public.submissions where student_id=v_me and cohort_project_id=p_cp
    and phase=3 and status in ('COMPLETED','REVIEWED') and final_score is not null)
  on conflict(student_id,cohort_project_id) do update set included=excluded.included,refreshed_at=clock_timestamp();
  perform public.count_project(v_me, p_cp, 'ALL');
end $$;


-- Retire the old trusted RPC as a way of grading hosted work. Historical tests use the database owner.
revoke execute on function public.complete_arbiter_submission(uuid,jsonb,timestamptz) from public,anon,authenticated,service_role;
