import {createHash} from "node:crypto";
import {readFileSync,mkdirSync,mkdtempSync,rmSync,writeFileSync} from "node:fs";
import {spawnSync} from "node:child_process";
import {tmpdir} from "node:os";
import {join} from "node:path";
import assert from "node:assert/strict";
import {TapCollector} from "../../../arbiter/dist/collectors/tap.js";
import {summarize} from "../../../arbiter/dist/collectors/result.js";
import {buildReport} from "../../../arbiter/dist/reporting/builder.js";

export const digest=bytes=>createHash("sha256").update(bytes).digest("hex");
const pins={
  correct:"23448a133d21022897423b3a98e0b1e524518fdd982f2b19399346d62288bb80",
  incorrect:"11d6529d5a18c82f62927f6e9f1c27ec5b0af3a5cad6b18cd69cd5276f8cb639",
  suite:"4d613a52d138aee4486f55540e2b68cdc70cde6ce671e441d0335d49486fad9a"
};
// Execute only pinned, trusted fixtures. Never accept a user path or student submission here.
function pinned(file,pin){
  const bytes=readFileSync(new URL("../../../"+file,import.meta.url));
  assert.equal(digest(bytes),pin);
  return bytes;
}
export function fixtureReport(binding,fixture){
  assert(["correct","incorrect","zero","reference"].includes(fixture));
  const suite=pinned("projects/calculator/1.0.0/task-0/tests/calculator.test.js",pins.suite);
  const code=fixture==="reference"?pinned("projects/calculator/1.0.0/task-0/reference/isEven.js",pins.correct):
    fixture==="zero"?"export default function invalid(){return undefined;}":
    pinned("arbiter/test/fixtures/"+fixture+".mjs",pins[fixture]);
  const cwd=mkdtempSync(join(tmpdir(),"chk-fixture-"));
  try {
    mkdirSync(join(cwd,"student"));mkdirSync(join(cwd,"tests"));
    writeFileSync(join(cwd,"package.json"),'{"type":"module"}');
    writeFileSync(join(cwd,"student/isEven.js"),code);
    writeFileSync(join(cwd,"tests/calculator.test.js"),suite);
    const startedAt=new Date();
    const test=spawnSync(process.execPath,["--test","--test-reporter=tap","tests/calculator.test.js"],{
      cwd,encoding:"utf8",env:{PATH:process.env.PATH},timeout:30000,maxBuffer:1048576
    });
    assert(!test.error && [0,1].includes(test.status));
    const suites=new TapCollector().collect(test.stdout);
    const {passed,total}=summarize(suites);
    assert.equal(total,16);assert.equal(passed,{correct:16,incorrect:5,zero:0,reference:16}[fixture]);
    // This contract probe constructs equal-weight score metadata without loading the Zod dependency.
    // Full engine and Docker tests remain independent gates.
    const percentage=100*passed/total;
    return buildReport({
      metadata:{evaluationId:binding.evaluation_id,taskId:binding.task_id,commitSha:binding.commit_sha,
        assignment:{id:"calculator",name:"Find the even number",version:"1.0.0"},startedAt},
      execution:{adapter:"node-stdin",status:"completed",durationMs:Date.now()-startedAt.getTime(),exitCode:test.status},
      suites,score:{method:"non-weighted",earnedPoints:percentage,maximumPoints:100,finalScore:percentage,percentage}
    });
  }finally{rmSync(cwd,{recursive:true,force:true});}
}

export function archive(envelope,id){
  const result=spawnSync("python3",["-I","-c",`import sys,io,zipfile
buf=io.BytesIO()
with zipfile.ZipFile(buf,'w',compression=zipfile.ZIP_DEFLATED,compresslevel=0) as out:
 out.writestr('arbiter-result-'+sys.argv[1]+'.enc',sys.stdin.buffer.read())
sys.stdout.buffer.write(buf.getvalue())`,id],{input:envelope,env:{PATH:process.env.PATH}});
  assert.equal(result.status,0);
  return result.stdout;
}
