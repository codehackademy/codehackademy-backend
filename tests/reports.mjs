import {test} from 'node:test';
import assert from 'node:assert/strict';
import {generateKeyPairSync,randomBytes,createHash,createCipheriv,publicEncrypt,createHmac,randomUUID} from 'node:crypto';
import {deflateRawSync} from 'node:zlib';
import {openReport,validateResult} from '../supabase/functions/_shared/arbiter-report.ts';
import {unpack,download} from '../supabase/functions/_shared/arbiter-artifact.ts';
import {processReports} from '../supabase/functions/_shared/process-reports.ts';
import {reportKey} from '../supabase/functions/_shared/runner.ts';

const {publicKey,privateKey}=generateKeyPairSync('rsa',{modulusLength:3072});
const hash=x=>createHash('sha256').update(x).digest('hex');
const keys={root:randomBytes(32).toString('hex'),private_pem_b64:Buffer.from(privateKey.export({type:'pkcs8',format:'pem'})).toString('base64')};
const b={key_id:'k1',runner:'codehackademy/arbiter-runner-1',runner_id:'92',run_id:'155',attempt:'1',workflow_id:'67',
  workflow_sha:'a'.repeat(40),commit_sha:'b'.repeat(40),projects_sha:'c'.repeat(40),engine_sha:'e'.repeat(40),
  key_fingerprint:hash(publicKey.export({format:'der',type:'spki'})),sandbox_image:'node:22-bookworm-slim@sha256:'+'f'.repeat(64),
  project_id:'calculator',project_version:'1.0.0',task_id:'task-0',entrypoint:'isEven.js',
  student_repository:'learner/example',repository_id:'26',owner_id:'2',phase:2,
  evaluation_id:randomUUID(),submission_id:randomUUID(),config_id:randomUUID(),assignment_id:randomUUID(),academic_task_id:randomUUID()};
function payload(n=12,phase=2) {
  const raw=n*6.25, factor=[0,100,90,75][phase];
  return {version:1,policy:{method:"non-weighted",maximum_score:100},binding:{...b,phase},assessment:{raw,phase,multiplier:factor/100,final:Math.round(raw*factor)/100},
    report:{schemaVersion:1,evaluationId:b.evaluation_id,taskId:b.task_id,commitSha:b.commit_sha,
      assignment:{id:b.project_id,name:'Find the even number',version:b.project_version},
      execution:{adapter:'node-stdin',status:'completed',exitCode:n===16?0:1,durationMs:100,
        startedAt:new Date(0).toISOString(),finishedAt:new Date(100).toISOString()},
      suites:[{name:'Sample',tests:Array.from({length:16},(_,i)=>({name:'private-'+i,status:i<n?'passed':'failed',diagnostics:'confidential'}))}],
      summary:{total:16,passed:n,failed:16-n,errors:0,skipped:0,timedOut:0},
      score:{method:'non-weighted',maximumPoints:100,earnedPoints:raw,finalScore:raw,percentage:raw}}};
}
// Synthetic A1 producer for tests in a standalone backend checkout.
function seal(p){
  const key=randomBytes(32),iv=randomBytes(12),cipher=createCipheriv('aes-256-gcm',key,iv);
  const header=['A1',publicEncrypt({key:publicKey,oaepHash:'sha256'},key).toString('base64url'),iv.toString('base64url')].join('.');
  cipher.setAAD(Buffer.from(header));
  const ciphertext=Buffer.concat([cipher.update(JSON.stringify(p)),cipher.final()]);
  const body=[header,ciphertext.toString('base64url'),cipher.getAuthTag().toString('base64url')].join('.');
  return Buffer.from(body+'.'+createHmac('sha256',Buffer.from(reportKey(keys.root,b),'base64url')).update(body).digest('base64url'));
}
function zip(bytes,method=8) {
  const name=Buffer.from('arbiter-result-'+b.evaluation_id+'.enc'),data=method?deflateRawSync(bytes):bytes;
  const l=Buffer.alloc(30),c=Buffer.alloc(46),d=Buffer.alloc(16),e=Buffer.alloc(22);
  l.writeUInt32LE(0x04034b50);l.writeUInt16LE(8,6);l.writeUInt16LE(method,8);l.writeUInt16LE(name.length,26);
  d.writeUInt32LE(0x08074b50);
  let crc=-1;
  for(const x of bytes){crc^=x;for(let n=8;n;n--)crc=(crc>>>1)^((crc&1)*0xedb88320);}
  d.writeUInt32LE(~crc>>>0,4);d.writeUInt32LE(data.length,8);d.writeUInt32LE(bytes.length,12);
  c.writeUInt32LE(0x02014b50);l.copy(c,6,4,30);d.copy(c,16,4);
  e.writeUInt32LE(0x06054b50);e.writeUInt16LE(1,8);e.writeUInt16LE(1,10);
  e.writeUInt32LE(46+name.length,12);e.writeUInt32LE(30+name.length+data.length+16,16);
  return Buffer.concat([l,name,data,d,c,name,e]);
}
const suite_hash=validateResult(payload(),b).suite_hash;
const sealed=seal(payload()),archive=zip(sealed);
const artifact={id:29,name:'evaluation-1',size_in_bytes:archive.length,expired:false,expires_at:new Date(Date.now()+60000).toISOString(),
  digest:'sha256:'+hash(archive),workflow_run:{id:155,repository_id:92,head_repository_id:92,head_sha:b.workflow_sha,head_branch:'main'}};
