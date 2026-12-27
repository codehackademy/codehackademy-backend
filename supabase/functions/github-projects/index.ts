import { authenticate, serviceClient } from "../_shared/runtime.ts";
import { catalog, handleProjects } from "../_shared/github-projects.ts";

Deno.serve((req: Request) => {
  const sb = serviceClient();
  return handleProjects(req,{
    authenticate: request => authenticate(sb,request),
    list: () => catalog(Deno.env.get("PROJECT_PAT") ?? ""),
    async pin(item) {
      const {data,error} = await sb.rpc("pin_github_version",{
        p_folder:item.folder,p_version:item.version,p_revision:item.revision,p_tasks:item.tasks
      });
      if (error || typeof data !== "string") throw Error("Pin failed");
      return data;
    },
  });
});
