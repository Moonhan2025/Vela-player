import { AjvJsonSchemaValidator } from '@modelcontextprotocol/sdk/validation/ajv';
import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { randomUUID } from 'node:crypto';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { auditPackage, parseBench, parseLog, pixelDiff, sentinels } from './checks.mjs';
import { mockNas } from './mock_nas.mjs';
import { runArchGuard as guard } from './arch_guard.mjs';
import { manage, capture, proxy, exe, runner, ps } from './session.mjs';

const str = { type: 'string', minLength: 1 }, bool = { type: 'boolean' };
const list = items => ({ type: 'array', items });
const int = (minimum, maximum) => ({ type: 'integer', minimum, maximum });
const choice = words => ({ type: 'string', enum: words.split(' ') });
const snapshot = join(tmpdir(), 'vela-' + randomUUID() + '.json');
const validator = new AjvJsonSchemaValidator();
const handlers = new Map(), tools = [];
function register(name, description, properties, required, handler) {
  const inputSchema = { type: 'object', properties, required, additionalProperties: false };
  tools.push({ name, description, inputSchema });
  handlers.set(name, { handler, validate: validator.getValidator(inputSchema) });
}
register('vela_session', 'Start only with absolute QA exePath, isolated:true, bridge:true. Default may run ordinary Release.', {
  action: choice('start stop status'), exePath: str, isolated: bool, mpvLogFile: str, bridge: bool,
}, ['action'], manage);
register('vela_capture', 'Foreground PNG. Region = x,y,w,h relative pixels.', {
  outputPath: str, mode: choice('window region'), region: list({ type: 'integer' }), sampleStats: bool,
}, ['outputPath'], capture);
register('vela_mpv_log', 'Surface, nits, failures and tail.', {
  logPath: str, tailLines: int(0, 500),
}, ['logPath'], parseLog);
register('vela_bench_cold_start', 'Unisolated cold start. Default may run ordinary Release. Never run in a real user profile.', {
  runs: int(1, 100), exePath: str, extraArgs: list(str),
}, [], async ({ runs = 5, exePath = exe, extraArgs = [] }) => {
  const args = ['-Runs', String(runs), '-ExePath', resolve(exePath)];
  for (let i = 0; i < extraArgs.length; i++) {
    const key = extraArgs[i];
    if (key === '-Warmup') args.push(key);
    else if (key === '-MediaPath' && extraArgs[i+1]) args.push(key, resolve(extraArgs[++i]));
    else if (key === '-TimeoutSeconds' && /^[1-9]\d{0,2}$/.test(extraArgs[i+1])) args.push(key, extraArgs[++i]);
    else return { error: 'invalid_bench_args' };
  }
  return parseBench(await ps('apps/vela_desktop/scripts/bench_cold_start.ps1', args, 0));
});
register('vela_sentinels', 'Snapshot or compare files.', {
  action: choice('snapshot verify'), paths: { ...list(str), minItems: 1 }, snapshotPath: str,
}, ['action','paths'], a => sentinels({ snapshotPath: snapshot, ...a }));
register('vela_package_audit', 'Audit artifacts.', {
  targetDir: str, runGates: bool, runArchGuard: bool, scanOnly: bool,
}, [], async ({ targetDir = runner, runGates, runArchGuard, scanOnly }) => {
  const audit = await auditPackage(resolve(targetDir), scanOnly).catch(e => ({
    scope: scanOnly ? 'scanOnly' : 'release', releaseStatus: scanOnly ? 'NOT_RUN' : 'FAIL',
    hits: [e.code === 'ENOENT' ? 'missing Release' : 'unreadable Release'],
    code: 'artifact_scan_failed',
  })), gates = {};
  const archGuard = runArchGuard ? guard() : undefined;
  if (runGates) for (const name of ['sqlite_assets','uosc_retire']) {
    gates[name] = await ps('packaging/test_' + name + '_gate.ps1', [], 120000)
      .then(() => 'PASS', () => 'FAIL');
  }
  const failed = audit.hits.length || archGuard?.status === 'FAIL' || Object.values(gates).includes('FAIL');
  if (failed && !scanOnly) audit.releaseStatus = 'FAIL';
  const status = failed ? 'FAIL' : scanOnly ? 'PASS' : audit.releaseStatus;
  return { status, ...audit, gates, archGuard };
});
register('vela_state', 'QA state.', {}, [], () => proxy());
register('vela_action', 'QA action. wait_until uses field and equals.', {
  action: choice('open_media close_media play_pause seek_ms set_quality_slot set_rate toggle_fullscreen poll_telemetry wait_until'),
  path: str, ms: int(0, Number.MAX_SAFE_INTEGER), slot: { type: 'integer' }, rate: { type: 'number' },
  field: str, equals: { type: ['boolean','number','string'] }, timeoutMs: int(1, 30000),
}, ['action'], proxy);
register('vela_mock_nas', 'Fake WebDAV/Emby/Jellyfin NAS with fault injection.', {
  action: choice('start stop status set_fault reset_state'),
  mediaRoot: str,
  sampleVideoPath: str,
  fault: choice('none auth_401 http_500 missing_404 redirect_302 slow_bytes timeout drop_connection'),
  scope: choice('all webdav emby jellyfin'),
  delayMs: int(0, 30000),
}, ['action'], mockNas);
register('vela_pixel_diff', 'Read-only 8-bit PNG pixel diff.', {
  baselinePath: str, candidatePath: str,
  roi: {
    type: 'object',
    properties: {
      x: int(0, Number.MAX_SAFE_INTEGER), y: int(0, Number.MAX_SAFE_INTEGER),
      width: int(1, Number.MAX_SAFE_INTEGER), height: int(1, Number.MAX_SAFE_INTEGER),
    },
    required: ['x', 'y', 'width', 'height'],
    additionalProperties: false,
  },
}, ['baselinePath', 'candidatePath'], ({ baselinePath, candidatePath, roi }) =>
  pixelDiff({ baselinePath: resolve(baselinePath), candidatePath: resolve(candidatePath), roi }));

const server = new Server({ name: 'vela-qa', version: '0.5.0' }, { capabilities: { tools: {} } });
server.setRequestHandler(ListToolsRequestSchema, () => ({ tools }));
server.setRequestHandler(CallToolRequestSchema, async ({ params }) => {
  const name = params.name, args = params.arguments ?? {};
  const tool = handlers.get(name);
  let result;
  try {
    result = tool?.validate(args).valid
      ? await tool.handler(args) : { error: 'invalid_arguments' };
  } catch (e) {
    result = { error: 'operation_failed', code: e.code ?? 'failed' };
  }
  return { content: [{ type: 'text', text: JSON.stringify(result) }], structuredContent: result, isError: !!result.error };
});
server.onclose = () => {
  void manage({ action: 'stop' }).catch(() => {});
  void mockNas({ action: 'stop' }).catch(() => {});
};
await server.connect(new StdioServerTransport());
