-- Phase 4, slice A: student dashboard data and notification generation (spec 13.1, 16.1).
-- Notifications are rows in public.notifications; the bell and list read them under RLS. Email delivery is not part of this slice.

------------------------------------------------------------------ notification de-duplication and links
alter table public.notifications add column dedupe_key text;
-- A job that runs every few minutes must never notify twice about the same thing.
create unique index notifications_dedupe_idx on public.notifications (user_id, dedupe_key) where dedupe_key is not null;
create index notifications_unread_idx on public.notifications (user_id) where read_at is null;

-- Same function, plus an optional de-duplication key. Payloads that name a submission are enriched with the course and
-- project, so every notification can link straight to its page without another lookup.
drop function public.notify(uuid, text, jsonb);
create function public.notify(p_user uuid, p_type text, p_payload jsonb, p_dedupe text default null) returns void language plpgsql security definer set search_path = public as $$
declare v_extra jsonb;
begin
  if p_payload ? 'submission_id' and not (p_payload ? 'cohort_course_id') then
    select jsonb_build_object('cohort_course_id', cp.cohort_course_id, 'project_id', cp.project_id) into v_extra
    from public.submissions s join public.cohort_projects cp on cp.id = s.cohort_project_id where s.id = (p_payload ->> 'submission_id')::uuid;
    p_payload := p_payload || coalesce(v_extra, '{}'::jsonb);
  end if;
  insert into public.notifications (user_id, type, payload, dedupe_key) values (p_user, p_type, p_payload, p_dedupe)
  on conflict (user_id, dedupe_key) where dedupe_key is not null do nothing;
end $$;

-- Defaults for the timings the spec marks as configurable (event_reminder_minutes already exists from the foundations migration). Seeded like the original defaults: not an admin action, so not audited.
alter table public.settings disable trigger audit_settings;
insert into public.settings (key, value, description) values
  ('notify_phase1_hours', '3', 'Hours before a Phase 1 deadline that students with unfinished tasks are reminded'),
  ('notify_phase2_hours', '24', 'Hours before a Phase 2 deadline that students with unfinished tasks are reminded'),
  ('peer_review_pending_hours', '24', 'Hours after creating a review link before the author is reminded it is still unreviewed');
alter table public.settings enable trigger audit_settings;

------------------------------------------------------------------ the cumulative-score notice (spec 16.1): re-create the deadline job with it
create or replace function public.run_deadline_counting() returns integer language plpgsql security definer set search_path = public as $$
declare r record; n integer := 0; v_before numeric; v_after numeric; v_cc uuid;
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
    select cohort_course_id into v_cc from public.cohort_projects where id = r.cp_id;
    select score_out_of_200 into v_before from public.cumulative_scores where student_id = r.student_id and cohort_course_id = v_cc;
    perform public.count_project(r.student_id, r.cp_id, r.target);
    select score_out_of_200 into v_after from public.cumulative_scores where student_id = r.student_id and cohort_course_id = v_cc;
    if v_after is distinct from coalesce(v_before, 0) then     -- the student is told when a deadline changes their cumulative score (spec 16.1)
      perform public.notify(r.student_id, 'CUMULATIVE_UPDATED',
        jsonb_build_object('cohort_course_id', v_cc, 'project_id', (select project_id from public.cohort_projects where id = r.cp_id),
                           'previous', coalesce(v_before, 0), 'score', v_after, 'stage', r.target),
        'cumulative:' || r.cp_id || ':' || r.target);
    end if;
    n := n + 1;
  end loop;
  return n;
end $$;


------------------------------------------------------------------ calendar events: audience notices (spec 5.7)
create function public.notify_event_audience(p_event public.calendar_events, p_type text, p_dedupe text) returns void language plpgsql security definer set search_path = public as $$
declare r record;
begin
  for r in
    select distinct e.student_id from public.enrollments e join public.cohort_courses cc on cc.id = e.cohort_course_id
    where e.status = 'ACTIVE' and cc.cohort_id = p_event.cohort_id and (p_event.cohort_course_id is null or cc.id = p_event.cohort_course_id)
  loop
    perform public.notify(r.student_id, p_type,
      jsonb_build_object('event_id', p_event.id, 'title', p_event.title, 'starts_at', p_event.starts_at, 'event_type', p_event.event_type, 'cohort_course_id', p_event.cohort_course_id),
      case when p_dedupe is null then null else p_dedupe || ':' end);   -- the key is completed below per user, so it stays unique per event
  end loop;
end $$;

