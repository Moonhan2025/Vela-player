import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync,mkdtempSync,rmSync,readFileSync,writeFileSync,existsSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { snapshot,png } from './fixtures.mjs';
import { archive, verdict } from './evidence.mjs';
import { withServer } from './scenario.mjs';
import { crosscheck } from './snapshot.mjs';
import { library } from './audit.mjs';
import { difference } from './difference.mjs';
import { decodePng } from './checks.mjs';

const base=join(import.meta.dirname,'runs');
mkdirSync(base,{recursive:true});
const tmp=mkdtempSync(join(base,'integration-'));
test.after(()=>rmSync(tmp,{recursive:true,force:true}));
function cli(args,env=process.env) {
  const r=spawnSync(process.execPath,['dev.mjs',...args],{cwd:import.meta.dirname,env,
    encoding:'utf8',timeout:20000,windowsHide:true});
  assert.ifError(r.error);
  return {exit:r.status,...JSON.parse(r.stdout)};
}
test('read-only audit detects invalid local endpoint previously hidden by SQL totals',async()=>{
  const file=join(tmp,'bad.db');
  await snapshot(file);
  const db=new DatabaseSync(file);
  db.exec("UPDATE media_source_endpoints SET protocol='localDirectory',base_uri='mock'");
  db.close();
  const result=await library(file,()=>{});
  assert.equal(result.status,'FAIL');
  assert.equal(result.errors.invalidLocalEndpoints,1);
});
test('WAL snapshot includes uncheckpointed changes in a private clone',async()=>{
  const file=join(tmp,'with.db');
  await snapshot(file);
  const db=new DatabaseSync(file);
  try {
    db.exec("PRAGMA wal_autocheckpoint=0; UPDATE library_series SET cover_uri=NULL,external_ids='{}'");
    const result=await crosscheck(file);
    assert.equal(result.status,'REVIEW');
    assert.equal(result.includedWal,true);
    assert.equal(result.agree && result.unchanged,true);
    assert.equal(result.independently.withoutBangumi,1);
    assert.equal(result.audit.review.missingCovers,1);
  } finally { db.close(); }
});
test('MCP failure surfaces the tool and reason without echoing arguments',async()=>{
  await withServer(()=>{},async(_,call)=>{
    await assert.rejects(call('vela_mpv_log',undefined,{logPath:join(tmp,'secret')}),
      {message:'vela_mpv_log_ENOENT'});
  });
});
test('brief CLI stores evidence with no raw filenames, no PASS from missing content',()=>{
  const r=cli(['trace','frames.json','--brief']);
  assert.equal(r.exit,0);
  assert.equal(r.timeline,undefined);
  assert.match(r.run,/^runs\/trace-[0-9a-f-]{36}$/);
  const dir=join(import.meta.dirname,r.run);
  try {
    for(const f of ['manifest.json','environment.json','metrics.json','assertions.json','report.md'])
      assert.ok(existsSync(join(dir,'report',f)));
  } finally {rmSync(dir,{recursive:true});}
  assert.equal(cli(['trace',join(tmp,'absent')]).code,'ENOENT');
  assert.equal(verdict([]),'FAIL');
  assert.equal(verdict([{status:'NOT_RUN'}]),'NOT_RUN');
  assert.throws(()=>archive(tmp,{assertions:[]}),/invalid_assertions/);
});
test('missing tools diagnosed without changing host configuration',()=>{
  const r=cli(['env'],{...process.env,PATH:'',Path:''});
  assert.equal(r.exit,1);
  assert.equal(r.checks.pwsh,false);
  assert.equal(r.checks.mcp,true);
  assert.ok(r.missing.includes('flutter') && r.missing.includes('dart'));
});
test('diff map locates dynamic areas and keeps all full-frame failures',async()=>{
  const [a,b,out]=['a','b','out'].map(name=>join(tmp,name));
  mkdirSync(a);mkdirSync(b);
  for(const dir of [a,b])writeFileSync(join(dir,'a.png'),png(Array.from({length:10},(_,i)=>
    [[0,i===8 && dir===b?1:0,0]])));
  const d=await difference(a,b,out);
  assert.equal(d.status,'FAIL');
  assert.deepEqual(d.items[0].regions,{top:0,center:0,bottom:1});
  assert.equal(decodePng(readFileSync(join(out,'diff-0.png'))).rgb[24],255);
});
