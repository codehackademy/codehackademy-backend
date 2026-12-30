// Private integration checks. Transport and identity providers are always simulated.
import assert from "node:assert/strict";
import {createHmac,generateKeyPairSync,randomBytes,randomUUID} from "node:crypto";
import {handleStudent} from "../../supabase/functions/_shared/submission.ts";
import {handleDispatch} from "../../supabase/functions/_shared/dispatch.ts";
import {handleRunner} from "../../supabase/functions/_shared/runner.ts";
import {openReport} from "../../supabase/functions/_shared/arbiter-report.ts";
import {processReports} from "../../supabase/functions/_shared/process-reports.ts";
import {request,validate} from "../../../arbiter/dist/actions/contract.js";
import {verifyRuntime} from "../../../arbiter/dist/actions/contract.js";
import {seal,grade} from "../../../arbiter/dist/actions/seal.js";
import {taskFinal,projectScore} from "../../shared/src/scoring/index.ts";
import {buildTaskProgress} from "../../shared/src/student/scores.ts";
import {archive,digest,fixtureReport} from "./fixtures.mjs";
import {disposable} from "./database.mjs";

assert(["--contract","--disposable-pg"].includes(process.argv[2]),"Choose an explicit test mode");
const db=process.argv[2]==="--disposable-pg"?disposable():null;
const ids=db?.ids??{student:randomUUID(),cp:randomUUID(),task:randomUUID()};
const secret=()=>randomBytes(32).toString("hex");
const {publicKey,privateKey}=generateKeyPairSync("rsa",{modulusLength:3072});
const publicB64=Buffer.from(publicKey.export({type:"spki",format:"pem"})).toString("base64");
const root=secret(), webhook=secret(), dispatch=secret(), worker=secret();
const keys={g:{root,private_pem_b64:Buffer.from(privateKey.export({type:"pkcs8",format:"pem"})).toString("base64")}};
const policy={owner_id:"19",actor_id:"11",engine_sha:"e".repeat(40),key_id:"g",
  image:"node:22-bookworm-slim@sha256:"+"f".repeat(64),
  key_fingerprint:digest(publicKey.export({format:"der",type:"spki"})),runners:{}};
const post=(route,body,key)=>new Request("https://test.invalid/"+route,{method:"POST",
  headers:{authorization:"Bearer "+key},body:JSON.stringify(body)});
