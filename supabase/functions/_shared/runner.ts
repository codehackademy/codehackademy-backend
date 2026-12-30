import {createHash,createHmac,randomBytes,timingSafeEqual} from "node:crypto";
import {Buffer} from "node:buffer";
import {uuid,type Rpc} from "./submission.ts";

type ObjectMap=Record<string,unknown>;
type Inputs=Record<string,string>;
export type Policy={
  owner_id:string; actor_id:string; engine_sha:string; image:string;
  key_id:string; key_fingerprint:string;
  runners:Record<string,{id:string; workflow_id:string; sha:string}>;
};
type Deps={
  enabled:boolean; policy:Policy; root:string; webhook:string;
  rpc:Rpc; verify:(jwt:string)=>Promise<ObjectMap>;
};
const workflow=".github/workflows/evaluate.yml";
const branch="refs/heads/main";
const sha=/^[a-f0-9]{40}$/;
const numeric=/^[1-9][0-9]{0,19}$/;
const runner=/^codehackademy\/arbiter-runner-(?:[1-9]|10)$/;
const hash=(value:string)=>createHash("sha256").update(value).digest("hex");
const response=(data:unknown,status=200)=>Response.json(data,{status,headers:{"Cache-Control":"no-store"}});
function deny(status=403):never {
  const code=({400:"INVALID_REQUEST",403:"FORBIDDEN",404:"UNKNOWN_RUN",409:"CONFLICT",413:"BODY_TOO_LARGE"} as Record<number,string>)[status]??"UNAVAILABLE";
  throw response({error:{code,message:"Runner request declined.",details:{}}},status);
}
function object(value:unknown):ObjectMap {
  if(!value || typeof value!=="object" || Array.isArray(value)) deny(400);
  return value as ObjectMap;
}
function parse(bytes:Uint8Array) {
  try {return object(JSON.parse(new TextDecoder("utf-8",{fatal:true}).decode(bytes)));}
  catch {deny(400);}
}
async function read(req:Request,limit:number) {
  if(!req.body) deny(400);
  const reader=req.body.getReader();
  const pieces:Uint8Array[]=[];
  let total=0;
  for(;;){
    const {done,value}=await reader.read();
    if(done) break;
    total+=value.length;
    if(total>limit){await reader.cancel();deny(413);}
    pieces.push(value);
  }
  return Buffer.concat(pieces);
}
function validId(value:unknown):string {
  if(typeof value!=="number" || !Number.isSafeInteger(value) || value<=0) deny(400);
  return String(value);
}
function identity(bytes:Uint8Array) {
  const value=parse(bytes);
  if(Object.keys(value).sort().join()!=="attempt,engine_sha,evaluation_id,run_id,runner,runner_id,submission_id,workflow_sha" ||
     Object.values(value).some(x=>typeof x!=="string")) deny(400);
  const req=value as Inputs;
  if(!uuid.test(req.evaluation_id)||!uuid.test(req.submission_id)||!runner.test(req.runner)||
     ![req.attempt,req.run_id,req.runner_id].every(x=>numeric.test(x))||
     !sha.test(req.workflow_sha)||!sha.test(req.engine_sha)) deny(400);
  return req;
}
function trusted(policy:Policy,name:string) {
  const config=policy.runners[name];
  if(!runner.test(name)||!config||!numeric.test(config.id)||!numeric.test(config.workflow_id)||
    !sha.test(config.sha)||!numeric.test(policy.owner_id)||!numeric.test(policy.actor_id)) deny();
  return config;
}
function authorize(c:ObjectMap,p:Policy,r:Inputs) {
  const cfg=trusted(p,r.runner);
  if(cfg.id!==r.runner_id||cfg.sha!==r.workflow_sha||p.engine_sha!==r.engine_sha) deny();
  const expected={
    iss:"https://token.actions.githubusercontent.com",aud:"codehackademy-arbiter",
    event_name:"repository_dispatch",repository:r.runner,repository_id:r.runner_id,
    repository_owner:"codehackademy",repository_owner_id:p.owner_id,repository_visibility:"public",
    ref:branch,sha:cfg.sha,workflow_ref:r.runner+"/"+workflow+"@"+branch,workflow_sha:cfg.sha,
    run_id:r.run_id,run_attempt:r.attempt,actor_id:p.actor_id,runner_environment:"github-hosted"
  };
  if(Object.entries(expected).some(([k,v])=>c[k]!==v)) deny();
  if(typeof c.jti!=="string" || !c.jti || typeof c.sub!=="string" || !c.sub ||
    typeof c.exp!=="number" || c.exp<=Date.now()/1000 || typeof c.iat!=="number" ||
    c.iat>Date.now()/1000+10 || c.iat<Date.now()/1000-300) deny();
  return {workflow:cfg.workflow_id,token:hash(c.jti)};
}

