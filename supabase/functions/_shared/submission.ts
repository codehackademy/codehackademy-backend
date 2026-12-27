import {json,readJson} from "./http.ts";

export type Rpc = (name:string, args:Record<string,unknown>)=>Promise<unknown>;
export type Sender = (url:string, init:RequestInit)=>Promise<Response>;
type Caller = {id:string;role:string;status:string};
type Services = {
  authenticate(req:Request):Promise<Caller|null>;
  rpc:Rpc;
  send:Sender;
  token?:string;
  enabled:boolean;
};
type Snapshot = {login:string;owner_id:string;repository:string;files:string[];mode:string};
type Item = {path:string;type:string;mode:string;size:number};
export const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const sha = /^[0-9a-f]{40}$/;
const login = /^[a-zA-Z0-9][a-zA-Z0-9-]{0,38}$/;
const messages:Record<string,string>={
  ACCOUNT_SUSPENDED:"Your account is suspended.", GITHUB_REQUIRED:"Verify your GitHub account first.",
  PROOF_INVALID:"GitHub verification failed. Check the Gist and challenge expiry.",
  FORBIDDEN_COHORT:"This assignment is unavailable.",PROJECT_LOCKED:"The project is still locked.",
  PROJECT_CLOSED:"The submission period has ended.",TASK_UNAVAILABLE:"This evaluation is unavailable.",
  TASK_ALREADY_GRADING:"Grading is already in progress.", COOLDOWN_ACTIVE:"Wait before submitting again.",
  TOO_MANY_ACTIVE_SUBMISSIONS:"Wait for another task to finish.",ASSIGNMENT_CHANGED:"Reload the assignment and retry.",
  FORBIDDEN:"Student access required.",VALIDATION_FAILED:"Invalid request.",REPO_NOT_FOUND:"Repository unavailable."
};
export function fault(code:string,status:number,message:string,details:Record<string,unknown>={}):never {
  throw json({error:{code,message,details}},status);
}
export function databaseError(code:string,message:string):never {
  if (/^TS(400|403|404|409|423|429)$/.test(code) && Object.hasOwn(messages,message))
    fault(message,Number(code.slice(2)),messages[message]);
  fault("UNAVAILABLE",503,"Submission service unavailable. Please retry.");
}
function invalid():never {fault("VALIDATION_FAILED",400,"Invalid request.");}
function unavailable():never {fault("GITHUB_UNAVAILABLE",503,"GitHub is unavailable. Please retry.");}
function forbidden():never {fault("REPOSITORY_MISMATCH",403,"Repository ownership could not be verified.");}
function numericId(id:unknown) {
  if(typeof id!=="number" || !Number.isSafeInteger(id) || id<=0) unavailable();
  return String(id);
}
async function get(s:Services,path:string,missing:string) {
  const headers:Record<string,string>={"user-agent":"codehackademy-submissions",accept:"application/vnd.github+json"};
  if(s.token) headers.authorization="Bearer "+s.token;
  for(let attempt=0;attempt<2;attempt++){
    let res:Response;
    try {
      res=await s.send("https://api.github.com/"+path,{headers,redirect:"error",signal:AbortSignal.timeout(6000)});
    } catch { if(!attempt) continue; unavailable(); }
    if(res.status===404) fault(missing,404,"The requested GitHub resource was not found.");
    if(res.ok) return await res.json();
    if(res.status<500) unavailable();
  }
  unavailable();
}

