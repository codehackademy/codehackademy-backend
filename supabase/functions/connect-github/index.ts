import { authenticate, serviceClient, submissionRpc } from "../_shared/runtime.ts";
import { handleStudent } from "../_shared/submission.ts";

Deno.serve((req:Request)=>{
  const sb=serviceClient();
  return handleStudent(req,{
    authenticate:request=>authenticate(sb,request),
    rpc:submissionRpc(sb),send:fetch,
    token:"",
    enabled:Deno.env.get("SUBMISSIONS_ENABLED")==="true",
  },"connect");
});
