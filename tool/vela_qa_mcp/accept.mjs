import { lstatSync, realpathSync, mkdirSync, readFileSync, copyFileSync, existsSync, mkdtempSync, rmSync } from 'node:fs';
import { switchProof } from './trace.mjs';
import { delimiter, join, resolve, relative } from 'node:path';
import { randomUUID } from 'node:crypto';
import { archive, environment, save, sha, verdict, qaRoot } from './evidence.mjs';
import { DevError, requireThat } from './metrics.mjs';
import { doctor } from './scenario.mjs';
import { sentinels } from './checks.mjs';
import { crosscheck } from './snapshot.mjs';

const runs=join(import.meta.dirname,'runs');
const reason=e=>e instanceof DevError?e.message:e.code||'operation_failed';
export function findPrograms() {
  return Object.fromEntries(['git','flutter','dart','pwsh','ffmpeg','ffprobe'].map(bin=>{
    const override=['ffmpeg','ffprobe'].includes(bin) && process.env['VELA_'+bin.toUpperCase()];
    const path=override || (process.env.PATH??'').split(delimiter).filter(Boolean).flatMap(d=>
      (process.platform==='win32'?['.exe','.bat','.cmd']:['']).map(ext=>join(d,bin+ext))).find(p=>existsSync(p));
    return [bin,Boolean(path && existsSync(path))];
  }));
}
export async function inspect(count) {
  const d=await doctor(count);
  const {head,dirty,target}=environment();
  const programs=findPrograms();
  const missing=Object.keys(programs).filter(k=>!programs[k]);
  const buildReceipt=join(runs,'eval/build.json');
  let build='absent';
  if(target) {
    build='unverified';
    if(existsSync(buildReceipt)) {
      const r=JSON.parse(readFileSync(buildReceipt,'utf8'));
      if(r.target?.sha256===target.sha256 && r.target.aot===target.aot && r.define==='VELA_TEST_BRIDGE=true')
        build='receipt_matches_runtime_unprobed';
    }
  }
  return {...d,head,dirty,programs,missing,build,
    status:d.status==='FAIL'?'FAIL':(!head||missing.some(x=>!x.startsWith('ff')))?'REVIEW':'PASS'};
}

