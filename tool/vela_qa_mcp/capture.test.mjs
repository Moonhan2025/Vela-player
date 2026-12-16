import test from 'node:test';
import assert from 'node:assert/strict';
import {join} from 'node:path';
import {mkdtempSync,writeFileSync,rmSync,readFileSync,unlinkSync,existsSync,mkdirSync} from 'node:fs';
import {png} from './fixtures.mjs';
import * as evidence from './evidence.mjs';
import {switchProof,trace} from './trace.mjs';

const dir=mkdtempSync(join(import.meta.dirname,'.capture-'));
test.after(()=>rmSync(dir,{recursive:true,force:true}));
const path=name=>join(dir,name);
const colors=[[255,0,0],[0,255,0],[255,255,0],[0,0,255],[255,0,255],[0,255,255]];
const image=fn=>png(Array.from({length:72},()=>Array.from({length:120},(_,x)=>fn(Math.floor(x/20)))));
const home=image(i=>i?[22,21,20]:[128,128,128]), video=image(i=>colors[i]);
const blank=image(()=>[0,0,0]), wrong=image(i=>colors[5-i]);
const target={sha256:'a'.repeat(64),aot:'b'.repeat(64)};
const media=['c','d','e'].map(c=>c.repeat(64));
const runId='accept-00000000-0000-4000-8000-000000000001';
const playing=(generation,positionMs)=>({mediaVisible:true,route:'player',mpv:{vo:'gpu-next'},
  playback:{generation,status:'playing',durationMs:30000+(generation-1)%3*2000,positionMs}});
const idle=generation=>({mediaVisible:false,route:'home',playback:{generation,status:'idle',positionMs:0,durationMs:0}});
const timeline=()=>[idle(0),...Array.from({length:10},(_,i)=>[playing(i+1,100),playing(i+1,700)]).flat(),
  idle(11),idle(11)].map((state,atMs)=>({state,atMs}));
function recording(){
  const frames=timeline(),actions=[];
  const add=(action,frame,extra)=>actions.push({action,frame,...extra});
  add('home',0);add('home-repeat',0);add('open_media',1,{media:0});add('player',2);
  for(const a of ['poll_telemetry','play_pause','seek_ms','toggle_fullscreen','toggle_fullscreen','play_pause']){
    frames.splice(3,0,{state:playing(1,900)});
    add(a,actions.length-1);
  }
  frames.forEach((f,i)=>f.atMs=i);
  for(let i=1;i<=9;i++)add('open_media',7+i*2,{media:i%3});
  add('close_media',27);
  const result={runId,actions,...target,media,generation:1,positions:[100,700],bridge:true,stopped:true,
    capture:true,visible:true,vo:'gpu-next',home:{width:120,height:72},rows:[{id:'picture',width:120,height:72}]};
  for(const [name,data] of Object.entries({'frames.json':JSON.stringify(frames),'result.json':JSON.stringify(result),
    'mpv.log':'dummy log','home.png':home,'home-repeat.png':home,'player.png':video}))writeFileSync(path(name),data);
  return {frames,result};
}
test('DT02 only testsrc2 interior bars, not bright pixels or home',()=>{
  assert.equal(evidence.testPicture(video),true);
  for(const data of [home,wrong,blank,image(()=>[255,255,255])])assert.equal(evidence.testPicture(data),false);
});
test('DT02 legacy never upgrades, binding covers every artifact and EXE/AOT/media',()=>{
  const {frames,result}=recording();
  const check=()=>evidence.inspectCapture(dir,target,media);
  assert.throws(check,/missing_receipt/);
  writeFileSync(path('result.json'),JSON.stringify({...result,runId:undefined,actions:undefined}));
  assert.equal(check().binding,'legacy');
  writeFileSync(path('result.json'),JSON.stringify(result));
  evidence.sealCapture(dir,result);
  assert.equal(check().binding,'verified');
  for(const args of [[{...target,aot:target.sha256},media],[target,media.slice().reverse()]]){
    assert.throws(()=>evidence.inspectCapture(dir,...args));
  }
  for(const [file,bad] of [['player.png',home],['player.png',blank],['player.png',wrong],['mpv.log','different'],
    ['home-repeat.png',video],['frames.json',JSON.stringify(frames.reverse())],
    ['result.json',JSON.stringify({...result,actions:result.actions.reverse()})]]){
    const data=readFileSync(path(file));
    writeFileSync(path(file),bad);assert.throws(check);writeFileSync(path(file),data);
  }
  unlinkSync(path('player.png'));assert.throws(check);
});
test('DT04 close edge advances, settles idle and cannot resurrect the old generation',()=>{
  assert.equal(switchProof(timeline(),1).status,'PASS');
  for(const change of [a=>a.slice(-2).forEach(f=>f.state.playback.generation=10),
    a=>a.at(-1).state.playback.status='playing',a=>a.at(-1).state.playback.positionMs=100,
    a=>a.at(-2).state.mediaVisible=true,a=>a.at(-1).state.playback.generation=12,
    a=>a.at(-1).state.route='player']){
    const a=timeline();change(a);assert.equal(switchProof(a,1).status,'FAIL');
  }
});
test('DT04 distinguish restart, regression, idle, pause/seek/loop and counter reset',()=>{
  const inspect=a=>trace(a.map((state,atMs)=>({state,atMs})),()=>{});
  const old=playing(3,400), next=playing(2,50);
  assert.equal(inspect([old,next]).status,'FAIL');
  assert.equal(inspect([old,{mediaVisible:true},next]).status,'FAIL');
  assert.equal(inspect([idle(0),idle(0)]).status,'REVIEW');
  assert.equal(inspect([old,idle(3)]).status,'FAIL');
  assert.equal(inspect([old,playing(3,0)]).status,'PASS');
  const paused=playing(3,50);paused.playback.status='paused';
  assert.equal(inspect([old,paused,playing(3,0)]).status,'PASS');
  old.mpv.frameDropCount=5;
  const reset=playing(3,100);reset.mpv.frameDropCount=0;
  assert.equal(inspect([old,reset]).status,'REVIEW');
  const t=trace([{atMs:1,state:old},{atMs:2,state:next,restart:true}],()=>{});
  assert.equal(t.status,'REVIEW');assert.deepEqual(t.anomalies,[]);
});

