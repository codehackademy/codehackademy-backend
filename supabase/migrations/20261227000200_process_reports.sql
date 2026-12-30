-- Reuse D's signed completion as the durable job. No raw report is persisted.
alter table public.arbiter_completions
 add column lease uuid,
 add column available_at timestamptz not null default now(),
 add column attempts integer not null default 0 check(attempts>=0),
 add column artifact_id text check(artifact_id ~ '^[1-9][0-9]*$'),
 add column artifact_digest text check(artifact_digest ~ '^sha256:[a-f0-9]{64}$'),
 add constraint artifact_pair check((artifact_id is null)=(artifact_digest is null));
create index ready_arbiter_reports on public.arbiter_completions(available_at) where processed_at is null;

create function public.reserve_arbiter_report() returns jsonb
language plpgsql security definer set search_path=public as $$
declare c public.arbiter_completions; b jsonb;
begin
 select * into c from public.arbiter_completions
 where processed_at is null and available_at<=clock_timestamp()
 order by available_at,evaluation_id limit 1 for update skip locked;
 if not found then return null; end if;
 select binding into strict b from public.arbiter_runs where evaluation_id=c.evaluation_id;
 update public.arbiter_completions set attempts=attempts+1,lease=gen_random_uuid(),
  available_at=clock_timestamp()+interval '2 minutes' where evaluation_id=c.evaluation_id returning * into c;
 return jsonb_build_object('binding',b,'conclusion',c.conclusion,'lease',c.lease);
end $$;

create function public.settle_arbiter_report(p_id uuid,p_lease uuid,p_result jsonb) returns text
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
 select * into strict s from public.submissions where id=e.submission_id for update;
 ts:=clock_timestamp();
 if r.started_at is null or s.status<>'TESTING' or s.phase is null or s.final_score is not null
  or not exists(select 1 from public.evaluation_bindings v where v.evaluation_id=p_id
    and r.binding @> (to_jsonb(v)-'state'-'runner')
    and r.binding->>'runner'='codehackademy/arbiter-runner-'||v.runner
    and r.binding->>'run_id'=r.run_id and r.binding->>'attempt'=r.attempt
    and r.binding->>'runner_id'=r.runner_id and r.binding->>'workflow_id'=r.workflow_id)
 then raise exception 'RUN_CONFLICT' using errcode='TS409'; end if;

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
     if c.attempts>=3 then
       for recipient in select id from public.profiles where role='ADMIN' and status='ACTIVE' loop
         perform public.notify(recipient,'EVALUATION_FAILED',jsonb_build_object('submission_id',s.id,
           'reason','REPORT_UNAVAILABLE'),'report:'||p_id);
       end loop;
     end if;
     return 'retry';
   end if;
   reason:='REPORT_UNAVAILABLE';
 end if;

 if reason is not null then
   update public.submissions set status='SYSTEM_ERROR',error_code=reason,
    error_message='Evaluation could not be verified. Please submit again.',finished_at=ts where id=s.id;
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
   raw:=round(100.0*passed/16,2);
   mult:=public.phase_multiplier(s.phase);
   update public.submissions set status='COMPLETED',raw_score=raw,phase_multiplier=mult,
    final_score=round(raw*mult,2),tests_passed=passed,tests_total=16,judged_by_kind='ARBITER',
    judged_by_user_id=null,judged_at=ts,finished_at=ts where id=s.id;
   update public.evaluations set state='completed',last_error=null,updated_at=ts where id=p_id;
   update public.arbiter_completions set artifact_id=p_result->>'artifact_id',artifact_digest=p_result->>'digest'
    where evaluation_id=p_id;
   perform public.recompute_live(s.student_id,s.cohort_project_id);
   perform public.apply_late_grading(s.id);
 end if;
 update public.arbiter_completions set processed_at=ts,lease=null where evaluation_id=p_id;
 return case when reason is null then 'completed' else 'failed' end;
end $$;

-- No delivery can authorize a grade until its raw-body signature has been verified.
-- Flag missing completions for redelivery and release abandoned jobs after retention.
create function public.sweep_missing_reports() returns integer
language plpgsql security definer set search_path=public as $$
declare e public.evaluations; n int:=0; admin_id uuid;
begin
 for e in select ev.* from public.evaluations ev join public.arbiter_runs r on r.evaluation_id=ev.id
   where ev.state='running' and r.started_at<now()-interval '20 minutes'
   and (ev.last_error is distinct from 'MISSING_COMPLETION' or r.started_at<now()-interval '7 days 15 minutes')
   and not exists(select 1 from public.arbiter_completions c where c.evaluation_id=ev.id)
   order by r.started_at limit 100 for update of ev skip locked loop
   if exists(select 1 from public.arbiter_completions where evaluation_id=e.id) then continue; end if;
   if exists(select 1 from public.arbiter_runs where evaluation_id=e.id and started_at<now()-interval '7 days 15 minutes') then
     update public.submissions set status='SYSTEM_ERROR',error_code='MISSING_COMPLETION',
       error_message='Evaluation confirmation expired. Please submit again.' where id=e.submission_id and status='TESTING';
     update public.evaluations set state='failed',last_error='MISSING_COMPLETION',updated_at=now() where id=e.id;
   else
     update public.evaluations set last_error='MISSING_COMPLETION',updated_at=now() where id=e.id;
   end if;
   for admin_id in select id from public.profiles where role='ADMIN' and status='ACTIVE' loop
    perform public.notify(admin_id,'EVALUATION_FAILED',jsonb_build_object('submission_id',e.submission_id,
      'reason','MISSING_COMPLETION'),'missing:'||e.id);
   end loop;
   n:=n+1;
 end loop;
 return n;
end $$;
revoke execute on function public.reserve_arbiter_report(),public.settle_arbiter_report(uuid,uuid,jsonb),
 public.sweep_missing_reports() from public,anon,authenticated;
grant execute on function public.reserve_arbiter_report(),public.settle_arbiter_report(uuid,uuid,jsonb),
 public.sweep_missing_reports() to service_role;
do $$ begin
 if exists(select 1 from pg_extension where extname='pg_cron') then
  perform cron.schedule('arbiter-missing-reports','*/5 * * * *','select public.sweep_missing_reports()');
 end if;
end $$;
