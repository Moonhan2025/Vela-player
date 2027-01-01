// Derive three unambiguous physical slots from the existing isolated QA runtime.
// No reads from the installed player's profile, no downloads, no model edits.
import {createReadStream,cpSync,existsSync,lstatSync,mkdirSync,readFileSync,writeFileSync} from 'node:fs';
import {join,resolve} from 'node:path';
import {requireThat} from './metrics.mjs';
import {qaRoot,sha,save} from './evidence.mjs';
import {pathToFileURL} from 'node:url';
import {isDeepStrictEqual} from 'node:util';
import {createHash} from 'node:crypto';

export const qualityRoot=resolve(import.meta.dirname,'runs/quality');
const read=file=>readFileSync(file,'utf8');
const normalize=text=>text.replaceAll('\r','').trim();

// Only the single-chain QA fixture is supported. Reject ambiguous slot/model selection.
export function qualityProfile(base) {
  const runtime=join(base,'suite/animejanai'), ini=join(runtime,'animejanai.conf');
  const sections=new Map();
  const supported=new Set(['min_resolution','max_resolution','min_fps','max_fps','upscale',
    'model_1_name','rife','rife_model','rife_factor_numerator','rife_factor_denominator',
    'rife_scene_detect_threshold','rife_ensemble','rife_before_upscale'].map(key=>'chain_1_'+key));
  supported.add('profile_name');
  const globalKeys=new Set(['config_version','backend','backend_auto_fallback','logging',
    'reuse_held_frames','native','default_slot']);
  let section;
  for(const line of normalize(read(ini)).split('\n')){
    if(!line.trim()) continue;
    const header=line.match(/^\[(global|slot_[123])\]$/)?.[1];
    if(header){
      requireThat(!sections.has(header),'duplicate_section');
      section=new Map();sections.set(header,section);
      continue;
    }
    const pair=line.match(/^([a-z0-9_]+)=(.*)$/);
    requireThat(section && pair && !section.has(pair[1]) &&
      (section===sections.get('global')?globalKeys:supported).has(pair[1]),'ambiguous_config');
    section.set(pair[1],pair[2]);
  }
  const global=sections.get('global');
  requireThat(global?.get('default_slot')==='0' && global.get('backend')==='TensorRT' &&
    global.get('config_version')==='3' && ['yes','no'].includes(global.get('backend_auto_fallback')),'wrong_backend');
  const model=sections.get('slot_1')?.get('chain_1_model_1_name');
  requireThat(/^[a-z0-9_-][a-z0-9_.-]*$/i.test(model??''),'invalid_model_name');
  for(const i of [1,2,3]){
    const slot=sections.get('slot_'+i);
    const get=key=>slot?.get('chain_1_'+key);
    requireThat(get('upscale')===(i===3?'no':'yes') && get('model_1_name')===(i===3?'':model) &&
      get('rife')===(i===2?'no':'yes') && (i===2 || (get('rife_model')==='426' &&
      get('rife_ensemble')==='no' && get('rife_factor_numerator')==='2' &&
      get('rife_factor_denominator')==='1')),'wrong_slot_config');
  }
  return {slots:['off','dual','upscale','rife'],conf:sha(ini),
    model:sha(join(runtime,'onnx',model+'.onnx')),rife:sha(join(runtime,'rife/rife_v4.26.onnx')),
    media:sha(join(base,'test.mp4'))};
}

