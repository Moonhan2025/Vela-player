import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { delimiter, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as sleep } from 'node:timers/promises';
import { withServer } from './scenario.mjs';
import { noListener } from './network.mjs';
import { codexProbe, isolatedEnv } from './clients-codex.mjs';

const names = ['session', 'capture', 'mpv_log', 'bench_cold_start', 'sentinels',
  'package_audit', 'state', 'action', 'mock_nas', 'pixel_diff'].map(s => 'vela_' + s);
const installed = command => (process.env.PATH ?? '').split(delimiter).some(dir =>
  (process.platform === 'win32' ? ['.exe', '.cmd', '.bat'] : ['']).some(ext =>
    dir && existsSync(join(dir, command + ext))));

// No client settings, server arguments or unrelated server identifiers are returned.
export function inspectConfigs(home) {
  const probe = relative => {
    try {
      const body = readFileSync(join(home, relative), 'utf8').replace(/^\uFEFF/, '');
      if (relative.endsWith('.toml')) {
        return /^\s*\[mcp_servers\.["']?vela_qa["']?\]/mi.test(body)
          ? 'entry_requires_validation' : 'no_standard_entry';
      }
      const config = JSON.parse(body);
      return Object.hasOwn(config?.mcpServers ?? {}, 'vela_qa')
        ? 'entry_requires_validation' : 'no_standard_entry';
    } catch (e) {
      return e.code === 'ENOENT' ? 'missing_file' : 'unreadable';
    }
  };
  return { codex: probe('.codex/config.toml'), antigravity: probe('.gemini/config/mcp_config.json'),
    qoder: probe('.qoder/settings.json'), qoderCN: probe('.qoder-cn/settings.json') };
}

export async function probeSdk(cwd, countCall = () => {}) {
  const checks = [];
  const check = (name, ok) => checks.push({ name, status: ok ? 'PASS' : 'FAIL' });
  const log = 'sample \u4e2d\u6587.log';
  writeFileSync(join(cwd, log), '[error] synthetic\n', { flag: 'wx' });
  const env = isolatedEnv(cwd);
  const options = { cwd, env: { ...env, PATH: '', PATHEXT: '' } };
  let nasPort;
  for (const attempt of [1, 2]) {
    await withServer(countCall, async (client, call, transport) => {
      countCall('listTools');
      const { tools } = await client.listTools({}, { timeout: 5000 });
      check('inventory_' + attempt, tools.length === names.length &&
        tools.every((t, i) => t.name === names[i]) && JSON.stringify(tools).length < 4500);
      const result = await call('vela_mpv_log', undefined, { logPath: log, tailLines: 0 });
      check('unicode_relative_path_' + attempt, result.errors === 1 && result.tail.length === 0);
      const nas = await call('vela_mock_nas', 'status');
      check('initially_stopped_' + attempt, nas.running === false);
      if (attempt === 1) {
        for (const [name, args, error, code] of [
          ['vela_mock_nas', { action: 'unknown' }, 'invalid_arguments'],
          ['vela_state', {}, 'bridge_unavailable'],
          ['vela_mpv_log', { logPath: 'gone.log' }, 'operation_failed', 'ENOENT'],
        ]) {
          countCall(name);
          const r = await client.callTool({ name, arguments: args }, undefined, { timeout: 5000 });
          check(error, r.isError === true && r.structuredContent?.error === error &&
            (!code || r.structuredContent?.code === code));
        }
        const started = await call('vela_mock_nas', 'start');
        if (!Number.isInteger(started.port) || !Number.isInteger(transport.pid)) throw Error('no_owned_nas');
        nasPort = started.port;
        // This SDK transport owns the new Node child. Never select a process by name.
        process.kill(transport.pid, 'SIGKILL');
        for (let i = 0; i < 100 && transport.pid; i++) await sleep(20);
        check('interrupted_owned_child', !transport.pid);
        countCall('http');
        check('interrupted_port_released', await noListener(nasPort));
      }
    }, attempt === 1 ? options : { cwd, env });
  }
  return { status: checks.every(c => c.status === 'PASS') ? 'PASS' : 'FAIL', checks };
}

export async function clients(countCall = () => {}) {
  const dir = join(import.meta.dirname, 'runs');
  mkdirSync(dir, { recursive: true });
  const scratch = mkdtempSync(join(dir, 'clients-\u63a2\u6d4b '));
  const result = {
    status: 'REVIEW', userConfig: inspectConfigs(homedir()),
    path: Object.fromEntries(['node', 'pwsh', 'git', 'flutter', 'dart', 'codex', 'agy', 'qodercli']
      .map(name => [name, installed(name)])),
    currentDesktop: 'NOT_RUN',
  };
  try {
    try { result.sdk = await probeSdk(scratch, countCall); }
    catch { result.sdk = { status: 'FAIL', code: 'sdk_probe_incomplete' }; }
    try { result.codex = await codexProbe(join(scratch, 'codex'), names, countCall); }
    catch { result.codex = { load: 'BLOCKED', call: 'NOT_RUN', reason: 'native_probe_unavailable' }; }
    for (const [key, cli] of [['antigravity', 'agy'], ['qoder', 'qodercli']]) {
      result[key] = { load: 'BLOCKED', call: 'NOT_RUN',
        reason: installed(cli) ? 'native_no_model_probe_unverified' : 'cli_not_on_path' };
    }
    if (result.sdk.status === 'FAIL' || result.codex.load === 'FAIL' ||
        result.codex.call === 'FAIL' || result.codex.closed === false || result.codex.forced) result.status = 'FAIL';
  } finally {
    // Windows may release app-server SQLite handles after the child exit event.
    for (let attempt = 0; attempt < 30; attempt++) {
      try {
        rmSync(scratch, { recursive: true, force: true });
        result.cleanup = 'PASS';
        break;
      } catch (e) {
        if (attempt < 29) await sleep(250);
        else { result.status = 'FAIL'; result.cleanup = 'FAIL'; result.cleanupError = e.code; }
      }
    }
  }
  return result;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const result = await clients();
  console.log(JSON.stringify(result));
  process.exitCode = result.status === 'FAIL' ? 1 : 2;
}
