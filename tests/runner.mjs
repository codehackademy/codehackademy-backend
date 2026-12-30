import test from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID,createHmac,createHash} from 'node:crypto';
import {handleRunner,reportKey} from '../supabase/functions/_shared/runner.ts';

const runner='codehackademy/arbiter-runner-10',sha='a'.repeat(40);
const body={runner,runner_id:'12',attempt:'1',run_id:'42',engine_sha:'b'.repeat(40),workflow_sha:sha,
  submission_id:randomUUID(),evaluation_id:randomUUID()};
const policy={owner_id:'19',actor_id:'11',engine_sha:body.engine_sha,key_id:'rotation1',
  image:'node:22-bookworm-slim@sha256:'+'a'.repeat(64),key_fingerprint:'c'.repeat(64),
  runners:{[runner]:{id:'12',workflow_id:'6',sha}}};
const now=Math.floor(Date.now()/1000),path='.github/workflows/evaluate.yml';
const claims={iss:'https://token.actions.githubusercontent.com',aud:'codehackademy-arbiter',
  event_name:'repository_dispatch',repository:runner,repository_id:'12',repository_owner:'codehackademy',
  repository_owner_id:'19',repository_visibility:'public',ref:'refs/heads/main',sha,
  workflow_ref:runner+'/'+path+'@refs/heads/main',workflow_sha:sha,run_id:'42',run_attempt:'1',
  actor_id:'11',runner_environment:'github-hosted',jti:randomUUID(),sub:'repo:'+runner+':ref:refs/heads/main',iat:now,exp:now+300};
const root='d'.repeat(64),webhook='z'.repeat(32);
function service(overrides={}) {
  const calls=[];
  return {enabled:true,policy,root,webhook,calls,verify:async()=>claims,
    async rpc(name,args){calls.push({name,args});return name==='claim_arbiter_run'?body:{ok:true};},...overrides};
}
const post=(s,route='claim',data=body,key='signed')=>handleRunner(new Request('https://unit/'+route,
  {method:'POST',headers:{authorization:'Bearer '+key},body:JSON.stringify(data)}),s);
test('claim and start use different proofs and store hashes only',async()=>{
  const s=service(),res=await post(s);
  assert.equal(res.status,200);
  assert.equal(res.headers.get('cache-control'),'no-store');
  const {binding,start_token,report_key}=await res.json();
  assert.deepEqual(binding,body);
  assert.equal(report_key,reportKey(root,{...body,key_id:policy.key_id}));
  assert.notEqual(report_key,reportKey(root,{...body,key_id:policy.key_id,attempt:'2'}));
  assert.equal((await post(s,'start',body,start_token)).status,200);
  assert.deepEqual(s.calls.map(x=>x.name),['claim_arbiter_run','start_arbiter_run']);
  for(const c of s.calls) assert.equal(c.args.p_start_hash,createHash('sha256').update(start_token).digest('hex'));
  for(const v of [start_token,report_key,claims.jti,root]) assert(!JSON.stringify(s.calls).includes(v));
});
test('reject unverified, stale or mismatched identities before database access',async()=>{
  for(const patch of [...Object.keys(claims).map(k=>({[k]:undefined})),{iat:now-301},{exp:now-1},
    {runner_environment:'self-hosted'},{run_attempt:'2'},{actor_id:'3'},{sha:body.engine_sha}]) {
    const s=service({verify:async()=>({...claims,...patch})});
    assert.equal((await post(s)).status,403);
    assert.equal(s.calls.length,0);
  }
  assert.equal((await post(service({verify:async()=>{throw Error();}}))).status,403);
});
test('closed rollout, malformed payloads and invalid authority',async()=>{
  assert.equal((await post(service({enabled:false}))).status,503);
  assert.equal((await post(service({root:''}))).status,503);
  assert.equal((await post(service(),'start')).status,403);
  for(const [patch,expected] of [[{extra:1},400],[{runner:runner+'0'},400],[{engine_sha:sha},403],
    [{run_id:'43'},403],[{task:'a'.repeat(5000)},413]]) {
    assert.equal((await post(service(),'claim',{...body,...patch})).status,expected);
  }
});
const event={action:'completed',repository:{full_name:runner,private:false,id:12,owner:{id:19}},
  workflow_run:{id:42,workflow_id:6,path,event:'repository_dispatch',head_branch:'main',head_sha:sha,
    status:'completed',conclusion:'success',run_attempt:1,actor:{id:11}}};
function send(s,data=event,headers={}) {
  const raw=JSON.stringify(data,null,2);
  return handleRunner(new Request('https://unit/completion',{method:'POST',body:raw,headers:{
    'x-github-event':'workflow_run','x-github-delivery':randomUUID(),
    'x-hub-signature-256':'sha256='+createHmac('sha256',webhook).update(raw).digest('hex'),...headers}}),s);
}
test('completion forwards a minimal receipt even when claims disabled',async()=>{
  const s=service({enabled:false});
  assert.equal((await send(s)).status,202);
  assert.equal(s.calls[0].name,'receive_arbiter_completion');
  assert.deepEqual(s.calls[0].args.p_identity,{runner,runner_id:'12',workflow_id:'6',run_id:'42',attempt:'1',workflow_sha:sha});
  assert.equal((await send(s,{...event,action:'requested'})).status,204);
  assert.equal(s.calls.length,1);
});
test('reject forged signature and unrelated or malformed deliveries',async()=>{
  const s=service();
  for(const h of [{'x-hub-signature-256':'sha256='+'0'.repeat(64)},{'x-github-delivery':'bad'},{'x-github-event':'push'}])
    assert((await send(s,event,h)).status>=400);
  for(const p of [{event:'push'},{workflow_id:7},{head_branch:'fork'},{path:'x'},{id:1.25},{conclusion:'unknown'}])
    assert((await send(s,{...event,workflow_run:{...event.workflow_run,...p}})).status>=400);
  assert.equal(s.calls.length,0);
});
test('internal failures are redacted',async()=>{
  const s=service({rpc:async()=>{throw Error('private details');}});
  const r=await post(s);
  assert.equal(r.status,503);
  assert(!(await r.text()).includes('private details'));
});
