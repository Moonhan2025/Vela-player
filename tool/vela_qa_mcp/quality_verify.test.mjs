import test from 'node:test';
import assert from 'node:assert/strict';
import {inspectSlots} from './quality_verify.mjs';

const roles=[2,3,1,0];
const rows=roles.map(requested=>({requested,samples:Array.from({length:5},(_,i)=>({
  slot:requested,failed:false,pos:1000*i,vo:'gpu-next',hwdec:'nvdec',drops:0,decoderDrops:0,
  rate:requested%2?48:24
}))}));
const transcript=roles.map(slot=>[
  'Run command: vf-command, label="aji", command="slot", argument="'+slot+'"',
  'Set property: video-sync="'+(slot%2?'audio':'display-resample')+'"',
  'Set property: interpolation="'+(slot%2?'no':'yes')+'"',
  [1,2].includes(slot)?'Configured slot '+slot+': 960x540 -> 1920x1080\nchain captured as CUDA graph':
    'slot '+slot+' (passthrough)',
  'VO: [gpu-next] '+([1,2].includes(slot)?'1920x1080':'960x540')+' cuda',
  slot%2?'RIFE active: 2/1\n'+(slot===1?'rife-first: interp pts=12':'rife: interp t=0.5'):''
].join('\n')).join('\n');
test('slot telemetry alone cannot prove model execution',()=>{
  assert.equal(inspectSlots('',rows).length,0);
  assert.ok(inspectSlots(transcript,rows).every(s=>s.status==='PASS'));
  for(const needle of ['chain captured as CUDA graph','rife-first: interp pts=','rife: interp t=',
      'VO: [gpu-next] 1920x1080 cuda','video-sync="audio"']){
    assert.ok(inspectSlots(transcript.replace(needle,''),rows).some(s=>s.status==='FAIL'),needle);
  }
});
test('drop, stall and wrong slot cannot be hidden behind valid model logs',()=>{
  for(const patch of [{drops:1},{decoderDrops:1},{pos:0},{slot:0},{failed:true},{rate:24}]){
    const changed=structuredClone(rows);
    Object.assign(changed[1].samples.at(-1),patch);
    assert.equal(inspectSlots(transcript,changed)[1].status,'FAIL');
  }
});

import {mkdirSync,mkdtempSync,readFileSync,writeFileSync,rmSync,unlinkSync} from 'node:fs';
import {join,dirname} from 'node:path';
import {tmpdir} from 'node:os';
import {randomUUID} from 'node:crypto';
import {sha} from './evidence.mjs';
import {verifyTrial} from './quality_verify.mjs';

const config=['[global]','config_version=3','backend=TensorRT','backend_auto_fallback=yes','default_slot=0',
  ...[1,2,3].flatMap(i=>['[slot_'+i+']','chain_1_upscale='+(i===3?'no':'yes'),
    'chain_1_model_1_name='+(i===3?'':'x'),'chain_1_rife='+(i===2?'no':'yes'),
    'chain_1_rife_model=426','chain_1_rife_ensemble=no',
    'chain_1_rife_factor_numerator=2','chain_1_rife_factor_denominator=1'])].join('\n');
function synthetic(t){
  const root=mkdtempSync(join(tmpdir(),'quality-'));
  t.after(()=>rmSync(root,{recursive:true,force:true}));
  const base=join(root,'quality'),release=join(root,'release'),dir=join(base,'trial-1');
  const runtime=join(base,'suite/animejanai');
  const put=(p,v)=>{mkdirSync(dirname(p),{recursive:true});writeFileSync(p,typeof v==='string'?v:JSON.stringify(v));return sha(p);};
  const exe=put(join(release,'vela_desktop.exe'),'qa');
  const aot=put(join(release,'data/app.so'),'aot');
  put(join(root,'eval/build.json'),{define:'VELA_TEST_BRIDGE=true',target:{sha256:exe,aot}});
  for(const dll of ['libmpv-2.dll','flutter_windows.dll']) put(join(release,dll),dll);
  for(const dll of ['aji.dll','aji_trt.dll']) put(join(runtime,'inference',dll),dll);
  put(join(runtime,'inference/aji-runtime.json'),{format:1,trt:'../runtime/packs/trt-runtime/1',
    trt_builder:['../runtime/packs/trt-sm89/1']});
  for(const [pack,dlls] of [['trt-runtime',['cudart64_13.dll','nvinfer_11.dll']],['trt-sm89',['nvinfer_builder_resource_sm89_11.dll']]]){
    const path=join(runtime,'runtime/packs',pack,'1');
    put(join(path,'.pack.json'),{files:dlls.map(dll=>({path:dll,sha256:put(join(path,dll),dll)}))});
  }
  const fixture={slots:['off','dual','upscale','rife'],conf:put(join(runtime,'animejanai.conf'),config),
    model:put(join(runtime,'onnx/x.onnx'),'model'),rife:put(join(runtime,'rife/rife_v4.26.onnx'),'rife'),
    media:put(join(base,'test.mp4'),'media')};
  put(join(base,'suite/profile.json'),fixture);
  const sample={status:'REVIEW',rows:structuredClone(rows),stopped:{running:false,forced:false},sha256:exe,fixture};
  const input=join(dir,'samples.json'),log=join(dir,'mpv.log');
  put(input,sample);
  put(log,'backend: TensorRT (aji_trt)\n'+transcript);
  return {base,dir,release,runtime,put,input,sample,log,check:()=>verifyTrial('trial-1',{base,release})};
}
test('legacy valid trial needs review and a nonzero drop still fails',async t=>{
  const {put,input,sample,check}=synthetic(t);
  assert.equal((await check()).status,'REVIEW');
  sample.rows[2].samples[2].drops=1;put(input,sample);
  assert.equal((await check()).status,'FAIL');
});
for(const kind of ['model','rife','both','missing','wrong-profile','wrong-model-file','wrong-rife-file','missing-file']){
  test('legacy identity rejects '+kind,async t=>{
    const {put,input,sample,base,runtime,check}=synthetic(t);
    if(['model','both'].includes(kind))sample.fixture.model='0'.repeat(64);
    if(['rife','both'].includes(kind))sample.fixture.rife='1'.repeat(64);
    if(kind==='missing')delete sample.fixture.rife;
    if(kind==='wrong-profile')put(join(base,'suite/profile.json'),{...sample.fixture,model:'0'.repeat(64)});
    if(kind==='wrong-model-file')put(join(runtime,'onnx/x.onnx'),'wrong');
    if(kind==='wrong-rife-file')put(join(runtime,'rife/rife_v4.26.onnx'),'wrong');
    if(kind==='missing-file')unlinkSync(join(runtime,'onnx/x.onnx'));
    put(input,sample);
    const result=await check();
    assert.equal(result.checks.binding,false);assert.equal(result.status,'FAIL');
  });
}


