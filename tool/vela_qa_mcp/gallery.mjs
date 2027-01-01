// Interactive QA capture companion. Never send input to arbitrary windows.
import { pathToFileURL } from 'node:url';
import { createInterface } from 'node:readline';
import { join, resolve } from 'node:path';
import { mkdirSync } from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';
import { DatabaseSync } from 'node:sqlite';
import { snapshot } from './fixtures.mjs';
import { place, preflight } from './live.mjs';
import { qaExe, save } from './evidence.mjs';
import { proxy, manage, capture } from './session.mjs';
import { requireThat } from './metrics.mjs';

const dir=resolve(process.argv[2]);
preflight();
mkdirSync(dir);
for (const child of ['baseline','candidate','profile/Vela/library']) mkdirSync(join(dir,child),{recursive:true});
const profile=join(dir,'profile');
for (const k in process.env) if (/^VELA_/i.test(k)) delete process.env[k];
for (const k of ['USERPROFILE','LOCALAPPDATA','APPDATA','TMP','TEMP']) process.env[k]=profile;
const file=join(profile,'Vela/library/vela.db');
await snapshot(file);
const db=new DatabaseSync(file);
const video=resolve(import.meta.dirname,'runs/lab-media/one.mp4');
try {
  db.exec(`UPDATE library_series SET display_title='Vela Fixture', cover_uri=NULL,external_ids='{}',
      created_at='2026-01-01T00:00:00Z',updated_at='2026-01-01T00:00:00Z';
    UPDATE library_episodes SET title='Episode 1',episode_number=1,duration_ms=30000,updated_at='2026-01-01T00:00:00Z';
    UPDATE media_source_endpoints SET protocol='localDirectory';`);
  db.prepare('UPDATE media_source_endpoints SET base_uri=?').run(pathToFileURL(resolve(video,'..')).href);
  db.exec("INSERT INTO source_item_facts(endpoint_id,provider_item_id,availability) VALUES('p','i','available')");
  db.prepare('UPDATE source_items SET locator=?').run(video);
} finally { db.close(); }
save(join(profile,'Vela/vela_appearance.json'),{homeLayoutMode:'cinemaFocus',reduceMotion:true});
const stdin=createInterface({input:process.stdin});
const rows=[];
const timeout=setTimeout(()=>stdin.close(),540000);
async function take(name) {
  const views=[];
  for(const side of ['baseline','candidate']) {
    const s=await proxy();
    requireThat(s.initialized && !s.library.failed,'invalid_bridge');
    const {width,height,stats}=await capture({outputPath:join(dir,side,name+'.png'),sampleStats:true});
    const {homeLayoutMode,activeTab,seriesDrawerOpen,seriesCount}=s.workspace;
    views.push({width,height,stats,homeLayoutMode,activeTab,seriesDrawerOpen,seriesCount,media:s.mediaVisible});
  }
  rows.push({name,views});
  console.log(name,views[0].activeTab,views[0].seriesDrawerOpen,views[0].seriesCount);
}
try {
  const {pid}=await manage({action:'start',bridge:true,exePath:qaExe});
  await sleep(2400);
  console.log(pid,place(pid));
  console.log((await proxy()).workspace);
  await sleep(500);
  try {await take('cinema');}catch(e){ console.log('initial_capture_failed',e.code); }
  console.log('Ready: cinema library drawer settings player quit');
  for await(const name of stdin) {
    if(name==='quit') break;
    if(!['cinema','library','drawer','settings','player'].includes(name)) continue;
    try {
      if(name==='player') {
        const state=await proxy({action:'open_media',path:video});
        requireThat(!state.error,'open_failed');
        await sleep(1000);
      }
      await take(name);
    } catch(e) {console.log('capture_failed',e.code??'failed');}
  }
} finally {
  clearTimeout(timeout);
  stdin.close();
  const stopped=await manage({action:'stop'});
  save(join(dir,'views.json'),{rows,stopped});
  console.log(stopped);
}
