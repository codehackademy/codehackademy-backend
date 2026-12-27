-- Only metadata from the private codehackademy-projects repository.
create table public.github_project_versions (
  id uuid primary key default gen_random_uuid(),
  folder text not null check (folder ~ '^[a-z0-9][a-z0-9-]{0,127}$'),
  version text not null check (length(version)<=64 and version ~ '^[0-9]+[.][0-9]+[.][0-9]+$'),
  revision text not null check (revision ~ '^[0-9a-f]{40}$'),
  path text generated always as (folder || '/' || version) stored,
  tasks text[] not null,
  unique(folder,version,revision)
);
alter table public.github_project_versions enable row level security;
revoke all on public.github_project_versions from public,anon,authenticated;
grant select on public.github_project_versions to authenticated, service_role;
create policy version_admin on public.github_project_versions for select to authenticated using (public.is_admin());

create function public.pin_github_version(p_folder text,p_version text,p_revision text,p_tasks text[])
returns uuid language plpgsql security definer set search_path=public as $$
declare result uuid;
begin
  if exists(select 1 from unnest(p_tasks) x where x is null or x !~ '^[a-z0-9][a-z0-9-]{0,127}$') then
    raise exception 'Invalid GitHub task' using errcode='23514';
  end if;
  insert into public.github_project_versions(folder,version,revision,tasks)
    values(p_folder,p_version,p_revision,p_tasks)
    on conflict(folder,version,revision) do nothing;
  select id into strict result from public.github_project_versions
    where folder=p_folder and version=p_version and revision=p_revision and tasks=p_tasks;
  return result;
end $$;
revoke all on function public.pin_github_version(text,text,text,text[]) from public,anon,authenticated;
grant execute on function public.pin_github_version(text,text,text,text[]) to service_role;

alter table public.projects add column github_version_id uuid references public.github_project_versions;
alter table public.tasks add column github_version_id uuid references public.github_project_versions,
  add column github_task_folder text,
  add column github_config_id uuid,
  add constraint github_pair check ((github_version_id is null) = (github_task_folder is null));
create index projects_github_version on public.projects(github_version_id) where github_version_id is not null;
create index tasks_github_version on public.tasks(github_version_id) where github_version_id is not null;

-- The trusted reference finalizer will insert a receipt only after verifying the exact revision.
create table public.github_reference_passes (
  task_id uuid references public.tasks on delete cascade,
  version_id uuid references public.github_project_versions,
  task_folder text not null,
  config_id uuid not null,
  evaluation_id uuid not null unique,
  score numeric not null check(score=100),
  primary key(task_id,version_id,task_folder,config_id)
);
alter table public.github_reference_passes enable row level security;
revoke all on public.github_reference_passes from public,anon,authenticated;
grant insert,select on public.github_reference_passes to service_role;

create function public.guard_github_task() returns trigger language plpgsql security definer set search_path=public as $$
declare pin uuid;
begin
  select github_version_id into pin from public.projects where id=new.project_id for share;
  if new.github_version_id is not null and (pin is distinct from new.github_version_id or
    not exists(select 1 from public.github_project_versions where id=pin and new.github_task_folder=any(tasks))) then
    raise exception 'Task folder does not belong to this revision. Reload the project.' using errcode='23514';
  end if;
  -- A certificate cannot survive changed execution settings or a folder switch.
  if new.github_version_id is null then
    new.github_config_id := null;
  elsif tg_op='INSERT' or row(new.github_version_id,new.github_task_folder,new.judging_mode,new.kind,
    new.language_runtime,new.entry_files,new.dependencies,new.time_limit_ms,new.memory_limit_mb,new.complexity_check_enabled)
    is distinct from row(old.github_version_id,old.github_task_folder,old.judging_mode,old.kind,
    old.language_runtime,old.entry_files,old.dependencies,old.time_limit_ms,old.memory_limit_mb,old.complexity_check_enabled) then
    new.github_config_id := gen_random_uuid();
  else
    new.github_config_id := old.github_config_id;
  end if;
  if pin is not null and new.judging_mode='ARBITER' then
    if new.github_version_id is null then
      raise exception 'Choose a GitHub task folder.' using errcode='23514';
    end if;
    if new.status='PUBLISHED' and not exists(select 1 from public.github_reference_passes
        where task_id=new.id and version_id=pin and task_folder=new.github_task_folder and config_id=new.github_config_id) then
      raise exception 'This revision needs a passing reference run.' using errcode='23514';
    end if;
  end if;
  return new;
