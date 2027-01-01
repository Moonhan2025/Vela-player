import {mkdirSync} from 'node:fs';
import {join} from 'node:path';
import {setTimeout as sleep} from 'node:timers/promises';
import {mockNas} from './mock_nas.mjs';
import {preflight} from './live.mjs';
import {manage,proxy} from './session.mjs';
import {requireThat} from './metrics.mjs';
import {qaExe,save,sha} from './evidence.mjs';

const root=join(import.meta.dirname,'runs','sidecar-'+Date.now());
mkdirSync(root);
const media=join(import.meta.dirname,'runs/lab-v2/one.mp4');
const result={status:'FAIL',exe:sha(qaExe),media:sha(media),cases:[]};
const names=['USERPROFILE','LOCALAPPDATA','APPDATA','TEMP','TMP'];
async function trial(healthy){
  preflight();
  const dir=join(root,healthy?'healthy':'offline');
  mkdirSync(dir);
  for(const k of names) process.env[k]=dir;
  const facts={healthy,healthCalls:0,otherCalls:0,samples:[]};
  result.cases.push(facts);
  function route(req,res,url){
    const health=url.pathname==='/qa/api/v2/favorite/list';
    if(health)facts.healthCalls++;
    else facts.otherCalls++;
    res.writeHead(healthy?200:503,{'content-type':'application/json'});
    res.end(health?'{"favorites":[]}':'{"success":true,"animes":[],"matches":[],"count":0}');
  }
  const nas=o=>mockNas({action:o},route);
  const {port}=await nas('start');
  try{
    const owned=await manage({action:'start',isolated:true,bridge:true,exePath:qaExe},port);
    requireThat(owned.running && owned.exePath===qaExe,'wrong_target');
    facts.pid=owned.pid;
    const home=await proxy({action:'wait_until',field:'initialized',equals:true,timeoutMs:15000});
    requireThat(home.initialized,'no_bridge');
    const start=await proxy({action:'open_media',path:media});
    requireThat(!start.error,'open_failed');
    for(let i=0;i<24;i++){
      await sleep(500);
      const s=await proxy();
      requireThat(s.playback && s.danmaku && typeof s.danmaku.sidecarError==='boolean','incomplete');
      facts.samples.push([s.playback.positionMs,s.danmaku.sidecarError]);
    }
    facts.observed=facts.samples.some(([,bad])=>bad);
    facts.matched=facts.healthCalls>0 && facts.observed===!healthy &&
      facts.samples.at(-1)[0]>facts.samples[0][0]+5000;
  }finally{
    try{facts.stopped=!(await manage({action:'stop'})).running;}
    finally{facts.released=!(await nas('stop')).running;}
  }
}
try{
  await trial(false);
  await trial(true);
  if(result.cases.every(c=>c.matched && c.stopped && c.released))result.status='PASS';
}finally{
  save(join(root,'result.json'),result);
  console.log(root.split('runs').at(-1),result.status,result.cases.map(({samples,...r})=>r));
}
if(result.status!=='PASS')process.exitCode=1;
