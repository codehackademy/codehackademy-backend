import { authenticate, serviceClient, submissionRpc } from "../_shared/runtime.ts";
import { handleStudent } from "../_shared/submission.ts";

Deno.serve((req:Request)=>{
  const sb=serviceClient();
  return handleStudent(req,{
    authenticate:request=>authenticate(sb,request),
    rpc:submissionRpc(sb),send:fetch,
    token:Deno.env.get("GITHUB_API_TOKEN") ?? "",
    enabled:Deno.env.get("SUBMISSIONS_ENABLED")==="true",
  },"submit");
});
