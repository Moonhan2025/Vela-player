#Requires -Version 7
# Synthetic contract tests only. Never import or execute the packager.
$ErrorActionPreference = 'Stop'
Push-Location -LiteralPath (Split-Path -Parent $PSScriptRoot)
try {
    $fixture = @'
import { auditPackage } from './tool/vela_qa_mcp/checks.mjs';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync, readdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname, resolve, sep } from 'node:path';
import { createHash } from 'node:crypto';
import assert from 'node:assert/strict';
assert(Number(process.versions.node.split('.')[0]) >= 22);
const sha = x => createHash('sha256').update(x).digest('hex');
const files = ['vela_desktop.exe','data/app.so','libmpv-2.dll','flutter_windows.dll','data/icudtl.dat','sqlite3.dll'];
const expected = {commit:'a'.repeat(40),raw:'1.2.1+38',config:'Release',args:['--release','--dart-define=VELA_TEST_BRIDGE=false']};
const manifest = old => Object.fromEntries(files.map(k=>[k,sha(old && k==='data/app.so' ? 'old' : k)]));
const approved = {schema:1,build:'windows-release',define:'VELA_TEST_BRIDGE=false',...expected,files:manifest(false)};
const pin = sha(JSON.stringify(approved));
const extra = 'danmu_api/node.exe';
const root = mkdtempSync(join(tmpdir(),'vela-inputs-'));
const put = (dir,key,data) => {
  const path = join(dir,key);
  mkdirSync(dirname(path),{recursive:true});
  writeFileSync(path,data,{flag:'wx'});
};
try {
  for (const [name,expectedAudit,allow=false] of [
    ['fresh','PASS',true],['sidecar','PASS',true],['old','PASS'],['metadata','PASS'],
    ['commit','PASS'],['buildNumber','PASS'],['config','PASS'],['args','PASS'],
    ['define','FAIL'],['extra','FAIL'],['stageExtra','PASS'],['swap','PASS'],
    ['runnerSwap','FAIL'],['missing','FAIL'],['review','REVIEW'],['scan','NOT_RUN'],
  ]) {
    const dir=join(root,name), runner=join(dir,'runner'), stage=join(dir,'stage');
    const receipt=structuredClone(approved);
    if(name==='old') Object.assign(receipt,{raw:'1.2.0+37',commit:'b'.repeat(40),files:manifest(true)});
    if(name==='metadata') for(const k of Object.keys(expected)) delete receipt[k];
    if(name==='commit') receipt.commit='b'.repeat(40);
    if(name==='buildNumber') receipt.raw='1.2.1+37';
    if(name==='config') receipt.config='Profile';
    if(name==='args') receipt.args.push('--dart-define=OTHER=true');
    if(name==='define') receipt.define='VELA_TEST_BRIDGE=true';
    const text=JSON.stringify(receipt);
    put(dir,'receipt.json',text);
    process.env.VELA_RELEASE_RECEIPT=join(dir,'receipt.json');
    process.env.VELA_RELEASE_RECEIPT_SHA256=sha(text);
    if(name==='review') delete process.env.VELA_RELEASE_RECEIPT_SHA256;
    for(const k of files) {
      const aot=k==='data/app.so', value=name==='old' && aot ? 'old' : k;
      if(!(name==='missing' && aot)) put(runner,k,name==='runnerSwap' && aot ? 'swap' : value);
      put(stage,k,name==='swap' && aot ? 'swap' : value);
    }
    if(name==='extra') put(runner,'unknown','extra');
    if(name==='stageExtra') put(stage,'unknown','extra');
    if(name==='sidecar') put(stage,extra,'fixture-sidecar');
    const {releaseStatus}=await auditPackage(runner,name==='scan');
    assert.equal(releaseStatus,expectedAudit,name);
    const staged=Object.fromEntries(readdirSync(stage,{recursive:true,withFileTypes:true})
      .filter(x=>x.isFile()).map(x=>{
        const path=join(x.parentPath,x.name);
        return [path.slice(stage.length+1).replaceAll(sep,'/'),sha(readFileSync(path))];
      }));
    const wanted={...approved.files,...(name==='sidecar'?{[extra]:sha('fixture-sidecar')}:{})};
    const stageOK=Object.keys(staged).length===Object.keys(wanted).length &&
      Object.keys(wanted).every(k=>staged[k]===wanted[k]);
    const accepted=releaseStatus==='PASS' && sha(text)===pin && stageOK;
    console.log(name,releaseStatus,accepted?'ACCEPT':'REJECT');
    assert.equal(accepted,allow,name);
  }
  const packager = readFileSync('packaging/package_windows.ps1','utf8');
  const pre = packager.indexOf('Assert-ReleaseInput',packager.indexOf('Invoke-RunnerInjection -ScriptPath'));
  const beforeSetup = packager.indexOf('Assert-ReleaseInput -Stage $stagingDir');
  const beforeZip = packager.lastIndexOf('Assert-ReleaseInput -Stage $stagingDir');
  assert(pre > 0 && pre < packager.indexOf('Remove-Item -LiteralPath $stagingRoot'));
  assert(beforeSetup < packager.indexOf("(& (Join-Path $sidecarDir 'node.exe')"));
  assert(beforeSetup > pre && beforeSetup < packager.indexOf('Remove-Item -LiteralPath $setupPath'));
  assert(beforeZip > packager.indexOf('& $makensisPath @makensisArgs') &&
    beforeZip < packager.indexOf('Remove-Item -LiteralPath $zipPath'));
  console.log('preflight and both stage checks precede cleanup');
  const { verifyReleaseInputs } = await import('./tool/vela_qa_mcp/checks.mjs');
  const source={...expected,tree:'c'.repeat(40),lock:sha('pubspec.lock'),
    args:['build','windows','--release','--no-pub','--dart-define=VELA_TEST_BRIDGE=false']};
  const receipt={...approved,...source,schema:2};
  for (const name of ['fresh','sidecar','old','absent','build','commit','tree','config','lock',
      'args','define','unknown','swap','more','runner','missing','review','scan','badPin',
      'wrongPolicy','wrongExtra','overwrite','unknownPolicy','legacy']) {
    const dir=join(root,'gate-'+name), runner=join(dir,'runner'), stage=join(dir,'stage');
    const input=structuredClone(receipt);
    if(name==='old') Object.assign(input,{raw:'1.2.0+37',commit:'b'.repeat(40),files:manifest(true)});
    if(name==='absent') delete input.commit;
    if(name==='build') input.raw='1.2.1+37';
    if(name==='legacy') input.schema=1;
    if(['commit','tree','lock'].includes(name)) input[name]='d'.repeat(input[name].length);
    if(name==='config') input.config='Profile';
    if(name==='args') input.args.push('--dart-define=OTHER=true');
    if(name==='define') input.define='VELA_TEST_BRIDGE=true';
    for(const k of files){
      const value=k==='data/app.so' && name==='old'?'old':k;
      if(k==='data/app.so' && name==='missing') continue;
      put(runner,k,name==='runner' && k==='data/app.so'?'swap':value);
      put(stage,k,name==='swap' && k==='data/app.so'?'swap':value);
    }
    if(name==='unknown') put(runner,'unknown','xx');
    if(name==='more') put(stage,'extra','xx');
    const add={};
    if(['sidecar','wrongExtra'].includes(name)){
      put(stage,extra,'ok');
      add[extra]=sha(name==='sidecar'?'ok':'no');
    }
    if(name==='overwrite') add[files[0]]=sha(files[0]);
    if(name==='unknownPolicy'){ put(stage,'extra','xx'); add.extra=sha('xx'); }
    const text=JSON.stringify(input);
    const policy=JSON.stringify({receipt:name==='wrongPolicy'?sha('other'):sha(text),add});
    for(const [key,value] of [['VELA_RELEASE_RECEIPT',text],['VELA_RELEASE_STAGE_POLICY',policy]]){
      put(dir,key,value);
      process.env[key]=join(dir,key);
      process.env[key+'_SHA256']=sha(value);
    }
    if(name==='review') delete process.env.VELA_RELEASE_RECEIPT_SHA256;
    if(name==='badPin') process.env.VELA_RELEASE_RECEIPT_SHA256=sha('bad');
    const status=(await auditPackage(runner,name==='scan')).releaseStatus;
    const check=()=>verifyReleaseInputs(runner,source,stage,status);
    if(name==='fresh'||name==='sidecar') assert.equal(await check(),'PASS');
    else await assert.rejects(check,/release|receipt|stage|artifact|metadata|policy/i,name);
    const preflight=()=>verifyReleaseInputs(runner,source,undefined,status,stage);
    if(['wrongPolicy','unknownPolicy','overwrite'].includes(name)){
      await assert.rejects(preflight,/policy/i,name);
    }
    if(name==='fresh') {
      assert.equal(await preflight(),'PASS');
      delete process.env.VELA_RELEASE_STAGE_POLICY;
      await assert.rejects(preflight,/policy/i,name);
    }
    console.log('gate',name,'OK');
  }
} finally {
  assert.equal(dirname(resolve(root)),resolve(tmpdir()));
  rmSync(root,{recursive:true});
}
'@
    $fixture | & node --input-type=module -
    if ($LASTEXITCODE -ne 0) { throw 'Release input fixture failed' }
} finally {
    Pop-Location
}
