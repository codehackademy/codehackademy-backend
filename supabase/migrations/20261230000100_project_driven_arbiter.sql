-- Apply after reference_evaluation, before enabling submissions on the fresh install.
-- Never invent the manifest of a previously issued receipt.
alter table public.github_reference_passes add column suite_hash text not null
 check(suite_hash ~ '^[0-9a-f]{64}$');

create or replace function public.assignment_snapshot(p_student uuid,p_assignment uuid,p_task uuid)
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
   cardinality(r.entry_files)<1 or
   not exists(select 1 from public.github_project_versions v join public.github_reference_passes cert on cert.version_id=v.id
     where v.id=r.github_version_id and r.github_task_folder=any(v.tasks)
       and cert.task_id=p_task and cert.config_id=r.github_config_id
       and cert.task_folder=r.github_task_folder and cert.score=100)) then
   raise exception 'TASK_UNAVAILABLE' using errcode='TS409';
 end if;
 return jsonb_build_object('login',u.github_username,'owner_id',owner_key,'repository',r.repo_name,
    'mode',r.judging_mode,'files',r.entry_files,'config_id',r.github_config_id,
    'version_id',r.github_version_id,'task_folder',r.github_task_folder);
end $$;

create or replace function public.reference_snapshot(p_task uuid,p_config uuid) returns jsonb
language sql volatile security definer set search_path=public as $$
 select jsonb_build_object('purpose','reference','academic_task_id',t.id,'assignment_id',t.project_id,
    'version_id',v.id,'config_id',t.github_config_id,'projects_sha',v.revision,'project_id',v.folder,
    'project_version',v.version,'task_id',t.github_task_folder,'entrypoint',t.entry_files[1],'phase',1)
 from public.tasks t join public.projects p on p.id=t.project_id and p.github_version_id=t.github_version_id
 join public.github_project_versions v on v.id=t.github_version_id
 where t.id=p_task and t.github_config_id=p_config and t.status='DRAFT' and t.judging_mode='ARBITER'
   and cardinality(t.entry_files)>0
   and t.github_task_folder=any(v.tasks)
 for share of t,p,v
$$;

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
   result:=p_request||result||jsonb_build_object('commit_sha',result->>'projects_sha',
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
       'commit_sha',r.binding->>'projects_sha')) is not true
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
    or p_result-'artifact_id'-'digest'-'passed'-'total'-'raw'-'suite_hash'<>'{}'::jsonb
    or jsonb_typeof(p_result->'total') is distinct from 'number'
    or coalesce(p_result->>'total','') !~ '^[1-9][0-9]{0,4}$'
    or jsonb_typeof(p_result->'passed') is distinct from 'number'
    or coalesce(p_result->>'passed','') !~ '^(0|[1-9][0-9]{0,4})$'
    or jsonb_typeof(p_result->'raw') is distinct from 'number'
    or coalesce(p_result->>'raw','') !~ '^(0|[1-9][0-9]{0,2})([.][0-9]{1,2})?$'
    or coalesce(p_result->>'suite_hash','') !~ '^[0-9a-f]{64}$'
    or coalesce(p_result->>'artifact_id','') !~ '^[1-9][0-9]{0,19}$'
    or coalesce(p_result->>'digest','') !~ '^sha256:[0-9a-f]{64}$'
   then raise exception 'INVALID_RESULT' using errcode='TS400'; end if;
   passed:=(p_result->>'passed')::integer;
   raw:=(p_result->>'raw')::numeric;
   if (p_result->>'total')::int>10000 or passed>(p_result->>'total')::int or raw>100
     or (passed=0 and raw<>0)
   then raise exception 'INVALID_RESULT' using errcode='TS400'; end if;
   if e.reference_task_id is not null then
     if passed=(p_result->>'total')::int and raw=100 then
       insert into public.github_reference_passes(task_id,version_id,task_folder,config_id,evaluation_id,score,suite_hash)
         values(e.reference_task_id,e.version_id,e.task_folder,e.config_id,e.id,100,p_result->>'suite_hash');
     else
       reason:='REFERENCE_BELOW_100';
     end if;
     update public.evaluations set state=case when reason is null then 'completed' else 'failed' end,
       last_error=reason,updated_at=ts where id=p_id;
   else
     if not exists(select 1 from public.github_reference_passes g
       where g.task_id=s.task_id and g.version_id=e.version_id and g.config_id=e.config_id
         and g.task_folder=e.task_folder and g.suite_hash=p_result->>'suite_hash') then
       update public.submissions set status='SYSTEM_ERROR',error_code='TEST_SET_MISMATCH',
         error_message='Evaluation did not match the certified tests.',finished_at=ts where id=s.id;
       update public.evaluations set state='failed',last_error='TEST_SET_MISMATCH',updated_at=ts where id=p_id;
       update public.arbiter_completions set processed_at=ts,lease=null where evaluation_id=p_id;
       return 'failed';
     end if;
     mult:=public.phase_multiplier(s.phase);
     update public.submissions set status='COMPLETED',raw_score=raw,phase_multiplier=mult,
      final_score=round(raw*mult,2),tests_passed=passed,tests_total=(p_result->>'total')::int,judged_by_kind='ARBITER',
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