const path=".github/workflows/evaluate.yml";
const history=[75];
let effective,expectedScore=75,replay;
async function scenario(i,fixture){
  const failed=fixture==="platform";
  const reference=fixture==="reference";
  const sha=reference?"b".repeat(40):i.toString(16).repeat(40), tree="b".repeat(40), phase=reference||i<3?1:2;
  const repo={id:567,owner:{id:321,type:"User",login:"xstudent1"},full_name:"xstudent1/repo",
    private:false,visibility:"public",default_branch:"main"};
  const replies=[repo,{ref:"refs/heads/main",object:{sha,type:"commit"}},{sha,tree:{sha:tree}},
    {sha:tree,truncated:false,tree:[{type:"blob",path:"isEven.js",mode:"100644",size:123}]}];
  let pending,receipt,claim,submitted,proof,delivery,ready,settled,projection;
  const lease=randomUUID();
  async function rpc(name,a){
    if(name==="settle_arbiter_report") projection=a.p_result;
    if(db){
      const value=db.rpc(name,a);
      if(name==="settle_arbiter_report") settled=value;
      return value;
    }
    // Contract mode stops at the RPC boundary. It never claims to persist a score.
    switch(name){
      case "assignment_snapshot":return {login:"xstudent1",owner_id:"321",repository:"repo",mode:"ARBITER",files:["isEven.js"]};
      case "accept_assignment":
        assert.equal(a.p_sha,sha);
        pending={evaluation_id:randomUUID(),submission_id:randomUUID(),runner:i,lease:randomUUID()};
        return {success:true,submission_id:pending.submission_id,evaluation_id:pending.evaluation_id};
      case "reserve_dispatch":{const job=pending;pending=null;return job;}
      case "settle_dispatch":return a.p_outcome==="dispatched";
      case "claim_arbiter_run":
        proof=a.p_start_hash;
        claim={...a.p_request,assignment_id:ids.cp,academic_task_id:ids.task,config_id:randomUUID(),
          student_repository:repo.full_name,repository_id:"567",owner_id:"321",phase,commit_sha:sha,projects_sha:tree,
          project_id:"calculator",project_version:"1.0.0",task_id:"task-0",entrypoint:"isEven.js",
          workflow_id:a.p_workflow,key_id:a.p_key_id,sandbox_image:a.p_image,key_fingerprint:a.p_fingerprint};
        if(reference){
          for(const k of ["student_repository","owner_id","repository_id"])delete claim[k];
          Object.assign(claim,{purpose:"reference",version_id:randomUUID()});
        }
        return claim;
      case "start_arbiter_run":
        assert.equal(proof,a.p_start_hash);proof=null;return {status:"running"};
      case "receive_arbiter_completion":
        if(delivery)return {duplicate:true};
        assert.equal(a.p_identity.run_id,claim.run_id);
        delivery=a.p_delivery;ready={binding:claim,lease,conclusion:a.p_conclusion};return {duplicate:false};
      case "reserve_arbiter_report":{const job=ready;ready=null;return job;}
      case "settle_arbiter_report":
        assert.equal(a.p_lease,lease);assert.equal(a.p_id,receipt.evaluation_id);
        settled="captured";return settled;
      default:throw Error("Unexpected RPC");
    }
  }
  if(reference){
    const id=db?db.queueReference():randomUUID();
    receipt={submission_id:id,evaluation_id:id};
    if(!db)pending={...receipt,runner:i,lease:randomUUID()};
  }else{
    const accepted=await handleStudent(post("submit",{assignment_id:ids.cp,task_id:ids.task},"student"),{
      rpc,enabled:true,authenticate:async()=>({id:ids.student,status:"ACTIVE",role:"STUDENT"}),
      send:async()=>Response.json(replies.shift())
    },"submit");
    assert.equal(accepted.status,202);receipt=await accepted.json();
    assert.equal(replies.length,0);
  }
  const sent=await handleDispatch(post("dispatch",{},dispatch),{rpc,secret:dispatch,enabled:true,token:"test",
    send:async(url,init)=>{submitted={url,body:JSON.parse(init.body)};return new Response(null,{status:204});}});
  assert.equal(sent.status,200);assert.equal((await sent.json()).processed,1);
  const slot=i+(db?1:0), runner="codehackademy/arbiter-runner-"+slot;
  assert.equal(submitted.url,"https://api.github.com/repos/"+runner+"/dispatches");
  const cfg=policy.runners[runner]={id:String(100+slot),workflow_id:String(200+slot),sha:"a".repeat(40)};
  const runId=300+i,workflowRef=runner+"/"+path+"@refs/heads/main";
  const body=request({...submitted.body,action:submitted.body.event_type},{
    GITHUB_EVENT_NAME:"repository_dispatch",GITHUB_REPOSITORY:runner,GITHUB_REF:"refs/heads/main",
    GITHUB_WORKFLOW_REF:workflowRef,GITHUB_RUN_ID:String(runId),GITHUB_RUN_ATTEMPT:"1",
    GITHUB_REPOSITORY_ID:cfg.id,GITHUB_SHA:cfg.sha,ENGINE_SHA:policy.engine_sha});
  assert.equal(body.evaluation_id,receipt.evaluation_id);assert.equal(body.submission_id,receipt.submission_id);
  const deps={rpc,enabled:true,policy,root,webhook,verify:async()=>({
    iss:"https://token.actions.githubusercontent.com",aud:"codehackademy-arbiter",event_name:"repository_dispatch",
    repository:runner,repository_id:cfg.id,repository_owner:"codehackademy",repository_owner_id:"19",repository_visibility:"public",
    ref:"refs/heads/main",sha:cfg.sha,workflow_ref:workflowRef,workflow_sha:cfg.sha,run_id:String(runId),run_attempt:"1",
    actor_id:"11",runner_environment:"github-hosted",sub:"test",iat:Date.now()/1000,exp:Date.now()/1000+300,jti:randomUUID()
  })};
  const registered=await handleRunner(post("claim",body,"identity"),deps);
  assert.equal(registered.status,200);
  const {binding:b,start_token,report_key}=await registered.json();
  validate(b,body);assert.equal(b.commit_sha,sha);assert.equal(b.phase,phase);
  assert.equal(b.purpose,reference?"reference":undefined);
  const pem=verifyRuntime(b,{SANDBOX_IMAGE:policy.image,REPORT_PUBLIC_KEY_B64:publicB64});
  const started=await handleRunner(post("start",body,start_token),deps);
  assert.equal((await started.json()).status,"running");
  let zip,passed;
  if(!failed){
    const report=fixtureReport(b,fixture);
    passed=report.summary.passed;
    const assessment=grade(report.score.percentage,b.phase);
    assert.equal(assessment.final,taskFinal(100*passed/16,phase));
    const envelope=seal({version:1,report,assessment,binding:b,policy:{method:"non-weighted",maximum_score:100}},pem,Buffer.from(report_key,"base64url"));
    if(reference){
      for(const patch of [{purpose:"student"},{config_id:randomUUID()},{version_id:randomUUID()},
        {projects_sha:"a".repeat(40)},{engine_sha:"d".repeat(40)},{academic_task_id:randomUUID()}]){
        assert.throws(()=>openReport(Buffer.from(envelope),{...b,...patch},keys.g));
      }
    }
    zip=archive(envelope,b.evaluation_id);
  }
  const raw=JSON.stringify({action:"completed",repository:{full_name:runner,private:false,id:+cfg.id,owner:{id:19}},
    workflow_run:{id:runId,workflow_id:+cfg.workflow_id,path,event:"repository_dispatch",head_branch:"main",head_sha:cfg.sha,
      status:"completed",conclusion:failed?"failure":"success",run_attempt:1,actor:{id:11}}});
  const headers={"x-github-event":"workflow_run","x-github-delivery":randomUUID(),
    "x-hub-signature-256":"sha256="+createHmac("sha256",webhook).update(raw).digest("hex")};
  async function deliver(duplicate){
    const response=await handleRunner(new Request("https://test.invalid/completion",{method:"POST",body:raw,headers}),deps);
    assert.equal(response.status,202);assert.equal((await response.json()).duplicate,duplicate);
  }
  await deliver(false);await deliver(true);
  if(i===1) replay=deliver;
  let requests=0;
  const send=async(url,init)=>{
    requests++;assert(!failed);
    if(url.endsWith("/runs/"+runId+"/artifacts?name=evaluation-1"))
      return Response.json({total_count:1,artifacts:[{id:runId,name:"evaluation-1",size_in_bytes:zip.length,
        digest:"sha256:"+digest(zip),expired:false,expires_at:new Date(Date.now()+60000).toISOString(),
        workflow_run:{id:runId,repository_id:+cfg.id,head_repository_id:+cfg.id,head_branch:"main",head_sha:cfg.sha}}]});
    if(url.endsWith("/artifacts/"+runId+"/zip"))return new Response(null,{status:302,headers:{location:"https://test.blob.core.windows.net/fixture"}});
    assert.equal(init.headers,undefined);assert.equal(init.redirect,"error");return new Response(zip);
  };
  const run=async()=>{
    const res=await processReports(post("process",{},worker),{rpc,secret:worker,enabled:true,token:"test",keys,send});
    assert.equal(res.status,200);return (await res.json()).handled;
  };
  if(i===2 && db)db.deadline();
  assert.equal(await run(),1);assert.equal(requests,failed?0:3);
  if(failed)assert.equal(projection,null);
  else {
    assert.match(projection.suite_hash,/^[a-f0-9]{64}$/);
    assert.deepEqual(projection,{passed,total:16,raw:passed*6.25,suite_hash:projection.suite_hash,digest:"sha256:"+digest(zip),artifact_id:String(runId)});
  }
  await deliver(true);await replay(true);assert.equal(await run(),0);
  if(reference){
    assert.equal(passed,16);
    if(db){
      assert.equal(settled,"completed");
      db.verifyReference(receipt.evaluation_id);
      assert.deepEqual(db.read().history,history);
    }
    console.log("reference 16/16",db?"certified and published in disposable PostgreSQL":"RPC boundary only");
    return;
  }
  if(!failed){effective=receipt.submission_id;expectedScore=taskFinal(passed*6.25,phase);}
  history.push(failed?null:expectedScore);
  if(db){
    assert.equal(settled,failed?"failed":"completed");
    const saved=db.read();
    assert.deepEqual(saved.history,history);assert.equal(saved.processed,history.length);
    assert.equal(saved.current,effective);assert.equal(saved.score,expectedScore);
    assert.equal(saved.live,projectScore([expectedScore]));
    if(i>=2){assert.equal(saved.counted,62.5);assert.equal(saved.course,62.5);assert.equal(saved.percent,31.25);}
    const [task]=buildTaskProgress([{id:ids.task}],[],[{taskId:ids.task,finalScore:saved.score}]);
    assert.equal(task.currentFinal,expectedScore);
  }
  console.log(fixture,failed?"no grade":passed+"/16",db?"PostgreSQL readback passed":"RPC boundary only");
}
for(const [index,fixture] of ["correct","incorrect","platform","zero","reference"].entries())await scenario(index+1,fixture);