function sender(items=[artifact],host='sample.blob.core.windows.net'){
  return async(url,opts)=>{
    if(url.startsWith('https://api.github.com/')){
      assert.equal(opts.headers.authorization,'Bearer test-token');
      assert.equal(opts.redirect,'manual');
      if(url.endsWith('/runs/155/artifacts?name=evaluation-1')) return Response.json({total_count:items.length,artifacts:items});
      assert(url.endsWith('/artifacts/29/zip'));
      return new Response(null,{status:302,headers:{location:'https://'+host+'/signed'}});
    }
    assert.equal(opts.headers,undefined);assert.equal(opts.redirect,'error');
    return new Response(archive);
  };
}
test('all 51 calculator score and phase combinations including zero',()=>{
  for(let phase=1;phase<=3;phase++)for(let passed=0;passed<=16;passed++)
    assert.deepEqual(validateResult(payload(passed,phase),{...b,phase}),{passed,total:16,raw:passed*6.25,suite_hash});
});
test('every binding field is authoritative',()=>{
  for(const k of Object.keys(b)){
    const p=payload();p.binding[k]='other';assert.throws(()=>validateResult(p,b));
  }
});
test('inconsistent and malformed reports fail closed',()=>{
  for(const change of [p=>p.version++,p=>p.report.schemaVersion++,p=>p.report.assignment.version='2',
    p=>p.report.commitSha='other',p=>p.report.evaluationId='other',p=>p.report.taskId='other',
    p=>p.report.execution.status='failed',p=>p.report.execution.exitCode=0,p=>p.report.execution.durationMs++,
    p=>p.report.summary.passed++,p=>p.report.score.percentage++,p=>p.assessment.final++,
    p=>p.report.suites[0].tests.pop(),p=>p.report.suites[0].tests[0].name='private-2',
    p=>p.report.suites[0].tests[0].diagnostics={},p=>p.report.suites[0].tests[0].status='skipped',
    p=>p.report.feedback='untrusted',p=>p.report.score=null]) {
    const p=payload();change(p);assert.throws(()=>validateResult(p,b));
  }
});
test('A1 requires intact envelope and pinned private recipient',()=>{
  assert.deepEqual(openReport(sealed,b,keys),{passed:12,total:16,raw:75,suite_hash});
  for(let i=0;i<6;i++){
    const parts=sealed.toString().split('.');parts[i]='Q'+parts[i];
    assert.throws(()=>openReport(Buffer.from(parts.join('.')),b,keys));
  }
  assert.throws(()=>openReport(sealed,{...b,key_fingerprint:'bad'},keys));
  assert.throws(()=>openReport(sealed,b,{...keys,root:'0'.repeat(64)}));
});
test('only one bounded regular file under the expected name',()=>{
  assert.deepEqual(unpack(zip(sealed,0),b.evaluation_id),sealed);
  assert.deepEqual(unpack(archive,b.evaluation_id),sealed);
  for(const offset of [0,30,archive.length-14,archive.length-23,archive.length-65]){
    const z=Buffer.from(archive);z[offset]^=1;assert.throws(()=>unpack(z,b.evaluation_id));
  }
  assert.throws(()=>unpack(zip(Buffer.alloc(524289)),b.evaluation_id));
});
test('check run, attempt, digest, expiration and download destination',async()=>{
  for(const list of [[],[artifact,artifact],...[{expired:true},{name:'evaluation-2'},{digest:'invalid'},
    {size_in_bytes:800000},{expires_at:new Date(0).toISOString()},
    {workflow_run:{...artifact.workflow_run,id:10}},{workflow_run:{...artifact.workflow_run,head_sha:'other'}}].map(a=>[{...artifact,...a}])])
    await assert.rejects(download(b,'test-token',sender(list)));
  await assert.rejects(download(b,'test-token',sender([artifact],'example.org')));
});
async function worker(conclusion='success',send=sender(),auth=true) {
  const secret='x'.repeat(40),calls=[];
  let job={binding:b,conclusion,lease:randomUUID()};
  const res=await processReports(new Request('https://unit',{method:'POST',headers:{authorization:'Bearer '+(auth?secret:'bad')}}),
    {enabled:true,secret,token:'test-token',keys:{k1:keys},send,rpc:async(n,args)=>{
      calls.push({n,args});if(n==='reserve_arbiter_report'){const j=job;job=null;return j;}return 'done';
    }});
  return {calls,res};
}
test('worker sends only counts and provenance to SQL, never report details',async()=>{
  const {calls,res}=await worker();assert.equal(res.status,200);
  const settled=calls.filter(x=>x.n==='settle_arbiter_report');assert.equal(settled.length,1);
  assert.deepEqual(settled[0].args.p_result,{passed:12,total:16,raw:75,suite_hash,artifact_id:'29',digest:artifact.digest});
  assert(!JSON.stringify(calls).includes('private-'));
});
test('invalid worker proof and unavailable artifacts cannot award zero',async()=>{
  const denied=await worker('success',sender(),false);assert.equal(denied.res.status,403);assert.equal(denied.calls.length,0);
  for(const conclusion of ['failure','cancelled','success']){
    let hits=0;
    const {calls}=await worker(conclusion,async()=>{hits++;throw Error('sensitive');});
    assert.equal(hits,conclusion==='success'?1:0);
    assert.equal(calls.find(x=>x.n==='settle_arbiter_report').args.p_result,null);
  }
});
test('confirmed expiry is terminal without any grade',async()=>{
  const {calls}=await worker('success',sender([{...artifact,expired:true}]));
  assert.deepEqual(calls.find(c=>c.n==='settle_arbiter_report').args.p_result,{expired:true});
});

