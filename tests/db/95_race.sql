-- Disposable cluster only. Both sessions use the exact same preflight snapshot.
\ir 95_fixture.sql
create table test.race_inputs as
 select :'student'::uuid student, :'cp'::uuid cp, :'task'::uuid task, :'snap'::jsonb snap;
create function test.race_submit() returns text language plpgsql as $$
declare x test.race_inputs;
begin
 select * into strict x from test.race_inputs;
 perform public.accept_assignment(x.student,x.cp,x.task,x.snap,'xstudent1/repo','567',repeat('c',40));
 perform pg_sleep(0.4);
 return 'accepted';
exception when sqlstate 'TS409' then
 if sqlerrm<>'TASK_ALREADY_GRADING' then raise; end if;
 return 'conflict';
end $$;
