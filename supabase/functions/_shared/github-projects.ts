import { fail, json, readJson } from "./http.ts";

type Entry = { path: string; mode: string; type: string; size?: number };
export type Version = { folder: string; version: string; revision: string; tasks: string[] };
const folder = /^[a-z0-9][a-z0-9-]{0,127}$/;
const version = /^\d+\.\d+\.\d+$/;
const sha = /^[a-f0-9]{40}$/;
const file = (e: Entry) => e.type === "blob" && ["100644","100755"].includes(e.mode) && (e.size ?? 0) > 0;
const directory = (e?: Entry) => e?.type === "tree" && e.mode === "040000";

// Work only with Git tree metadata. Never request test blobs or return test filenames.
export function discover(revision: string, entries: Entry[]): Version[] {
  if (!sha.test(revision)) throw Error("Invalid commit");
  const index = new Map(entries.map(e => [e.path,e]));
  const found = new Map<string,Version>();
  for (const e of entries) {
    const [f,v,name,...rest] = e.path.split("/");
    if (rest.length || name !== "project.yml" || !file(e) || !folder.test(f) ||
        !version.test(v) || v.length > 64 || !directory(index.get(f)) || !directory(index.get(f+"/"+v))) continue;
    found.set(f+"/"+v,{folder:f,version:v,revision,tasks:[]});
  }
  const seen = new Set<string>();
  for (const e of entries) {
    const [f,v,t,tests,...tail] = e.path.split("/");
    const base = f+"/"+v, path = base+"/"+t, item = found.get(base);
    if (!item || seen.has(path) || !folder.test(t) || tests !== "tests" || !tail.length ||
        tail.some(part=>!part || part.startsWith(".")) || !file(e) ||
        !directory(index.get(path)) || !directory(index.get(path+"/tests"))) continue;
    const override = index.get(path+"/task.yml");
    if (!override || !file(override) || !directory(index.get(path+"/reference"))) continue;
    seen.add(path);
    item.tasks.push(t);
  }
  for (const item of found.values()) item.tasks.sort((a,b)=>a.localeCompare(b,"en",{numeric:true}));
  return Array.from(found.values()).sort((a,b)=>a.folder.localeCompare(b.folder) ||
    b.version.localeCompare(a.version,"en",{numeric:true}));
}

export async function catalog(token: string, send = fetch) {
  if (!token) throw Error("GitHub unavailable");
  async function get(path: string) {
    const url = "https://api.github.com/repos/codehackademy/codehackademy-projects/"+path;
    for (let i=0;i<2;i++) {
      const response = await send(url,{redirect:"error",signal:AbortSignal.timeout(8000),
        headers:{authorization:"Bearer "+token,accept:"application/vnd.github+json","user-agent":"codehackademy-catalog"}});
      if (response.ok) return response.json();
      if (response.status < 500) break;
      await new Promise(resolve=>setTimeout(resolve,250));
    }
    throw Error("GitHub unavailable");
  }
  const head = await get("commits/main");
  const tree = head.commit?.tree?.sha;
  if (!sha.test(head.sha) || !sha.test(tree)) throw Error("Invalid GitHub response");
  const snapshot = await get("git/trees/"+tree+"?recursive=1");
  if (snapshot.truncated !== false || snapshot.sha !== tree || !Array.isArray(snapshot.tree))
    throw Error("Incomplete Git tree");
  return discover(head.sha,snapshot.tree);
}

type Deps = {
  authenticate(req: Request): Promise<{role:string;status:string}|null>;
  list(): Promise<Version[]>;
  pin(item:Version): Promise<string>;
};
export async function handleProjects(req:Request, deps:Deps) {
  if (req.method !== "POST") return fail("VALIDATION_FAILED","POST required.");
  try {
    const user = await deps.authenticate(req);
    if (!user) return fail("UNAUTHENTICATED","Sign in again.");
    if (user.role !== "ADMIN" || user.status !== "ACTIVE") return fail("FORBIDDEN","Admin access required.");
    const body = await readJson(req);
    if (!body || typeof body !== "object" || !("action" in body)) return fail("VALIDATION_FAILED","Invalid request.");
    if (body.action === "list" && Object.keys(body).length===1)
      return json({versions:(await deps.list()).map(v=>({folder:v.folder,version:v.version,revision:v.revision}))});
    if (body.action !== "pin" || Object.keys(body).sort().join() !== "action,folder,revision,version" ||
        !("folder" in body && typeof body.folder==="string" && folder.test(body.folder)) ||
        !("version" in body && typeof body.version==="string" && version.test(body.version)) ||
        !("revision" in body && typeof body.revision==="string" && sha.test(body.revision)))
      return fail("VALIDATION_FAILED","Invalid selection.");
    const item = (await deps.list()).find(v=>v.folder===body.folder && v.version===body.version && v.revision===body.revision);
    if (!item) return fail("CONFLICT","GitHub changed. Refresh the list.");
    return json({id:await deps.pin(item)});
  } catch {
    console.warn("github-projects: catalog unavailable");
    return fail("GITHUB_UNAVAILABLE","Project discovery unavailable. Retry shortly.");
  }
}
