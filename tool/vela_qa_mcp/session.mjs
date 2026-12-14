import { execFile, spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { mkdtemp, stat } from 'node:fs/promises';
import { request } from 'node:http';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { promisify } from 'node:util';

const root = resolve(import.meta.dirname, '../..');
const host = '127.0.0.1';
// The SDK's Windows stdio allowlist omits PATHEXT. Nested PowerShell
// invocations in the existing gates need it to resolve pwsh.exe.
const childEnv = () => ({
  ...process.env,
  PATHEXT: process.env.PATHEXT || '.COM;.EXE;.BAT;.CMD',
});
export const runner = join(root, 'apps/vela_desktop/build/windows/x64/runner/Release');
export const exe = join(runner, 'vela_desktop.exe');
export const ps = async (script, args = [], timeout = 30000) =>
  (await promisify(execFile)('pwsh', ['-NoProfile', '-NonInteractive', '-File',
    resolve(root, script), ...args], { windowsHide: true, timeout, env: childEnv() })).stdout;

let session, changing = false;
async function allocate() {
  const socket = createServer();
  socket.listen(0, host);
  await once(socket, 'listening');
  const port = socket.address().port;
  await new Promise(resolve => socket.close(resolve));
  return { port, token: randomBytes(32).toString('hex') };
}
function status() {
  return session ? { running: true, pid: session.child.pid, exePath: session.path,
    isolatedRoot: session.dir, bridgeRequested: !!session.auth } : { running: false };
}
async function stop() {
  const active = session;
  if (!active) return status();
  const { child } = active;
  await ps('tool/vela_qa_mcp/window.ps1', ['-ProcessId', String(child.pid), '-Close'])
    .catch(() => {});
  const forced = session === active;
  if (forced) {
    child.kill();
    await once(child, 'exit', { signal: AbortSignal.timeout(5000) });
  }
  return { ...status(), forced };
}
export async function manage(a) {
  if (a.action === 'status') return status();
  if (changing) return { error: 'session_busy' };
  changing = true;
  try {
    if (a.action === 'stop') return await stop();
    if (session) return { error: 'already_running', ...status() };
    const path = resolve(a.exePath ?? exe);
    if (!(await stat(path)).isFile()) throw Error('exe');
    const env = childEnv();
    for (const key in env) if (/^VELA_TEST_BRIDGE_/i.test(key)) delete env[key];
    const dir = a.isolated ? await mkdtemp(join(tmpdir(), 'vela-qa-')) : undefined;
    if (dir) Object.assign(env, { LOCALAPPDATA: dir, APPDATA: dir, TEMP: dir, TMP: dir });
    if (a.mpvLogFile) env.VELA_MPV_LOG_FILE = resolve(a.mpvLogFile);
    const auth = a.bridge ? await allocate() : null;
    if (auth) Object.assign(env, {
      VELA_TEST_BRIDGE_PORT: String(auth.port), VELA_TEST_BRIDGE_TOKEN: auth.token,
    });
    const child = spawn(path, [], { env, cwd: dirname(path), stdio: 'ignore' });
    child.once('exit', () => { if (session?.child === child) session = undefined; });
    await once(child, 'spawn');
    session = { child, path, dir, auth };
    return status();
  } finally { changing = false; }
}
export async function inspectPng(path) {
  return JSON.parse(await ps('tool/vela_qa_mcp/window.ps1', ['-InspectPath', resolve(path)]));
}
export async function capture({ outputPath, mode = 'window', region, sampleStats = false }) {
  if (!session) return { error: 'no_session' };
  const args = ['-ProcessId', String(session.child.pid), '-OutputPath', resolve(outputPath)];
  if (sampleStats) args.push('-SampleStats');
  if (mode === 'region') {
    if (!region || region.length !== 4) return { error: 'invalid_region' };
    args.push('-Region', region.join(','));
  }
  return JSON.parse(await ps('tool/vela_qa_mcp/window.ps1', args));
}

export async function proxy(action) {
  const active = session;
  const unavailable = { error: 'bridge_unavailable', hint: 'Start a VELA_TEST_BRIDGE=true QA build with bridge:true and wait for startup.' };
  if (!active?.auth) return unavailable;
  // Direct loopback only. Never forward a credential through a proxy or redirect.
  try {
    return await new Promise((resolve, reject) => {
      const req = request({ host, port: active.auth.port, agent: false,
        path: action ? '/action' : '/state', method: action ? 'POST' : 'GET',
        headers: { Authorization: 'Bearer ' + active.auth.token, 'Content-Type': 'application/json' },
        signal: AbortSignal.timeout(action ? 65000 : 3000) }, async res => {
        try {
          let body = '';
          res.setEncoding('utf8');
          for await (const part of res) {
            body += part;
            if (body.length > 65536) throw Error('size');
          }
          resolve(session === active && [200,400,404,408,409,500].includes(res.statusCode)
            ? JSON.parse(body) : unavailable);
        } catch (e) { reject(e); }
      });
      req.on('error', reject);
      req.end(action ? JSON.stringify(action) : undefined);
    });
  } catch { return unavailable; }
}
