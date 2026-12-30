import { Buffer } from "node:buffer";
import { createDecipheriv,createHash,createHmac,createPrivateKey,createPublicKey,privateDecrypt,timingSafeEqual } from "node:crypto";
import { reportKey } from "./runner.ts";

export type Binding={phase:number;[key:string]:string|number} & Record<"runner"|"run_id"|"attempt"|"key_id"|"submission_id"|"evaluation_id"|"runner_id",string>;
export type Keys={root:string;private_pem_b64:string};
type Json=Record<string,unknown>;
export function check(ok:unknown):asserts ok {
  if(!ok) throw new Error("INVALID_REPORT");
}
function shape(x:unknown,required:string,optional=""):Json {
  check(x && typeof x==="object" && !Array.isArray(x));
  const keys=required.split(" "), allowed=new Set([...keys,...(optional?optional.split(" "):[])]);
  check(keys.every(k=>Object.hasOwn(x,k)) && Object.keys(x).every(k=>allowed.has(k)));
  return x as Json;
}
function exact(x:unknown,expected:Json) {
  const obj=shape(x,Object.keys(expected).join(" "));
  check(Object.entries(expected).every(([k,v])=>obj[k]===v));
}
function label(x:unknown) {check(typeof x==="string" && x.trim().length && x.length<=512);}
function duration(x:unknown) {check(typeof x==="number" && x>=0 && x<=900000);}
function instant(x:unknown) {
  check(typeof x==="string" && new Date(x).toISOString()===x);
  return Date.parse(x);
}

// Recompute scores and bind the ordered case identities and policy to the certified revision.
export function validateResult(value:unknown,b:Binding) {
  const p=shape(value,"version binding assessment report policy");
  check(p.version===1 && [1,2,3].includes(b.phase));
  exact(p.binding,b);
  const r=shape(p.report,"schemaVersion evaluationId taskId commitSha assignment execution suites summary score");
  check(r.schemaVersion===1 && r.evaluationId===b.evaluation_id && r.taskId===b.task_id && r.commitSha===b.commit_sha);
  const assignment=shape(r.assignment,"id version name");
  label(assignment.name);
  check(assignment.id===b.project_id && assignment.version===b.project_version);
  const e=shape(r.execution,"adapter status durationMs startedAt finishedAt exitCode");
  duration(e.durationMs);
  check(["node-stdin","python-stdin","playwright"].includes(String(e.adapter)) && typeof e.adapter==="string" &&
    e.status==="completed" && instant(e.finishedAt)-instant(e.startedAt)===e.durationMs);
  const policy=shape(p.policy,"method maximum_score","criteria");
  const weighted=policy.method==="weighted", max=policy.maximum_score;
  check(weighted || policy.method==="non-weighted" || policy.method==="unweighted");
  check(typeof max==="number" && Number.isInteger(max) && max>0 && max<=100);
  const criteria=policy.criteria===undefined?[]:policy.criteria;
  check(Array.isArray(criteria) && criteria.length<=10000 && (!weighted || criteria.length>0));
  const weights=new Map<string,number>();
  let sum=0, points=0;
  for(const row of criteria) {
    const c=shape(row,"test_id points");
    label(c.test_id);
    check(typeof c.test_id==="string" && !weights.has(c.test_id) && typeof c.points==="number" &&
      Number.isSafeInteger(c.points) && c.points>=0);
    weights.set(c.test_id,c.points);
    sum+=c.points;
  }
  check(!weighted || sum<=max);
  check(Array.isArray(r.suites) && r.suites.length>0 && r.suites.length<=1000);
  const summary={total:0,passed:0,failed:0,errors:0,skipped:0,timedOut:0};
  const seen=new Set<string>();
  for(const suite of r.suites) {
    const s=shape(suite,"name tests","durationMs");
    label(s.name);
    if("durationMs" in s) duration(s.durationMs);
    check(Array.isArray(s.tests) && s.tests.length<=10000);
    for(const item of s.tests) {
      const t=shape(item,"name status","id className directive error diagnostics durationMs");
      label(t.name);
      for(const k of ["id","className"]) if(k in t) label(t[k]);
      const key=String(t.id??t.name);
      const id=JSON.stringify([s.name,t.className,key,t.name,weights.get(key)]);
      check(!seen.has(id)); seen.add(id);
      if(criteria.length) {
        check(weights.has(key));
        if(t.status==="passed") points+=weights.get(key)!;
        weights.delete(key);
      }
      if("durationMs" in t) duration(t.durationMs);
      for(const k of ["diagnostics","error"]) if(k in t) check(typeof t[k]==="string" && t[k].length<=4096);
      if("directive" in t) check(t.status==="skipped" && (t.directive==="skip" || t.directive==="todo"));
      check(++summary.total<=10000);
      switch(t.status) {
        case "passed": check(!("error" in t)); summary.passed++;break;
        case "failed": summary.failed++;break;
        case "error": summary.errors++;break;
        case "timeout": summary.timedOut++;break;
        case "skipped": summary.skipped++;break;
        default: throw new Error("INVALID_REPORT");
      }
    }
  }
  check(!weights.size && summary.total>0 && e.exitCode===((summary.failed+summary.errors+summary.timedOut)>0?1:0));
  exact(r.summary,summary);
  const {passed,total}=summary;
  const raw=Math.round(weighted?points*10000/max:passed*10000/total)/100;
  const earned=weighted?points:Math.round(passed*max*100/total)/100;
  const factor=[0,100,90,75][b.phase]!;
  exact(r.score,{method:weighted?"weighted":"non-weighted",maximumPoints:max,earnedPoints:earned,finalScore:earned,percentage:raw});
  exact(p.assessment,{raw,phase:b.phase,multiplier:factor/100,final:Math.round(Math.round(raw*100)*factor/100)/100});
  const suite_hash=createHash("sha256").update(JSON.stringify([e.adapter,policy.method,max,[...seen].sort()])).digest("hex");
  return {passed,total,raw,suite_hash};
}

export function openReport(bytes:Buffer,b:Binding,keys:Keys) {
  const parts=bytes.toString("utf8").split(".");
  check(parts.length===6 && parts[0]==="A1");
  const [wrapped,nonce,data,tag,mac]=parts.slice(1).map(str=>{
    const bytes=Buffer.from(str,"base64url");
    check(bytes.length && bytes.toString("base64url")===str);
    return bytes;
  });
  check(nonce.length===12 && tag.length===16 && mac.length===32);
  const secret=Buffer.from(reportKey(keys.root,b),"base64url");
  const expected=createHmac("sha256",secret).update(parts.slice(0,5).join(".")).digest();
  check(timingSafeEqual(mac,expected));
  const key=createPrivateKey(Buffer.from(keys.private_pem_b64,"base64"));
  check(key.asymmetricKeyType==="rsa" && (key.asymmetricKeyDetails?.modulusLength??0)>=3072);
  const pub=createPublicKey(key).export({format:"der",type:"spki"});
  check(createHash("sha256").update(pub).digest("hex")===b.key_fingerprint);
  const aes=privateDecrypt({key,oaepHash:"sha256"},wrapped);
  const decipher=createDecipheriv("aes-256-gcm",aes,nonce);
  decipher.setAAD(Buffer.from(parts.slice(0,3).join(".")));
  decipher.setAuthTag(tag);
  const plain=Buffer.concat([decipher.update(data),decipher.final()]);
  return validateResult(JSON.parse(new TextDecoder("utf-8",{fatal:true}).decode(plain)),b);
}
