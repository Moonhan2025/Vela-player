import {isDeepStrictEqual as same} from 'node:util';
import {decodePng} from './checks.mjs';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync, mkdirSync, existsSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { release } from 'node:os';
import { requireThat } from './metrics.mjs';

export const qaRoot = resolve(import.meta.dirname, 'runs/q/apps/vela_desktop/build/windows/x64/runner/Release');
export const qaExe = join(qaRoot, 'vela_desktop.exe');
export const sha = file => createHash('sha256').update(readFileSync(file)).digest('hex');
export const save = (path, obj) => writeFileSync(path, JSON.stringify(obj, null, 2) + '\n', {flag:'wx'});
export const states = ['PASS','FAIL','REVIEW','BLOCKED','NOT_RUN'];

export function environment() {
  const git = (...args) => execFileSync('git',['--no-optional-locks', ...args],
    {cwd:import.meta.dirname, windowsHide:true, encoding:'utf8', stdio:['ignore','pipe','ignore']}).trim();
  const env = {toolVersion:'0.5.0', node:process.version, os:process.platform, release:release(),
    arch:process.arch, head:null, dirty:null, target:null};
  try {
    env.head = git('rev-parse','HEAD');
    env.dirty = Boolean(git('status','--porcelain'));
  } catch { env.gitError = 'git_unavailable'; }
  if (existsSync(qaExe) && existsSync(join(qaRoot,'data/app.so'))) {
    env.target = {exe:'runs/q/.../runner/Release/vela_desktop.exe', sha256:sha(qaExe),
      aot:sha(join(qaRoot,'data/app.so')), build:'isolated-release-bridge-unconfirmed'};
  }
  return env;
}

export function verdict(rows) {
  if (!rows.length || rows.some(r => !states.includes(r.status))) return 'FAIL';
  return ['FAIL','BLOCKED','REVIEW','NOT_RUN','PASS'].find(s => rows.some(r => r.status === s));
}

// Inputs must already be projected onto public fields. Never pass raw MCP content here.
export function archive(dir, { command, environment, metrics, assertions }) {
  requireThat(Array.isArray(assertions) && assertions.length &&
    assertions.every(r => /^[A-Za-z0-9_.-]+$/.test(r.id) && states.includes(r.status)), 'invalid_assertions');
  mkdirSync(dir);
  const status = verdict(assertions);
  const manifest = {command, status, toolVersion:environment.toolVersion,
    created:new Date().toISOString(), files:['environment.json','metrics.json','assertions.json','report.md']};
  for (const [file,data] of Object.entries({environment, metrics, assertions})) save(join(dir,file+'.json'),data);
  const lines = ['# Vela QA · '+command+' · '+status, '', 'Git `'+environment.head+'` · dirty '+environment.dirty,
    '', '| ID | Result | Evidence type | Reason | Evidence |', '|---|---|---|---|---|',
    ...assertions.map(r => '| '+[r.id,r.status,r.kind,r.code,r.ref].map(v => v ?? '').join(' | ')+' |')];
  writeFileSync(join(dir,'report.md'),lines.join('\n')+'\n',{flag:'wx'});
  save(join(dir,'manifest.json'),manifest);
  return {status};
}

// Known 16:9 FFmpeg testsrc2 fixture only. Inspect the six bands in the video
// interior, above the moving graphics and away from window/control chrome.
export function testPicture(bytes) {
  const {width:w,height:h,rgb}=decodePng(bytes);
  if(w<120 || h<68 || w/h<1.55 || w/h>1.9) return false;
  return [4,2,6,1,5,3].every((color,band)=>{
    let hits=0;
    for(let y=30;y<=48;y+=3) for(let dx=-3;dx<=3;dx++) {
      const x=(band+0.5)/6+dx/100;
      const offset=3*(Math.floor(h*y/100)*w+Math.floor(w*x));
      if([4,2,1].every((mask,i)=>color&mask ? rgb[offset+i]>=160 : rgb[offset+i]<=95)) hits++;
    }
    return hits>=35; // 35 of 49 in each band
  });
}

