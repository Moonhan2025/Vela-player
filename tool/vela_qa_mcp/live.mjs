import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, realpathSync, readFileSync } from 'node:fs';
import { join, resolve, dirname, basename } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { qaExe, qaRoot, sha, save, sealCapture, testPicture } from './evidence.mjs';
import { withServer } from './scenario.mjs';
import { DevError, requireThat } from './metrics.mjs';
import { replay, trace } from './trace.mjs';
import { parseLog } from './checks.mjs';

const shell = script => execFileSync('pwsh',['-NoProfile','-NonInteractive','-Command',script],
  {encoding:'utf8',windowsHide:true,timeout:8000,stdio:['ignore','pipe','ignore']}).trim();
const errorCode = e => e instanceof DevError ? e.message : e.code || 'operation_failed';
export function place(pid) {
  return JSON.parse(execFileSync('pwsh',['-NoProfile','-NonInteractive','-File',
    join(import.meta.dirname,'place.ps1'),'-OwnedPid',String(pid)],
    {encoding:'utf8',windowsHide:true,timeout:10000,stdio:['ignore','pipe','ignore']}));
}
export function preflight() {
  const receipt = JSON.parse(readFileSync(join(import.meta.dirname,'runs/eval/build.json'),'utf8'));
  requireThat(realpathSync(qaExe) === qaExe && receipt.define === 'VELA_TEST_BRIDGE=true' &&
    receipt.target.sha256 === sha(qaExe) && receipt.target.aot === sha(join(qaRoot,'data/app.so')),
    'qa_hash_mismatch');
  requireThat(!shell("Get-Process -Name vela_desktop -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id; exit 0"),
    'player_busy');
  return receipt;
}

// Only the benchmark harness can request the short path. It performs preflight outside timing.
export function smoke(exe,media,dir,countCall=()=>{},captured) {
  return execute(exe,[resolve(media)],resolve(dir),countCall,false,captured);
}
export async function live(mediaDir,dir,countCall=()=>{}) {
  preflight();
  return execute(qaExe,['one','two','three'].map(n=>resolve(mediaDir,n+'.mp4')),resolve(dir),countCall,true);
}

