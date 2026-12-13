import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm, writeFile, unlink } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { parseBench } from './checks.mjs';

const client = new Client({ name: 'probe', version: '1' });
const root = await mkdtemp(join(tmpdir(), 'vela-test-'));
const call = async (name, args = {}) =>
  (await client.callTool({ name: 'vela_' + name, arguments: args })).structuredContent;
test.before(() => client.connect(new StdioClientTransport({
  command: process.execPath, args: [join(import.meta.dirname, 'index.mjs')],
})));
test.after(async () => {
  await client.close();
  await rm(root, { recursive: true });
});
test('stdio inventory and offline QA', async () => {
  const { tools } = await client.listTools();
  assert.deepEqual(tools.map(t => t.name), ['session','capture','mpv_log','bench_cold_start',
    'sentinels','package_audit','state','action'].map(n => 'vela_' + n));
  console.log('inventory bytes', Buffer.byteLength(JSON.stringify(tools)));
  assert.ok(JSON.stringify(tools).length < 4000);
  assert.equal((await call('state')).error, 'bridge_unavailable');
  assert.equal((await call('action', { action: 'play_pause' })).error, 'bridge_unavailable');
  assert.equal((await call('session', { action: 'status' })).running, false);
});
test('surface modes, nits, independent severity and failure hits', async () => {
  const logPath = join(root, 'mpv.log');
  await writeFile(logPath, [
    '[v] Picked surface configuration 6: VK_COLOR_SPACE_SRGB_NONLINEAR_KHR',
    '[v] Picked surface configuration 2: VK_COLOR_SPACE_HDR10_ST2084_EXT',
    '[v] Dynamic tone map target: 203.5 nits',
    '[w] cudaError 700',
    '[e][vf] Disabling filter @aji because it has failed',
  ].join('\n'));
  const r = await call('mpv_log', { logPath, tailLines: 1 });
  assert.deepEqual(r.surface.map(s => s.mode), ['SDR','HDR']);
  assert.deepEqual(r.targetNits, [203.5]);
  assert.equal(r.cudaErrors[0].line, 4);
  assert.equal(r.disabledAji[0].line, 5);
  assert.equal(r.tail.length, 1);
  assert.equal(r.errors, 1);
});
test('same length tamper, missing file, no overwrite', async () => {
  const file = join(root, 'runtime.json');
  const args = { paths: [file], action: 'snapshot' };
  await writeFile(file, 'ABC');
  assert.ok((await call('sentinels', args)).snapshot);
  assert.equal((await call('sentinels', args)).code, 'EEXIST');
  const status = async () => (await call('sentinels', { ...args, action: 'verify' })).results[0].status;
  assert.equal(await status(), 'UNCHANGED');
  await writeFile(file, 'ACB');
  assert.equal(await status(), 'MODIFIED');
  await unlink(file);
  assert.equal(await status(), 'MISSING');
});
test('audit ignores case, bench preserves missing warm P95', async () => {
  const audit = () => call('package_audit', { targetDir: root });
  assert.equal((await audit()).status, 'PASS');
  for (const name of ['AJI.dll','nvinfer_10.dll','net.ONNX','a.engine','a.trt','a.7z','.qoder','uosc_danmaku.conf'])
    await writeFile(join(root, name), '');
  assert.equal((await audit()).hits.length, 8);
  const b = parseBench('{"run":1}\nappFirstFrameMs n=0 median=NA P95=NA\nprocessWallMs n=1 median=2 P95=2');
  assert.equal(b.summary.processWallMs.p95, 2);
  assert.equal(b.summary.appFirstFrameMs.p95, null);
});
