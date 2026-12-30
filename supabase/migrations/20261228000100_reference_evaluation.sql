-- Reference jobs use the same authenticated worker chain, never a student record.
-- The legacy dispatch field submission_id carries the opaque job UUID for reference jobs.
alter table public.evaluations alter column submission_id drop not null,
 add column reference_task_id uuid,
 add column requested_by uuid,
 add constraint evaluation_origin check (
   (submission_id is not null and reference_task_id is null and requested_by is null) or
   (submission_id is null and reference_task_id is not null and requested_by is not null));
create unique index one_active_reference on public.evaluations(reference_task_id,config_id)
 where reference_task_id is not null and state not in ('completed','failed','cancelled');
create index reference_history on public.evaluations(reference_task_id,config_id,created_at desc)
 where reference_task_id is not null;
revoke all on public.github_reference_passes from public,anon,authenticated,service_role;
grant select on public.github_reference_passes to service_role;
revoke insert,update,delete,truncate on public.evaluations,public.arbiter_runs,public.arbiter_completions from service_role;

-- Retain historical evaluations if a draft is deleted. A missing or changed draft
-- cannot reach settlement. Lock it against concurrent edits through receipt insertion.
create function public.reference_snapshot(p_task uuid,p_config uuid) returns jsonb
language sql volatile security definer set search_path=public as $$
 select jsonb_build_object('purpose','reference','academic_task_id',t.id,'assignment_id',t.project_id,
    'version_id',v.id,'config_id',t.github_config_id,'projects_sha',v.revision,'project_id',v.folder,
    'project_version',v.version,'task_id',t.github_task_folder,'entrypoint',t.entry_files[1],'phase',1)
 from public.tasks t join public.projects p on p.id=t.project_id and p.github_version_id=t.github_version_id
 join public.github_project_versions v on v.id=t.github_version_id
 where t.id=p_task and t.github_config_id=p_config and t.status='DRAFT' and t.judging_mode='ARBITER'
   and t.kind='FUNCTION' and t.language_runtime='NODE' and t.entry_files=array['isEven.js']
   and v.folder='calculator' and v.version='1.0.0' and t.github_task_folder='task-0'
   and t.github_task_folder=any(v.tasks)
 for share of t,p,v
$$;
revoke all on function public.reference_snapshot(uuid,uuid) from public,anon,authenticated,service_role;

-- Only the signed-in active administrator can queue a saved draft or inspect its state.
create function public.reference_evaluation(p_task uuid,p_config uuid,p_enqueue boolean default false)
returns text language plpgsql security definer set search_path=public as $$
declare snap jsonb; job uuid; mid bigint; latest text;
begin
 if not exists(select 1 from public.profiles where id=auth.uid() and role='ADMIN' and status='ACTIVE')
 then raise exception 'FORBIDDEN' using errcode='42501'; end if;
 if p_enqueue then
   perform 1 from public.tasks where id=p_task and github_config_id=p_config for update;
 end if;
 snap:=public.reference_snapshot(p_task,p_config);
 if snap is null then return 'unsupported'; end if;
 if exists(select 1 from public.github_reference_passes where task_id=p_task and config_id=p_config
   and version_id=(snap->>'version_id')::uuid and task_folder=snap->>'task_id' and score=100)
 then return 'certified'; end if;
 select state into latest from public.evaluations where reference_task_id=p_task and config_id=p_config
   order by created_at desc,id desc limit 1;
 if latest='completed' then return 'unavailable'; end if;
 if latest in ('queued','dispatching','dispatched','uncertain','running') then return latest; end if;
 if p_enqueue is not true then return coalesce(latest,'ready'); end if;
 insert into public.evaluations(reference_task_id,requested_by,version_id,config_id,task_folder,entrypoint,created_at)
 values(p_task,auth.uid(),(snap->>'version_id')::uuid,p_config,snap->>'task_id',snap->>'entrypoint',clock_timestamp())
 returning id into job;
 select pgmq.send('arbiter_jobs',jsonb_build_object('submission_id',job,'evaluation_id',job)) into mid;
 if mid is null then raise exception 'QUEUE_UNAVAILABLE'; end if;
 update public.evaluations set message_id=mid where id=job;
 return 'queued';
