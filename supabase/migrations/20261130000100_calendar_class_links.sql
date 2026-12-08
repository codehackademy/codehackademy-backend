-- Phase 4, slice B: class links, the student calendar and its iCal feed (spec 5.7, 10.4, 13.3).

------------------------------------------------------------------ class links (spec 10.4)
-- A link to a class session (URL, optional date and time) on a project or one of its tasks, for ONE cohort course.
-- Moderators of that course and admins manage them; the students of the course read them.
create table public.class_links (
  id uuid primary key default gen_random_uuid(),
  cohort_project_id uuid not null references public.cohort_projects (id) on delete cascade,
  task_id uuid references public.tasks (id) on delete cascade,
  title text not null default '' check (char_length(title) <= 160),
  url text not null check (char_length(url) <= 2000 and url ~ '^https://[^[:space:]]+$'),     -- https only: no javascript:, data: or plain http
  starts_at timestamptz,
  created_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index class_links_project_idx on public.class_links (cohort_project_id);
alter table public.class_links enable row level security;
create policy class_links_select on public.class_links for select to authenticated using (
  public.is_admin() or public.can_access_cohort_course(public.cohort_course_of_project(cohort_project_id)));   -- admins, and the course's students and moderators

create function public.class_link_staff(p_cohort_project uuid) returns void language plpgsql stable security definer set search_path = public as $$
declare v_cc uuid;
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  select cohort_course_id into v_cc from public.cohort_projects where id = p_cohort_project;
  if v_cc is null or not (public.is_admin() or public.moderates_cohort_course(v_cc)) then
    raise exception 'NOT_FOUND' using errcode = 'TS404';               -- not assigned: indistinguishable from missing
  end if;
end $$;

create function public.add_class_link(p_cohort_project uuid, p_task uuid, p_url text, p_title text, p_starts_at timestamptz default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid;
begin
  perform public.class_link_staff(p_cohort_project);
  if p_url is null or p_url !~ '^https://[^[:space:]]+$' or char_length(p_url) > 2000 or char_length(coalesce(p_title, '')) > 160 then
    raise exception 'VALIDATION_FAILED' using errcode = 'TS400';
  end if;
  if p_task is not null and not exists (
      select 1 from public.tasks t join public.cohort_projects cp on cp.project_id = t.project_id where t.id = p_task and cp.id = p_cohort_project) then
    raise exception 'VALIDATION_FAILED' using errcode = 'TS400';       -- the task must belong to this project
  end if;
  insert into public.class_links (cohort_project_id, task_id, title, url, starts_at, created_by)
  values (p_cohort_project, p_task, btrim(coalesce(p_title, '')), p_url, p_starts_at, auth.uid()) returning id into v_id;
  insert into public.audit_logs (actor_id, action, entity_type, entity_id, after_json)
  values (auth.uid(), 'CLASS_LINK_ADDED', 'class_links', v_id::text, jsonb_build_object('cohort_project_id', p_cohort_project, 'task_id', p_task, 'url', p_url, 'starts_at', p_starts_at));
  return v_id;
end $$;

create function public.update_class_link(p_id uuid, p_url text, p_title text, p_starts_at timestamptz default null) returns void
language plpgsql security definer set search_path = public as $$
declare l public.class_links;
begin
  select * into l from public.class_links where id = p_id;
  if not found then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  perform public.class_link_staff(l.cohort_project_id);
  if p_url is null or p_url !~ '^https://[^[:space:]]+$' or char_length(p_url) > 2000 or char_length(coalesce(p_title, '')) > 160 then
    raise exception 'VALIDATION_FAILED' using errcode = 'TS400';
  end if;
  update public.class_links set url = p_url, title = btrim(coalesce(p_title, '')), starts_at = p_starts_at, updated_at = now() where id = p_id;
  insert into public.audit_logs (actor_id, action, entity_type, entity_id, before_json, after_json)
  values (auth.uid(), 'CLASS_LINK_UPDATED', 'class_links', p_id::text, jsonb_build_object('url', l.url, 'title', l.title, 'starts_at', l.starts_at),
          jsonb_build_object('url', p_url, 'title', btrim(coalesce(p_title, '')), 'starts_at', p_starts_at));
end $$;

create function public.remove_class_link(p_id uuid) returns void language plpgsql security definer set search_path = public as $$
declare l public.class_links;
begin
  select * into l from public.class_links where id = p_id;
  if not found then raise exception 'NOT_FOUND' using errcode = 'TS404'; end if;
  perform public.class_link_staff(l.cohort_project_id);
  delete from public.class_links where id = p_id;
  insert into public.audit_logs (actor_id, action, entity_type, entity_id, before_json)
  values (auth.uid(), 'CLASS_LINK_REMOVED', 'class_links', p_id::text, jsonb_build_object('url', l.url, 'title', l.title, 'starts_at', l.starts_at));
end $$;

------------------------------------------------------------------ the calendar (spec 5.7, 13.3)
-- One student's calendar between two instants: project unlocks, Phase 1 and Phase 2 deadlines, class links that have a time, events
-- for the student's cohort or courses, and holidays (global, cohort-wide, or for one course). Saturday Challenge windows arrive with Phase 6.
-- Internal: reached through my_calendar() (the caller) or calendar_feed() (the holder of a feed token).
create function public.calendar_items(p_user uuid, p_from timestamptz, p_to timestamptz) returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if p_from is null or p_to is null or p_to <= p_from or p_to - p_from > interval '800 days' then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;
  return coalesce((
    with enr as (
      select cc.id as cc_id, cc.cohort_id, crs.name as course_name
      from public.enrollments e join public.cohort_courses cc on cc.id = e.cohort_course_id
      join public.cohorts co on co.id = cc.cohort_id and co.status <> 'DRAFT' join public.courses crs on crs.id = cc.course_id
      where e.student_id = p_user and e.status = 'ACTIVE'),
    items as (
      select 'UNLOCK:' || cp.id as id, 'UNLOCK' as kind, p.title, cp.unlock_at as starts_at, null::timestamptz as ends_at, false as all_day, enr.cc_id, enr.course_name,
             p.id as project_id, null::text as url, null::text as event_type, null::text as location, null::text as description
      from enr join public.cohort_projects cp on cp.cohort_course_id = enr.cc_id join public.projects p on p.id = cp.project_id and p.status = 'PUBLISHED'
      where cp.unlock_at >= p_from and cp.unlock_at < p_to
      union all
      select 'PHASE1:' || cp.id, 'PHASE1_DEADLINE', p.title, cp.phase1_ends_at, null, false, enr.cc_id, enr.course_name, p.id, null, null, null, null
      from enr join public.cohort_projects cp on cp.cohort_course_id = enr.cc_id join public.projects p on p.id = cp.project_id and p.status = 'PUBLISHED'
      where cp.phase1_ends_at >= p_from and cp.phase1_ends_at < p_to
      union all
      select 'PHASE2:' || cp.id, 'PHASE2_DEADLINE', p.title, cp.phase2_ends_at, null, false, enr.cc_id, enr.course_name, p.id, null, null, null, null
      from enr join public.cohort_projects cp on cp.cohort_course_id = enr.cc_id join public.projects p on p.id = cp.project_id and p.status = 'PUBLISHED'
      where cp.phase2_ends_at >= p_from and cp.phase2_ends_at < p_to
      union all
      select 'CLASS_LINK:' || l.id, 'CLASS_LINK', coalesce(nullif(l.title, ''), 'Class session: ' || p.title), l.starts_at, null, false, enr.cc_id, enr.course_name, p.id, l.url, null, null, null
      from enr join public.cohort_projects cp on cp.cohort_course_id = enr.cc_id join public.projects p on p.id = cp.project_id and p.status = 'PUBLISHED'
      join public.class_links l on l.cohort_project_id = cp.id
      where l.starts_at is not null and l.starts_at >= p_from and l.starts_at < p_to
      union all
      select 'EVENT:' || ev.id, 'EVENT', ev.title, ev.starts_at, ev.ends_at, false, ev.cohort_course_id,
             (select crs.name from public.cohort_courses cc2 join public.courses crs on crs.id = cc2.course_id where cc2.id = ev.cohort_course_id),
             null::uuid, null, ev.event_type::text, ev.location_or_link, nullif(ev.description, '')
      from public.calendar_events ev
      where ev.starts_at < p_to and ev.ends_at >= p_from
        and exists (select 1 from enr where enr.cohort_id = ev.cohort_id and (ev.cohort_course_id is null or ev.cohort_course_id = enr.cc_id))
      union all
      select 'HOLIDAY:' || h.id, 'HOLIDAY', h.label, (h.date::timestamp at time zone 'UTC'), null, true, h.cohort_course_id,
             (select crs.name from public.cohort_courses cc3 join public.courses crs on crs.id = cc3.course_id where cc3.id = h.cohort_course_id),
             null::uuid, null, null, null, null
      from public.holidays h
      where h.date >= (p_from at time zone 'UTC')::date and h.date <= (p_to at time zone 'UTC')::date
        and exists (select 1 from enr where (h.cohort_id is null and h.cohort_course_id is null) or (h.cohort_course_id is null and h.cohort_id = enr.cohort_id) or h.cohort_course_id = enr.cc_id)
    )
    select jsonb_agg(jsonb_build_object(
      'id', i.id, 'kind', i.kind, 'title', i.title, 'starts_at', i.starts_at, 'ends_at', i.ends_at, 'all_day', i.all_day,
      'date', case when i.all_day then to_char(i.starts_at at time zone 'UTC', 'YYYY-MM-DD') end,
      'cohort_course_id', i.cc_id, 'course_name', i.course_name, 'project_id', i.project_id, 'url', i.url,
      'event_type', i.event_type, 'location', i.location, 'description', i.description) order by i.starts_at, i.id)
    from items i), '[]'::jsonb);
end $$;

create function public.my_calendar(p_from timestamptz, p_to timestamptz) returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  return jsonb_build_object('items', public.calendar_items(auth.uid(), p_from, p_to));
end $$;

------------------------------------------------------------------ the iCal feed (spec 13.3)
-- A secret address per student. Whoever holds the token reads that student's schedule, nothing else (no scores, no names).
-- The token is stored readable by the student, who needs to copy it again; no browser role can select the column.
create table public.calendar_feeds (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  token text not null unique check (token ~ '^[0-9a-f]{64}$'),
  created_at timestamptz not null default now()
);
alter table public.calendar_feeds enable row level security;       -- no policies: only the functions below touch it
revoke all on public.calendar_feeds from anon, authenticated;

create function public.my_calendar_feed_token() returns text language plpgsql security definer set search_path = public, extensions as $$
declare v_me uuid := auth.uid(); v_token text;
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  if not exists (select 1 from public.profiles where id = v_me and role = 'STUDENT') then raise exception 'FORBIDDEN' using errcode = 'TS403'; end if;
  select token into v_token from public.calendar_feeds where user_id = v_me;
  if v_token is null then
    v_token := encode(gen_random_bytes(32), 'hex');
    insert into public.calendar_feeds (user_id, token) values (v_me, v_token);
  end if;
  return v_token;
end $$;

-- A new address; the old one stops working at once (use it if the link was shared by mistake).
create function public.reset_calendar_feed_token() returns text language plpgsql security definer set search_path = public, extensions as $$
declare v_me uuid := auth.uid(); v_token text := encode(gen_random_bytes(32), 'hex');
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  if not exists (select 1 from public.profiles where id = v_me and role = 'STUDENT') then raise exception 'FORBIDDEN' using errcode = 'TS403'; end if;
  insert into public.calendar_feeds (user_id, token) values (v_me, v_token)
  on conflict (user_id) do update set token = excluded.token, created_at = now();
  return v_token;
end $$;

-- Callable without signing in: calendar apps cannot log in. Unknown or malformed tokens return null and reveal nothing.
create function public.calendar_feed(p_token text) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_user uuid;
begin
  if p_token is null or p_token !~ '^[0-9a-f]{64}$' then return null; end if;
  select user_id into v_user from public.calendar_feeds where token = p_token;
  if v_user is null then return null; end if;
  return jsonb_build_object('items', public.calendar_items(v_user, now() - interval '60 days', now() + interval '400 days'));
end $$;

------------------------------------------------------------------ grants
revoke all on all functions in schema public from public;
grant select on public.class_links to authenticated;
grant all on public.class_links, public.calendar_feeds to service_role;
grant execute on function public.add_class_link(uuid, uuid, text, text, timestamptz), public.update_class_link(uuid, text, text, timestamptz),
  public.remove_class_link(uuid), public.my_calendar(timestamptz, timestamptz), public.my_calendar_feed_token(), public.reset_calendar_feed_token() to authenticated, service_role;
grant execute on function public.calendar_feed(text) to anon, authenticated, service_role;
grant execute on function public.class_link_staff(uuid), public.calendar_items(uuid, timestamptz, timestamptz) to service_role;
