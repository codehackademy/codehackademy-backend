import {timingSafeEqual} from "node:crypto";
import {json} from "./http.ts";
import {uuid,type Rpc,type Sender} from "./submission.ts";

type Job={evaluation_id:string;submission_id:string;runner:number;lease:string};
type Worker={rpc:Rpc;send:Sender;secret:string;token:string;enabled:boolean};
function allowed(req:Request,secret:string) {
  const actual=new TextEncoder().encode(req.headers.get("authorization")??"");
  const wanted=new TextEncoder().encode("Bearer "+secret);
  return secret.length>=32 && actual.length===wanted.length && timingSafeEqual(actual,wanted);
}

async function dispatch(job:Job,s:Worker){
  const {runner,evaluation_id,submission_id,lease}=job;
  if(!Number.isInteger(runner) || runner<1 || runner>10 ||
     ![evaluation_id,submission_id,lease].every(x=>typeof x==="string" && uuid.test(x))) throw Error("Invalid intent");
  let outcome="uncertain", delay=30;
  try {
    const response=await s.send("https://api.github.com/repos/codehackademy/arbiter-runner-"+runner+"/dispatches",{
      method:"POST",redirect:"error",signal:AbortSignal.timeout(8000),
      headers:{"user-agent":"codehackademy-dispatch",authorization:"Bearer "+s.token,
        "content-type":"application/json",accept:"application/vnd.github+json"},
      body:JSON.stringify({event_type:"arbiter.evaluate.v1",client_payload:{evaluation_id,submission_id}})
    });
    if(response.status===204) outcome="dispatched";
    else if(response.status===429 || (response.status===403 &&
      (response.headers.has("retry-after") || response.headers.get("x-ratelimit-remaining")==="0"))) {
      outcome="retry";
      const reset=Number(response.headers.get("x-ratelimit-reset"))-Date.now()/1000;
      const seconds=Number(response.headers.get("retry-after")) || (reset>0?reset:60);
      delay=Math.min(3600,Math.max(5,Math.ceil(seconds)));
    } else if([400,401,403,404,422].includes(response.status)) outcome="rejected";
  } catch { /* GitHub may have accepted the POST. Do not issue a second POST. */ }
  const settled=await s.rpc("settle_dispatch",{p_id:evaluation_id,p_lease:lease,p_outcome:outcome,p_delay:delay});
  console.info(JSON.stringify({submission_id,evaluation_id,runner,outcome,settled}));
}
export async function handleDispatch(req:Request,s:Worker){
  if(req.method!=="POST" || !allowed(req,s.secret)) return json({error:{code:"FORBIDDEN",message:"Access denied.",details:{}}},403);
  if(!s.enabled || !s.token) return json({paused:true},503);
  try {
    let processed=0;
    // Each lane reserves immediately before sending. No prefetched batch can get stranded.
    const results=await Promise.allSettled(Array.from({length:3},async()=>{
      const job=await s.rpc("reserve_dispatch",{}) as Job|null;
      if(job){await dispatch(job,s);processed++;}
    }));
    if(results.some(result=>result.status==="rejected")) throw Error("Worker failure");
    return json({processed});
  } catch {
    console.warn("Dispatch state requires verification.");
    return json({error:{code:"UNAVAILABLE",message:"Worker unavailable.",details:{}}},503);
  }
}