export async function accept(media,clone,count,recording) {
  mkdirSync(runs,{recursive:true});
  const id='accept-'+randomUUID(), dir=join(runs,id);
  mkdirSync(dir);
  const env=environment(), start=performance.now(), assertions=[];
  const run=async (id,kind,fn)=>{
    const t=performance.now();
    let value;
    try { value=await fn(); } catch(e) { value={status:'FAIL',code:reason(e)}; }
    save(join(dir,id+'.json'),value);
    if(recording && kind.startsWith('device-')) kind='recorded-'+kind.slice(7);
    assertions.push({id,kind,status:value.status,code:value.code,
      ms:+(performance.now()-t).toFixed(3),ref:'../'+id+'.json'});
    return value;
  };
  const truth=JSON.parse(readFileSync(join(media,'truth.json'),'utf8'));
  env.fixture={version:truth.version,sha256:sha(join(media,'truth.json'))};
  const files=['one.mp4','two.mp4','three.mp4','large.db'].map(f=>resolve(media,f));
  const hashes=files.map(f=>sha(f));
  const ok=hashes.every((hash,i)=>hash===truth.hashes[['one.mp4','two.mp4','three.mp4','large.db'][i]]);
  const paths=[...files,join(import.meta.dirname,'index.mjs')];
  if(env.target) paths.push(join(qaRoot,'vela_runtime.json'));
  const snapshotPath=join(dir,'sentinel.private.json');
  await sentinels({action:'snapshot',paths,snapshotPath});
  await run('R01','local-protocol',()=>inspect(count));
  const liveDir=join(dir,'live');
  env.execution=recording?'recheck-recorded-qa':'live-qa';
  let live;
  try {
    requireThat(ok,'fixture_hash_mismatch');
    const {inspectCapture,captureFiles}=await import('./evidence.mjs');
    if(recording) {
      const source=realpathSync(resolve(recording));
      const rel=relative(realpathSync(runs),source).replaceAll('\\','/');
      requireThat(/^(?:eval\/|rework\/|accept-[a-f0-9-]{36}\/live$)/.test(rel),'not_eval_recording');
      mkdirSync(liveDir);
      for(const f of [...captureFiles,'capture.json']){
        const path=join(source,f);
        if(!existsSync(path)) continue;
        requireThat(lstatSync(path).isFile(),'unsafe_recording');
        copyFileSync(path,join(liveDir,f));
      }
      const {result,frames,binding}=inspectCapture(liveDir,env.target,hashes.slice(0,3));
      if(rel.startsWith('accept-') && binding==='verified')
        requireThat(rel===result.runId+'/live','wrong_run');
      const {trace}=await import('./trace.mjs');
      const analysis=trace(frames,count);
      save(join(liveDir,'trace.json'),analysis);
      live={...result,trace:analysis.status};
      env.recordedRun=result.runId;
      env.recordingBinding=binding;
    } else {
      live=await (await import('./live.mjs')).live(media,liveDir,count);
      if(live.capture && live.stopped) {
        const checked=inspectCapture(liveDir,env.target,hashes.slice(0,3));
        requireThat(checked.binding==='verified' && checked.result.runId===id,'missing_receipt');
        env.recordingBinding=checked.binding;
      }
    }
  } catch(e) {
    const code=reason(e);
    live={status:['player_busy','ENOENT','qa_hash_mismatch'].includes(code) && !recording?'BLOCKED':'FAIL',code};
  }
  const passed=key=>live.rows?.some(r=>r.id===key && r.status==='PASS');
  function section(keys) {
    if(!live.bridge) return {status:live.status==='BLOCKED'?'BLOCKED':'FAIL',code:live.code??'no_bridge'};
    const missing=keys.filter(k=>!passed(k));
    return {status:missing.length?'FAIL':'PASS',code:missing.length?(live.code??'missing_evidence'):undefined,
      missing,ref:'live/result.json'};
  }
  if(live.bridge && !recording) env.target.build='isolated-release-bridge-confirmed';
  await run('R02','device-decode',()=>{
    const r=section(['owned','pid_path','advance','picture','telemetry','stopped']);
    if(r.status==='PASS' && env.recordingBinding!=='verified')
      Object.assign(r,{status:'REVIEW',code:'legacy_unbound'});
    return {...r,binding:env.recordingBinding,positions:live.positions,display:live.display,
      ...(recording?{recordedBridge:live.bridge,currentBridge:'NOT_RUN'}:{bridge:live.bridge}),vo:live.vo};
  });
  await run('R03','device-samples',()=>{
    const r=section(['settled_0','settled_1','settled_2','closed']);
    if(r.status!=='PASS') return r;
    const frames=JSON.parse(readFileSync(join(liveDir,'frames.json'),'utf8'));
    const proof=switchProof(frames,live.generation);
    if(proof.status==='PASS' && env.recordingBinding!=='verified')
      Object.assign(proof,{status:'REVIEW',code:'legacy_unbound'});
    return {...r,...proof,samples:'live/frames.json',internalEvents:'NOT_RUN'};
  });
  await run('R04','device-controls',()=> {
    const r=section(['pause_seek','fullscreen','restore','telemetry']);
    if(r.status==='PASS') {
      if(!live.mpv || live.mpv.errors || live.mpv.cudaErrors || live.mpv.disabledAji) {
        r.status='FAIL'; r.code='mpv_log';
      } else { r.status='REVIEW'; r.code='model_slots_unverified'; }
    }
    return {...r,mpv:live.mpv,model:'NOT_RUN'};
  });
  await run('Trace','device-samples',()=>({status:live.trace??'NOT_RUN',ref:'live/trace.json',
    code:live.trace==='FAIL'?'trace_anomalies':undefined}));
  await run('R05','offline-copy',()=>clone?crosscheck(clone,count):{status:'NOT_RUN',code:'no_clone'});
  await run('R05_fixture','synthetic',()=>crosscheck(files[3],count));
  await run('R06','mock-http',async()=>({...await (await import('./network.mjs')).matrix(count),playerHandling:'NOT_RUN'}));
  await run('R07','device-pixels',async()=>{
    if(!live.bridge) return section(['empty']);
    const {pixelDiff}=await import('./checks.mjs');
    const follow=join(liveDir,'home-repeat.png');
    const repeat=existsSync(follow)?await pixelDiff({baselinePath:join(liveDir,'home.png'),candidatePath:follow}):null;
    return {status:passed('empty') && live.home && live.capture && (repeat?.changedPixelCount===0 || (!repeat && env.recordingBinding==='legacy'))?'REVIEW':'FAIL',
      code:'separate_gallery_required',home:live.home,player:live.capture,repeat};
  });
  await run('R08','fixture-sentinels',async()=>{
    const {results}=await sentinels({action:'verify',paths,snapshotPath});
    rmSync(snapshotPath);
    const stable=results.length===paths.length && results.every(r=>r.status==='UNCHANGED');
    return {status:stable && live.stopped?'PASS':live.bridge?'FAIL':'BLOCKED',stable,
      count:results.length,stopped:live.stopped,profile:live.isolation,scope:recording?'recheck-only':'live-run',productionData:'NOT_RUN'};
  });
  await run('R09','stdio-recovery',async()=>{
    const scratch=mkdtempSync(join(dir,'probe-'));
    try { return await (await import('./clients.mjs')).probeSdk(scratch,count); }
    finally {rmSync(scratch,{recursive:true,force:true});}
  });
  const report=join(dir,'summary');
  archive(report,{command:'accept',environment:env,metrics:{ms:+(performance.now()-start).toFixed(3)},assertions});
  const complete=assertions.every(r=>existsSync(join(dir,r.id+'.json'))) &&
    JSON.parse(readFileSync(join(report,'manifest.json'),'utf8')).status===verdict(assertions);
  await run('R10','archive',()=>({status:complete?'PASS':'FAIL',ref:'summary/report.md'}));
  return {status:verdict(assertions),run:'runs/'+id,assertions,environment:env};
}
