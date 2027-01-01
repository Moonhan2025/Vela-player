import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { inspectConfigs, probeSdk } from './clients.mjs';
import { matrix } from './network.mjs';

const runs = join(import.meta.dirname, 'runs');
function scratch(t) {
  mkdirSync(runs, { recursive: true });
  const dir = mkdtempSync(join(runs, 'clients-\u4e2d\u6587 test-'));
  t.after(() => rmSync(dir, { recursive: true }));
  return dir;
}

test('network: all 21 scoped faults actually observed, both peers healthy, all recovered', async () => {
  const counts = {};
  const r = await matrix(name => { counts[name] = (counts[name] ?? 0) + 1; });
  assert.equal(r.status, 'PASS', JSON.stringify(r.checks.filter(c => c.status === 'FAIL')));
  assert.equal(r.player, 'NOT_RUN');
  assert.equal(r.stopped, true);
  assert.equal(counts.http, 91);
  assert.equal(r.checks.length, 133);
  assert.equal(new Set(r.checks.map(c => c.name)).size, r.checks.length);
  for (const scope of ['webdav', 'jellyfin', 'emby']) {
    const cases = r.checks.filter(c => c.name.startsWith(scope + '/'));
    assert.equal(cases.filter(c => c.name.includes('/isolated/')).length, 14);
    assert.equal(cases.filter(c => c.name.includes('/recovery/')).length, 7);
    const outcomes = cases.filter(c => c.name.endsWith('/target/' + scope)).map(c => c.observed);
    assert.deepEqual(outcomes, [401, 500, 404, 302, 200, 'deadline', 'ECONNRESET']);
  }
  assert.doesNotMatch(JSON.stringify(r), /127\.0\.0\.1|test-pass|Authorization|password/);
});

test('SDK: interrupted process closes listener, restart with Chinese path, no user client needed', async t => {
  const result = await probeSdk(scratch(t));
  assert.equal(result.status, 'PASS', JSON.stringify(result.checks));
  assert.equal(result.checks.length, 11);
  assert.doesNotMatch(JSON.stringify(result), /test-pass|Authorization|password/);
});

test('config probe reads only the standard marker and never echoes command, env or unrelated servers', t => {
  const root = scratch(t);
  for (const dir of ['.codex', '.qoder', '.gemini/config']) mkdirSync(join(root, dir), { recursive: true });
  writeFileSync(join(root, '.codex/config.toml'), '[mcp_servers.vela_qa]\ncommand = "SECRET"');
  writeFileSync(join(root, '.qoder/settings.json'), '{"mcpServers":{"SECRET":{"env":{"KEY":"SECRET"}}}}');
  writeFileSync(join(root, '.gemini/config/mcp_config.json'), 'SECRET');
  assert.deepEqual(inspectConfigs(root), { codex: 'entry_requires_validation', qoder: 'no_standard_entry',
    qoderCN: 'missing_file', antigravity: 'unreadable' });
});