// The backend can regenerate this per-run MAC key in E from private configuration
// and its immutable binding. No report key is persisted in the database.
export function reportKey(root:string,b:Record<string,string|number>) {
  if(!/^[a-f0-9]{64}$/.test(root)) deny(503);
  return createHmac("sha256",Buffer.from(root,"hex")).update(JSON.stringify([
    "arbiter-A1",b.key_id,b.evaluation_id,b.submission_id,b.runner_id,b.run_id,b.attempt
  ])).digest("base64url");
}

async function completion(req:Request,s:Deps) {
  const signature=req.headers.get("x-hub-signature-256")??"";
  if(s.webhook.length<32||!/^sha256=[0-9a-f]{64}$/.test(signature)) deny();
  const bytes=await read(req,1048576);
  const mac=createHmac("sha256",s.webhook).update(bytes).digest();
  if(!timingSafeEqual(mac,Buffer.from(signature.slice(7),"hex"))) deny();
  const payload=parse(bytes);
  const event=req.headers.get("x-github-event");
  if(event==="ping" && typeof payload.zen==="string") return response({pong:true});
  if(event!=="workflow_run") deny(400);
  if(payload.action==="requested" || payload.action==="in_progress") return new Response(null,{status:204});
  const delivery=req.headers.get("x-github-delivery")??"";
  if(!uuid.test(delivery)||payload.action!=="completed") deny(400);
  const repo=object(payload.repository),run=object(payload.workflow_run);
  if(typeof repo.full_name!=="string" || repo.private!==false) deny();
  const cfg=trusted(s.policy,repo.full_name);
  if(validId(repo.id)!==cfg.id || validId(object(repo.owner).id)!==s.policy.owner_id ||
     validId(run.workflow_id)!==cfg.workflow_id || run.path!==workflow ||
     run.event!=="repository_dispatch" || run.head_branch!=="main" || run.status!=="completed" ||
     typeof run.head_sha!=="string" || !sha.test(run.head_sha) ||
     validId(object(run.actor).id)!==s.policy.actor_id) deny();
  if(typeof run.conclusion!=="string" || !["success","failure","cancelled","timed_out","neutral","skipped",
    "action_required","stale","startup_failure"].includes(run.conclusion)) deny(400);
  // A deployment can move main while an approved previous run is completing.
  // The SQL check matches head_sha against the revision bound at claim.
  const outcome=await s.rpc("receive_arbiter_completion",{p_delivery:delivery,p_conclusion:run.conclusion,
    p_identity:{runner:repo.full_name,runner_id:cfg.id,workflow_id:cfg.workflow_id,
      run_id:validId(run.id),attempt:validId(run.run_attempt),workflow_sha:run.head_sha}});
  return response(outcome,202);
}

export async function handleRunner(req:Request,s:Deps) {
  try {
    if(req.method!=="POST") deny(400);
    const path=new URL(req.url).pathname.split("/").at(-1);
    if(path==="completion") return await completion(req,s);
    if(path!=="claim"&&path!=="start") deny(404);
    if(!s.enabled) deny(503);
    const bearer=/^Bearer ([A-Za-z0-9_.-]{1,16384})$/.exec(req.headers.get("authorization")??"")?.[1];
    if(!bearer) deny();
    const r=identity(await read(req,4096));
    if(path==="start") {
      if(!/^[\w-]{43}$/.test(bearer)) deny();
      return response(await s.rpc("start_arbiter_run",{p_request:r,p_start_hash:hash(bearer)}));
    }
    const claims=await s.verify(bearer).catch(()=>deny());
    const verified=authorize(claims,s.policy,r);
    const p=s.policy;
    if(!/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/.test(p.key_id)||!/^[a-f0-9]{64}$/.test(p.key_fingerprint)||
      typeof p.image!=="string" || !p.image.split(",").every(x=>/^(?:node|python):[a-z0-9.-]+@sha256:[a-f0-9]{64}$/.test(x))) deny(503);
    const key=reportKey(s.root,{...r,key_id:p.key_id});
    const start=randomBytes(32).toString("base64url");
    const binding=await s.rpc("claim_arbiter_run",{p_request:r,p_workflow:verified.workflow,
      p_token_hash:verified.token,p_start_hash:hash(start),p_key_id:p.key_id,p_image:p.image,
      p_fingerprint:p.key_fingerprint});
    return response({binding,start_token:start,report_key:key});
  } catch(error) {
    if(error instanceof Response) return error;
    return response({error:{code:"UNAVAILABLE",message:"Runner service unavailable.",details:{}}},503);
  }
}