async function execute(exe,media,dir,countCall,full,captured) {
  requireThat(resolve(exe) === qaExe && realpathSync(exe) === qaExe,'wrong_build');
  requireThat(media.every(f=>existsSync(f)), 'missing_media');
  mkdirSync(dir);
  const frames = [], rows = [], t0=performance.now();
  const result = {status:'FAIL',sha256:sha(exe),positions:[],capture:false,stopped:false};
  if(full) {
    result.runId=basename(dirname(dir));
    result.actions=[];
    result.aot=sha(join(qaRoot,'data/app.so'));
    result.media=media.map(sha);
  }
  const log = join(dir,'mpv.log');
  const mark = (id,ok,detail={}) => {
    rows.push({id,status:ok?'PASS':'FAIL',...detail});
    requireThat(ok,id);
  };
  const record = state => {
    if (full && state?.playback) {
      const atMs = Math.max(Math.floor(performance.now()-t0), (frames.at(-1)?.atMs ?? -1)+1);
      const {values} = replay([{atMs,state}],()=>{})[0];
      const safe = {};
      for (const [path,value] of Object.entries(values)) {
        const [k,v] = path.split('.');
        if (v) (safe[k] ??= {})[v]=value;
        else safe[k]=value;
      }
      frames.push({atMs,state:safe});
    }
    return state;
  };
  try {
    await withServer(countCall,async (client, call)=>{
      const session = (a,opts)=>call('vela_session',a,opts);
      const act = async (action,opts)=>{
        const before=frames.length;
        const state=record(await call('vela_action',action,opts));
        if(full) {
          requireThat(frames.length===before+1,'missing_action_frame');
          result.actions.push({action,frame:before,...(action==='open_media'?{media:media.indexOf(opts.path)}:{})});
        }
        return state;
      };
      const until = async (predicate,code) => {
        const end=performance.now()+15000;
        do {
          const state = await client.callTool({name:'vela_state',arguments:{}},undefined,{timeout:5000});
          countCall('vela_state');
          if (!state.isError && predicate(record(state.structuredContent))) return state.structuredContent;
          if (state.isError && !(await session('status')).running) throw new DevError('qa_exited');
          await delay(150);
        } while(performance.now()<end);
        throw new DevError(code);
      };
      const capture = async name=>{
        const shot=await call('vela_capture',undefined,{outputPath:join(dir,name+'.png'),sampleStats:true});
        if(full) result.actions.push({action:name,frame:frames.length-1});
        return {width:shot.width,height:shot.height,stats:shot.stats};
      };
      const playing = s=>s.mediaVisible && s.playback.status==='playing' && s.mpv.vo==='gpu-next';
      try {
        const owned = await session('start',{isolated:true,bridge:true,exePath:exe,...(full?{mpvLogFile:log}:{})});
        mark('owned',owned.running && owned.bridgeRequested && owned.exePath===exe && dirname(owned.isolatedRoot)===dir);
        if (full) {
          const path = shell('(Get-Process -Id '+Number(owned.pid)+').Path');
          mark('pid_path',path===exe && sha(path)===result.sha256,{pid:owned.pid});
          result.isolation=owned.isolatedRoot.slice(dir.length+1);
        }
        const home=await until(s=>s.initialized,'bridge_timeout');
        result.bridge=true;
        result.display=place(owned.pid);
        if(full) {
          mark('empty',!home.mediaVisible && home.workspace.seriesCount===0,{layout:home.workspace.homeLayoutMode});
          await delay(400);
          try {result.home=await capture('home'); await capture('home-repeat');} catch(e){rows.push({id:'home_capture',status:'FAIL',code:errorCode(e)});}
        }
        await act('open_media',{path:media[0]});
        const a=await until(playing,'not_playing');
        const b=await until(s=>playing(s) && s.playback.positionMs>=a.playback.positionMs+300,'no_progress');
        Object.assign(result,{generation:b.playback.generation,positions:[a.playback.positionMs,b.playback.positionMs],
          visible:b.mediaVisible,vo:b.mpv.vo});
        mark('advance',a.playback.generation===b.playback.generation && b.playback.generation>home.playback.generation);
        try {
          const shot=await capture('player');
          if(!full) captured();
          result.capture=shot.stats.nonBlackRatio>0.1 && shot.stats.maxLuma>80 &&
            testPicture(readFileSync(join(dir,'player.png')));
          mark('picture',result.capture,shot);
        } catch(e) {
          if (!full) throw e;
          rows.push({id:'player_capture',status:'FAIL',code:errorCode(e)});
        }
        if(full) {
          const tele=await act('poll_telemetry');
          mark('telemetry',tele.mpv.vo==='gpu-next',{vo:tele.mpv.vo,hwdec:tele.mpv.hwdec,fps:tele.mpv.fps});
          await act('play_pause');
          await until(s=>s.playback.paused,'pause_timeout');
          await act('seek_ms',{ms:8000});
          const seek=await until(s=>s.playback.paused && Math.abs(s.playback.positionMs-8000)<500,'seek_timeout');
          mark('pause_seek',true,{ms:seek.playback.positionMs});
          const original=seek.window.fullscreen;
          for(const expected of [!original,original]) {
            await act('toggle_fullscreen');
            await until(s=>s.window.fullscreen===expected,'fullscreen_timeout');
            mark(expected?'fullscreen':'restore',true);
          }
          await act('play_pause');
          await until(playing,'resume_timeout');
          let gen=b.playback.generation;
          for(let n=0;n<3;n++) {
            for(const i of [1,2,0]) {
              const s=await act('open_media',{path:media[i]});
              mark('generation_'+n+'_'+i,s.playback.generation>gen,{generation:s.playback.generation});
              gen=s.playback.generation;
            }
            const last=await until(s=>playing(s) && s.playback.generation===gen &&
              Math.abs(s.playback.durationMs-30000)<200,'last_request_mismatch');
            const stable=await until(s=>playing(s) && s.playback.positionMs>last.playback.positionMs+500,'stalled');
            mark('settled_'+n,stable.playback.generation===gen && Math.abs(stable.playback.durationMs-30000)<200,
              {generation:gen,ms:stable.playback.positionMs,duration:stable.playback.durationMs});
          }
          const closing=await act('close_media');
          const closed=await until(s=>!s.mediaVisible,'close_timeout');
          mark('closed',[closing,closed].every(s=>s.mediaVisible===false && s.playback.generation===gen+1 &&
            s.playback.status==='idle' && s.playback.positionMs===0 && s.route==='home'),
            {before:gen,after:closed.playback.generation});
        }
      } finally {
        const stop = await session('stop');
        result.stopped=!stop.running && !(await session('status')).running;
        mark('stopped',result.stopped,{forced:stop.forced??false});
      }
    },{env:{TEMP:dir,TMP:dir}});
    if(rows.every(r=>r.status==='PASS')) result.status='PASS';
  } catch(e) { result.code=errorCode(e); }
  if(full) {
    result.rows=rows;
    save(join(dir,'frames.json'),frames);
    if(frames.length) {
      const analysis=trace(frames,()=>{});
      save(join(dir,'trace.json'),analysis);
      result.trace=analysis.status;
      if (analysis.status !== 'PASS') result.status = 'FAIL';
    }
    if(existsSync(log)) {
      const m=await parseLog({logPath:log,tailLines:0});
      result.mpv={errors:m.errors,cudaErrors:m.cudaErrors.length,disabledAji:m.disabledAji.length,
        surfaces:m.surface.map(s=>s.mode)};
    }
    if (!result.mpv || result.mpv.errors || result.mpv.cudaErrors || result.mpv.disabledAji) result.status='FAIL';
    save(join(dir,'result.json'),result);
    if(result.capture && result.home && result.mpv && result.stopped && existsSync(join(dir,'home-repeat.png')))
      sealCapture(dir,result);
  }
  return result;
}