async function captured(t){
  const data=synthetic(t);
  const {dir,base,release,put,runtime,input,sample,log}=data;
  const {trialManifest,trialInputs}=await import('./quality_fixture.mjs');
  const inputs=await trialInputs(base,release);
  Object.assign(sample,{trial:'trial-1',pid:123,runId:randomUUID()});
  put(input,sample);
  const effective=join(dir,'Vela/vela_enhancement.conf');
  put(effective,config.replace('fallback=yes','fallback=no'));
  const options={lib:join(runtime,'inference/aji.dll'),conf:effective,'model-dir':join(runtime,'onnx'),
    'rife-model-dir':join(runtime,'rife'),stats:join(dir,'Vela/vela_aji_stats.log')};
  put(log,['Playing: '+join(base,'test.mp4'),...Object.entries(options).map(([k,v])=>
    "Setting option '"+k+"' = '"+v+"'"),readFileSync(log,'utf8')].join('\n'));
  const seal=()=>put(join(dir,'manifest.json'),trialManifest(dir,inputs,sample));
  seal();
  return {...data,seal,effective};
}
test('new trial binds active config, media, build, DLLs, log and samples',async t=>{
  const {check,input,log}=await captured(t);
  const result=await check();
  assert.equal(result.status,'PASS',result.reason);
  assert.equal(result.logHash,sha(log));assert.equal(result.samplesHash,sha(input));
});
for(const kind of ['aot','build','shim','libmpv','runtime','config','slot','second-chain','wrong-model',
  'rife-ensemble','samples','mixed-log','other-trial-rehashed','missing-manifest','wrong-manifest']){
  test('trial rejects '+kind,async t=>{
    const {check,input,sample,log,dir,put,runtime,release,base,seal,effective}=await captured(t);
    if(kind==='aot')put(join(release,'data/app.so'),'changed');
    if(kind==='build')put(join(base,'../eval/build.json'),{});
    if(kind==='shim')put(join(runtime,'inference/aji.dll'),'changed');
    if(kind==='libmpv')put(join(release,'libmpv-2.dll'),'changed');
    if(kind==='runtime')put(join(runtime,'runtime/packs/trt-runtime/1/nvinfer_11.dll'),'changed');
    if(kind==='config')put(effective,config.replace('name=x','name=y'));
    if(kind==='samples')put(input,{...sample,unrelated:42});
    if(kind==='mixed-log')put(log,readFileSync(log,'utf8')+'\nother recording');
    if(kind==='other-trial-rehashed'){put(log,readFileSync(log,'utf8').replaceAll('trial-1','trial-2'));seal();}
    if(kind==='missing-manifest')unlinkSync(join(dir,'manifest.json'));
    if(kind==='wrong-manifest')put(join(dir,'manifest.json'),{version:2});
    const bad={'slot':config.replace('upscale=yes','upscale=no'),'second-chain':config+'\nchain_2_upscale=yes',
      'wrong-model':config.replace('name=x','name=y'),'rife-ensemble':config.replace('ensemble=no','ensemble=yes')}[kind];
    if(bad){
      sample.fixture.conf=put(join(runtime,'animejanai.conf'),bad);
      put(join(base,'suite/profile.json'),sample.fixture);put(input,sample);
    }
    const result=await check();
    assert.equal(result.checks.binding,false);assert.equal(result.status,'FAIL');
    if(bad)assert.match(result.reason,/wrong_slot_config|ambiguous_config/);
  });
}


test('unknown RIFE variants cannot reuse the base model identity',async t=>{
  const {runtime,put,base}=synthetic(t);
  const {qualityProfile}=await import('./quality_fixture.mjs');
  put(join(runtime,'animejanai.conf'),config+'\nchain_1_rife_lite=yes');
  assert.throws(()=>qualityProfile(base),/ambiguous_config/);
});
