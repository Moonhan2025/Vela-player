import { join } from 'node:path';
import { mkdirSync,readFileSync,existsSync } from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';
import { preflight } from './live.mjs';
import { save,qaExe } from './evidence.mjs';
import { manage,proxy } from './session.mjs';
import { requireThat } from './metrics.mjs';

import {randomUUID} from 'node:crypto';
import {qualityRoot as base,trialInputs,trialManifest} from './quality_fixture.mjs';

const trial=process.argv[2];
requireThat(/^trial-\d+$/.test(trial),'trial_name');
const inputs=await trialInputs();
const dir=join(base,trial);
const runtime=join(base,'suite');
preflight();
mkdirSync(dir);
mkdirSync(join(dir,'Vela'));
for(const k in process.env) if(/^VELA_/i.test(k)) delete process.env[k];
for(const k of ['USERPROFILE','LOCALAPPDATA','APPDATA','TMP','TEMP','CUDA_CACHE_PATH']) process.env[k]=dir;
save(join(dir,'Vela/vela_enhancement.json'),{schemaVersion:3,enabled:true,preset:'s0Passthrough',
  byorRoot:runtime,runtimeSource:'byor'});
const rows=[];
const log=join(dir,'mpv.log');
const stats=join(dir,'Vela/vela_aji_stats.log');
const report={status:'REVIEW',rows,sha256:inputs.exe,fixture:inputs.fixture,
  trial,runId:randomUUID()};
try {
  const owned=await manage({action:'start',bridge:true,exePath:qaExe,mpvLogFile:log});
  requireThat(owned.running && owned.exePath===qaExe && Number.isSafeInteger(owned.pid) &&
    owned.pid>0,'not_started');
  report.pid=owned.pid;
  const ready=await proxy({action:'wait_until',field:'initialized',equals:true,timeoutMs:15000});
  requireThat(ready.initialized,'not_initialized');
  const open=await proxy({action:'open_media',path:join(base,'test.mp4')});
  requireThat(!open.error,'open_failed');
  await sleep(1800);
  for(const slot of [2,3,1,0]) {
    const command=await proxy({action:'set_quality_slot',slot});
    const row={requested:slot,error:command.error,samples:[]};
    rows.push(row);
    if(command.error) continue;
    for(let i=0;i<24;i++) {
      await sleep(1000);
      const s=await proxy({action:'poll_telemetry'});
      if(!s.playback) { row.error=s.error;break; }
      row.samples.push({slot:s.quality.slot,failed:s.quality.filterFailed,
        pos:s.playback.positionMs,rate:s.mpv.fps,drops:s.mpv.frameDropCount,
        hwdec:s.mpv.hwdec,vo:s.mpv.vo,decoderDrops:s.mpv.decoderFrameDropCount,
        statsBytes:existsSync(stats)?readFileSync(stats).length:0});
      if(s.quality.filterFailed || s.playback.status==='completed' || (i>=4 &&
        s.playback.positionMs>row.samples[0].pos+1000)) break;
    }
    if(row.samples.some(s=>s.failed)) break;
  }
} finally {
  report.stopped=await manage({action:'stop'});
  if(report.stopped.running || rows.length!==4 || !existsSync(log) || rows.some(r=>
    r.error || r.samples.some(s=>s.failed) || !r.samples.length ||
    r.samples.at(-1).slot!==r.requested || !(r.samples.at(-1).pos>r.samples[0].pos+1000)
  )) report.status='FAIL';
  process.exitCode=report.status==='FAIL'?1:2;
  save(join(dir,'samples.json'),report);
  if(report.status!=='FAIL')save(join(dir,'manifest.json'),trialManifest(dir,inputs,report));
  console.log(rows.map(r=>[r.requested,r.error,r.samples.at(-1)]),report.stopped);
}
