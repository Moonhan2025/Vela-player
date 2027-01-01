import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { join } from 'node:path';
import { DevError, requireThat } from './metrics.mjs';
import { replay } from './trace.mjs';

export async function withServer(countCall, run, { cwd, env } = {}) {
  const { Client } = await import('@modelcontextprotocol/sdk/client/index.js');
  const { StdioClientTransport } = await import('@modelcontextprotocol/sdk/client/stdio.js');
  const client = new Client({ name: 'vela-dev', version: '0.5.0' });
  const transport = new StdioClientTransport({
    command: process.execPath, args: [join(import.meta.dirname, 'index.mjs')], stderr: 'ignore', cwd, env,
  });
  const options = { timeout: 10000 };
  const call = async (name, action, args = {}) => {
    countCall(name);
    const result = await client.callTool({ name, arguments: action === undefined ? args : { action, ...args } }, undefined, options);
    const reason = result.structuredContent?.code ?? result.structuredContent?.error;
    requireThat(!result.isError && result.structuredContent,
      name + '_' + (/^[a-z0-9_]+$/i.test(reason ?? '') ? reason : 'call_failed'));
    return result.structuredContent;
  };
  try {
    countCall('initialize');
    await client.connect(transport, options);
    return await run(client, call, transport);
  } finally {
    await transport.close();
  }
}

