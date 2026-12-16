import test from 'node:test';
import assert from 'node:assert/strict';
import {execFile,spawnSync} from 'node:child_process';
import {promisify} from 'node:util';
import {join} from 'node:path';
import {mkdtempSync,mkdirSync,readFileSync,writeFileSync,rmSync,copyFileSync} from 'node:fs';
import {DatabaseSync} from 'node:sqlite';
import {snapshot,png} from './fixtures.mjs';
import {compare} from './metrics.mjs';
import {scenario} from './scenario.mjs';

const dir=mkdtempSync(join(import.meta.dirname,'.workflow-'));
test.after(()=>rmSync(dir,{recursive:true,force:true}));
const path=f=>join(dir,f);
const row=(name,status='PASS')=>({version:1,command:name,workload:'a'.repeat(64),status,ms:5,calls:1,counts:{test:1}});
function run(ledger,...args){
  const r=spawnSync(process.execPath,['dev.mjs',...args,'--ledger',path(ledger),'--label','same'],
    {cwd:import.meta.dirname,windowsHide:true,encoding:'utf8',timeout:15000});
  assert.equal(r.status,0,r.stdout+r.stderr);
}
test('DT07 same label cannot merge two databases or two sets of images',async()=>{
  const db=path('small.db'),other=path('large.db');
  await snapshot(db);copyFileSync(db,other);
  const conn=new DatabaseSync(other);
  conn.exec("INSERT INTO library_episodes(series_id,episode_key,title,position_ms,duration_ms,completed,updated_at) VALUES ('s','2','different',0,10,0,'0'); INSERT INTO source_items(endpoint_id,provider_item_id,kind,series_id,episode_key) VALUES ('p','j','localFile','s','2')");
  conn.close();
  run('a.jsonl','library',db);run('b.jsonl','library',other);
  for(let i=0;i<2;i++) {
    const p=path('images'+i);
    mkdirSync(p);
    writeFileSync(join(p,'a.png'),png([[[1,2,i]]]));
    run(i?'b.jsonl':'a.jsonl','visual',p,p);
  }
  const groups=compare(path('a.jsonl'),path('b.jsonl')).groups;
  assert.equal(groups.length,4);
  assert.ok(groups.every(g=>!g.comparable && g.deltaMs===null));
  run('c.jsonl','library',db);run('c.jsonl','visual',path('images0'),path('images0'));
  assert.equal(compare(path('a.jsonl'),path('c.jsonl')).status,'PASS');
});
test('DT07 legacy label-only and mixed outcomes never imply savings',()=>{
  for(const name of ['library','visual','trace']){
    const r=row(name);
    const entries=name==='trace'?[r,row(name,'FAIL')]:[r];
    writeFileSync(path('legacy.jsonl'),entries.map(o=>JSON.stringify(o)+'\n').join(''));
    const result=compare(path('legacy.jsonl'),path('legacy.jsonl'));
    assert.equal(result.groups[0].comparable,false);
    assert.equal(result.groups[0].deltaMs,null);
  }
});
test('DT07 12 concurrent CLI appends from an absent ledger',async()=>{
  const file=path('concurrent.jsonl');
  await Promise.all(Array.from({length:12},()=>promisify(execFile)(process.execPath,
    ['dev.mjs','trace','frames.json','--ledger',file],{cwd:import.meta.dirname,windowsHide:true,timeout:20000})));
  assert.equal(compare(file,file).groups[0].after.passed,12);
});
const frames=[{atMs:0,state:{route:'home'}}];
test('DT09 reject late malformed replay and NAS before assertions, SDK or HTTP',async()=>{
  for(const [kind,step] of [['nas',{fault:'none',expect:207}],['replay',{frame:0,field:'route',equals:'home'}]]){
    const calls=[];
    const r=await scenario({kind,steps:[step,{},step]},kind==='nas'?undefined:frames,k=>calls.push(k));
    assert.equal(r.status,'FAIL');assert.equal(r.code,'invalid_step');assert.equal(r.failedIndex,1);
    assert.deepEqual(r.steps,[]);assert.equal(r.skipped,3);assert.equal(r.phase,'validation');
    assert.deepEqual(calls.filter(x=>x!=='frame'),[]);
  }
});
test('DT09 failing assertion preserves prefix and index',async()=>{
  const s={frame:0,field:'route',equals:'home'};
  const r=await scenario({kind:'replay',steps:[s,{...s,equals:'player'},s]},frames,()=>{});
  assert.equal(r.failedIndex,1);assert.deepEqual(r.steps.map(x=>x.ok),[true,false]);assert.equal(r.skipped,1);
});
for(const code of ['timeout','disconnect','abort'])test('DT09 '+code+' keeps evidence and frees real NAS',async()=>{
  const request=globalThis.fetch;
  let url,calls=0;
  try {
    globalThis.fetch=async (resource,opts)=>{
      url=resource;
      if(++calls===1) return request(resource,opts);
      if(code==='timeout')await new Promise((_,reject)=>opts.signal.addEventListener('abort',()=>reject(opts.signal.reason)));
      if(code==='abort')throw new DOMException('private','AbortError');
      throw new TypeError('private');
    };
    const r=await scenario({kind:'nas',steps:Array(3).fill({fault:'none',expect:207})},undefined,()=>{});
    assert.equal(r.status,'FAIL');assert.equal(r.code,code);assert.equal(r.failedIndex,1);
    assert.equal(r.steps.length,1);assert.equal(r.steps[0].ok,true);assert.equal(r.skipped,1);
    assert.equal(r.stopped,true);assert.doesNotMatch(JSON.stringify(r),/private/);
    await assert.rejects(request(url,{signal:AbortSignal.timeout(1000)}),TypeError);
  } finally {globalThis.fetch=request;}
});
