-- Phase 1 revision: Cohort -> Courses -> Projects -> Tasks.
--  * Each cohort COURSE owns its settings (unlock time, phase lengths), its schedule, its holidays and its events.
--  * Holidays can be course-specific, cohort-wide (shared by every course in the cohort) or global (public holidays).
--  * Reordering projects re-dates cohorts (draft: fully; active: only projects that have not unlocked yet).
--  * Reference images (screenshots) for tasks, stored in a private bucket with RLS.

------------------------------------------------------------------ per-course settings
alter table public.cohort_courses
  add column unlock_time_utc time,
  add column phase1_hours integer check (phase1_hours > 0),
  add column phase2_hours integer check (phase2_hours > 0);
update public.cohort_courses cc set unlock_time_utc = c.unlock_time_utc, phase1_hours = c.phase1_hours, phase2_hours = c.phase2_hours
  from public.cohorts c where c.id = cc.cohort_id;
alter table public.cohort_courses alter column unlock_time_utc set not null, alter column phase1_hours set not null, alter column phase2_hours set not null;

-- New cohort courses start from the cohort's defaults; each course can then diverge.
create function public.cohort_course_defaults() returns trigger language plpgsql security definer set search_path = public as $$
declare c public.cohorts%rowtype;
begin
  select * into c from public.cohorts where id = new.cohort_id;
  new.unlock_time_utc := coalesce(new.unlock_time_utc, c.unlock_time_utc);
  new.phase1_hours := coalesce(new.phase1_hours, c.phase1_hours);
  new.phase2_hours := coalesce(new.phase2_hours, c.phase2_hours);
  return new;
end $$;
create trigger cohort_courses_defaults before insert on public.cohort_courses for each row execute function public.cohort_course_defaults();

------------------------------------------------------------------ course-scoped holidays
alter table public.holidays add column cohort_course_id uuid references public.cohort_courses (id) on delete cascade;
alter table public.holidays drop constraint holidays_cohort_id_date_key;
alter table public.holidays add constraint holidays_scope_date_key unique nulls not distinct (cohort_id, cohort_course_id, date);

create function public.holiday_scope() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.cohort_course_id is not null then
    select cohort_id into new.cohort_id from public.cohort_courses where id = new.cohort_course_id;
  end if;
  return new;
end $$;
create trigger holidays_scope before insert or update on public.holidays for each row execute function public.holiday_scope();

drop policy holidays_select on public.holidays;
create policy holidays_select on public.holidays for select to authenticated using (
  public.is_admin() or (cohort_id is null and cohort_course_id is null)
  or (cohort_course_id is null and (public.is_cohort_member(cohort_id) or public.moderates_cohort(cohort_id)))
  or (cohort_course_id is not null and public.can_access_cohort_course(cohort_course_id)));

------------------------------------------------------------------ scheduling reads per-course settings
drop function public.next_project_day(date, uuid);
create function public.next_project_day(p_date date, p_cohort uuid, p_cc uuid default null) returns date
language plpgsql stable security definer set search_path = public as $$
declare d date := p_date; n int := 0;
begin
  loop
    exit when extract(isodow from d) between 1 and 5 and not exists (
      select 1 from public.holidays h where h.date = d and (
        (h.cohort_id is null and h.cohort_course_id is null)                       -- global (public holiday)
        or (h.cohort_id = p_cohort and h.cohort_course_id is null)                 -- shared by every course of the cohort
        or (p_cc is not null and h.cohort_course_id = p_cc)));                     -- this course only
    d := d + 1; n := n + 1;
    if n > 3660 then raise exception 'no project day found within ten years'; end if;
  end loop;
  return d;
end $$;
grant execute on function public.next_project_day(date, uuid, uuid) to authenticated, service_role;

create or replace function public.schedule_cohort_course(p_cc uuid, p_from date default null) returns integer
language plpgsql security definer set search_path = public as $$
declare
  cc public.cohort_courses%rowtype;
  v_cursor date; v_day date; v_ud date; v_unlock timestamptz; v_p1 timestamptz; v_n integer := 0; r record; v_new uuid[];
