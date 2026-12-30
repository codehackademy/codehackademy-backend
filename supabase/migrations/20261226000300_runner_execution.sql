-- D: each evaluation gets exactly one authenticated run. Store identifiers, never report data.
create table public.arbiter_runs (
 evaluation_id uuid primary key references public.evaluations(id),
 runner_id text not null check(runner_id ~ '^[1-9][0-9]*$'),
 run_id text not null check(run_id ~ '^[1-9][0-9]*$'),
 attempt text not null check(attempt ~ '^[1-9][0-9]*$'),
 workflow_id text not null check(workflow_id ~ '^[1-9][0-9]*$'),
 token_id_hash text not null unique check(token_id_hash ~ '^[a-f0-9]{64}$'),
 binding jsonb not null,
 start_hash text check(start_hash ~ '^[a-f0-9]{64}$'),
 claimed_at timestamptz not null default clock_timestamp(),
 start_deadline timestamptz not null,
 started_at timestamptz,
 unique(runner_id,run_id),
 check (binding->>'evaluation_id'=evaluation_id::text)
);
create table public.arbiter_completions (
 evaluation_id uuid primary key references public.arbiter_runs(evaluation_id),
 delivery_id uuid not null unique,
 conclusion text not null,
 received_at timestamptz not null default clock_timestamp(),
 processed_at timestamptz
);
create index pending_arbiter_completions on public.arbiter_completions(received_at) where processed_at is null;
alter table public.arbiter_runs enable row level security;
alter table public.arbiter_completions enable row level security;
revoke all on public.arbiter_runs,public.arbiter_completions from public,anon,authenticated,service_role;
grant select on public.arbiter_runs,public.arbiter_completions to service_role;

-- Called only after the Edge Function verifies GitHub OIDC against the deployment allowlist.
create function public.claim_arbiter_run(p_request jsonb,p_workflow text,p_token_hash text,p_start_hash text,
 p_key_id text,p_image text,p_fingerprint text) returns jsonb
language plpgsql security definer set search_path=public as $$
declare e public.evaluations; b public.evaluation_bindings; result jsonb;
begin
 select * into e from public.evaluations where id=(p_request->>'evaluation_id')::uuid for update;
 if not found or e.state not in ('dispatching','dispatched','uncertain') or e.runner is null
   or e.updated_at<=clock_timestamp()-interval '5 minutes'
   or e.submission_id::text is distinct from p_request->>'submission_id'
   or (p_request->>'runner') is distinct from ('codehackademy/arbiter-runner-'||e.runner)
   or exists(select 1 from public.arbiter_runs where evaluation_id=e.id)
 then raise exception 'RUN_CONFLICT' using errcode='TS409'; end if;
 perform 1 from public.submissions s join public.tasks t on t.id=s.task_id
 join public.profiles u on u.id=s.student_id join public.github_connections g on g.student_id=s.student_id
 where s.id=e.submission_id and s.status='QUEUED' and s.phase is not null
   and u.status='ACTIVE' and g.owner_id=s.github_owner_id and t.github_config_id=e.config_id
   and t.status='PUBLISHED' and t.judging_mode='ARBITER' for share of t,u,g,s;
 if not found then raise exception 'STALE_EVALUATION' using errcode='TS409'; end if;
 select * into strict b from public.evaluation_bindings where evaluation_id=e.id;
 result:=p_request||jsonb_build_object('assignment_id',b.assignment_id,'academic_task_id',b.academic_task_id,
    'config_id',b.config_id,'student_repository',b.student_repository,'commit_sha',b.commit_sha,
    'repository_id',b.repository_id,'owner_id',b.owner_id,'phase',b.phase,'projects_sha',b.projects_sha,
    'project_id',b.project_id,'project_version',b.project_version,'task_id',b.task_id,'entrypoint',b.entrypoint,
    'workflow_id',p_workflow,'key_id',p_key_id,'sandbox_image',p_image,'key_fingerprint',p_fingerprint);
 insert into public.arbiter_runs(evaluation_id,runner_id,run_id,attempt,workflow_id,token_id_hash,
   binding,start_hash,start_deadline) values(e.id,p_request->>'runner_id',p_request->>'run_id',
   p_request->>'attempt',p_workflow,p_token_hash,result,p_start_hash,clock_timestamp()+interval '4 minutes');
 -- A claim can arrive before the C worker receives 204. Fence its stale settlement.
 update public.evaluations set state='dispatched',dispatch_token=null,last_error=null,updated_at=clock_timestamp() where id=e.id;
 return result;
