import { serviceClient } from "../_shared/runtime.ts";
import { processReports } from "../_shared/process-reports.ts";

const get=(k:string)=>Deno.env.get(k)??"";
Deno.serve(async(req:Request)=>{
  try {
    const client=serviceClient();
    return await processReports(req,{
      secret:get("REPORT_WORKER_SECRET"),enabled:get("REPORTS_ENABLED")==="true",
      keys:JSON.parse(get("ARBITER_REPORT_KEYS")||"{}"),token:get("ARTIFACT_PAT"),send:fetch,
      async rpc(name,args) {
        const {data,error}=await client.rpc(name,args);
        if(error) throw Error("DATABASE_UNAVAILABLE");
        return data;
      }
    });
  } catch {return new Response(null,{status:503});}
});
