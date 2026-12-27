-- Milestone C. PGMQ is required in production. The disposable test cluster supplies only its API.
do $$
begin
  if to_regprocedure('pgmq.create(text)') is null then
    create extension if not exists pgmq;
  end if;
  perform pgmq.create('arbiter_jobs');
  perform pgmq.create('arbiter_dead');
end $$;

create table public.github_connections (
 student_id uuid primary key references public.profiles(id),
 login text not null,
 owner_id text unique check(owner_id ~ '^[1-9][0-9]*$'),
 verified_at timestamptz,
 challenge uuid,
 expires_at timestamptz,
 check ((owner_id is null)=(verified_at is null))
);
create function public.reset_github_connection() returns trigger language plpgsql security definer set search_path=public as $$
begin
 delete from public.github_connections where student_id=new.id;
 return new;
end $$;
create trigger reset_github_connection after update of github_username on public.profiles for each row
 when (old.github_username is distinct from new.github_username) execute function public.reset_github_connection();

create function public.connect_github(p_student uuid, p_challenge uuid default null,
 p_login text default null, p_owner text default null) returns jsonb
language plpgsql security definer set search_path=public as $$
declare login_name text; c public.github_connections;
begin
 select github_username into login_name from public.profiles where id=p_student and role='STUDENT' and status='ACTIVE' for update;
 if login_name is null then raise exception 'GITHUB_REQUIRED' using errcode='TS403'; end if;
 if p_challenge is null then
   insert into public.github_connections(student_id,login,challenge,expires_at)
   values(p_student,login_name,gen_random_uuid(),now()+interval '10 minutes')
   on conflict(student_id) do update set challenge=excluded.challenge,expires_at=excluded.expires_at
   returning * into c;
   return jsonb_build_object('challenge',c.challenge,'expires_at',c.expires_at);
 end if;
 update public.github_connections set owner_id=p_owner,verified_at=now(),challenge=null,expires_at=null
 where student_id=p_student and challenge=p_challenge and expires_at>clock_timestamp()
   and lower(login)=lower(p_login) and login=login_name and p_owner is not null
   and (owner_id is null or owner_id=p_owner);
 if not found then raise exception 'PROOF_INVALID' using errcode='TS403'; end if;
 return '{"verified":true}'::jsonb;
exception when unique_violation then raise exception 'PROOF_INVALID' using errcode='TS403';
end $$;

alter table public.submissions add column github_owner_id text, add column github_repository_id text,
 add constraint submission_github_ids check (
   (github_owner_id is null and github_repository_id is null) or
   (github_owner_id is not null and github_repository_id is not null and
    github_owner_id ~ '^[1-9][0-9]*$' and github_repository_id ~ '^[1-9][0-9]*$'));
create function public.freeze_repository() returns trigger language plpgsql as $$
begin
 if row(old.github_owner_id,old.github_repository_id,old.github_username) is distinct from
    row(new.github_owner_id,new.github_repository_id,new.github_username) then
   raise exception 'Repository identity is immutable' using errcode='23514';
 end if;
 return new;
end $$;
create trigger freeze_repository before update on public.submissions for each row execute function public.freeze_repository();

create table public.evaluations (
 id uuid primary key default gen_random_uuid(),
 submission_id uuid not null unique references public.submissions(id),
 version_id uuid not null references public.github_project_versions(id),
 config_id uuid not null,
 task_folder text not null,
 entrypoint text not null,
 state text not null default 'queued' check(state in ('queued','dispatching','uncertain','dispatched','running','completed','failed','cancelled')),
 runner smallint check(runner between 1 and 10),
 message_id bigint unique,
 attempts smallint not null default 0 check(attempts between 0 and 3),
 dispatch_token uuid,
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now(),
 last_error text
);
create index evaluations_state_age on public.evaluations(state,updated_at);
create table public.runner_rotation (
 singleton boolean primary key default true check(singleton),
 next_runner smallint not null check(next_runner between 1 and 10)
);
insert into public.runner_rotation(next_runner) values(1);