exception when unique_violation then raise exception 'RUN_CONFLICT' using errcode='TS409';
end $$;

create function public.start_arbiter_run(p_request jsonb,p_start_hash text) returns jsonb
language plpgsql security definer set search_path=public as $$
declare e public.evaluations; r public.arbiter_runs; ts timestamptz;
begin
 select * into e from public.evaluations where id=(p_request->>'evaluation_id')::uuid for update;
 if not found or e.state<>'dispatched' then raise exception 'RUN_CONFLICT' using errcode='TS409'; end if;
 select * into r from public.arbiter_runs where evaluation_id=e.id for update;
 ts:=clock_timestamp();
 if not found or r.start_hash is null or r.start_hash is distinct from p_start_hash
   or r.start_deadline<=ts or r.started_at is not null or not (r.binding @> p_request)
   or exists(select 1 from public.arbiter_completions where evaluation_id=e.id)
 then raise exception 'START_DENIED' using errcode='TS403'; end if;
 update public.submissions s set status='FETCHING',started_at=ts
   where s.id=e.submission_id and s.status='QUEUED' and exists(
    select 1 from public.tasks t join public.profiles u on u.id=s.student_id
    join public.github_connections g on g.student_id=u.id
    where t.id=s.task_id and t.github_config_id=e.config_id and t.judging_mode='ARBITER'
     and t.status='PUBLISHED' and u.status='ACTIVE' and u.role='STUDENT' and g.owner_id=s.github_owner_id);
 if not found then raise exception 'STALE_EVALUATION' using errcode='TS409'; end if;
 -- Follow existing transition guards. Neither intermediate write is externally visible.
 update public.submissions set status='TESTING' where id=e.submission_id;
 update public.arbiter_runs set start_hash=null,started_at=ts where evaluation_id=e.id;
 update public.evaluations set state='running',updated_at=ts where id=e.id;
 return jsonb_build_object('status','running','started_at',ts);
end $$;

-- A receipt is a work item for E. It does not mean that a grade exists.
create function public.receive_arbiter_completion(p_delivery uuid,p_identity jsonb,p_conclusion text)
returns jsonb language plpgsql security definer set search_path=public as $$
declare eid uuid; e public.evaluations; r public.arbiter_runs; prior public.arbiter_completions;
begin
 select evaluation_id into eid from public.arbiter_runs
 where runner_id=p_identity->>'runner_id' and run_id=p_identity->>'run_id';
 if not found then raise exception 'UNKNOWN_RUN' using errcode='TS404'; end if;
 select * into strict e from public.evaluations where id=eid for update;
 select * into strict r from public.arbiter_runs where evaluation_id=eid;
 if not (r.binding @> p_identity) then raise exception 'RUN_CONFLICT' using errcode='TS409'; end if;
 select * into prior from public.arbiter_completions where evaluation_id=eid or delivery_id=p_delivery
 order by (delivery_id=p_delivery) desc limit 1;
 if found then
   if prior.evaluation_id<>eid or prior.conclusion<>p_conclusion then raise exception 'DELIVERY_CONFLICT' using errcode='TS409'; end if;
   return '{"duplicate":true}'::jsonb;
 end if;
 if e.state not in ('running','dispatched') or (p_conclusion='success' and (r.started_at is null or e.state<>'running'))
 then raise exception 'RUN_CONFLICT' using errcode='TS409'; end if;
 insert into public.arbiter_completions(evaluation_id,delivery_id,conclusion) values(eid,p_delivery,p_conclusion);
 if r.started_at is null then
   perform public.fail_dispatch(eid,'RUNNER_SETUP_FAILED');
   update public.arbiter_runs set start_hash=null where evaluation_id=eid;
   update public.arbiter_completions set processed_at=clock_timestamp() where evaluation_id=eid;
 end if;
 return '{"duplicate":false}'::jsonb;
exception when unique_violation then raise exception 'DELIVERY_CONFLICT' using errcode='TS409';
end $$;

revoke execute on function public.claim_arbiter_run(jsonb,text,text,text,text,text,text),
 public.start_arbiter_run(jsonb,text),public.receive_arbiter_completion(uuid,jsonb,text) from public,anon,authenticated;
grant execute on function public.claim_arbiter_run(jsonb,text,text,text,text,text,text),
 public.start_arbiter_run(jsonb,text),public.receive_arbiter_completion(uuid,jsonb,text) to service_role;
