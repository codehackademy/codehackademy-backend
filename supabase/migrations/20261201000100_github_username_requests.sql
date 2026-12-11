-- Phase 4, slice C: GitHub username change requests (spec 13.3, 10.4).
-- The GitHub username is read-only for students. Changing it is a request that a moderator of the student's course, or an admin,
-- must approve, so a student cannot borrow someone else's repository. Submissions keep the username they were made with.
-- Not done here: confirming the new username exists on GitHub. That needs a network call from an Edge Function (Phase 2 slice B);
-- until then the approver is shown a link to the account to check it by eye.

create type public.request_status as enum ('PENDING', 'APPROVED', 'REJECTED', 'CANCELLED');

create table public.github_username_requests (
  id uuid primary key default gen_random_uuid(),
  student_id uuid not null references public.profiles (id) on delete cascade,
  old_username text,
  new_username text not null check (new_username ~* '^[a-z\d](?:[a-z\d]|-(?=[a-z\d])){0,38}$'),
  reason text check (char_length(reason) <= 500),
  status public.request_status not null default 'PENDING',
  decided_by uuid references public.profiles (id) on delete set null,
  decision_note text check (char_length(decision_note) <= 500),
  requested_at timestamptz not null default now(),
  decided_at timestamptz
);
-- One open request per student.
create unique index github_requests_one_pending on public.github_username_requests (student_id) where status = 'PENDING';
create index github_requests_student_idx on public.github_username_requests (student_id, requested_at desc);

alter table public.github_username_requests enable row level security;
-- A student reads their own; an admin or a moderator of the student's course reads theirs. Nobody writes the table directly.
create policy github_requests_select on public.github_username_requests for select to authenticated using (
  student_id = auth.uid() or public.is_admin() or public.moderates_student(student_id));

create function public.request_github_username_change(p_username text, p_reason text default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); p public.profiles; v_new text := btrim(coalesce(p_username, '')); v_id uuid; m record;
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  select * into p from public.profiles where id = v_me and role = 'STUDENT';
  if not found then raise exception 'FORBIDDEN' using errcode = 'TS403'; end if;
  if p.status <> 'ACTIVE' then raise exception 'ACCOUNT_SUSPENDED' using errcode = 'TS403'; end if;
  if v_new !~* '^[a-z\d](?:[a-z\d]|-(?=[a-z\d])){0,38}$' or char_length(coalesce(p_reason, '')) > 500 or lower(v_new) = lower(coalesce(p.github_username, '')) then
    raise exception 'VALIDATION_FAILED' using errcode = 'TS400';
  end if;
  if exists (select 1 from public.profiles where lower(github_username) = lower(v_new) and id <> v_me) then
    raise exception 'GITHUB_USERNAME_TAKEN' using errcode = 'TS409';
  end if;
  begin
    insert into public.github_username_requests (student_id, old_username, new_username, reason)
    values (v_me, p.github_username, v_new, nullif(btrim(coalesce(p_reason, '')), '')) returning id into v_id;
  exception when unique_violation then
    raise exception 'CONFLICT' using errcode = 'TS409';                  -- a request is already waiting
  end;
  for m in select distinct ma.moderator_id from public.enrollments e join public.moderator_assignments ma on ma.cohort_course_id = e.cohort_course_id
           where e.student_id = v_me and e.status = 'ACTIVE' loop
    perform public.notify(m.moderator_id, 'GITHUB_CHANGE_REQUESTED', jsonb_build_object('request_id', v_id, 'student_id', v_me, 'new_username', v_new));
  end loop;
  return v_id;
end $$;

create function public.cancel_github_username_request() returns void language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  update public.github_username_requests set status = 'CANCELLED', decided_at = now() where student_id = auth.uid() and status = 'PENDING';
end $$;

create function public.decide_github_username_change(p_request uuid, p_approve boolean, p_note text default null) returns void
language plpgsql security definer set search_path = public as $$
declare v_me uuid := auth.uid(); r public.github_username_requests; v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if v_me is null then raise exception 'UNAUTHENTICATED' using errcode = '42501'; end if;
  select * into r from public.github_username_requests where id = p_request for update;
  if not found or not (public.is_admin() or public.moderates_student(r.student_id)) then
    raise exception 'NOT_FOUND' using errcode = 'TS404';                 -- not assigned: indistinguishable from missing
  end if;
  if r.status <> 'PENDING' then raise exception 'CONFLICT' using errcode = 'TS409'; end if;
  if char_length(coalesce(v_note, '')) > 500 then raise exception 'VALIDATION_FAILED' using errcode = 'TS400'; end if;

  if p_approve then
    -- Checked again now: someone else may have taken the username since it was requested.
    if exists (select 1 from public.profiles where lower(github_username) = lower(r.new_username) and id <> r.student_id) then
      raise exception 'GITHUB_USERNAME_TAKEN' using errcode = 'TS409';
    end if;
    update public.profiles set github_username = r.new_username where id = r.student_id;     -- audited by the profiles trigger, with this person as actor
  end if;
  update public.github_username_requests
  set status = case when p_approve then 'APPROVED' else 'REJECTED' end::public.request_status, decided_by = v_me, decision_note = v_note, decided_at = now()
  where id = p_request;
  perform public.notify(r.student_id, case when p_approve then 'GITHUB_CHANGE_APPROVED' else 'GITHUB_CHANGE_REJECTED' end,
                        jsonb_build_object('request_id', r.id, 'new_username', r.new_username, 'note', v_note));
end $$;

revoke all on all functions in schema public from public;
grant select on public.github_username_requests to authenticated;
grant all on public.github_username_requests to service_role;
grant execute on function public.request_github_username_change(text, text), public.cancel_github_username_request(),
  public.decide_github_username_change(uuid, boolean, text) to authenticated, service_role;