begin
  perform public.require_admin();
  select * into cc from public.cohort_courses where id = p_cc;
  if not found then raise exception 'cohort course not found' using errcode = 'P0002'; end if;

  with ins as (
    insert into public.cohort_projects (cohort_course_id, project_id, unlock_at, phase1_ends_at, phase2_ends_at)
    select p_cc, p.id, now(), now() + interval '1 hour', now() + interval '2 hours'
    from public.projects p where p.course_id = cc.course_id
    on conflict (cohort_course_id, project_id) do nothing
    returning id)
  select coalesce(array_agg(id), '{}') into v_new from ins;

  v_cursor := public.next_project_day(cc.course_start_date, cc.cohort_id, p_cc);
  -- Nothing that is re-dated may land before p_from (e.g. in the past for a live cohort).
  if p_from is not null then v_cursor := greatest(v_cursor, public.next_project_day(p_from, cc.cohort_id, p_cc)); end if;

  for r in select cp.id, cp.dates_locked, cp.unlock_at from public.cohort_projects cp join public.projects p on p.id = cp.project_id
           where cp.cohort_course_id = p_cc order by p.sequence_no loop
    v_ud := (r.unlock_at at time zone 'UTC')::date;
    if not (r.id = any (v_new)) and (r.dates_locked or (p_from is not null and v_ud < p_from)) then
      v_cursor := greatest(v_cursor, public.next_project_day(v_ud + 1, cc.cohort_id, p_cc));
    else
      v_day := public.next_project_day(v_cursor, cc.cohort_id, p_cc);
      v_unlock := (v_day + cc.unlock_time_utc) at time zone 'UTC';
      v_p1 := v_unlock + make_interval(hours => cc.phase1_hours);
      update public.cohort_projects set unlock_at = v_unlock, phase1_ends_at = v_p1,
        phase2_ends_at = v_p1 + make_interval(hours => cc.phase2_hours) where id = r.id;
      v_cursor := public.next_project_day(v_day + 1, cc.cohort_id, p_cc);
      v_n := v_n + 1;
    end if;
  end loop;
  return v_n;
end $$;

-- Draft cohorts are re-dated completely; live cohorts only for projects that have not unlocked yet (students may already be working).
create function public.reschedule_safely(p_cc uuid) returns integer language plpgsql security definer set search_path = public as $$
declare v_status public.cohort_status;
begin
  perform public.require_admin();
  select c.status into v_status from public.cohort_courses cc join public.cohorts c on c.id = cc.cohort_id where cc.id = p_cc;
  if v_status = 'COMPLETED' then return 0; end if;
  return public.schedule_cohort_course(p_cc, case when v_status = 'ACTIVE' then ((now() at time zone 'UTC')::date + 1) end);
end $$;

create or replace function public.admin_set_course_start(p_cc uuid, p_start date) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.require_admin();
  update public.cohort_courses set course_start_date = p_start where id = p_cc;
  perform public.reschedule_safely(p_cc);
end $$;

create function public.admin_set_course_settings(p_cc uuid, p_start date, p_unlock time, p_phase1 integer, p_phase2 integer) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.require_admin();
  if p_phase1 < 1 or p_phase2 < 1 then raise exception 'phase lengths must be at least one hour' using errcode = '23514'; end if;
  update public.cohort_courses set course_start_date = p_start, unlock_time_utc = p_unlock, phase1_hours = p_phase1, phase2_hours = p_phase2 where id = p_cc;
  if not found then raise exception 'cohort course not found' using errcode = 'P0002'; end if;
  perform public.reschedule_safely(p_cc);
end $$;

drop function public.admin_add_holiday(uuid, date, text, boolean);
create function public.admin_add_holiday(p_cohort uuid, p_date date, p_label text, p_shift boolean default false, p_cc uuid default null) returns integer
language plpgsql security definer set search_path = public as $$
declare v_moved integer := 0; r record; v_cohort uuid := p_cohort;
begin
  perform public.require_admin();
  if p_cc is not null then select cohort_id into v_cohort from public.cohort_courses where id = p_cc; end if;
  insert into public.holidays (cohort_id, cohort_course_id, date, label) values (v_cohort, p_cc, p_date, p_label);
  if p_shift then
    for r in select cc.id from public.cohort_courses cc join public.cohorts c on c.id = cc.cohort_id
             where c.status <> 'COMPLETED' and (p_cc is null or cc.id = p_cc) and (v_cohort is null or cc.cohort_id = v_cohort) loop
      v_moved := v_moved + public.schedule_cohort_course(r.id, p_date);
    end loop;
  end if;
  return v_moved;
end $$;

