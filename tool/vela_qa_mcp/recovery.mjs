import { mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { withServer } from './scenario.mjs';
import { preflight } from './live.mjs';
import { qaExe,save } from './evidence.mjs';
import { requireThat } from './metrics.mjs';

const dir=join(import.meta.dirname,'runs','recovery-'+Date.now());
mkdirSync(dir);
const checks=[];
const alive=pid=>{try {process.kill(pid,0);return true;}catch(e){if(e.code==='ESRCH')return false;throw e;}};
for (const mode of ['worker_exit','server_exit']) {
  preflight();
  await withServer(()=>{},async(client,call,transport)=>{
    const {pid}=await call('vela_session','start',{isolated:true,bridge:true,exePath:qaExe});
    try {
      const home=await call('vela_action','wait_until',{field:'initialized',equals:true,timeoutMs:12000});
      requireThat(home.initialized,'not_ready');
      const timeout=await client.callTool({name:'vela_action',arguments:{
        action:'wait_until',field:'mediaVisible',equals:true,timeoutMs:150}});
      requireThat(timeout.structuredContent?.error==='timeout','bridge_timeout_not_observed');
      const missing=await client.callTool({name:'vela_action',arguments:{
        action:'open_media',path:join(dir,'missing.mp4')}});
      requireThat(missing.structuredContent?.error==='invalid_arguments','missing_not_rejected');
      process.kill(mode==='worker_exit'?pid:transport.pid,'SIGKILL');
      for (let i=0;i<100 && alive(pid);i++) await sleep(120);
      if(mode==='worker_exit') {
        await sleep(250);
        requireThat(!(await call('vela_session','status')).running,'stale_session');
      }
      checks.push({mode,stopped:!alive(pid),timeout:true,missing:true});
    } finally {
      if (transport.pid && alive(pid)) await call('vela_session','stop');
    }
  },{env:{TMP:dir,TEMP:dir}});
}
const result={status:checks.length===2 && checks.every(c=>c.stopped)?'PASS':'FAIL',checks};
save(join(dir,'result.json'),result);
console.log(result);
if (result.status!=='PASS') process.exitCode=1;
