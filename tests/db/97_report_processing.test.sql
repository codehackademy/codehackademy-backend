\set ON_ERROR_STOP on
begin;
\ir 95_fixture.sql
select public.accept_assignment(:'student',:'cp',:'task',:'snap','xstudent1/repo','567',repeat('a',40)) as receipt \gset
select (:'receipt'::jsonb->>'submission_id')::uuid as sid,(:'receipt'::jsonb->>'evaluation_id')::uuid as eid \gset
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
select test.eq(public.reserve_arbiter_report(),null::jsonb,'exclusive reservation');
select jsonb_build_object('artifact_id','17','digest','sha256:'||repeat('d',64),'passed',12,'total',16,'raw',75,'suite_hash','bad1e0168adcd72ca8f32a13de4c6535ee55f301238bc7343207433d3eb6d227') as result \gset
select test.eq(public.settle_arbiter_report(:'eid',gen_random_uuid(),:'result'),'stale'::text,'wrong token');
select test.throws(format('select public.settle_arbiter_report(%L,%L,%L)',:'eid',:'token',
 :'result'::jsonb||'{"passed":17}'::jsonb),'TS400','reject bad count');
savepoint wrong_manifest;
select test.eq(public.settle_arbiter_report(:'eid',:'token',:'result'::jsonb||jsonb_build_object('suite_hash',repeat('0',64))),
 'failed'::text,'changed case identities do not authorize a grade');
select test.eq((select final_score from public.submissions where id=:'sid'),null::numeric,'manifest mismatch has no score');
rollback to wrong_manifest;
savepoint retry;
select test.eq(public.settle_arbiter_report(:'eid',:'token',null),'retry'::text,'recoverable missing artifact');
select test.eq(public.reserve_arbiter_report(),null::jsonb,'backoff');
update public.arbiter_completions set available_at=now()-interval '1 minute' where evaluation_id=:'eid';
select public.reserve_arbiter_report()->>'lease' as replacement \gset
select test.eq(public.settle_arbiter_report(:'eid',:'token',:'result'),'stale'::text,'old lease fenced');
select test.eq(public.settle_arbiter_report(:'eid',:'replacement',:'result'::jsonb||'{"passed":0,"raw":0}'::jsonb),'completed'::text,'valid zero');
select test.eq((select final_score from public.submissions where id=:'sid'),0::numeric,'zero stored');
rollback to retry;
savepoint expired;
select test.eq(public.settle_arbiter_report(:'eid',:'token','{"expired":true}'),'failed'::text,'upstream expiry');
select test.eq((select error_code from public.submissions where id=:'sid'),'ARTIFACT_EXPIRED'::text,'expired artifact');
rollback to expired;
update public.arbiter_completions set received_at=now()-interval '8 days' where evaluation_id=:'eid';
select test.eq(public.settle_arbiter_report(:'eid',:'token',null),'failed'::text,'expired report');
select test.eq((select final_score from public.submissions where id=:'sid'),null::numeric,'no grade for failure');
rollback to expired;
select test.phase(:'cp',2);
select test.eq(public.settle_arbiter_report(:'eid',:'token',:'result'),'completed'::text,'completed once');
select test.eq(public.settle_arbiter_report(:'eid',:'token',:'result'),'stale'::text,'duplicate ignored');
select test.eq(public.receive_arbiter_completion(:'delivery',:'identity','success'),'{"duplicate":true}'::jsonb,'delivery replay');
select test.eq((select current_submission_id from public.task_scores where task_id=:'task' and student_id=:'student'),:'sid'::uuid,'current pointer');
select test.eq((select final_score from public.submissions where id=:'sid'),75::numeric,'phase frozen');
select test.eq((select counted_score from public.project_scores where student_id=:'student' and cohort_project_id=:'cp'),150::numeric,'late Phase 1 counted');
select test.eq((select score_out_of_200 from public.cumulative_scores where student_id=:'student' and cohort_course_id=public.cohort_course_of_project(:'cp')),150::numeric,'one cumulative update');
select test.as_user(:'student');
select test.throws('select public.reserve_arbiter_report()','42501','students cannot reserve');
select test.throws(format('select public.settle_arbiter_report(%L,%L,%L)',:'eid',:'token',:'result'),'42501','students cannot settle');
select test.throws('select * from public.phase3_snapshots','42501','no private refresh data');
rollback;

begin;
reset role;
update public.settings set value='0' where key='submission_cooldown_seconds';
select test.mk_cp('f4000000-0000-0000-0000-000000000001',1,1,10) as cp \gset
select test.task(:'cp',1) as task \gset
select test.grade(:'student',:'task',9) as earlier \gset
select test.grade(:'student',:'task',6) as later \gset
update public.submissions set finished_at=clock_timestamp()+interval '1 hour' where id=:'earlier';
select public.recompute_live(:'student',:'cp');
select test.eq((select current_submission_id from public.task_scores where task_id=:'task'),:'later'::uuid,'delivery time cannot replace newer valid grade');
select test.phase(:'cp',3);
select public.run_deadline_counting();
select test.eq((select counted_score from public.project_scores where student_id=:'student' and cohort_project_id=:'cp'),120::numeric,'lower counted grade');
select test.as_user(:'student');
select public.refresh_cumulative_score(:'cp');
reset role;
select test.grade(:'student',:'task',0);
select public.count_project(:'student',:'cp','ALL');
select test.eq((select live_score from public.project_scores where student_id=:'student' and cohort_project_id=:'cp'),0::numeric,'earned zero replaces');
select test.eq((select counted_score from public.project_scores where student_id=:'student' and cohort_project_id=:'cp'),120::numeric,'recount excludes unrefreshed Phase 3');
select test.as_user(:'student');
select public.refresh_cumulative_score(:'cp');
reset role;
select test.eq((select counted_score from public.project_scores where student_id=:'student' and cohort_project_id=:'cp'),0::numeric,'explicit refresh counts zero');
rollback;