alter table public.github_connections enable row level security;
alter table public.evaluations enable row level security;
alter table public.runner_rotation enable row level security;
revoke all on public.github_connections,public.evaluations,public.runner_rotation from public,anon,authenticated;
grant select on public.evaluations to service_role;
grant select(id,submission_id,state,created_at,updated_at) on public.evaluations to authenticated;
create policy evaluation_owner on public.evaluations for select to authenticated using (
 exists(select 1 from public.submissions s where s.id=submission_id and s.student_id=auth.uid())
);

-- Called before GitHub access and again inside the accepting transaction. Never trust a client-supplied owner.
create function public.assignment_snapshot(p_student uuid,p_assignment uuid,p_task uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare u public.profiles; owner_key text; r record;
begin
 select * into u from public.profiles where id=p_student and role='STUDENT' for update;
 if not found then raise exception 'FORBIDDEN' using errcode='TS403'; end if;
 if u.status<>'ACTIVE' then raise exception 'ACCOUNT_SUSPENDED' using errcode='TS403'; end if;
 select owner_id into owner_key from public.github_connections where student_id=p_student and login=u.github_username;
 if owner_key is null then raise exception 'GITHUB_REQUIRED' using errcode='TS403'; end if;

 select cp.unlock_at,cp.phase2_ends_at,c.status as cohort_status,c.end_date,p.repo_name,
    t.judging_mode,t.entry_files,t.github_task_folder,t.github_version_id,t.github_config_id,t.kind,t.language_runtime
 into r
 from public.cohort_projects cp
 join public.cohort_courses cc on cc.id=cp.cohort_course_id
 join public.courses cr on cr.id=cc.course_id and cr.status='PUBLISHED'
 join public.cohorts c on c.id=cc.cohort_id and c.status in ('ACTIVE','COMPLETED')
 join public.cohort_members m on m.cohort_id=c.id and m.user_id=p_student and m.member_role='STUDENT'
 join public.enrollments en on en.cohort_course_id=cc.id and en.student_id=p_student and en.status='ACTIVE'
 join public.projects p on p.id=cp.project_id and p.course_id=cc.course_id and p.status='PUBLISHED'
 join public.tasks t on t.project_id=p.id and t.status='PUBLISHED'
 where cp.id=p_assignment and t.id=p_task
 for share of cp,cc,cr,c,m,en,p,t;
 if not found then raise exception 'FORBIDDEN_COHORT' using errcode='TS403'; end if;
 if r.unlock_at>clock_timestamp() then raise exception 'PROJECT_LOCKED' using errcode='TS423'; end if;
 if r.cohort_status='COMPLETED' and (r.end_date is null or clock_timestamp()<=r.phase2_ends_at or
    clock_timestamp()>=((r.end_date+1)::timestamp+interval '6 months') at time zone 'UTC') then
    raise exception 'PROJECT_CLOSED' using errcode='TS403';
 end if;
 if r.repo_name is null then raise exception 'REPO_NOT_FOUND' using errcode='TS404'; end if;
 if r.judging_mode='ARBITER' and (
   r.kind<>'FUNCTION' or r.language_runtime<>'NODE' or r.entry_files<>array['isEven.js'] or
   not exists(select 1 from public.github_project_versions v join public.github_reference_passes cert on cert.version_id=v.id
     where v.id=r.github_version_id and v.folder='calculator' and v.version='1.0.0'
       and r.github_task_folder='task-0' and cert.task_id=p_task and cert.config_id=r.github_config_id
       and cert.task_folder=r.github_task_folder and cert.score=100)) then
   raise exception 'TASK_UNAVAILABLE' using errcode='TS409';
 end if;
 return jsonb_build_object('login',u.github_username,'owner_id',owner_key,'repository',r.repo_name,
    'mode',r.judging_mode,'files',r.entry_files,'config_id',r.github_config_id,
    'version_id',r.github_version_id,'task_folder',r.github_task_folder);
end $$;

create function public.accept_assignment(p_student uuid,p_assignment uuid,p_task uuid,p_expected jsonb,
 p_repository text,p_repository_id text,p_sha text) returns jsonb
language plpgsql security definer set search_path=public as $$
declare snap jsonb; mode public.judging_mode; active public.submissions; prior public.submissions;
 at_time timestamptz; sid uuid; eid uuid; attempt integer; mid bigint;
begin
 -- The profile row lock serializes different tasks as well as identical requests.
 snap:=public.assignment_snapshot(p_student,p_assignment,p_task);
 if snap is distinct from p_expected then raise exception 'ASSIGNMENT_CHANGED' using errcode='TS409'; end if;
 if p_repository is null or lower(p_repository)<>lower((snap->>'login')||'/'||(snap->>'repository'))
    or p_repository_id is null or p_repository_id !~ '^[1-9][0-9]*$' or p_sha is null or p_sha !~ '^[a-f0-9]{40}$'
 then raise exception 'VALIDATION_FAILED' using errcode='TS400'; end if;
 mode:=(snap->>'mode')::public.judging_mode;
 at_time:=clock_timestamp();
 select * into active from public.submissions where student_id=p_student and task_id=p_task
  and not public.submission_is_terminal(status) for update;
 if found and not (mode='PEER' and active.status in ('SUBMITTED','AWAITING_REVIEW')
    and active.cohort_project_id=p_assignment and active.commit_sha<>p_sha) then
   raise exception 'TASK_ALREADY_GRADING' using errcode='TS409';
 end if;
 select * into prior from public.submissions where student_id=p_student and task_id=p_task and cohort_project_id=p_assignment
    and commit_sha=p_sha and status in ('COMPLETED','REVIEWED') and
    (github_repository_id=p_repository_id or (github_repository_id is null and lower(repo_url)=lower('https://github.com/'||p_repository)))
    order by queued_at desc limit 1;
 if found then
   select id into eid from public.evaluations where submission_id=prior.id;
   return jsonb_build_object('success',true,'submission_id',prior.id,'evaluation_id',eid,'status',lower(prior.status::text),'reused',true);
 end if;
 if exists(select 1 from public.submissions where student_id=p_student and task_id=p_task
   and queued_at>at_time-make_interval(secs=>public.setting_int('submission_cooldown_seconds',30))) then
   raise exception 'COOLDOWN_ACTIVE' using errcode='TS429';
 end if;
 if active.id is not null then
   update public.submissions set status='CANCELLED' where id=active.id;
   update public.review_links set closed_at=at_time where submission_id=active.id and closed_at is null;
 end if;
 if (select count(*) from public.submissions where student_id=p_student and not public.submission_is_terminal(status))
    >=public.setting_int('max_concurrent_submissions',3) then
   raise exception 'TOO_MANY_ACTIVE_SUBMISSIONS' using errcode='TS429';
 end if;
 select count(*)+1 into attempt from public.submissions where student_id=p_student and task_id=p_task
   and status not in ('FETCH_FAILED','SYSTEM_ERROR','CANCELLED');
 insert into public.submissions(task_id,cohort_project_id,student_id,github_username,repo_url,commit_sha,
    github_owner_id,github_repository_id,status,phase,queued_at,attempt_no)
 values(p_task,p_assignment,p_student,snap->>'login','https://github.com/'||p_repository,p_sha,snap->>'owner_id',p_repository_id,
    (case when mode='ARBITER' then 'QUEUED' else 'SUBMITTED' end)::public.submission_status,
    case when mode='PEER' then null else public.phase_at(p_assignment,at_time) end,at_time,attempt)
 returning id into sid;
 if mode='ARBITER' then
   insert into public.evaluations(submission_id,version_id,config_id,task_folder,entrypoint)
    values(sid,(snap->>'version_id')::uuid,(snap->>'config_id')::uuid,snap->>'task_folder',snap->'files'->>0)
    returning id into eid;
   select pgmq.send('arbiter_jobs',jsonb_build_object('submission_id',sid,'evaluation_id',eid)) into mid;
   if mid is null then raise exception 'QUEUE_UNAVAILABLE'; end if;
   update public.evaluations set message_id=mid where id=eid;
 else
   update public.submissions set status='AWAITING_REVIEW' where id=sid;
 end if;
 return jsonb_build_object('success',true,'submission_id',sid,'evaluation_id',eid,'reused',false,
   'status',case when mode='ARBITER' then 'queued' else 'awaiting_review' end);
end $$;

-- Only a definite rejection can be retried automatically. An ambiguous HTTP result
-- remains claimable by its assigned runner until reconciliation or timeout.
create function public.fail_dispatch(p_id uuid,p_code text) returns void
language plpgsql security definer set search_path=public as $$
declare sid uuid; a uuid;
begin
 update public.evaluations set state='failed',last_error=p_code,updated_at=clock_timestamp(),dispatch_token=null
 where id=p_id and state in ('queued','dispatching','uncertain','dispatched') returning submission_id into sid;
 if not found then return; end if;
 update public.submissions set status='SYSTEM_ERROR',error_code=p_code,
   error_message='Evaluation could not start. Please try again later.'
   where id=sid and status='QUEUED';
 perform pgmq.send('arbiter_dead',jsonb_build_object('evaluation_id',p_id,'submission_id',sid,'reason',p_code));
 for a in select id from public.profiles where role='ADMIN' and status='ACTIVE' loop
   perform public.notify(a,'EVALUATION_FAILED',jsonb_build_object('submission_id',sid,'reason',p_code),'dispatch:'||p_id);
 end loop;
end $$;

create function public.reserve_dispatch() returns jsonb language plpgsql security definer set search_path=public as $$
declare msg record; ev public.evaluations; slot smallint; lease uuid;
begin
 select * into msg from pgmq.read('arbiter_jobs',60,1);
 if not found then return null; end if;
 -- Transfer the message to the durable HTTP intent in this same transaction.
 perform pgmq.archive('arbiter_jobs',msg.msg_id);
 select * into ev from public.evaluations where message_id=msg.msg_id for update;
 if not found then
   perform pgmq.send('arbiter_dead',jsonb_build_object('message_id',msg.msg_id,'reason','UNKNOWN_JOB'));
   return null;
 end if;
 if ev.state<>'queued' then return null; end if;
 if msg.message is distinct from jsonb_build_object('evaluation_id',ev.id,'submission_id',ev.submission_id) then
   perform public.fail_dispatch(ev.id,'INVALID_MESSAGE');
   return null;
 end if;
 if not exists(select 1 from public.submissions s join public.tasks t on t.id=s.task_id
     join public.profiles u on u.id=s.student_id join public.github_connections g on g.student_id=u.id
     where s.id=ev.submission_id and s.status='QUEUED' and t.github_config_id=ev.config_id
       and t.judging_mode='ARBITER' and u.status='ACTIVE' and g.owner_id=s.github_owner_id) then
   perform public.fail_dispatch(ev.id,'STALE_JOB');
   return null;
 end if;
 slot:=ev.runner;
 if slot is null then
   select next_runner into strict slot from public.runner_rotation where singleton for update;
   update public.runner_rotation set next_runner=slot%10+1 where singleton;
 end if;
 lease:=gen_random_uuid();
 update public.evaluations set state='dispatching',attempts=attempts+1,dispatch_token=lease,
    runner=slot,updated_at=clock_timestamp() where id=ev.id;
 return jsonb_build_object('evaluation_id',ev.id,'submission_id',ev.submission_id,'runner',slot,'lease',lease);
end $$;

create function public.settle_dispatch(p_id uuid,p_lease uuid,p_outcome text,p_delay integer default 30)
returns boolean language plpgsql security definer set search_path=public as $$
declare ev public.evaluations; mid bigint;
begin
 select * into ev from public.evaluations where id=p_id and dispatch_token=p_lease and state='dispatching' for update;
 if not found then return false; end if;
 if p_outcome='retry' and ev.attempts<3 then
   select pgmq.send('arbiter_jobs',jsonb_build_object('evaluation_id',ev.id,'submission_id',ev.submission_id),
     greatest(5,least(3600,p_delay))) into strict mid;
   if mid is null then raise exception 'QUEUE_UNAVAILABLE'; end if;
   update public.evaluations set state='queued',dispatch_token=null,message_id=mid,last_error='RATE_LIMITED',
     updated_at=clock_timestamp() where id=ev.id;
 elsif p_outcome in ('retry','rejected') then
   perform public.fail_dispatch(ev.id,'DISPATCH_REJECTED');
 elsif p_outcome in ('dispatched','uncertain') then
   update public.evaluations set state=p_outcome,dispatch_token=null,updated_at=clock_timestamp(),
     last_error=case when p_outcome='uncertain' then 'ACK_UNKNOWN' end where id=ev.id;
 else raise exception 'Invalid dispatch outcome'; end if;
 return true;
end $$;

create function public.sweep_dispatches() returns integer language plpgsql security definer set search_path=public as $$
declare ev public.evaluations; n integer:=0;
begin
 for ev in select * from public.evaluations where state in ('dispatching','uncertain','dispatched')
  and updated_at<now()-interval '5 minutes' order by updated_at limit 100 for update skip locked loop
   -- Terminal row fences a delayed claim. Never send the same uncertain request twice.
   perform public.fail_dispatch(ev.id,'RUNNER_NOT_CONFIRMED');
   n:=n+1;
 end loop;
 return n;
end $$;

-- Server reads only. The eventual claim handler must match runner + state under row lock.
create view public.evaluation_bindings with (security_invoker=true) as
 select e.id as evaluation_id,e.submission_id,e.state,e.runner,e.config_id,s.cohort_project_id as assignment_id,
 s.task_id as academic_task_id,s.commit_sha,substr(s.repo_url,length('https://github.com/')+1) as student_repository,
 s.github_repository_id as repository_id,s.github_owner_id as owner_id,s.phase,
 v.folder as project_id,v.version as project_version,v.revision as projects_sha,e.task_folder as task_id,e.entrypoint
 from public.evaluations e join public.submissions s on s.id=e.submission_id
 join public.github_project_versions v on v.id=e.version_id;
revoke all on public.evaluation_bindings from public,anon,authenticated;
grant select on public.evaluation_bindings to service_role;
revoke execute on function public.create_submission(uuid,uuid,text,text) from public,anon,authenticated,service_role;
revoke execute on function public.reset_github_connection(),public.freeze_repository(),
 public.fail_dispatch(uuid,text),public.connect_github(uuid,uuid,text,text),
 public.assignment_snapshot(uuid,uuid,uuid),public.accept_assignment(uuid,uuid,uuid,jsonb,text,text,text),
 public.reserve_dispatch(),public.settle_dispatch(uuid,uuid,text,integer),public.sweep_dispatches()
 from public,anon,authenticated;
grant execute on function public.connect_github(uuid,uuid,text,text),public.assignment_snapshot(uuid,uuid,uuid),
 public.accept_assignment(uuid,uuid,uuid,jsonb,text,text,text),public.reserve_dispatch(),
 public.settle_dispatch(uuid,uuid,text,integer),public.sweep_dispatches() to service_role;
do $$
begin
 if exists(select 1 from pg_extension where extname='pg_cron') then
   perform cron.schedule('arbiter-dispatch-watchdog','* * * * *','select public.sweep_dispatches()');
 end if;
end $$;