async function resolve(s:Services,snap:Snapshot){
  if(!login.test(snap.login) || !/^[a-z0-9][a-z0-9._-]{0,99}$/.test(snap.repository)) invalid();
  const full=snap.login+"/"+snap.repository;
  const base="repos/"+full;
  const repo=await get(s,base,"REPO_NOT_FOUND");
  if(repo.private!==false || repo.visibility!=="public") fault("REPO_NOT_PUBLIC",403,"Use a public repository.");
  if(repo.owner?.type!=="User" || numericId(repo.owner.id)!==snap.owner_id ||
    repo.owner.login?.toLowerCase()!==snap.login.toLowerCase() ||
    repo.full_name?.toLowerCase()!==full.toLowerCase()) forbidden();
  const repositoryId=numericId(repo.id);
  const branch=repo.default_branch;
  if(typeof branch!=="string" || branch.split("/").some(x=>!x || x==="." || x==="..")) unavailable();
  const ref=await get(s,base+"/git/ref/heads/"+branch.split("/").map(encodeURIComponent).join("/"),"INVALID_COMMIT");
  if(ref.ref!=="refs/heads/"+branch || ref.object?.type!=="commit" || !sha.test(ref.object.sha))
    fault("INVALID_COMMIT",422,"Push a valid commit to your default branch.");
  const hash=ref.object.sha;
  const commit=await get(s,base+"/git/commits/"+hash,"INVALID_COMMIT");
  if(commit.sha!==hash || !sha.test(commit.tree?.sha)) unavailable();
  if(snap.files.length) {
    const tree=await get(s,base+"/git/trees/"+commit.tree.sha+"?recursive=1","INVALID_COMMIT");
    if(tree.truncated!==false || tree.sha!==commit.tree.sha || !Array.isArray(tree.tree)) unavailable();
    const entries=new Map<string,Item>(tree.tree.map((e:Item)=>[e.path,e]));
    const missing:string[]=[],large:string[]=[];
    for(const path of snap.files) {
      if(path.includes("\\") || path.split("/").some(x=>!x || x==="." || x==="..")) invalid();
      const item=entries.get(path);
      if(!item || item.type!=="blob" || !["100644","100755"].includes(item.mode)) missing.push(path);
      else if(!Number.isSafeInteger(item.size) || item.size<0) unavailable();
      else if(item.size>262144) large.push(path);
    }
    if(missing.length) fault("FILE_MISSING",422,"Required files are missing.",{paths:missing});
    if(large.length) fault("FILE_TOO_LARGE",422,"Entry files must be at most 256 KiB.",{paths:large});
  }
  return {p_repository:repo.full_name,p_repository_id:repositoryId,p_sha:hash};
}

export async function handleStudent(req:Request,s:Services,operation:"connect"|"submit"){
  try {
    if(req.method!=="POST") fault("METHOD_NOT_ALLOWED",405,"POST required.");
    const student=await s.authenticate(req);
    if(!student) fault("UNAUTHENTICATED",401,"Sign in first.");
    if(student.role!=="STUDENT") fault("FORBIDDEN",403,messages.FORBIDDEN);
    if(student.status!=="ACTIVE") fault("ACCOUNT_SUSPENDED",403,messages.ACCOUNT_SUSPENDED);
    const body=await readJson(req);
    if(!body || typeof body!=="object" || Array.isArray(body)) invalid();
    const keys=Object.keys(body).sort().join();
    const user={p_student:student.id};
    if(operation==="connect") {
      if(keys==="action" && "action" in body && body.action==="challenge")
        return json(await s.rpc("connect_github",user));
      if(keys!=="challenge,gist_id" || !("challenge" in body && typeof body.challenge==="string" && uuid.test(body.challenge)) ||
        !("gist_id" in body && typeof body.gist_id==="string" && /^[a-f0-9]{32}$/.test(body.gist_id))) invalid();
      const gist=await get(s,"gists/"+body.gist_id,"PROOF_INVALID");
      const file=gist.files?.["codehackademy.txt"];
      if(gist.id!==body.gist_id || !gist.owner || !login.test(gist.owner.login) || !file ||
        file.truncated!==false || file.content?.trim()!=="codehackademy:"+body.challenge)
        fault("PROOF_INVALID",403,messages.PROOF_INVALID);
      return json(await s.rpc("connect_github",{...user,p_challenge:body.challenge,p_login:gist.owner.login,p_owner:numericId(gist.owner.id)}));
    }
    if(!s.enabled) fault("SUBMISSIONS_PAUSED",503,"Submissions are paused.");
    if(keys!=="assignment_id,task_id" || !("assignment_id" in body && typeof body.assignment_id==="string" && uuid.test(body.assignment_id))
       || !("task_id" in body && typeof body.task_id==="string" && uuid.test(body.task_id))) invalid();
    const ids={...user,p_assignment:body.assignment_id,p_task:body.task_id};
    const snapshot=await s.rpc("assignment_snapshot",ids) as Snapshot;
    const resolved=await resolve(s,snapshot);
    const receipt=await s.rpc("accept_assignment",{...ids,p_expected:snapshot,...resolved}) as {reused:boolean};
    return json(receipt,receipt.reused?200:202);
  } catch(error) {
    if(error instanceof Response) return error;
    console.warn("student request unavailable");
    return json({error:{code:"UNAVAILABLE",message:"Request unavailable. Please retry.",details:{}}},503);
  }
}
