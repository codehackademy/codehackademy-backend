// This adapter is for scripts/test-db.sh only. It must never use a network database.
import {execFileSync} from "node:child_process";
import {realpathSync} from "node:fs";
import {basename,join} from "node:path";
import assert from "node:assert/strict";

export function disposable() {
  const dir=realpathSync(process.env.G_TEST_SOCKET);
  assert.match(basename(dir),/^chk-pg\.[A-Za-z0-9]{6}$/);
  const psql=join(process.env.G_PGBIN,"psql");
  function query(text,args={}) {
    const options=["-X","-qAt","-v","ON_ERROR_STOP=1","-h",dir,"-p",process.env.G_PORT,"-U","postgres","-d","chk_test"];
    for(const [k,v] of Object.entries(args)) options.push("-v",k+"="+(typeof v==="object"?JSON.stringify(v):String(v)));
    const output=execFileSync(psql,options,{input:text+";\n",encoding:"utf8",env:{PATH:process.env.PATH}}).trim();
    return output?JSON.parse(output):null;
  }
  assert.equal(query("select to_jsonb(current_setting('data_directory'))"),join(dir,"data"));
  const ids=query("select jsonb_build_object('student',student,'cp',cp,'task',task) from test.race_inputs");
  query("update public.settings set value='0' where key='submission_cooldown_seconds'");
  const allowed=new Set(["assignment_snapshot","accept_assignment","reserve_dispatch","settle_dispatch","claim_arbiter_run",
    "start_arbiter_run","receive_arbiter_completion","reserve_arbiter_report","settle_arbiter_report"]);
  let draft;
  const asAdmin="begin; set local role authenticated; set local request.jwt.claim.sub='a0000000-0000-0000-0000-000000000001'; ";
  return {
    ids,
    queueReference(){
      const course=query("insert into public.courses(name,slug,runtime_stack) values('Reference','ref-flow','NODE_BACKEND') returning to_jsonb(id)");
      const project=query(`insert into public.projects(course_id,title,slug,github_version_id)
        select :'course','Reference','ref-flow',github_version_id from public.tasks where id=:'task'
        returning jsonb_build_object('project',id,'version',github_version_id)`,{course,task:ids.task});
      draft=query(`insert into public.tasks(project_id,title,description_markdown,judging_mode,language_runtime,kind,entry_files,github_version_id,github_task_folder)
        values(:'project','Reference','Numbers','ARBITER','NODE','FUNCTION',array['isEven.js'],:'version','task-0')
        returning jsonb_build_object('task',id,'config',github_config_id)`,project);
      assert.equal(query(asAdmin+"select to_jsonb(public.reference_evaluation(:'task',:'config',true)); commit",draft),"queued");
      return query("select to_jsonb(id) from public.evaluations where reference_task_id=:'task'",draft);
    },
    verifyReference(id){
      assert.equal(query(asAdmin+"select to_jsonb(public.reference_evaluation(:'task',:'config',false)); commit",draft),"certified");
      query(asAdmin+"select public.publish_task(:'task'); commit",draft);
      assert.equal(query(`select to_jsonb(exists(select 1 from public.tasks t join public.github_reference_passes g
        on g.task_id=t.id and g.config_id=t.github_config_id and g.version_id=t.github_version_id
        where t.id=:'task' and t.status='PUBLISHED' and g.evaluation_id=:'id' and g.score=100
        and not exists(select 1 from public.submissions s where s.task_id=t.id)))`,{...draft,id}),true);
    },
    rpc(name,args) {
      assert(allowed.has(name));
      const params=Object.keys(args).map(k=>{
        assert.match(k,/^p_[a-z_]+$/);
        return k+" => "+(args[k]===null?"null":":'"+k+"'");
      });
      return query("set role service_role; select to_jsonb(public."+name+"("+params.join(",")+"))",args);
    },
    deadline(){
      query("do $$begin perform test.phase((select cp from test.race_inputs),2); perform public.run_deadline_counting(); end$$");
    },
    // Each invocation uses a fresh SQL connection after the worker commits.
    read(){
      return query(`select jsonb_build_object('score',t.final_score,'current',t.current_submission_id,
        'live',p.live_score,'counted',p.counted_score,'course',c.score_out_of_200,'percent',c.percentage,
        'history',(select jsonb_agg(s.final_score order by s.queued_at,s.attempt_no,s.id)
          from public.submissions s where s.student_id=x.student and s.task_id=x.task),
        'processed',(select count(*) from public.arbiter_completions ac join public.evaluations ev on ev.id=ac.evaluation_id
          join public.submissions s on s.id=ev.submission_id where s.task_id=x.task and ac.processed_at is not null))
        from test.race_inputs x join public.task_scores t on t.student_id=x.student and t.task_id=x.task and t.cohort_project_id=x.cp
        join public.project_scores p on p.student_id=x.student and p.cohort_project_id=x.cp
        join public.cohort_projects cp on cp.id=x.cp
        left join public.cumulative_scores c on c.student_id=x.student and c.cohort_course_id=cp.cohort_course_id`);
    }
  };
}
