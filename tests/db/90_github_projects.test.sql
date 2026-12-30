\set ON_ERROR_STOP on
begin;
select public.pin_github_version('calculator','1.0.0',repeat('a',40),array['task-0']) as first_pin \gset
select public.pin_github_version('calculator','1.1.0',repeat('b',40),array['task-1']) as incompatible \gset
select public.pin_github_version('calculator','1.2.0',repeat('c',40),array['task-0']) as compatible \gset
select test.eq(public.pin_github_version('calculator','1.0.0',repeat('a',40),array['task-0']),:'first_pin'::uuid,'concurrent pin identity is stable');
select test.as_user('c0000000-0000-0000-0000-000000000001');
select test.eq(test.count('select * from public.github_project_versions'),0::bigint,'students cannot enumerate private metadata');
select test.as_user('b0000000-0000-0000-0000-000000000001');
select test.eq(test.count('select * from public.github_project_versions'),0::bigint,'moderators cannot enumerate private metadata');
reset role;
select test.as_user('a0000000-0000-0000-0000-000000000001');
select test.throws($$select public.pin_github_version('forged','1.0.0',repeat('a',40),'{}')$$,'42501','admin cannot mint a pin');
insert into public.courses(name,slug,runtime_stack) values('GitHub test','github-catalog-test','NODE_BACKEND') returning id as course \gset
insert into public.projects(course_id,title,slug,github_version_id) values(:'course','Catalog','catalog',:'first_pin') returning id as pid \gset
insert into public.tasks(project_id,title,description_markdown,judging_mode,language_runtime,kind,entry_files,github_version_id,github_task_folder)
 values(:'pid','Task zero','A description','ARBITER','NODE','FUNCTION',array['isEven.js'],:'first_pin','task-0') returning id as tid \gset
select test.eq((select task_path from public.github_task_references where task_id=:'tid'),'calculator/1.0.0/task-0'::text,'derived task path');
select test.throws(format('update public.tasks set github_task_folder=%L where id=%L','task-42',:'tid'),'23514','mismatched folder fails');
select test.throws(format('update public.projects set github_version_id=%L where id=%L',:'incompatible',:'pid'),'23514','missing task rolls back version update');
select test.throws(format('update public.tasks set status=%L where id=%L','PUBLISHED',:'tid'),'23514','direct publication cannot bypass validation');
select test.throws(format('insert into public.test_cases(task_id,name,kind) values(%L,%L,%L)',:'tid','invalid','FUNCTION'),'23514','no private tests on linked tasks');
reset role;
insert into public.github_reference_passes select id,github_version_id,github_task_folder,github_config_id,gen_random_uuid(),100,'bad1e0168adcd72ca8f32a13de4c6535ee55f301238bc7343207433d3eb6d227' from public.tasks where id=:'tid';
select test.as_user('a0000000-0000-0000-0000-000000000001');
select test.eq((select count(*) from public.task_publish_problems(:'tid')),0::bigint,'trusted exact pass accepted');
update public.projects set github_version_id=:'compatible' where id=:'pid';
select test.eq((select github_version_id from public.tasks where id=:'tid'),:'compatible'::uuid,'compatible draft moves atomically');
select test.eq((select code from public.task_publish_problems(:'tid')),'REFERENCE_NOT_VALIDATED'::text,'prior pass does not carry forward');
rollback;
