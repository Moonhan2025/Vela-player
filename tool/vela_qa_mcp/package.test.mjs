import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { decodePng } from './checks.mjs';
import { rawPng } from './fixtures.mjs';

const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const artifacts = ['vela_desktop.exe', 'data/app.so', 'libmpv-2.dll',
  'flutter_windows.dll', 'data/icudtl.dat', 'sqlite3.dll'];

async function workspace(t) {
  const root = await mkdtemp(join(tmpdir(), 'vela-package-'));
  t.after(() => rm(root, { recursive: true }));
  return root;
}

async function sample(root, options = {}) {
  const targetDir = join(root, 'release');
  await mkdir(join(targetDir, 'data'), { recursive: true });
  const files = {};
  for (const name of artifacts) {
    if (name === options.omit) continue;
    const bytes = name === 'data/app.so' && options.qaMarker
      ? Buffer.concat([Buffer.alloc(65531), Buffer.from('VELA_TEST_BRIDGE_PORT')]) : name;
    await writeFile(join(targetDir, name), bytes);
    files[name] = sha(bytes);
  }
  const path = join(root, 'receipt.json');
  const text = JSON.stringify({ schema: 1, build: 'windows-release',
    define: 'VELA_TEST_BRIDGE=false', files, ...options.receipt });
  await writeFile(path, text);
  return { targetDir, env: { VELA_RELEASE_RECEIPT: path, VELA_RELEASE_RECEIPT_SHA256: sha(text) } };
}

async function withAudit(env, exercise) {
  const client = new Client({ name: 'package-check', version: '1' });
  try {
    await client.connect(new StdioClientTransport({ command: process.execPath,
      args: [join(import.meta.dirname, 'index.mjs')], env }));
    const tools = (await client.listTools()).tools;
    assert.equal(tools.length, 10);
    assert.ok(JSON.stringify(tools).length < 4500);
    await exercise(async (targetDir, args = {}) => {
      const reply = await client.callTool({ name: 'vela_package_audit', arguments: { targetDir, ...args } });
      assert.ok(!reply.isError, JSON.stringify(reply.structuredContent));
      return reply.structuredContent;
    });
  } finally { await client.close(); }
}

test('DT06 empty directory fails even with a passing architecture guard', async t => {
  const root = await workspace(t);
  await withAudit({}, async audit => {
    const result = await audit(root, { runArchGuard: true });
    assert.equal(result.archGuard.status, 'PASS');
    assert.equal(result.status, 'FAIL');
    assert.equal(result.releaseStatus, 'FAIL');
    assert.ok(result.missing.includes('data/app.so'));
  });
});

test('DT06 scanOnly never certifies release isolation', async t => {
  const root = await workspace(t);
  await withAudit({}, async audit => {
    const result = await audit(root, { scanOnly: true });
    assert.equal(result.status, 'PASS');
    assert.equal(result.releaseStatus, 'NOT_RUN');
    assert.equal(result.scope, 'scanOnly');
    await writeFile(join(root, 'model.ONNX'), 'model');
    assert.equal((await audit(root, { scanOnly: true })).status, 'FAIL');
  });
});

test('DT06 a complete tree and unpinned self-report cannot prove Bridge is off', async t => {
  const root = await workspace(t);
  const { targetDir, env } = await sample(root);
  await withAudit({ VELA_RELEASE_RECEIPT: env.VELA_RELEASE_RECEIPT }, async audit => {
    const result = await audit(targetDir);
    assert.equal(result.status, 'REVIEW');
    assert.equal(result.releaseStatus, 'REVIEW');
  });
});

test('DT06 trusted release checks EXE, AOT, runtime, extra files and banned model', async t => {
  const root = await workspace(t);
  const { targetDir, env } = await sample(root);
  await withAudit(env, async audit => {
    const good = await audit(targetDir);
    assert.equal(good.status, 'PASS');
    assert.equal(good.releaseStatus, 'PASS');
    assert.equal(good.scope, 'release');
    for (const name of artifacts) {
      await writeFile(join(targetDir, name), 'tampered');
      assert.equal((await audit(targetDir)).status, 'FAIL', name);
      await writeFile(join(targetDir, name), name);
    }
    await writeFile(join(targetDir, 'unlisted.dll'), 'extra');
    assert.equal((await audit(targetDir)).status, 'FAIL');
    await writeFile(join(targetDir, 'model.onnx'), 'model');
    const banned = await audit(targetDir);
    assert.equal(banned.status, 'FAIL');
    assert.deepEqual(banned.hits, ['model.onnx']);
  });
});

for (const [label, options] of [
  ['missing AOT', { omit: 'data/app.so' }],
  ['QA marker split across read boundary even with a matching receipt', { qaMarker: true }],
  ['QA build', { receipt: { define: 'VELA_TEST_BRIDGE=true' } }],
  ['missing define', { receipt: { define: undefined } }],
  ['wrong receipt digest', { badDigest: true }],
]) test('DT06 reject ' + label, async t => {
  const { targetDir, env } = await sample(await workspace(t), options);
  if (options.badDigest) env.VELA_RELEASE_RECEIPT_SHA256 = '0'.repeat(64);
  await withAudit(env, async audit => assert.equal((await audit(targetDir)).status, 'FAIL'));
});

test('DT08 visual CLI rejects surplus and truncated rows even with valid CRCs', async t => {
  const root = await workspace(t);
  const dirs = ['a', 'b'].map(name => join(root, name));
  for (const dir of dirs) await mkdir(dir);
  for (const [name, length] of [['surplus', 8], ['truncated', 3], ['same', 4]]) {
    const file = name + '.png';
    await writeFile(join(dirs[0], file), rawPng(1, 1, Buffer.alloc(4)));
    await writeFile(join(dirs[1], file), rawPng(1, 1, Buffer.alloc(length)));
  }
  await writeFile(join(dirs[0], 'one.png'), rawPng(1, 1, Buffer.alloc(4)));
  await writeFile(join(dirs[1], 'one.png'), rawPng(1, 1, Buffer.from([0, 0, 1, 0])));
  const result = spawnSync(process.execPath, [join(import.meta.dirname, 'dev.mjs'), 'visual', ...dirs],
    { encoding: 'utf8', windowsHide: true });
  assert.equal(result.status, 1);
  const report = JSON.parse(result.stdout);
  const byName = Object.fromEntries(report.items.map(item => [item.name, item]));
  assert.equal(byName['surplus.png'].code, 'invalid_png');
  assert.equal(byName['truncated.png'].code, 'invalid_png');
  assert.equal(byName['same.png'].status, 'PASS');
  assert.equal(byName['one.png'].maxAbsDiff, 1);
  assert.equal(report.failed, 3);
});

test('DT08 odd-width RGB scanlines decode for filters 0 through 4', () => {
  // A flat image of value 10. Predictors differ only at row starts.
  const raw = Buffer.concat([0, 1, 2, 3, 4].map(filter => Buffer.from([
    filter, ...Array(3).fill([10, 10, 0, 5, 0][filter]), ...Array(6).fill(filter ? 0 : 10),
  ])));
  const { rgb } = decodePng(rawPng(3, 5, raw));
  assert.deepEqual([...rgb], Array(45).fill(10));
});

test('DT08 reject implausible pixel count before inflate', () => {
  assert.throws(() => decodePng(rawPng(0xffffffff, 0xffffffff, Buffer.alloc(0))),
    { code: 'invalid_png', message: /limit/ });
});