-- Reordering the curriculum re-dates the cohorts that use it, so the order is reflected everywhere.
create or replace function public.reorder_projects(p_course uuid, p_ids uuid[]) returns void language plpgsql security definer set search_path = public as $$
declare r record;
begin
  perform public.require_admin();
  if (select count(*) from public.projects where course_id = p_course) <> cardinality(p_ids)
     or exists (select 1 from unnest(p_ids) i where not exists (select 1 from public.projects where id = i and course_id = p_course)) then
    raise exception 'the list must contain exactly the course projects' using errcode = '23514';
  end if;
  update public.projects p set sequence_no = o.n from unnest(p_ids) with ordinality as o (id, n) where p.id = o.id;
  set constraints all immediate;   -- surface any sequence conflict now, before dates are recalculated
  for r in select cc.id from public.cohort_courses cc where cc.course_id = p_course loop
    perform public.reschedule_safely(r.id);
  end loop;
end $$;

-- Cloning keeps each course's own settings.
create or replace function public.clone_cohort(p_source uuid, p_name text, p_start date, p_course_starts jsonb default '{}') returns uuid
language plpgsql security definer set search_path = public as $$
declare s public.cohorts%rowtype; v_new uuid; r record; v_cc uuid;
begin
  perform public.require_admin();
  select * into s from public.cohorts where id = p_source;
  if not found then raise exception 'source cohort not found' using errcode = 'P0002'; end if;
  insert into public.cohorts (name, start_date, unlock_time_utc, phase1_hours, phase2_hours, cloned_from_cohort_id, status)
  values (p_name, p_start, s.unlock_time_utc, s.phase1_hours, s.phase2_hours, p_source, 'DRAFT') returning id into v_new;
  for r in select course_id, unlock_time_utc, phase1_hours, phase2_hours from public.cohort_courses where cohort_id = p_source order by course_start_date loop
    insert into public.cohort_courses (cohort_id, course_id, course_start_date, unlock_time_utc, phase1_hours, phase2_hours)
    values (v_new, r.course_id, coalesce((p_course_starts ->> r.course_id::text)::date, p_start), r.unlock_time_utc, r.phase1_hours, r.phase2_hours) returning id into v_cc;
    perform public.schedule_cohort_course(v_cc);
  end loop;
  return v_new;
end $$;

------------------------------------------------------------------ reference images for tasks
create table public.task_reference_images (
  id uuid primary key default gen_random_uuid(),
  task_id uuid not null references public.tasks (id) on delete cascade,
  storage_path text not null unique,
  filename text not null check (char_length(filename) between 1 and 200),
  content_type text not null check (content_type in ('image/png', 'image/jpeg', 'image/webp', 'image/gif')),
  size_bytes integer not null check (size_bytes between 1 and 4194304),
  caption text not null default '' check (char_length(caption) <= 200),
  sort_order integer not null default 0,
  created_at timestamptz not null default now()
);
create index task_reference_images_task_idx on public.task_reference_images (task_id, sort_order);

create function public.limit_reference_images() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from public.task_reference_images where task_id = new.task_id) >= 8 then
    raise exception 'a task can have at most 8 reference images' using errcode = '23514';
  end if;
  return new;
end $$;
create trigger reference_images_limit before insert on public.task_reference_images for each row execute function public.limit_reference_images();
create trigger audit_task_reference_images after insert or update or delete on public.task_reference_images for each row execute function public.audit_row_change('id');

alter table public.task_reference_images enable row level security;
grant select, insert, update, delete on public.task_reference_images to authenticated;
grant all on public.task_reference_images to service_role;
create policy reference_images_select on public.task_reference_images for select to authenticated using (public.can_read_task(task_id));
create policy reference_images_admin_write on public.task_reference_images for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- Private bucket. Files are served through short-lived signed URLs created with the viewer's own session.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('task-reference-images', 'task-reference-images', false, 4194304, array['image/png', 'image/jpeg', 'image/webp', 'image/gif'])
on conflict (id) do nothing;
create policy task_images_admin_all on storage.objects for all to authenticated
  using (bucket_id = 'task-reference-images' and public.is_admin()) with check (bucket_id = 'task-reference-images' and public.is_admin());
create policy task_images_read on storage.objects for select to authenticated using (
  bucket_id = 'task-reference-images' and exists (select 1 from public.task_reference_images i where i.storage_path = storage.objects.name and public.can_read_task(i.task_id)));

------------------------------------------------------------------ privileges
revoke all on all functions in schema public from public;
grant execute on function public.reschedule_safely(uuid), public.admin_set_course_settings(uuid, date, time, integer, integer),
  public.admin_add_holiday(uuid, date, text, boolean, uuid), public.reorder_projects(uuid, uuid[]), public.schedule_cohort_course(uuid, date),
  public.admin_set_course_start(uuid, date), public.clone_cohort(uuid, text, date, jsonb) to authenticated, service_role;
