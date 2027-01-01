import { test } from 'node:test';
import assert from 'node:assert/strict';
import { fork, spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';

// Exercise the real Windows parent/child handle checks with our own headless Node worker.
// Change the expected path and record the orphan branch in a private test copy. Never redirect production watch.ps1.
test('Windows watcher reaps a headless test worker after its own Node parent dies',
  {skip:process.platform!=='win32',timeout:35000},async()=>{
  const base=join(import.meta.dirname,'runs');
  mkdirSync(base,{recursive:true});
  const root=mkdtempSync(join(base,'watch-'));
  const probe=join(root,'probe.mjs');
  const check=join(root,'watch.ps1');
  const script=readFileSync(join(import.meta.dirname,'watch.ps1'),'utf8');
  const copy=script.replace(/^\$expected=.*$/m,()=>"$expected=$env:VELA_TEST_NODE");
  assert.notEqual(copy,script);
  writeFileSync(check,copy.replace('if ($parent.HasExited) {',()=>`if ($parent.HasExited) {
    Set-Content -LiteralPath (Join-Path $PSScriptRoot 'orphan') -Value 'observed'`));
  writeFileSync(probe,`
    import { spawn } from 'node:child_process';
    const worker=spawn(process.execPath,['-e','setTimeout(()=>{},23000)'],{stdio:'ignore',windowsHide:true,detached:true});
    worker.once('spawn',()=>process.send({pid:worker.pid}));
    process.once('disconnect',()=>worker.kill());
    setTimeout(()=>worker.kill(),24000).unref();
  `);
  const parent=fork(probe,[check],{env:{...process.env,VELA_TEST_NODE:process.execPath},windowsHide:true});
  try {
    const [start]=await once(parent,'message',{signal:AbortSignal.timeout(10000)});
    // Keep this monitor outside the worker's Windows job to observe parent loss.
    const guard=spawn('pwsh',['-NoProfile','-NonInteractive','-File',check,
      '-Owner',String(parent.pid),'-Child',String(start.pid)],
      {windowsHide:true,env:{...process.env,VELA_TEST_NODE:process.execPath}});
    const ready=await Promise.race([
      once(guard.stdout,'data').then(([b])=>b.toString().trim()),
      once(guard,'exit').then(()=>null),
    ]);
    assert.equal(ready,'ready');
    process.kill(start.pid,0);
    const exited=once(parent,'exit');
    parent.kill('SIGKILL');
    await exited;
    const stopped=()=>{
      try {process.kill(start.pid,0);return false;}
      catch(e){if(e.code==='ESRCH')return true;throw e;}
    };
    for(let i=0;i<125 && !stopped();i++) await delay(100);
    assert.ok(stopped(),'orphan worker');
    assert.equal(readFileSync(join(root,'orphan'),'utf8').trim(),'observed');
  } finally {
    if(parent.connected) parent.disconnect();
    rmSync(root,{recursive:true,force:true});
  }
});