// Stream the large TensorRT libraries. Resolve only the packs named by this QA shim.
async function libraryHash(file){
  const hash=createHash('sha256');
  for await(const chunk of createReadStream(file,{highWaterMark:1024*1024}))hash.update(chunk);
  return hash.digest('hex');
}
export async function trialInputs(base=qualityRoot,release=qaRoot){
  const fixture=qualityProfile(base), profile=join(base,'suite/profile.json');
  requireThat(isDeepStrictEqual(JSON.parse(read(profile)),fixture),'wrong_quality_fixture');
  const exe=sha(join(release,'vela_desktop.exe')),aot=sha(join(release,'data/app.so'));
  const build=join(base,'../eval/build.json'),receipt=JSON.parse(read(build));
  requireThat(receipt.define==='VELA_TEST_BRIDGE=true' && receipt.target?.sha256===exe &&
    receipt.target?.aot===aot,'wrong_build_receipt');
  const runtime=join(base,'suite/animejanai'),shim=join(runtime,'inference/aji-runtime.json');
  const packs=JSON.parse(read(shim)),libraries={};
  for(const name of ['libmpv-2.dll','flutter_windows.dll'])libraries[name]=await libraryHash(join(release,name));
  for(const name of ['aji.dll','aji_trt.dll'])libraries[name]=await libraryHash(join(runtime,'inference',name));
  requireThat(packs.format===1 && Array.isArray(packs.trt_builder) && packs.trt_builder.length,'missing_packs');
  for(const path of [packs.trt,...packs.trt_builder]){
    const pack=path.replaceAll('\\','/');
    requireThat(/^\.\.\/runtime\/packs\/trt-(runtime|sm\d+)\/[a-z0-9][\w.-]*$/i.test(pack),'invalid_pack');
    const key=pack.slice(3),root=join(runtime,key),manifest=join(root,'.pack.json');
    libraries[key+'/.pack.json']=sha(manifest);
    const dlls=JSON.parse(read(manifest)).files.filter(f=>/\.dll$/i.test(f.path));
    const required=path===packs.trt?[/^nvinfer_\d+\.dll$/, /^cudart64_\d+\.dll$/]:[/^nvinfer_builder_resource_\w+\.dll$/];
    requireThat(required.every(rx=>dlls.some(f=>rx.test(f.path))),'incomplete_runtime');
    for(const file of dlls){
      requireThat(/^[\w.-]+\.dll$/i.test(file.path),'invalid_library');
      const hash=await libraryHash(join(root,file.path));
      requireThat(hash===file.sha256,'wrong_runtime_library');
      libraries[key+'/'+file.path]=hash;
    }
  }
  return {fixture,exe,aot,libraries,buildHash:sha(build),profileHash:sha(profile),shimHash:sha(shim)};
}

export function trialManifest(dir,inputs,{trial,runId,pid}){
  const effective=join(dir,'Vela/vela_enhancement.conf');
  const template=join(dir,'../suite/animejanai/animejanai.conf');
  requireThat(normalize(read(effective))===normalize(read(template)).replace(
    /^backend_auto_fallback=yes$/m,'backend_auto_fallback=no'),'wrong_effective_config');
  return {version:2,trial,runId,pid,inputs,effective:sha(effective),
    samplesHash:sha(join(dir,'samples.json')),logHash:sha(join(dir,'mpv.log'))};
}

if(process.argv[1] && pathToFileURL(process.argv[1]).href===import.meta.url){
  const root=qualityRoot;
  const original=join(root,'animejanai');
  const base=join(root,'suite');
  const target=join(base,'animejanai');
  const text=readFileSync(join(original,'animejanai.conf'),'utf8').replaceAll('\r','');
  const conf=text.split('[slot_2]')[0];
  const [global,dual]=conf.split('[slot_1]\n');
  requireThat(global && dual?.includes('chain_1_rife=yes') && dual.includes('chain_1_upscale=yes') &&
    dual.includes('chain_1_rife_model=426'),'missing_dual_template');
  const name=dual.match(/^chain_1_model_1_name=(.+)$/m)?.[1];
  requireThat(/^[a-z0-9_.-]+$/i.test(name??'') && existsSync(join(original,'onnx',name+'.onnx')),'missing_upscale_model');
  const up=dual.replace(/^profile_name=.+$/m,'profile_name=QA Upscale').replace('chain_1_rife=yes','chain_1_rife=no');
  const rife=dual.replace(/^profile_name=.+$/m,'profile_name=QA RIFE').replace('chain_1_upscale=yes','chain_1_upscale=no')
    .replace(/^chain_1_model_1_name=.+$/m,'chain_1_model_1_name=');
  const profile=global.replace(/^default_slot=.+$/m,'default_slot=0')+'[slot_1]\n'+dual+'[slot_2]\n'+up+'[slot_3]\n'+rife;
  requireThat(!lstatSync(original).isSymbolicLink() && lstatSync(root).isDirectory(),'invalid_qa_root');
  mkdirSync(base);
  mkdirSync(target);
  for(const dir of ['inference','runtime','onnx','rife']){
    cpSync(join(original,dir),join(target,dir),{recursive:true,force:false,errorOnExist:true,
      filter:path=>{requireThat(!lstatSync(path).isSymbolicLink(),'unexpected_link');return true;}});
  }
  const ini=join(target,'animejanai.conf');
  writeFileSync(ini,profile,{flag:'wx'});
  save(join(base,'profile.json'),qualityProfile(root));
  console.log('Profile created. Engine execution NOT_RUN.');
}