export async function doctor(countCall) {
  const checks = { node: Number(process.versions.node.split('.')[0]) >= 22 };
  const report = { node: process.version, platform: process.platform, checks };
  const version = (async () => {
  try {
    report.pwsh = (await promisify(execFile)('pwsh', ['-NoProfile', '-NonInteractive', '-Command',
      '$PSVersionTable.PSVersion.ToString()'], { windowsHide: true, timeout: 5000, encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'] })).stdout.trim();
    checks.pwsh = Number.parseInt(report.pwsh, 10) >= 7;
  } catch { checks.pwsh = false; }
  })();
  try {
    const { DatabaseSync } = await import('node:sqlite');
    const db = new DatabaseSync(':memory:');
    try { checks.sqlite = db.prepare("SELECT json_valid('{}') AS ok").get().ok === 1; }
    finally { db.close(); }
  } catch { checks.sqlite = false; }
  checks.mcp = false;
  try {
    await withServer(countCall, async (client, call) => {
      countCall('listTools');
      const { tools } = await client.listTools({}, { timeout: 10000 });
      report.toolCount = tools.length;
      report.inventoryChars = JSON.stringify(tools).length;
      const expected = ['session', 'capture', 'mpv_log', 'bench_cold_start', 'sentinels',
        'package_audit', 'state', 'action', 'mock_nas', 'pixel_diff'];
      checks.inventory = tools.length === expected.length && report.inventoryChars < 4500 &&
        expected.every((name, i) => tools[i].name === 'vela_' + name);
      checks.mcp = (await call('vela_mock_nas', 'status')).running === false;
    });
  } catch (e) {
    checks.mcp = false;
    report.mcpError = e.code === 'ERR_MODULE_NOT_FOUND' ? 'sdk_unavailable'
      : checks.inventory === undefined ? 'initialize_or_list_failed' : 'status_or_close_failed';
  }
  await version;
  return { status: Object.values(checks).every(Boolean) ? 'PASS' : 'FAIL', ...report };
}

function reason(e) {
  if(e instanceof DevError) return e.message;
  if(e.name==='TimeoutError' || e.code===-32001) return 'timeout';
  if(e.name==='AbortError') return 'abort';
  return e instanceof TypeError || e.code===-32000 ? 'disconnect' : 'operation_failed';
}
function failed(steps,rows,phase,index,code) {
  const skipped=phase==='validation' ? steps.length : steps.length-Math.max(rows.length,(index??-1)+1);
  return {status:'FAIL',phase,failedIndex:index,code,steps:rows,skipped};
}

async function nas(steps,countCall) {
  const rows=[];
  let failure, index=null, stopped=false, cleanupCode;
  try {
    await withServer(countCall,async (_,call)=>{
      const mock=(action,args)=>call('vela_mock_nas',action,args);
      try {
        const {running,credentials,port}=await mock('start');
        requireThat(running && Number.isInteger(port),'nas_start_failed');
        const basic=Buffer.from(credentials.username+':'+credentials.password).toString('base64');
        for (const [i,step] of steps.entries()) {
          index=i;
          const result=await mock('set_fault',{scope:'webdav',fault:step.fault});
          requireThat(result.fault===step.fault,'fault_not_set');
          countCall('propfind');
          const response=await fetch('http://127.0.0.1:'+port+'/webdav/',{
            method:'PROPFIND',redirect:'error',signal:AbortSignal.timeout(3000),
            headers:{Authorization:'Basic '+basic,Depth:'1'},
          });
          const body=await response.text();
          const ok=response.status===step.expect && (step.expect!==207 || /multistatus/i.test(body));
          rows.push({fault:step.fault,expected:step.expect,actual:response.status,ok});
          if(!ok){ failure=failed(steps,rows,'assertion',i,'unexpected_response');break; }
        }
      } catch(e) {
        failure=failed(steps,rows,index===null?'start':'execution',index,reason(e));
      } finally {
        try {
          stopped=(await mock('stop')).running===false && (await mock('status')).running===false;
          requireThat(stopped,'cleanup_failed');
        } catch(e){ cleanupCode=reason(e); }
      }
    });
  } catch(e) {
    if(rows.length || failure) cleanupCode=reason(e);
    else failure=failed(steps,rows,'initialize',null,reason(e));
  }
  if(cleanupCode) failure??=failed(steps,rows,'cleanup',null,'cleanup_failed');
  return {...(failure??{status:'PASS',steps:rows}),stopped,...(cleanupCode?{cleanupCode}:{})};
}

export async function scenario(spec,frames,countCall) {
  const steps=spec?.steps;
  if(!Array.isArray(steps) || !steps.length || Object.keys(spec).some(k=>!['kind','steps'].includes(k)) ||
    !(spec.kind==='replay' || (spec.kind==='nas' && frames===undefined)))
    return failed(Array.isArray(steps)?steps:[],[],'validation',null,'invalid_scenario');
  let timeline, previous=0, index=null;
  try {
    if(spec.kind==='replay') timeline=replay(frames,countCall);
    for(const [i,step] of steps.entries()){
      index=i;
      if(spec.kind==='nas'){
        requireThat(['none','auth_401','http_500','missing_404'].includes(step?.fault) &&
          Number.isInteger(step.expect) && step.expect>=100 && step.expect<=599 &&
          Object.keys(step).length===2,'invalid_step');
      } else {
        requireThat(Number.isInteger(step?.frame) && step.frame>=previous && step.frame<timeline.length &&
          Object.hasOwn(step,'equals') && Object.keys(step).length===3 &&
          ['boolean','number','string'].includes(typeof step.equals),'invalid_step');
        previous=step.frame;
        requireThat(typeof step.field==='string' && Object.hasOwn(timeline[previous].values,step.field),'missing_field');
      }
    }
  } catch(e) {
    return {...failed(steps,[],'validation',index,reason(e)),cleanup:'NOT_RUN'};
  }
  if(spec.kind==='nas')return nas(steps,countCall);
  const rows=[];
  for(const [i,step] of steps.entries()) {
    countCall('assert');
    const {atMs,values}=timeline[step.frame];
    const actual=values[step.field], ok=actual===step.equals;
    rows.push({frame:step.frame,atMs,field:step.field,actual,ok});
    if(!ok) return failed(steps,rows,'assertion',i,'unexpected_value');
  }
  return {status:'PASS',steps:rows};
}
