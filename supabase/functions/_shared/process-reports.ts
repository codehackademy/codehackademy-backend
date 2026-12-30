import { timingSafeEqual } from "node:crypto";
import { Buffer } from "node:buffer";
import type { Rpc,Sender } from "./submission.ts";
import { download,ExpiredArtifact } from "./arbiter-artifact.ts";
import { openReport,type Binding,type Keys } from "./arbiter-report.ts";

type Services={rpc:Rpc;send:Sender;enabled:boolean;token:string;secret:string;keys:Record<string,Keys>};
type Job={binding:Binding;lease:string;conclusion:string};
async function processOne(s:Services) {
  const job=await s.rpc("reserve_arbiter_report",{}) as Job|null;
  if(!job) return 0;
  const {binding:b,lease,conclusion}=job;
  let result=null;
  if(conclusion==="success"){
    try {
      const {bytes,artifact_id,digest}=await download(b,s.token,s.send);
      result={...openReport(bytes,b,s.keys[b.key_id]),artifact_id,digest};
    } catch(error) {
      if(error instanceof ExpiredArtifact) result={expired:true};
      // Retries cover propagation delays, upstream errors and key rotation.
      // Never log the upstream error, URL, artifact, key or plaintext.
      console.warn(JSON.stringify({evaluation_id:b.evaluation_id,code:"REPORT_UNAVAILABLE"}));
    }
  }
  await s.rpc("settle_arbiter_report",{p_id:b.evaluation_id,p_lease:lease,p_result:result});
  return 1;
}
export async function processReports(req:Request,s:Services) {
  const expected=Buffer.from("Bearer "+s.secret),actual=Buffer.from(req.headers.get("authorization")??"");
  if(req.method!=="POST" || s.secret.length<32 || actual.length!==expected.length || !timingSafeEqual(actual,expected))
    return Response.json({error:"FORBIDDEN"},{status:403});
  if(!s.enabled || !s.token || !Object.keys(s.keys).length)
    return Response.json({error:"DISABLED"},{status:503});
  const results=await Promise.allSettled(Array.from({length:3},()=>processOne(s)));
  if(results.some(x=>x.status==="rejected")) return Response.json({error:"PROCESSING_UNAVAILABLE"},{status:503});
  return Response.json({handled:results.filter(x=>x.status==="fulfilled" && x.value===1).length});
}