create function public.calendar_events_notify() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    perform public.notify_event_audience(new, 'EVENT_ADDED', 'event-added:' || new.id);
  elsif (new.title, new.description, new.starts_at, new.ends_at, new.location_or_link, new.cohort_course_id)
        is distinct from (old.title, old.description, old.starts_at, old.ends_at, old.location_or_link, old.cohort_course_id) then
    perform public.notify_event_audience(new, 'EVENT_CHANGED', 'event-changed:' || new.id || ':' || extract(epoch from clock_timestamp())::text);
  end if;
  return null;
end $$;
create trigger calendar_events_notify after insert or update on public.calendar_events for each row execute function public.calendar_events_notify();

------------------------------------------------------------------ scheduled notices (spec 16.1). Idempotent: run every 5 minutes.
create function public.run_notification_jobs() returns integer language plpgsql security definer set search_path = public as $$
declare n integer := 0; v integer; ev public.calendar_events;
begin
  -- New project unlocked: students of the cohort course, for projects that unlocked in the last 6 hours (a missed run still catches it).
  with ins as (
    insert into public.notifications (user_id, type, payload, dedupe_key)
    select e.student_id, 'PROJECT_UNLOCKED',
           jsonb_build_object('cohort_course_id', cp.cohort_course_id, 'project_id', cp.project_id, 'title', p.title, 'unlock_at', cp.unlock_at, 'phase1_ends_at', cp.phase1_ends_at),
           'unlock:' || cp.id
    from public.cohort_projects cp
    join public.projects p on p.id = cp.project_id and p.status = 'PUBLISHED'
    join public.cohort_courses cc on cc.id = cp.cohort_course_id
    join public.cohorts co on co.id = cc.cohort_id and co.status = 'ACTIVE'
    join public.enrollments e on e.cohort_course_id = cc.id and e.status = 'ACTIVE'
    where cp.unlock_at <= now() and cp.unlock_at > now() - interval '6 hours'
    on conflict (user_id, dedupe_key) where dedupe_key is not null do nothing returning 1)
  select count(*) into v from ins; n := n + v;

  -- Phase 1 deadline soon: only students with an unfinished task (a published task without a graded best result).
  with ins as (
    insert into public.notifications (user_id, type, payload, dedupe_key)
    select e.student_id, 'PHASE1_DEADLINE_SOON',
           jsonb_build_object('cohort_course_id', cp.cohort_course_id, 'project_id', cp.project_id, 'title', p.title, 'ends_at', cp.phase1_ends_at),
           'p1:' || cp.id
    from public.cohort_projects cp
    join public.projects p on p.id = cp.project_id and p.status = 'PUBLISHED'
    join public.cohort_courses cc on cc.id = cp.cohort_course_id
    join public.cohorts co on co.id = cc.cohort_id and co.status = 'ACTIVE'
    join public.enrollments e on e.cohort_course_id = cc.id and e.status = 'ACTIVE'
    where cp.unlock_at <= now() and cp.phase1_ends_at > now()
      and cp.phase1_ends_at <= now() + make_interval(hours => public.setting_int('notify_phase1_hours', 3))
      and exists (select 1 from public.tasks t where t.project_id = cp.project_id and t.status = 'PUBLISHED'
                  and not exists (select 1 from public.task_scores ts where ts.student_id = e.student_id and ts.cohort_project_id = cp.id and ts.task_id = t.id))
    on conflict (user_id, dedupe_key) where dedupe_key is not null do nothing returning 1)
  select count(*) into v from ins; n := n + v;

  -- Phase 2 deadline soon: only once Phase 1 is over, so a student is not nagged about the later deadline while still in Phase 1.
  with ins as (
    insert into public.notifications (user_id, type, payload, dedupe_key)
    select e.student_id, 'PHASE2_DEADLINE_SOON',
           jsonb_build_object('cohort_course_id', cp.cohort_course_id, 'project_id', cp.project_id, 'title', p.title, 'ends_at', cp.phase2_ends_at),
           'p2:' || cp.id
    from public.cohort_projects cp
    join public.projects p on p.id = cp.project_id and p.status = 'PUBLISHED'
    join public.cohort_courses cc on cc.id = cp.cohort_course_id
    join public.cohorts co on co.id = cc.cohort_id and co.status = 'ACTIVE'
    join public.enrollments e on e.cohort_course_id = cc.id and e.status = 'ACTIVE'
    where cp.phase1_ends_at < now() and cp.phase2_ends_at > now()
      and cp.phase2_ends_at <= now() + make_interval(hours => public.setting_int('notify_phase2_hours', 24))
      and exists (select 1 from public.tasks t where t.project_id = cp.project_id and t.status = 'PUBLISHED'
                  and not exists (select 1 from public.task_scores ts where ts.student_id = e.student_id and ts.cohort_project_id = cp.id and ts.task_id = t.id))
    on conflict (user_id, dedupe_key) where dedupe_key is not null do nothing returning 1)
  select count(*) into v from ins; n := n + v;

  -- Peer review still pending after the configured time: remind the author.
  with ins as (
    insert into public.notifications (user_id, type, payload, dedupe_key)
    select l.created_by, 'PEER_REVIEW_PENDING',
           jsonb_build_object('submission_id', s.id, 'task_id', s.task_id, 'cohort_course_id', cp.cohort_course_id, 'project_id', cp.project_id), 'peerpending:' || l.id
    from public.review_links l join public.submissions s on s.id = l.submission_id join public.cohort_projects cp on cp.id = s.cohort_project_id
    where l.link_type = 'PEER' and l.closed_at is null and l.used_at is null and s.status = 'AWAITING_REVIEW'
      and l.created_at <= now() - make_interval(hours => public.setting_int('peer_review_pending_hours', 24))
    on conflict (user_id, dedupe_key) where dedupe_key is not null do nothing returning 1)
  select count(*) into v from ins; n := n + v;

  -- Calendar events about to start.
  for ev in select * from public.calendar_events
            where starts_at > now() and starts_at <= now() + make_interval(mins => public.setting_int('event_reminder_minutes', 60)) loop
    perform public.notify_event_audience(ev, 'EVENT_SOON', 'event-soon:' || ev.id);
  end loop;
  return n;
