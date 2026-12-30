reset role;
\set student 'c4000000-0000-0000-0000-000000000001'
update public.courses set status='PUBLISHED' where id='d4000000-0000-0000-0000-000000000001';
select test.mk_cp('f4000000-0000-0000-0000-000000000001',1,0) as cp \gset
select public.pin_github_version('calculator','1.0.0',repeat('b',40),array['task-0']) as pin \gset
update public.projects set github_version_id=:'pin' where id=(select project_id from public.cohort_projects where id=:'cp') returning id as project \gset
insert into public.tasks(project_id,title,description_markdown,kind,judging_mode,entry_files,language_runtime,github_version_id,github_task_folder)
 values(:'project','Fixture','Numbers','FUNCTION','ARBITER',array['isEven.js'],'NODE',:'pin','task-0') returning id as task \gset
insert into public.github_reference_passes select id,github_version_id,github_task_folder,github_config_id,gen_random_uuid(),100,'bad1e0168adcd72ca8f32a13de4c6535ee55f301238bc7343207433d3eb6d227' from public.tasks where id=:'task';
update public.tasks set status='PUBLISHED' where id=:'task';
select test.throws(format('select public.assignment_snapshot(%L,%L,%L)',:'student',:'cp',:'task'),'TS403','missing connection');
select public.connect_github(:'student')->>'challenge' as nonce \gset
select public.connect_github(:'student',:'nonce','xstudent1','321');
select test.throws(format('select public.connect_github(%L,%L,%L,%L)',:'student',:'nonce','xstudent1','321'),'TS403','proof is consumed');
select test.throws(format('select public.assignment_snapshot(%L,%L,%L)',:'student',gen_random_uuid(),:'task'),'TS403','assignment mismatch');
select public.assignment_snapshot(:'student',:'cp',:'task') as snap \gset
