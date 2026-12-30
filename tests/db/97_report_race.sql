-- Continue from the accepted job in 95_race.sql, using the disposable cluster only.
\set ON_ERROR_STOP on
select id as eid,submission_id as sid from public.evaluations \gset
select public.reserve_dispatch() as job \gset
select jsonb_build_object('submission_id',:'sid','evaluation_id',:'eid','runner','codehackademy/arbiter-runner-1',
 'runner_id','55','run_id','93','attempt','1','workflow_sha',repeat('d',40),'engine_sha',repeat('e',40)) as req \gset
select public.claim_arbiter_run(:'req','12',repeat('1',64),repeat('2',64),'key1',
 'node:22-bookworm-slim@sha256:'||repeat('3',64),repeat('4',64)) as binding \gset
select (:'req'::jsonb - 'submission_id' - 'evaluation_id' - 'engine_sha')||'{"workflow_id":"12"}'::jsonb as identity,
 gen_random_uuid() as delivery \gset
select test.eq(public.start_arbiter_run(:'req',repeat('2',64))->>'status','running'::text,'authenticated start');
select test.eq(public.receive_arbiter_completion(:'delivery',:'identity','success'),'{"duplicate":false}'::jsonb,'pending');
select public.reserve_arbiter_report()->>'lease' as token \gset
create table test.race_report as select :'eid'::uuid eid, :'token'::uuid lease;
create function test.race_settle() returns text language plpgsql as $$
declare x test.race_report; outcome text;
begin
 select * into strict x from test.race_report;
 outcome:=public.settle_arbiter_report(x.eid,x.lease,jsonb_build_object('artifact_id','17',
  'digest','sha256:'||repeat('d',64),'passed',12,'total',16,'raw',75,'suite_hash','bad1e0168adcd72ca8f32a13de4c6535ee55f301238bc7343207433d3eb6d227'));
 perform pg_sleep(0.4);
 return outcome;
end $$;
