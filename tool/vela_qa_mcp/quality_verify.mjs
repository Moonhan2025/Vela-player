import {pathToFileURL} from 'node:url';
import {join} from 'node:path';
import {existsSync,readFileSync} from 'node:fs';
import {parseLog} from './checks.mjs';
import {sha,qaRoot,save} from './evidence.mjs';
import {trialInputs,qualityRoot,trialManifest} from './quality_fixture.mjs';
import {isDeepStrictEqual} from 'node:util';
import {DevError,requireThat} from './metrics.mjs';

const read=f=>readFileSync(f,'utf8');
export function inspectSlots(text,rows) {
  const markers=[...text.matchAll(/Run command: vf-command, .*label="aji", command="slot", argument="(\d+)"/g)];
  const requests=markers.slice(-4);
  if(requests.map(x=>x[1]).join()!=='2,3,1,0'||rows.length!==4)return [];
  return requests.map((m,i)=>{
    const slot=Number(m[1]), upscale=slot===1 || slot===2, rife=slot===1 || slot===3;
    const block=text.slice(m.index,requests[i+1]?.index);
    const vo=[...block.matchAll(/VO: \[gpu-next\] (\d+x\d+) cuda/g)].at(-1)?.[1];
    const interp=(block.match(/rife: interp t=|rife-first: interp pts=/g)??[]).length;
    const {samples,requested,error}=rows[i];
    const last=samples.at(-1);
    const sync=[...text.slice(0,requests[i+1]?.index).matchAll(/Set property: video-sync="([^"]+)"/g)].at(-1)?.[1];
    const interpolation=[...text.slice(0,requests[i+1]?.index).matchAll(/Set property: interpolation="([^"]+)"/g)].at(-1)?.[1];
    const checks={
      request:!error && requested===slot && samples.length>=5,
      playing:last?.pos>samples[0]?.pos+1000,
      path:samples.every(s=>s.slot===slot && s.failed===false && s.vo==='gpu-next' && s.hwdec==='nvdec'),
      dimensions:vo===(upscale?'1920x1080':'960x540'),
      engine:upscale?block.includes('Configured slot '+slot+': 960x540 -> 1920x1080') &&
        block.includes('chain captured as CUDA graph'):block.includes('slot '+slot+' (passthrough)'),
      rate:Math.abs(last?.rate-(rife?48:24))<0.5,
      interpolation:rife?interp>0 && block.includes('RIFE active: 2/1') && (slot!==1||block.includes('rife-first: interp pts=')):interp===0,
      sync:sync===(rife?'audio':'display-resample') && interpolation===(rife?'no':'yes'),
      drops:samples.every(s=>s.drops===0 && s.decoderDrops===0)
    };
    return {slot,vo,interp,rate:last?.rate,sync,interpolation,checks,status:Object.values(checks).every(Boolean)?'PASS':'FAIL'};
  });
}
// A local integrity receipt binds records, not a signature or a GPU memory attestation.
function logPaths(log,base,dir){
  const suite=join(base,'suite/animejanai');
  const expected={lib:join(suite,'inference/aji.dll'),conf:join(dir,'Vela/vela_enhancement.conf'),
    'model-dir':join(suite,'onnx'),'rife-model-dir':join(suite,'rife'),stats:join(dir,'Vela/vela_aji_stats.log')};
  const text=log.replaceAll('\\','/');
  const options=[...text.matchAll(/Setting option '([^']+)' = '([^']+)'/g)];
  const playing=[...text.matchAll(/Playing: (.+)$/gm)];
  return playing.length===1 && playing[0][1]===join(base,'test.mp4').replaceAll('\\','/') &&
    Object.entries(expected).every(([k,v])=>{
      const matches=options.filter(m=>m[1]===k);
      return matches.length===1 && matches[0][2]===v.replaceAll('\\','/');
    });
}
export async function verifyTrial(name,{base=qualityRoot,release=qaRoot,dir=join(base,name)}={}){
  requireThat(/^trial-\d+$/.test(name),'invalid_trial');
  const logPath=join(dir,'mpv.log'), input=join(dir,'samples.json'), manifest=join(dir,'manifest.json');
  const result={status:'FAIL',checks:{binding:false},slots:[]};
  const {checks}=result;
  try{
    result.logHash=sha(logPath);result.samplesHash=sha(input);
    const raw=JSON.parse(read(input));
    const m=await parseLog({logPath,tailLines:0});
    const log=read(logPath);
    result.slots=inspectSlots(log,raw.rows);
    result.pathMatch=logPaths(log,base,dir);
    checks.stopped=raw.stopped?.running===false && raw.stopped?.forced===false;
    checks.recorded=raw.status==='REVIEW';
    checks.runtime=log.includes('backend: TensorRT (aji_trt)');
    checks.log=m.errors===0 && m.cudaErrors.length===0 && m.disabledAji.length===0;
    checks.slots=result.slots.length===4 && result.slots.every(s=>s.status==='PASS');
    const inputs=await trialInputs(base,release);
    checks.fixture=inputs.exe===raw.sha256 && isDeepStrictEqual(inputs.fixture,raw.fixture);
    requireThat(checks.fixture,'wrong_sample_identity');
    if(!existsSync(manifest) && !('runId' in raw || 'trial' in raw || 'pid' in raw)){
      result.reason='legacy_unbound';
      if(Object.entries(checks).every(([key,v])=>key==='binding'||v))result.status='REVIEW';
      return result;
    }
    requireThat(raw.trial===name && /^[a-f0-9-]{36}$/.test(raw.runId) &&
      Number.isSafeInteger(raw.pid) && raw.pid>0,'invalid_trial_identity');
    const actual=trialManifest(dir,inputs,raw);
    requireThat(result.samplesHash===actual.samplesHash && result.logHash===actual.logHash &&
      isDeepStrictEqual(JSON.parse(read(manifest)),actual),'wrong_trial_manifest');
    requireThat(result.pathMatch,'wrong_log_paths');
    checks.binding=true;
    if(Object.values(checks).every(Boolean))result.status='PASS';
  } catch(error){
    result.reason=error instanceof DevError?error.message:error.code==='ENOENT'?'missing_file':'invalid_record';
  }
  return result;
}

if(process.argv[1] && pathToFileURL(process.argv[1]).href===import.meta.url) {
  requireThat(process.argv.length===3 || (process.argv.length===4 &&
    process.argv[3]==='--read-only'),'invalid_arguments');
  const result=await verifyTrial(process.argv[2]);
  if(process.argv[3]==='--read-only')console.log(JSON.stringify(result));
  else {
    save(join(qualityRoot,process.argv[2],'verification.json'),result);
    console.log(result.status,result.reason??'',result.checks,result.slots.map(s=>[s.slot,s.vo,s.rate,s.interp,s.status]));
  }
  if(result.status!=='PASS')process.exitCode=result.status==='REVIEW'?2:1;
}
