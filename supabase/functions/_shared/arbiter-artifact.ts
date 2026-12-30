import { Buffer } from "node:buffer";
import { createHash } from "node:crypto";
import { inflateRawSync } from "node:zlib";
import { check, type Binding } from "./arbiter-report.ts";
import type { Sender } from "./submission.ts";

export class ExpiredArtifact extends Error {}
const limit=512*1024;
async function bounded(response:Response,max:number) {
  const reader=response.body?.getReader();
  check(reader && Number(response.headers.get("content-length"))<=max);
  let n=0;
  const chunks:Uint8Array[]=[];
  for(;;){
    const {done,value}=await reader.read();
    if(done) break;
    n+=value.length;
    if(n>max){await reader.cancel();throw Error("TOO_LARGE");}
    chunks.push(value);
  }
  return Buffer.concat(chunks);
}

// The upload has one root entry. Never extract paths or accept nested archives.
export function unpack(z:Buffer,id:string) {
  const u=(n:number)=>z.readUInt16LE(n), w=(n:number)=>z.readUInt32LE(n);
  const end=z.length-22, name=Buffer.from("arbiter-result-"+id+".enc");
  check(z.length<=limit && end>0 && w(end)===0x06054b50 && w(end+4)===0 &&
    u(end+8)===1 && u(end+10)===1 && !u(end+20));
  const c=w(end+16);
  check(c+w(end+12)===end && w(c)===0x02014b50 && w(c+42)===0 && !u(c+34) &&
    c+46+u(c+28)+u(c+30)+u(c+32)===end && w(0)===0x04034b50);
  const kind=(u(c+40)&0xf000);
  check(!kind || kind===0x8000);
  check(z.subarray(30,30+u(26)).equals(name) && z.subarray(c+46,c+46+u(c+28)).equals(name));
  const flags=u(6), method=u(8), size=w(c+24), length=w(c+20);
  check(flags===u(c+8) && !(flags & ~0x80e) && method===u(c+10) && [0,8].includes(method) &&
    size>0 && size<=limit);
  const start=30+u(26)+u(28), stop=start+length;
  const desc=(flags&8)!==0, at=desc?stop+4:14;
  check(desc ? stop+16===c && w(stop)===0x08074b50 : stop===c);
  check(w(at)===w(c+16) && w(at+4)===length && w(at+8)===size);
  const raw=z.subarray(start,stop);
  const result=method===0?raw:inflateRawSync(raw,{maxOutputLength:size});
  check(result.length===size);
  let crc=0xffffffff;
  for(const byte of result) {
    crc^=byte;
    for(let i=0;i<8;i++) crc=(crc>>>1)^((crc&1)?0xedb88320:0);
  }
  check((~crc>>>0)===w(c+16));
  return result;
}

export async function download(b:Binding,token:string,send:Sender) {
  check(token && /^codehackademy\/arbiter-runner-(?:[1-9]|10)$/.test(b.runner) &&
    /^[1-9]\d*$/.test(b.run_id) && /^[1-9]\d*$/.test(b.attempt));
  const base="https://api.github.com/repos/"+b.runner+"/actions/";
  const api=(path:string)=>send(base+path,{redirect:"manual",signal:AbortSignal.timeout(10000),
    headers:{"user-agent":"codehackademy-results",accept:"application/vnd.github+json",authorization:"Bearer "+token}});
  const name="evaluation-"+b.attempt;
  const list=await api("runs/"+b.run_id+"/artifacts?name="+name);
  check(list.status===200);
  const page=JSON.parse((await bounded(list,65536)).toString());
  check(page.total_count===1 && Array.isArray(page.artifacts) && page.artifacts.length===1);
  const [a]=page.artifacts, r=a.workflow_run;
  check(a.name===name && Number.isSafeInteger(a.id) && a.id>0 &&
    typeof a.expires_at==="string" && Number.isFinite(Date.parse(a.expires_at)) &&
    Number.isSafeInteger(r.id) && String(r.id)===b.run_id && String(r.repository_id)===b.runner_id &&
    r.head_repository_id===r.repository_id && r.head_branch==="main" && r.head_sha===b.workflow_sha);
  if(a.expired===true || Date.parse(a.expires_at)<=Date.now()) throw new ExpiredArtifact();
  check(a.expired===false && a.size_in_bytes>0 && a.size_in_bytes<=limit);
  const redirect=await api("artifacts/"+a.id+"/zip");
  if(redirect.status===410) throw new ExpiredArtifact();
  check(redirect.status===302);
  const url=new URL(redirect.headers.get("location")??"");
  check(url.protocol==="https:" && !url.username && !url.password && !url.port &&
    [".blob.core.windows.net",".actions.githubusercontent.com",".objects.githubusercontent.com"].some(s=>url.hostname.endsWith(s)));
  const response=await send(url.href,{redirect:"error",signal:AbortSignal.timeout(15000),credentials:"omit"});
  check(response.status===200);
  const z=await bounded(response,limit);
  check(z.length===a.size_in_bytes && "sha256:"+createHash("sha256").update(z).digest("hex")===a.digest);
  return {bytes:unpack(z,b.evaluation_id),artifact_id:String(a.id),digest:a.digest};
}