end $$;
revoke all on function public.reference_evaluation(uuid,uuid,boolean) from public,anon,authenticated,service_role;
grant execute on function public.reference_evaluation(uuid,uuid,boolean) to authenticated;

create or replace function public.reserve_dispatch() returns jsonb language plpgsql security definer set search_path=public as $$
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
 if msg.message is distinct from jsonb_build_object('evaluation_id',ev.id,'submission_id',coalesce(ev.submission_id,ev.id)) then
   perform public.fail_dispatch(ev.id,'INVALID_MESSAGE');
   return null;
 end if;
 if ev.reference_task_id is not null then
   if public.reference_snapshot(ev.reference_task_id,ev.config_id) is null then
     perform public.fail_dispatch(ev.id,'STALE_JOB');
     return null;
   end if;
 elsif not exists(select 1 from public.submissions s join public.tasks t on t.id=s.task_id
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
 return jsonb_build_object('evaluation_id',ev.id,'submission_id',coalesce(ev.submission_id,ev.id),'runner',slot,'lease',lease);
end $$;

create or replace function public.settle_dispatch(p_id uuid,p_lease uuid,p_outcome text,p_delay integer default 30)
returns boolean language plpgsql security definer set search_path=public as $$
declare ev public.evaluations; mid bigint;
begin
 select * into ev from public.evaluations where id=p_id and dispatch_token=p_lease and state='dispatching' for update;
 if not found then return false; end if;
 if p_outcome='retry' and ev.attempts<3 then
   select pgmq.send('arbiter_jobs',jsonb_build_object('evaluation_id',ev.id,'submission_id',coalesce(ev.submission_id,ev.id)),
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

create or replace function public.claim_arbiter_run(p_request jsonb,p_workflow text,p_token_hash text,p_start_hash text,
 p_key_id text,p_image text,p_fingerprint text) returns jsonb
language plpgsql security definer set search_path=public as $$
declare e public.evaluations; b public.evaluation_bindings; result jsonb;
begin
 select * into e from public.evaluations where id=(p_request->>'evaluation_id')::uuid for update;
 if not found or e.state not in ('dispatching','dispatched','uncertain') or e.runner is null
   or e.updated_at<=clock_timestamp()-interval '5 minutes'
   or coalesce(e.submission_id,e.id)::text is distinct from p_request->>'submission_id'
   or (p_request->>'runner') is distinct from ('codehackademy/arbiter-runner-'||e.runner)
   or exists(select 1 from public.arbiter_runs where evaluation_id=e.id)
 then raise exception 'RUN_CONFLICT' using errcode='TS409'; end if;
 if e.reference_task_id is not null then
   result:=public.reference_snapshot(e.reference_task_id,e.config_id);
   if result is null or (result->>'version_id')::uuid<>e.version_id or result->>'task_id'<>e.task_folder
      or result->>'entrypoint'<>e.entrypoint or coalesce(p_request->>'engine_sha','') !~ '^[a-f0-9]{40}$'
   then raise exception 'STALE_EVALUATION' using errcode='TS409'; end if;
   result:=p_request||result||jsonb_build_object('commit_sha',p_request->>'engine_sha',
     'workflow_id',p_workflow,'key_id',p_key_id,'sandbox_image',p_image,'key_fingerprint',p_fingerprint);
 else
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
 end if;
 insert into public.arbiter_runs(evaluation_id,runner_id,run_id,attempt,workflow_id,token_id_hash,
   binding,start_hash,start_deadline) values(e.id,p_request->>'runner_id',p_request->>'run_id',
   p_request->>'attempt',p_workflow,p_token_hash,result,p_start_hash,clock_timestamp()+interval '4 minutes');
 -- A claim can arrive before the C worker receives 204. Fence its stale settlement.
 update public.evaluations set state='dispatched',dispatch_token=null,last_error=null,updated_at=clock_timestamp() where id=e.id;
 return result;
exception when unique_violation then raise exception 'RUN_CONFLICT' using errcode='TS409';
end $$;

create or replace function public.start_arbiter_run(p_request jsonb,p_start_hash text) returns jsonb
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
 if e.reference_task_id is not null then
   if (r.binding @> public.reference_snapshot(e.reference_task_id,e.config_id)) is not true
   then raise exception 'STALE_EVALUATION' using errcode='TS409'; end if;
 else
   update public.submissions s set status='FETCHING',started_at=ts
     where s.id=e.submission_id and s.status='QUEUED' and exists(
      select 1 from public.tasks t join public.profiles u on u.id=s.student_id
      join public.github_connections g on g.student_id=u.id
      where t.id=s.task_id and t.github_config_id=e.config_id and t.judging_mode='ARBITER'
       and t.status='PUBLISHED' and u.status='ACTIVE' and u.role='STUDENT' and g.owner_id=s.github_owner_id);
   if not found then raise exception 'STALE_EVALUATION' using errcode='TS409'; end if;
   -- Follow existing transition guards. Neither intermediate write is externally visible.
   update public.submissions set status='TESTING' where id=e.submission_id;
 end if;
 update public.arbiter_runs set start_hash=null,started_at=ts where evaluation_id=e.id;
 update public.evaluations set state='running',updated_at=ts where id=e.id;
 return jsonb_build_object('status','running','started_at',ts);
end $$;

create or replace function public.settle_arbiter_report(p_id uuid,p_lease uuid,p_result jsonb) returns text
language plpgsql security definer set search_path=public as $$
declare e public.evaluations; c public.arbiter_completions; r public.arbiter_runs;
 s public.submissions; ts timestamptz; raw numeric; mult numeric; passed integer; reason text; recipient uuid;
begin
 select * into e from public.evaluations where id=p_id for update;
 if not found or e.state<>'running' then return 'stale'; end if;
 select * into c from public.arbiter_completions where evaluation_id=p_id for update;
 if not found or c.processed_at is not null or c.lease is null or c.lease is distinct from p_lease
   or c.available_at<=clock_timestamp() then return 'stale'; end if;
 select * into strict r from public.arbiter_runs where evaluation_id=p_id;
 ts:=clock_timestamp();
 if e.reference_task_id is not null then
   if r.started_at is null or (r.binding @> public.reference_snapshot(e.reference_task_id,e.config_id)) is not true
     or (r.binding @> jsonb_build_object('version_id',e.version_id,'task_id',e.task_folder,'entrypoint',e.entrypoint,
       'submission_id',e.id,'evaluation_id',e.id,'runner','codehackademy/arbiter-runner-'||e.runner,
       'run_id',r.run_id,'attempt',r.attempt,'runner_id',r.runner_id,'workflow_id',r.workflow_id,
       'commit_sha',r.binding->>'engine_sha')) is not true
     or coalesce(r.binding->>'engine_sha','') !~ '^[a-f0-9]{40}$'
   then reason:='STALE_REFERENCE'; end if;
 else
   select * into strict s from public.submissions where id=e.submission_id for update;
   if r.started_at is null or s.status<>'TESTING' or s.phase is null or s.final_score is not null
    or not exists(select 1 from public.evaluation_bindings v where v.evaluation_id=p_id
      and r.binding @> (to_jsonb(v)-'state'-'runner')
      and r.binding->>'runner'='codehackademy/arbiter-runner-'||v.runner
      and r.binding->>'run_id'=r.run_id and r.binding->>'attempt'=r.attempt
      and r.binding->>'runner_id'=r.runner_id and r.binding->>'workflow_id'=r.workflow_id)
   then raise exception 'RUN_CONFLICT' using errcode='TS409'; end if;

 end if;
 if reason is null then
   if c.conclusion<>'success' then
     reason:='WORKFLOW_FAILED';
   elsif p_result='{"expired":true}'::jsonb then
     reason:='ARTIFACT_EXPIRED';
   elsif p_result is null then
     if ts < least(c.received_at+interval '7 days',r.started_at+interval '7 days 15 minutes') then
       update public.arbiter_completions set lease=null,
         available_at=ts+make_interval(secs=>least(3600,30*(2^least(attempts,7))::integer))
         where evaluation_id=p_id;
       update public.evaluations set last_error='REPORT_UNAVAILABLE',updated_at=ts where id=p_id;
       if c.attempts>=3 and e.submission_id is not null then
         for recipient in select id from public.profiles where role='ADMIN' and status='ACTIVE' loop
           perform public.notify(recipient,'EVALUATION_FAILED',jsonb_build_object('submission_id',s.id,
             'reason','REPORT_UNAVAILABLE'),'report:'||p_id);
         end loop;
       end if;
       return 'retry';
     end if;
     reason:='REPORT_UNAVAILABLE';
   end if;
 end if;

 if reason is not null then
   if e.submission_id is not null then
     update public.submissions set status='SYSTEM_ERROR',error_code=reason,
      error_message='Evaluation could not be verified. Please submit again.',finished_at=ts where id=s.id;
   end if;
   update public.evaluations set state=case when c.conclusion='cancelled' then 'cancelled' else 'failed' end,
    last_error=reason,updated_at=ts where id=p_id;
 else
   if jsonb_typeof(p_result) is distinct from 'object'
    or p_result-'artifact_id'-'digest'-'passed'-'total'<>'{}'::jsonb
    or not (p_result @> '{"total":16}'::jsonb)
    or jsonb_typeof(p_result->'passed') is distinct from 'number'
    or coalesce(p_result->>'passed','') !~ '^([0-9]|1[0-6])$'
    or coalesce(p_result->>'artifact_id','') !~ '^[1-9][0-9]{0,19}$'
    or coalesce(p_result->>'digest','') !~ '^sha256:[0-9a-f]{64}$'
    or not (r.binding @> '{"project_id":"calculator","project_version":"1.0.0","task_id":"task-0","entrypoint":"isEven.js"}'::jsonb)
   then raise exception 'INVALID_RESULT' using errcode='TS400'; end if;
   passed:=(p_result->>'passed')::integer;
   if e.reference_task_id is not null then
     if passed=16 then
       insert into public.github_reference_passes(task_id,version_id,task_folder,config_id,evaluation_id,score)
         values(e.reference_task_id,e.version_id,e.task_folder,e.config_id,e.id,100);
     else
       reason:='REFERENCE_BELOW_100';
     end if;
     update public.evaluations set state=case when reason is null then 'completed' else 'failed' end,
       last_error=reason,updated_at=ts where id=p_id;
   else
     raw:=round(100.0*passed/16,2);
     mult:=public.phase_multiplier(s.phase);
     update public.submissions set status='COMPLETED',raw_score=raw,phase_multiplier=mult,
      final_score=round(raw*mult,2),tests_passed=passed,tests_total=16,judged_by_kind='ARBITER',
      judged_by_user_id=null,judged_at=ts,finished_at=ts where id=s.id;
     update public.evaluations set state='completed',last_error=null,updated_at=ts where id=p_id;
     perform public.recompute_live(s.student_id,s.cohort_project_id);
     perform public.apply_late_grading(s.id);
   end if;
   update public.arbiter_completions set artifact_id=p_result->>'artifact_id',artifact_digest=p_result->>'digest'
    where evaluation_id=p_id;
 end if;
 update public.arbiter_completions set processed_at=ts,lease=null where evaluation_id=p_id;
 return case when reason is null then 'completed' else 'failed' end;
end $$;
