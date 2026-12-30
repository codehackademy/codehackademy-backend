\set ON_ERROR_STOP on
begin;
select public.pin_github_version('geometry','2.3.0',repeat('b',40),array['area']) as pin \gset
insert into public.courses(name,slug,runtime_stack) values('Reference','ref-test','NODE_BACKEND') returning id as course \gset
insert into public.projects(course_id,title,slug,github_version_id)
 values(:'course','Reference','ref-test',:'pin') returning id as pid \gset
insert into public.tasks(project_id,title,description_markdown,judging_mode,language_runtime,kind,entry_files,github_version_id,github_task_folder)
 values(:'pid','Reference test','Numbers','ARBITER','NODE','FUNCTION',array['area.js'],:'pin','area')
 returning id as tid,github_config_id as cfg \gset
select test.eq(has_table_privilege('service_role','public.github_reference_passes','INSERT'),false,'worker cannot directly insert passes');
select test.eq(has_function_privilege('authenticated','public.settle_arbiter_report(uuid,uuid,jsonb)','EXECUTE'),false,'admin cannot settle');
select test.as_user('c0000000-0000-0000-0000-000000000001');
select test.throws(format('select public.reference_evaluation(%L,%L,true)',:'tid',:'cfg'),'42501','student denied');
select test.as_user('b0000000-0000-0000-0000-000000000001');
select test.throws(format('select public.reference_evaluation(%L,%L,false)',:'tid',:'cfg'),'42501','moderator denied');
select test.as_user('a0000000-0000-0000-0000-000000000001');
select test.eq(public.reference_evaluation(:'tid',gen_random_uuid(),true),'unsupported'::text,'stale page rejected');
select test.eq(public.reference_evaluation(:'tid',:'cfg',true),'queued'::text,'active admin queues');
select test.eq(public.reference_evaluation(:'tid',:'cfg',true),'queued'::text,'second request observes pending run');
reset role;
select test.eq((select count(*) from public.evaluations where reference_task_id=:'tid'),1::bigint,'only one evaluation');
create function test.run_reference(p_run int,p_conclusion text default 'success') returns jsonb language plpgsql as $$
declare job jsonb; req jsonb; b jsonb; ident jsonb; delivery uuid:=gen_random_uuid();
begin
 job:=public.reserve_dispatch();
 perform test.eq(job->>'submission_id',job->>'evaluation_id','wire ID is opaque');
 req:=jsonb_build_object('submission_id',job->>'submission_id','evaluation_id',job->>'evaluation_id',
  'runner','codehackademy/arbiter-runner-'||(job->>'runner'),'runner_id',job->>'runner','run_id',p_run::text,
  'attempt','1','workflow_sha',repeat('d',40),'engine_sha',repeat('e',40));
 b:=public.claim_arbiter_run(req,'12',lpad(to_hex(p_run),64,'0'),repeat('2',64),'key1',
   'node:22-bookworm-slim@sha256:'||repeat('3',64),repeat('4',64));
 perform test.eq(b->>'purpose','reference'::text,'database chooses origin');
 perform test.eq(b->>'commit_sha',b->>'projects_sha','reference pinned to projects');
 perform test.eq(b->>'project_id','geometry'::text,'generic project');
 perform test.eq(b ? 'student_repository',false,'no student source');
 perform test.eq(public.start_arbiter_run(req,repeat('2',64))->>'status','running'::text,'reference started');
 ident:=(req-'submission_id'-'evaluation_id'-'engine_sha')||'{"workflow_id":"12"}'::jsonb;
 perform public.receive_arbiter_completion(delivery,ident,p_conclusion);
 perform test.eq(public.receive_arbiter_completion(delivery,ident,p_conclusion),'{"duplicate":true}'::jsonb,'duplicate delivery');
 return public.reserve_arbiter_report();
end $$;
create function test.finish_reference(job jsonb,passed int) returns text language sql as $$
 select public.settle_arbiter_report((job->'binding'->>'evaluation_id')::uuid,(job->>'lease')::uuid,
  jsonb_build_object('artifact_id',job->'binding'->>'run_id','digest','sha256:'||repeat('d',64),
    'passed',passed,'total',3,'raw',round(passed*100.0/3,2),'suite_hash','bad1e0168adcd72ca8f32a13de4c6535ee55f301238bc7343207433d3eb6d227'))
$$;
select test.run_reference(41) as job \gset
select test.throws(format('select test.finish_reference(%L,17)',:'job'),'TS400','invalid projection rejected');
select test.eq(test.finish_reference(:'job',2),'failed'::text,'partial result denied');
select test.eq(test.finish_reference(:'job',3),'stale'::text,'replay cannot upgrade a failure');
select test.eq(public.reference_evaluation(:'tid',:'cfg',true),'queued'::text,'retry allowed');
select test.eq(test.finish_reference(test.run_reference(42,'failure'),3),'failed'::text,'failed workflow denied');
select public.reference_evaluation(:'tid',:'cfg',true);
select test.run_reference(43) as job \gset
update public.tasks set time_limit_ms=time_limit_ms+1 where id=:'tid' returning github_config_id as fresh \gset
select test.eq(test.finish_reference(:'job',3),'failed'::text,'edit invalidates completed run before settlement');
select test.eq((select count(*) from public.github_reference_passes where task_id=:'tid'),0::bigint,'no forged pass');
select test.eq(public.reference_evaluation(:'tid',:'fresh',true),'queued'::text,'new configuration queues');
select test.run_reference(44) as job \gset
select test.eq(test.finish_reference(:'job',3),'completed'::text,'verified perfect result accepted');
select test.eq(test.finish_reference(:'job',3),'stale'::text,'one settlement');
select test.eq(public.reference_evaluation(:'tid',:'fresh',true),'certified'::text,'no requeue after success');
select test.eq((select count(*) from public.github_reference_passes where task_id=:'tid' and config_id=:'fresh'
 and evaluation_id=(:'job'::jsonb->'binding'->>'evaluation_id')::uuid and score=100),1::bigint,'receipt tied to evaluation');
select test.eq((select count(*) from public.submissions where task_id=:'tid'),0::bigint,'no submission');
select test.eq((select count(*) from public.task_scores where task_id=:'tid'),0::bigint,'no student grade');
select test.as_user('a0000000-0000-0000-0000-000000000001');
select public.publish_task(:'tid');
select test.eq((select status::text from public.tasks where id=:'tid'),'PUBLISHED'::text,'certified task publishes');
rollback;
