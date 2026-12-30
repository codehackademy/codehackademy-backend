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
select test.eq(:'binding'::jsonb->>'repository_id','567'::text,'server repository');
select test.eq(:'binding'::jsonb->>'commit_sha',repeat('a',40),'immutable commit');
select test.eq(public.settle_dispatch(:'eid',(:'job'::jsonb->>'lease')::uuid,'uncertain'),false,'claim fences late worker');
select test.throws(format('select public.claim_arbiter_run(%L,%L,%L,%L,%L,%L,%L)',:'req','12',repeat('1',64),
 repeat('2',64),'key1','image','fingerprint'),'TS409','duplicate claim');
select test.throws(format('select public.start_arbiter_run(%L,%L)',:'req',repeat('0',64)),'TS403','wrong start token');
select test.throws(format('select public.start_arbiter_run(%L,%L)',:'req'::jsonb||'{"attempt":"2"}'::jsonb,
 repeat('2',64)),'TS403','changed attempt');
select (:'req'::jsonb - 'submission_id' - 'evaluation_id' - 'engine_sha')||'{"workflow_id":"12"}'::jsonb as identity,
 gen_random_uuid() as delivery \gset
select test.throws(format('select public.receive_arbiter_completion(%L,%L,%L)',:'delivery',:'identity','success'),
 'TS409','no success before start');
savepoint prestart;
select public.receive_arbiter_completion(:'delivery',:'identity','failure');
select test.eq((select state from public.evaluations where id=:'eid'),'failed'::text,'setup failure');
rollback to prestart;
select test.eq(public.start_arbiter_run(:'req',repeat('2',64))->>'status','running'::text,'authenticated start');
select test.throws(format('select public.start_arbiter_run(%L,%L)',:'req',repeat('2',64)),'TS409','one use');
select test.throws(format('select public.receive_arbiter_completion(%L,%L,%L)',:'delivery',
 :'identity'::jsonb||'{"run_id":"82"}'::jsonb,'success'),'TS404','unknown run');
select test.eq(public.receive_arbiter_completion(:'delivery',:'identity','success'),'{"duplicate":false}'::jsonb,'pending');
select test.eq(public.receive_arbiter_completion(:'delivery',:'identity','success'),'{"duplicate":true}'::jsonb,'redelivery');
select test.eq(public.receive_arbiter_completion(gen_random_uuid(),:'identity','success'),'{"duplicate":true}'::jsonb,'new delivery id');
select test.eq((select count(*) from public.arbiter_completions where processed_at is null and evaluation_id=:'eid'),1::bigint,'one receipt');
select test.eq((select state from public.evaluations where id=:'eid'),'running'::text,'no finalization');
select test.as_user(:'student');
select test.throws('select * from public.arbiter_runs','42501','private binding');
select test.throws('select * from public.arbiter_completions','42501','private receipt');
select test.throws(format('select public.start_arbiter_run(%L,%L)',:'req',repeat('2',64)),'42501','no client start');
rollback;