end $$;

------------------------------------------------------------------ dashboard data (spec 13.1), scoped to the caller
-- p_include_all: false returns only projects still in Phase 1 or Phase 2 (the dashboard); true returns every unlocked project (the Projects tab).
create function public.my_dashboard(p_include_all boolean default false) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_me uuid := auth.uid();
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  return jsonb_build_object('courses', coalesce((
    select jsonb_agg(jsonb_build_object(
      'cohort_course_id', cc.id, 'cohort_name', co.name, 'course_name', crs.name, 'course_start', cc.course_start_date,
      'unlock_time_utc', substr(co.unlock_time_utc::text, 1, 5),
      'cumulative', (select jsonb_build_object('score', cs.score_out_of_200, 'percentage', cs.percentage) from public.cumulative_scores cs where cs.student_id = v_me and cs.cohort_course_id = cc.id),
      'counted_projects', (select count(*) from public.cohort_projects cp2 join public.project_scores ps2 on ps2.cohort_project_id = cp2.id and ps2.student_id = v_me
                           where cp2.cohort_course_id = cc.id and ps2.counted_score is not null and cp2.phase1_ends_at < now()),
      'projects', coalesce((
        select jsonb_agg(jsonb_build_object(
          'cohort_project_id', cp.id, 'project_id', p.id, 'title', p.title, 'unlock_at', cp.unlock_at, 'phase1_ends_at', cp.phase1_ends_at, 'phase2_ends_at', cp.phase2_ends_at,
          'phase', case when now() <= cp.phase1_ends_at then 1 when now() <= cp.phase2_ends_at then 2 else 3 end,
          'tasks_total', (select count(*) from public.tasks t where t.project_id = p.id and t.status = 'PUBLISHED'),
          'tasks_done', (select count(*) from public.task_scores ts join public.tasks t on t.id = ts.task_id and t.status = 'PUBLISHED'
                         where ts.student_id = v_me and ts.cohort_project_id = cp.id),
          'live_score', coalesce(ps.live_score, 0), 'counted_score', ps.counted_score, 'counted_stage', coalesce(ps.counted_stage::text, 'NONE')
        ) order by cp.unlock_at desc)
        from public.cohort_projects cp
        join public.projects p on p.id = cp.project_id and p.status = 'PUBLISHED'
        left join public.project_scores ps on ps.cohort_project_id = cp.id and ps.student_id = v_me
        where cp.cohort_course_id = cc.id and cp.unlock_at <= now() and (p_include_all or cp.phase2_ends_at >= now())), '[]'::jsonb)
    ) order by co.start_date desc, crs.name)
    from public.enrollments e
    join public.cohort_courses cc on cc.id = e.cohort_course_id
    join public.cohorts co on co.id = cc.cohort_id
    join public.courses crs on crs.id = cc.course_id
    where e.student_id = v_me and e.status = 'ACTIVE'), '[]'::jsonb));
end $$;

------------------------------------------------------------------ grants
revoke all on all functions in schema public from public;
grant execute on function public.my_dashboard(boolean) to authenticated, service_role;
grant execute on function public.notify(uuid, text, jsonb, text), public.notify_event_audience(public.calendar_events, text, text),
  public.run_notification_jobs(), public.run_deadline_counting() to service_role;

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('notification-jobs', '*/5 * * * *', 'select public.run_notification_jobs()');
  end if;
end $$;
