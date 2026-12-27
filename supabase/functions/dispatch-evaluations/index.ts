import { serviceClient, submissionRpc } from "../_shared/runtime.ts";
import { handleDispatch } from "../_shared/dispatch.ts";

Deno.serve((req:Request)=>handleDispatch(req,{
  rpc:submissionRpc(serviceClient()),send:fetch,
  enabled:Deno.env.get("DISPATCH_ENABLED")==="true",
  secret:Deno.env.get("DISPATCH_WORKER_SECRET") ?? "",
  token:Deno.env.get("DISPATCH_PAT") ?? "",
}));