export const captureFiles=['home.png','home-repeat.png','player.png','mpv.log','frames.json','result.json'];
function receipt(dir,r) {
  const files=Object.fromEntries(captureFiles.map(f=>[f,sha(join(dir,f))]));
  return {version:1,runId:r.runId,sha256:r.sha256,aot:r.aot,media:r.media,actions:r.actions,files};
}
export function sealCapture(dir,result) {
  save(join(dir,'capture.json'),receipt(dir,result));
}

function checkSequence(actions,frames,generation) {
  const expected=['home','home-repeat','open_media','player','poll_telemetry','play_pause','seek_ms',
    'toggle_fullscreen','toggle_fullscreen','play_pause',...Array(9).fill('open_media'),'close_media'];
  requireThat(Array.isArray(actions) && actions.length===expected.length,'action_count');
  let last=-1,opened=0;
  for(const [i,{action,frame,media}] of actions.entries()){
    const state=frames[frame]?.state;
    requireThat(expected[i]===action && Number.isSafeInteger(frame) && state &&
      (i===1 || action==='player' ? frame>=last : frame>last),'action_sequence');
    if(action==='open_media'){
      requireThat(media===opened%3 && state.mediaVisible===true &&
        state.playback.generation===generation+opened,'wrong_open');
      opened++;
    }
    if(i<=1) requireThat(state.mediaVisible===false,'wrong_home');
    if(action==='close_media') {
      const before=frames[frame-1]?.state;
      requireThat(frame<frames.length-1 && before?.mediaVisible===true &&
        before.playback.generation===generation+9 && frames.slice(frame).every(({state:s})=>
          s.mediaVisible===false && s.route==='home' && s.playback.generation===generation+10 &&
          s.playback.status==='idle' && s.playback.positionMs===0 && s.playback.durationMs===0),'wrong_close');
    }
    last=frame;
  }
}

// A local integrity receipt detects mix-ups, not a malicious writer replacing
// both the evidence and its receipt. Never issue retroactive receipts.
export function inspectCapture(dir,target,media) {
  const read=file=>readFileSync(join(dir,file));
  const r=JSON.parse(read('result.json')), frames=JSON.parse(read('frames.json'));
  const bound=existsSync(join(dir,'capture.json'));
  requireThat(target && r.sha256===target.sha256 && r.bridge===true && r.stopped===true &&
    (!bound && r.aot===undefined && r.media===undefined ||
      r.aot===target.aot && media.length===3 && same(r.media,media)), 'wrong_recording');
  if(bound){
    requireThat(/^accept-[a-f0-9-]{36}$/.test(r.runId) &&
      same(JSON.parse(read('capture.json')),receipt(dir,r)), 'capture_mismatch');
    checkSequence(r.actions,frames,r.generation);
    requireThat(read('mpv.log').length>0,'empty_log');
  } else requireThat(!r.runId,'missing_receipt');
  const home=decodePng(read('home.png')), picture=read('player.png');
  const {width,height}=decodePng(picture);
  const ref=r.rows.find(row=>row.id==='picture');
  requireThat(home.width===r.home?.width && home.height===r.home.height && home.rgb.some(x=>x>80) &&
    width===ref?.width && height===ref.height && width===home.width && height===home.height &&
    !picture.equals(read('home.png')) && testPicture(picture),'bad_capture');
  const [a,b]=r.positions;
  const eligible=f=>f.state.mediaVisible===true && f.state.playback?.status==='playing' &&
    f.state.playback.generation===r.generation && (f.state.mpv?.vo==='gpu-next' || (!bound && f.state.mpv?.vo===undefined)) &&
    Math.abs(f.state.playback.durationMs-30000)<200;
  const from=bound?r.actions[2].frame:0, to=bound?r.actions[3].frame:frames.length-1;
  const playing=frames.slice(from,to+1).filter(eligible);
  requireThat(r.vo==='gpu-next' && r.visible===true && r.capture===true && b>=a+300 &&
    playing.some((f,i)=>f.state.playback.positionMs===a &&
      playing.slice(i+1).some(g=>g.state.playback.positionMs===b)) &&
    (!bound || (eligible(frames[to]) && frames[to].state.playback.positionMs===b)),'no_progress');
  return {result:r,frames,binding:bound?'verified':'legacy'};
}
