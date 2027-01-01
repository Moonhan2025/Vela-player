import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';

export function isolatedEnv(dir) {
  const temp = join(dir, 'tmp');
  mkdirSync(temp, { recursive: true });
  const env = { HOME: dir, USERPROFILE: dir, LOCALAPPDATA: dir, APPDATA: dir, CODEX_HOME: dir,
    TEMP: temp, TMP: temp, TMPDIR: temp, OPENAI_BASE_URL: 'http://127.0.0.1:1/v1',
    NO_PROXY: 'localhost,127.0.0.1', DO_NOT_TRACK: '1' };
  for (const key of ['PATH', 'PATHEXT', 'SystemRoot', 'ComSpec', 'SystemDrive', 'WINDIR',
    'ProgramFiles', 'ProgramData', 'PROCESSOR_ARCHITECTURE']) {
    if (process.env[key]) env[key] = process.env[key];
  }
  return env;
}

// Native local app-server RPC. No turn/start, model, credential or active account.
export async function codexProbe(cwd, expected, countCall = () => {}) {
  const report = { load: 'NOT_RUN', call: 'NOT_RUN', mode: 'isolated_app_server' };
  const env = isolatedEnv(cwd);
  const server = 'vela_qa';
  const config = ['check_for_update_on_startup = false', '[analytics]', 'enabled = false',
    '[mcp_servers.vela_qa]', 'command = ' + JSON.stringify(process.execPath),
    'args = ' + JSON.stringify([join(import.meta.dirname, 'index.mjs')])];
  writeFileSync(join(cwd, 'config.toml'), config.join('\n'), { flag: 'wx' });
  const child = spawn('codex', ['app-server', '--listen', 'stdio://'], {
    cwd, env, stdio: ['pipe', 'pipe', 'ignore'], windowsHide: true,
  });
  let pending, id = 0, phase = 'launch';
  const closed = new Promise(resolve => {
    child.once('error', () => { if (!child.pid) resolve(true); });
    child.once('exit', () => {
      pending?.reject(Error('closed'));
      resolve(true);
    });
  });
  child.stdin.on('error', () => pending?.reject(Error('stdin')));
  const lines = createInterface({ input: child.stdout });
  lines.on('line', line => {
    let data;
    try { data = JSON.parse(line); } catch { return; }
    if (!pending || data.method || data.id !== id) return;
    if (data.error) {
      if (Number.isInteger(data.error.code)) report.rpcCode = data.error.code;
      pending.reject(Error('rpc_error'));
    } else pending.resolve(data.result);
  });
  const send = body => child.stdin.write(JSON.stringify(body) + '\n');
  async function rpc(method, params) {
    phase = method;
    countCall('codexRpc');
    let timer;
    try {
      return await new Promise((resolve, reject) => {
        pending = { resolve, reject };
        timer = setTimeout(() => reject(Error('deadline')), 15000);
        send({ id: ++id, method, params });
      });
    } finally { clearTimeout(timer); pending = undefined; }
  }
  try {
    await once(child, 'spawn');
    const init = await rpc('initialize', { clientInfo: { name: 'vela_probe', version: '1' },
      capabilities: { experimentalApi: true, requestAttestation: false } });
    report.version = init.userAgent?.match(/\b\d+\.\d+\.\d+(?:-[\w.]+)?/)?.[0] ?? null;
    send({ method: 'initialized', params: {} });
    const started = await rpc('thread/start', { cwd, ephemeral: true, sandbox: 'read-only' });
    const threadId = started.thread.id;
    let entry;
    for (let i = 0; i < 12; i++) {
      const result = await rpc('mcpServerStatus/list', { threadId, serverName: server });
      entry = result.data.find(s => s.name === server);
      if (entry?.tools?.vela_mock_nas) break;
      await sleep(250);
    }
    report.toolCount = Object.keys(entry?.tools ?? {}).length;
    report.load = report.toolCount === expected.length && expected.every(name => Object.hasOwn(entry.tools, name)) ? 'PASS' : 'FAIL';
    if (report.load === 'PASS') {
      const r = await rpc('mcpServer/tool/call', {
        threadId, server, tool: 'vela_mock_nas', arguments: { action: 'status' },
      });
      report.call = !r.isError && r.structuredContent?.running === false ? 'PASS' : 'FAIL';
      report.nasStopped = r.structuredContent?.running === false;
    }
    await rpc('thread/unsubscribe', { threadId });
  } catch (e) {
    if (report.load === 'NOT_RUN') report.load = 'BLOCKED';
    else report.call = 'BLOCKED';
    report.at = phase;
    report.reason = e.code === 'ENOENT' ? 'missing_client' :
      ['rpc_error', 'deadline', 'closed'].includes(e.message) ? e.message : 'client_error';
  } finally {
    child.stdin.end();
    const waitClose = () => Promise.race([closed, sleep(3000, false, { ref: false })]);
    if (!await waitClose() && child.pid && child.exitCode === null) {
      report.forced = true;
      child.kill();
    }
    report.closed = await waitClose();
    lines.close();
    child.stdout.destroy();
  }
  return report;
}