test('different assignment, task, language, case count and per-case weights',()=>{
  const other={...b,project_id:'geometry',project_version:'2.3.0',task_id:'area',entrypoint:'area.py'};
  const p=payload(1,2),r=p.report;
  p.binding=other;
  r.assignment={id:other.project_id,name:'Geometry',version:other.project_version};
  r.taskId=other.task_id;
  r.execution.adapter='python-stdin';
  r.suites[0].tests.length=3;
  Object.assign(r.summary,{total:3,passed:1,failed:2});
  Object.assign(r.score,{percentage:33.33,earnedPoints:33.33,finalScore:33.33});
  Object.assign(p.assessment,{raw:33.33,final:30});
  const unweighted=validateResult(p,other);
  assert.equal(unweighted.raw,33.33);
  p.policy={method:'weighted',maximum_score:10,criteria:[7,1,2].map((points,i)=>({points,test_id:'private-'+i}))};
  r.score={method:'weighted',percentage:70,earnedPoints:7,finalScore:7,maximumPoints:10};
  Object.assign(p.assessment,{raw:70,final:63});
  const result=validateResult(p,other);
  assert.equal(result.raw,70);
  assert.notEqual(result.suite_hash,unweighted.suite_hash);
  p.policy.criteria[0].points=5;
  assert.throws(()=>validateResult(p,other));
});
test('zip from another evaluation is rejected',()=>assert.throws(()=>unpack(archive,randomUUID())));