// Synthetic B02 workers use exactly the same sealed report and PNG contract.
import * as bench from './bench_score.mjs';
let sequence=0;
function batch(){
  const runId='bench-'+String(++sequence).padStart(17,'0');
  const truth={exe:target.sha256,aot:target.aot,media:media[0],runId};
  const folder=path(runId);
  mkdirSync(folder);
  evidence.save(join(folder,'manifest.json'),{truth,rounds:1,tasks:['B02']});
  const rows=[];
  function sample(arm,bytes=video){
    const key='B02-1-'+arm, output=join(folder,key);
    mkdirSync(output);
    const report={status:'PASS',sha256:target.sha256,vo:'gpu-next',generation:1,
      visible:true,positions:[100,700],capture:true,stopped:true};
    const image=join(output,'player.png'), seal=join(output,'capture.json');
    writeFileSync(image,bytes);
    const digest=evidence.sha(image);
    evidence.save(output+'.json',{report,arm});
    bench.sealB02(output,arm,digest);
    const verdict=()=>bench.score('B02',report,truth,output);
    rows.push({task:'B02',round:1,arm,evidence:key+'.json',status:'PASS',binding:evidence.sha(seal)});
    return {output,report,verdict,image,seal};
  }
  return {folder,truth,sample,rows,paired:()=>bench.pairedB02(folder,rows,truth,1)};
}
test('DT02 B02 never accepts an unbound historical color bar',()=>{
  const report={status:'PASS',sha256:target.sha256,vo:'gpu-next',generation:1,
    visible:true,positions:[100,700],capture:true,stopped:true};
  writeFileSync(path('player.png'),video);
  assert.equal(bench.score('B02',report,{exe:target.sha256},dir).status,'FAIL');
});
test('DT02 B02 common scorer rejects a bright home even with a receipt',()=>{
  const b=batch();
  assert.equal(b.sample('A',home).verdict().status,'FAIL');
  assert.equal(b.sample('B').verdict().status,'PASS');
});
test('DT02 B02 separately sealed equal bytes are legal, a different valid bar is not',()=>{
  const b=batch(), a=b.sample('A'), other=b.sample('B');
  assert.equal(evidence.sha(a.image),evidence.sha(other.image));
  assert.equal(b.paired(),true);
  const changed=image(i=>colors[i].map(v=>v?245:0));
  assert.equal(evidence.testPicture(changed),true);
  writeFileSync(other.image,changed);
  assert.equal(other.verdict().status,'FAIL');
  assert.equal(b.paired(),false);
});
for(const fault of ['missing','round','arm','run','argument','report','manifest','pair'])test('DT02 B02 rejects '+fault,()=>{
  const b=batch(), a=b.sample('A'), other=b.sample('B');
  const receipt=JSON.parse(readFileSync(a.seal));
  if(fault==='missing')unlinkSync(a.seal);
  if(fault==='round')writeFileSync(a.seal,JSON.stringify({...receipt,round:2}));
  if(fault==='arm')writeFileSync(a.seal,readFileSync(other.seal));
  if(fault==='run')writeFileSync(a.seal,readFileSync(batch().sample('A').seal));
  if(fault==='argument')a.report.positions[1]++;
  if(fault==='report')writeFileSync(a.output+'.json',JSON.stringify({report:a.report,arm:'B'}));
  if(fault==='manifest')unlinkSync(join(b.folder,'manifest.json'));
  if(fault==='pair')b.rows[1]=b.rows[0];
  if(fault!=='pair')assert.equal(a.verdict().status,'FAIL');
  if(fault!=='argument')assert.equal(b.paired(),false);
});
test('DT04 sealed but inconsistent close and media action cannot pass',()=>{
  for(const change of [
    ({frames})=>frames.at(-1).state.playback.positionMs=undefined,
    ({frames})=>frames.at(-2).state.playback.status='paused',
    ({result})=>result.actions.at(-2).media=2,
    ({result})=>result.actions.at(-1).frame--
  ]){
    const rec=recording();
    change(rec);
    writeFileSync(path('result.json'),JSON.stringify(rec.result));
    writeFileSync(path('frames.json'),JSON.stringify(rec.frames));
    if(existsSync(path('capture.json')))unlinkSync(path('capture.json'));
    evidence.sealCapture(dir,rec.result);
    assert.throws(()=>evidence.inspectCapture(dir,target,media));
  }
});
