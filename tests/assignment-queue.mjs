import test from "node:test";
import assert from "node:assert/strict";
import {handleStudent,databaseError} from "../supabase/functions/_shared/submission.ts";
import {handleDispatch} from "../supabase/functions/_shared/dispatch.ts";
import {randomUUID} from "node:crypto";

const student={id:randomUUID(),role:"STUDENT",status:"ACTIVE"};
const ids={assignment_id:randomUUID(),task_id:randomUUID()};
const snapshot={login:"learner",owner_id:"42",repository:"repo",mode:"ARBITER",files:["isEven.js"]};
const sha="a".repeat(40),tree="b".repeat(40);
const repo={id:17,owner:{type:"User",login:"Learner",id:42},full_name:"Learner/repo",private:false,visibility:"public",default_branch:"release/v1"};
const ref={ref:"refs/heads/release/v1",object:{sha,type:"commit"}};
const entry={path:"isEven.js",mode:"100644",type:"blob",size:99};
const listing={sha:tree,truncated:false,tree:[entry]};
function api(body,secret="x"){
 return new Request("https://unit.invalid",{method:"POST",headers:{authorization:"Bearer "+secret},body:JSON.stringify(body)});
}
function deps(replies=[repo,ref,{sha,tree:{sha:tree}},listing]){
 const calls=[],urls=[];
 return {enabled:true,calls,urls,authenticate:async()=>student,
  send:async(url,init)=>{urls.push(url);assert.equal(init.redirect,"error");return Response.json(replies.shift());},
  rpc:async(name,args)=>{
    calls.push({name,args});
    if(name==="assignment_snapshot")return snapshot;
    if(name==="connect_github")return {verified:true};
    return {success:true,status:"queued",reused:false};
  }};
}
test("authenticated profile, exact branch, commit, tree and owner drive acceptance",async()=>{
 const s=deps();
 const res=await handleStudent(api(ids),s,"submit");
 assert.equal(res.status,202);
 assert.deepEqual(s.calls.map(c=>c.name),["assignment_snapshot","accept_assignment"]);
 assert.deepEqual(s.calls[1].args,{p_student:student.id,p_task:ids.task_id,p_assignment:ids.assignment_id,p_expected:snapshot,
  p_repository:"Learner/repo",p_repository_id:"17",p_sha:sha});
 assert(s.urls[1].endsWith("git/ref/heads/release/v1"));
 assert(s.urls[2].endsWith("git/commits/"+sha));
 assert(s.urls[3].endsWith("git/trees/"+tree+"?recursive=1"));
});
for(const [name,user,status] of [["signed out",null,401],["moderator",{...student,role:"MODERATOR"},403],["suspended",{...student,status:"SUSPENDED"},403]]){
 test(name+" blocked before GitHub",async()=>{
  const s=deps();s.authenticate=async()=>user;
  assert.equal((await handleStudent(api(ids),s,"submit")).status,status);
  assert.equal(s.calls.length+s.urls.length,0);
 });
}
test("browser authority and malformed requests rejected",async()=>{
 for(const patch of [{student_id:student.id},{commit_sha:sha},{score:100},{repo_url:"x"},{status:"queued"},{task_id:"bad"}]){
  const s=deps();
  assert.equal((await handleStudent(api({...ids,...patch}),s,"submit")).status,400);
  assert.equal(s.calls.length,0);
 }
});
for(const [label,data,status] of [
 ["wrong owner",[{...repo,owner:{...repo.owner,id:43}}],403],
 ["different repository",[{...repo,full_name:"Other/repo"}],403],
 ["private repository",[{...repo,private:true}],403],
 ["invalid SHA",[repo,{...ref,object:{type:"commit",sha:"main"}}],422],
 ["wrong branch",[repo,{...ref,ref:"refs/heads/other"}],422],
 ["mismatched commit",[repo,ref,{sha:tree}],503],
 ["symlink",[repo,ref,{sha,tree:{sha:tree}},{...listing,tree:[{...entry,mode:"120000"}]}],422],
 ["oversized",[repo,ref,{sha,tree:{sha:tree}},{...listing,tree:[{...entry,size:262145}]}],422],
 ["truncated tree",[repo,ref,{sha,tree:{sha:tree}},{...listing,truncated:true}],503]
])test(label+" cannot create a submission",async()=>{
 const s=deps(data);
 assert.equal((await handleStudent(api(ids),s,"submit")).status,status);
 assert.equal(s.calls.length,1);
});
test("challenge proof uses the Gist owner's stable ID",async()=>{
 const challenge=randomUUID(),gist_id="b".repeat(32);
 for(const valid of [true,false]){
  const s=deps([{id:gist_id,owner:repo.owner,files:{"codehackademy.txt":{content:"codehackademy:"+(valid?challenge:randomUUID()),truncated:false}}}]);
  const res=await handleStudent(api({challenge,gist_id}),s,"connect");
  assert.equal(res.status,valid?200:403);
  if(valid)assert.deepEqual(s.calls[0].args,{p_student:student.id,p_challenge:challenge,p_login:"Learner",p_owner:"42"});
  else assert.equal(s.calls.length,0);
 }
});
test("database errors are translated without exposing server details",async()=>{
 for(const [msg,code,status] of [["GITHUB_REQUIRED","TS403",403],["PROJECT_LOCKED","TS423",423],["TASK_ALREADY_GRADING","TS409",409],["COOLDOWN_ACTIVE","TS429",429],["private-query","XX000",503]]){
  const s=deps();s.rpc=async()=>databaseError(code,msg);
  const res=await handleStudent(api(ids),s,"submit");
  assert.equal(res.status,status);assert(!(await res.text()).includes("private-query"));assert.equal(s.urls.length,0);
 }
});
const secret=randomUUID();
function worker(status,runner=10){
 const calls=[],posts=[];
 const job={runner,submission_id:randomUUID(),evaluation_id:randomUUID(),lease:randomUUID()};
 let claimed=false;
 return {enabled:true,secret,token:"test",calls,posts,job,rpc:async(name,args)=>{
   if(name==="reserve_dispatch"){if(claimed)return null;claimed=true;return job;}
   calls.push(args);return true;
 },send:async(url,init)=>{
   posts.push({url,init});
   if(!status)throw Error("timeout");
   return new Response(null,{status});
 }};
}
test("worker requires its own secret and an enable switch",async()=>{
 const w=worker(204);
 assert.equal((await handleDispatch(api({}),w)).status,403);
 w.enabled=false;
 assert.equal((await handleDispatch(api({},secret),w)).status,503);
 assert.equal(w.posts.length,0);
});
for(const [status,outcome] of [[204,"dispatched"],[429,"retry"],[422,"rejected"],[500,"uncertain"],[0,"uncertain"]]){
 test("dispatch "+status+" => "+outcome+" without an immediate replay",async()=>{
  const w=worker(status);
  const res=await handleDispatch(api({},secret),w);
  assert.deepEqual(await res.json(),{processed:1});
  assert.equal(w.posts.length,1);
  assert.equal(w.posts[0].url,"https://api.github.com/repos/codehackademy/arbiter-runner-10/dispatches");
  assert.deepEqual(JSON.parse(w.posts[0].init.body),{event_type:"arbiter.evaluate.v1",client_payload:{evaluation_id:w.job.evaluation_id,submission_id:w.job.submission_id}});
  assert.equal(w.calls[0].p_outcome,outcome);assert.equal(w.calls[0].p_lease,w.job.lease);
 });
}
test("invalid dispatch intent makes no external request",async()=>{
 const w=worker(204,11);
 assert.equal((await handleDispatch(api({},secret),w)).status,503);
 assert.equal(w.posts.length,0);
});
