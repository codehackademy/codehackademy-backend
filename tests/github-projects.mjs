import test from "node:test";
import assert from "node:assert/strict";
import {catalog,discover,handleProjects} from "../supabase/functions/_shared/github-projects.ts";

const revision="a".repeat(40), tree="b".repeat(40);
const dir=path=>({path,type:"tree",mode:"040000"});
const blob=path=>({path,type:"blob",mode:"100644",size:90});
const base="calculator/1.0.0";
function task(name){
  const root=base+"/"+name;
  return [dir(root),dir(root+"/tests"),blob(root+"/tests/hidden.js"),dir(root+"/reference"),blob(root+"/task.yml")];
}
const entries=[dir("calculator"),dir(base),blob(base+"/project.yml"),...task("task-0"),
  blob(base+"/task-0/task.yml"),...task("task-1")];
const pin={action:"pin",folder:"calculator",version:"1.0.0",revision};
const expected={folder:"calculator",version:"1.0.0",revision,tasks:["task-0","task-1"]};
const request=(body)=>new Request("https://example.invalid",{method:"POST",body:JSON.stringify(body)});
const deps={authenticate:async()=>({role:"ADMIN",status:"ACTIVE"}),list:async()=>discover(revision,entries),
  pin:async v=>{assert.deepEqual(v,expected);return "verified";}};
test("require task overrides, exclude symlinks, dotfiles and missing tests",()=>{
  const data=[...entries,...task("x"),{...blob(base+"/x/task.yml"),mode:"120000"},
    ...task("bad").slice(0,2),blob(base+"/bad/tests/.gitkeep"),dir("calculator/latest"),
    blob("calculator/latest/project.yml"),dir("calculator/1.0.1")];
  assert.deepEqual(discover(revision,data),[expected]);
  assert.deepEqual(discover(revision,entries.filter(x=>!x.path.endsWith("project.yml"))),[]);
});
test("catalog uses a fixed private repo and immutable tree, never blobs",async()=>{
  const calls=[];
  const result=await catalog("opaque",async (url,options)=>{
    calls.push(url);
    assert.equal(options.redirect,"error");
    return Response.json(calls.length===1?{sha:revision,commit:{tree:{sha:tree}}}:{sha:tree,truncated:false,tree:entries});
  });
  assert.deepEqual(result,[expected]);
  assert.deepEqual(calls,["commits/main","git/trees/"+tree+"?recursive=1"].map(x=>"https://api.github.com/repos/codehackademy/codehackademy-projects/"+x));
});
test("truncated trees and inaccessible repositories fail closed",async()=>{
  await assert.rejects(catalog("opaque",async()=>new Response(null,{status:403})));
  await assert.rejects(catalog("opaque",async url=>Response.json(url.endsWith("main")?
    {sha:revision,commit:{tree:{sha:tree}}}:{sha:tree,truncated:true,tree:entries})));
});
test("denied users never reach GitHub",async()=>{
  let calls=0;
  for (const user of [null,{role:"MODERATOR",status:"ACTIVE"},{role:"ADMIN",status:"SUSPENDED"},{role:"STUDENT",status:"ACTIVE"}]) {
    const res=await handleProjects(request(pin),{...deps,authenticate:async()=>user,list:async()=>{calls++;return [];}});
    assert.equal(res.status,user?403:401);
  }
  assert.equal(calls,0);
});
test("list projects without exposing task names or private test paths",async()=>{
  const result=await handleProjects(request({action:"list"}),deps);
  assert.deepEqual(await result.json(),{versions:[{folder:"calculator",version:"1.0.0",revision}]});
});
test("only server-derived tasks may be saved",async()=>{
  const res=await handleProjects(request(pin),deps);
  assert.deepEqual(await res.json(),{id:"verified"});
  for(const patch of [{folder:"../calculator"},{tasks:["forged"]},{revision:"main"},{version:"1.x"}]){
    assert.equal((await handleProjects(request({...pin,...patch}),deps)).status,400);
  }
});
test("stale revisions and unrelated projects are rejected",async()=>{
  for(const patch of [{revision:tree},{folder:"different"},{version:"2.0.0"}])
    assert.equal((await handleProjects(request({...pin,...patch}),deps)).status,409);
});
test("service errors are redacted",async()=>{
  const res=await handleProjects(request(pin),{...deps,pin:async()=>{throw Error("secret-marker");}});
  assert.equal(res.status,503);
  assert(!(await res.text()).includes("secret-marker"));
});