end $$;
create trigger guard_github_task before insert or update on public.tasks for each row execute function public.guard_github_task();

create function public.change_github_version() returns trigger language plpgsql security definer set search_path=public as $$
begin
  if new.github_version_id is null then
    raise exception 'A linked project cannot lose its GitHub version.' using errcode='23514';
  end if;
  if exists(select 1 from public.tasks where project_id=new.id and judging_mode='ARBITER' and status='PUBLISHED') then
    raise exception 'Published Arbiter tasks need a reviewed version migration.' using errcode='23514';
  end if;
  -- Rebind compatible draft folders atomically. A missing folder rolls back the entire edit.
  update public.tasks set github_version_id=new.github_version_id
    where project_id=new.id and github_task_folder is not null;
  return new;
end $$;
create trigger github_project_change after update of github_version_id on public.projects for each row
  when (old.github_version_id is distinct from new.github_version_id) execute function public.change_github_version();

-- Keep legacy checks intact for pre-existing unmapped projects and human rubrics.
alter function public.task_publish_problems(uuid) rename to prior_task_publish_problems;
revoke execute on function public.prior_task_publish_problems(uuid) from public,anon,authenticated;
create function public.task_publish_problems(p_task uuid) returns table(code text,message text)
language plpgsql stable security definer set search_path=public as $$
declare t public.tasks; pin uuid;
begin
  perform public.require_admin();
  select * into t from public.tasks where id=p_task;
  if not found then return; end if;
  select github_version_id into pin from public.projects where id=t.project_id;
  if pin is null or t.judging_mode<>'ARBITER' then
    return query select * from public.prior_task_publish_problems(p_task);
    return;
  end if;
  if btrim(t.description_markdown)='' then return query select 'DESCRIPTION_MISSING','Add a task description.'; end if;
  if t.kind<>'GIT' and cardinality(t.entry_files)=0 then return query select 'NO_ENTRY_FILES','List the required files.'; end if;
  if t.github_version_id is distinct from pin then
    return query select 'NO_GITHUB_TASK','Select a task folder on the saved GitHub version.';
  elsif not exists(select 1 from public.github_reference_passes
      where task_id=t.id and version_id=pin and task_folder=t.github_task_folder and config_id=t.github_config_id) then
    return query select 'REFERENCE_NOT_VALIDATED','Arbiter must verify a reference score of 100 for this revision before publishing.';
  end if;
end $$;
revoke all on function public.task_publish_problems(uuid) from public,anon;
grant execute on function public.task_publish_problems(uuid) to authenticated,service_role;

create function public.guard_legacy_cases() returns trigger language plpgsql security definer set search_path=public as $$
begin
  if exists(select 1 from public.tasks t join public.projects p on p.id=t.project_id
    where t.id=new.task_id and p.github_version_id is not null) then
    raise exception 'Manage this assignment in the private projects repository.' using errcode='23514';
  end if;
  return new;
end $$;
create trigger github_cases before insert or update on public.test_cases for each row execute function public.guard_legacy_cases();
create trigger github_reference before insert or update on public.task_reference_solutions for each row execute function public.guard_legacy_cases();
revoke execute on function public.guard_github_task(), public.change_github_version(),public.guard_legacy_cases() from public,anon,authenticated;

create view public.github_task_references with (security_invoker=true) as
select t.project_id,t.id as task_id,t.github_config_id,v.folder as project_folder,v.version,v.revision,t.github_task_folder,
       v.path||'/'||t.github_task_folder as task_path
from public.tasks t join public.github_project_versions v on v.id=t.github_version_id;
revoke all on public.github_task_references from public,anon,authenticated;
grant select on public.github_task_references to authenticated,service_role;

create or replace function public.get_task_test_cases(p_task uuid) returns table (id uuid, name text, kind public.task_kind, input_spec jsonb, expected_spec jsonb, sort_order integer)
language sql stable security definer set search_path = public as $$
  select tc.id, tc.name, tc.kind, tc.input_spec, tc.expected_spec, tc.sort_order
  from public.test_cases tc join public.tasks t on t.id = tc.task_id
  where tc.task_id = p_task and exists(select 1 from public.projects p where p.id=t.project_id and p.github_version_id is null) and public.can_read_task(p_task)
    and (public.is_admin() or t.show_test_cases = 'ALL' or (t.show_test_cases = 'SAMPLES_ONLY' and tc.is_visible))
  order by tc.sort_order, tc.name
$$;
