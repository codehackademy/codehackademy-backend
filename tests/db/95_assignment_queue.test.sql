\set ON_ERROR_STOP on
begin;
\ir 95_fixture.sql
select public.accept_assignment(:'student',:'cp',:'task',:'snap','xstudent1/repo','567',repeat('a',40)) as receipt \gset
select (:'receipt'::jsonb->>'submission_id')::uuid as sid,(:'receipt'::jsonb->>'evaluation_id')::uuid as eid \gset
select test.eq((select phase from public.submissions where id=:'sid'),1::smallint,'phase captured at acceptance');
select test.throws(format('select public.accept_assignment(%L,%L,%L,%L,%L,%L,%L)',:'student',:'cp',:'task',:'snap','xstudent1/repo','567',repeat('b',40)),'TS409','duplicate active request');
select test.eq((select count(*) from public.evaluations where submission_id=:'sid'),1::bigint,'one durable evaluation');
select public.reserve_dispatch() as job \gset
select test.eq(:'job'::jsonb->>'runner','1'::text,'first runner');
select test.eq(public.reserve_dispatch(),null::jsonb,'no second dispatch while HTTP is pending');
select test.eq(public.settle_dispatch(:'eid',gen_random_uuid(),'dispatched'),false,'stale lease');
select test.eq(public.settle_dispatch(:'eid',(:'job'::jsonb->>'lease')::uuid,'uncertain'),true,'unknown outcome retained');
select test.eq(public.reserve_dispatch(),null::jsonb,'unknown delivery is never posted twice');
select test.as_user('c4000000-0000-0000-0000-000000000002');
select test.eq(test.count('select id from public.evaluations'),0::bigint,'cross-student isolation');
select test.throws('select public.reserve_dispatch()','42501','no browser dispatch');
select test.as_user(:'student');
select test.eq(test.count('select id from public.evaluations'),1::bigint,'own status visible');
select test.throws('select dispatch_token from public.evaluations','42501','private lease');
reset role;
update public.evaluations set updated_at=now()-interval '6 minutes' where id=:'eid';
select test.eq(public.sweep_dispatches(),1,'watchdog recovers stalled attempt');
select test.eq((select status::text from public.submissions where id=:'sid'),'SYSTEM_ERROR'::text,'system error releases task');
update public.settings set value='0' where key='submission_cooldown_seconds';
do $$
declare i integer; cp uuid; tid uuid; student uuid:='c4000000-0000-0000-0000-000000000001'; job jsonb;
begin
 select cohort_project_id,task_id into strict cp,tid from public.submissions where github_repository_id='567';
 for i in 2..11 loop
   perform public.accept_assignment(student,cp,tid,public.assignment_snapshot(student,cp,tid),'xstudent1/repo','567',test.sha());
   job:=public.reserve_dispatch();
   perform test.eq((job->>'runner')::integer,(i-1)%10+1,'round robin including wraparound');
   perform public.settle_dispatch((job->>'evaluation_id')::uuid,(job->>'lease')::uuid,'rejected');
 end loop;
end $$;
select test.eq((select max(attempt_no) from public.submissions where task_id=:'task'),1,'infra errors consume no attempts');
select public.accept_assignment(:'student',:'cp',:'task',:'snap','xstudent1/repo','567',test.sha());
select public.reserve_dispatch() as pending_job \gset
select test.eq(public.settle_dispatch((:'pending_job'::jsonb->>'evaluation_id')::uuid,
    (:'pending_job'::jsonb->>'lease')::uuid,'retry',60),true,'explicit rate-limit rejection schedules retry');
select test.eq(public.reserve_dispatch(),null::jsonb,'delayed retry unavailable immediately');
select test.eq((select state from public.evaluations where id=(:'pending_job'::jsonb->>'evaluation_id')::uuid),
 'queued'::text,'retry retains the original evaluation');
rollback;
