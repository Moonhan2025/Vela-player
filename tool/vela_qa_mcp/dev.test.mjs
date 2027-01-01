import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { copyFileSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { png, snapshot } from './fixtures.mjs';

const dir = import.meta.dirname;
const temp = mkdtempSync(join(dir, '.dev-test-'));
test.after(() => rmSync(temp, { recursive: true }));
const path = name => join(temp, name);
function put(name, value) {
  writeFileSync(path(name), JSON.stringify(value));
  return path(name);
}
function cli(exit, ...args) {
  const proc = spawnSync(process.execPath, ['dev.mjs', ...args], {
    encoding: 'utf8', cwd: dir, timeout: 20000, windowsHide: true,
  });
  assert.ifError(proc.error);
  assert.equal(proc.status, exit, proc.stdout + proc.stderr);
  const result = JSON.parse(proc.stdout);
  assert.equal(result.status, ['PASS', 'FAIL', 'REVIEW'][exit]);
  assert.doesNotMatch(proc.stdout + proc.stderr, /SECRET_MARKER|test-pass/);
  return result;
}

test('doctor completes the actual stdio handshake, inventory gate and status request', () => {
  const d = cli(0, 'doctor');
  assert.equal(d.toolCount, 10);
  assert.ok(d.inventoryChars < 4500);
  assert.deepEqual(d.metrics.counts, { initialize: 1, listTools: 1, vela_mock_nas: 1 });
});

test('doctor fails if the SDK loads but no stdio server can initialize', () => {
  for (const module of ['dev.mjs', 'metrics.mjs', 'scenario.mjs', 'trace.mjs']) {
    copyFileSync(join(dir, module), path(module));
  }
  const proc = spawnSync(process.execPath, [path('dev.mjs'), 'doctor'], {
    cwd: temp, encoding: 'utf8', windowsHide: true, timeout: 20000,
  });
  assert.ifError(proc.error);
  assert.equal(proc.status, 1);
  const result = JSON.parse(proc.stdout);
  assert.equal(result.checks.mcp, false);
  assert.equal(result.mcpError, 'initialize_or_list_failed');
});

test('WebDAV recovery and early assertion failure both stop the owned NAS', () => {
  const pass = cli(0, 'scenario', 'nas.json');
  assert.deepEqual(pass.steps.map(s => s.actual), [207, 401, 500, 207]);
  assert.equal(pass.stopped, true);
  const fail = cli(1, 'scenario', put('bad.json', { kind: 'nas', steps: [
    { fault: 'http_500', expect: 207 }, { fault: 'none', expect: 207 },
  ] }));
  assert.equal(fail.steps.length, 1);
  assert.equal(fail.steps[0].ok, false);
  assert.equal(fail.stopped, true);
  assert.equal(fail.metrics.counts.vela_mock_nas, 4);
});

test('QA replay uses recorded frames, rejects missing fields and suppresses arbitrary expectations', () => {
  assert.equal(cli(0, 'scenario', 'replay.json', 'frames.json').steps.length, 4);
  const spec = field => put('assert.json', { kind: 'replay',
    steps: [{ frame: 0, field, equals: 'SECRET_MARKER' }] });
  assert.equal(cli(1, 'scenario', spec('route'), 'frames.json').steps[0].actual, 'home');
  assert.equal(cli(1, 'scenario', spec('title'), 'frames.json').code, 'missing_field');
  assert.equal(cli(1, 'scenario', 'replay.json').code, 'invalid_frames');
});

test('trace drops unknown fields, validates known strings and scopes counter deltas to generation', () => {
  const sparse = put('sparse.json', [{ atMs: 0, state: { mediaVisible: true } }]);
  assert.deepEqual(cli(2, 'trace', sparse).coverage, {});
  const frame = (atMs, generation, n) => ({ atMs, state: {
    title: 'SECRET_MARKER', playback: { generation, path: 'SECRET_MARKER' },
    mpv: { frameDropCount: n, decoderFrameDropCount: n, log: 'SECRET_MARKER' },
  } });
  const frames = [frame(0, 1, 1), frame(10, 2, 10)];
  const crossGeneration = cli(2, 'trace', put('series.json', frames));
  assert.deepEqual(crossGeneration.anomalies, []);
  assert.deepEqual(crossGeneration.coverage, {});
  frames.push(frame(20, 2, 12));
  Object.assign(frames[2].state, { quality: { filterFailed: true }, library: { failed: true } });
  frames[2].state.playback.status = 'error';
  const report = cli(1, 'trace', put('series.json', frames));
  assert.deepEqual(report.anomalies.map(a => a.code), ['playback_error', 'quality.filterFailed',
    'library.failed', 'mpv.frameDropCount', 'mpv.decoderFrameDropCount']);
  assert.equal(report.anomalies.at(-1).delta, 2);
  assert.equal(report.coverage['mpv.frameDropCount'], 1);
  frames[0].state.playback.status = 'SECRET_MARKER';
  assert.equal(cli(1, 'trace', put('series.json', frames)).code, 'invalid_field');
  assert.equal(cli(1, 'trace', put('series.json', [frames[1], frames[1]])).code, 'invalid_frame');
  assert.equal(cli(1, 'trace', put('series.json', [])).code, 'invalid_frames');
});

test('ledger persists failures, compares matching PASS medians and rejects unrelated content', () => {
  const base = path('base.jsonl'), current = path('current.jsonl');
  const a = cli(0, 'trace', 'frames.json', '--ledger', base).metrics;
  const b = cli(0, 'trace', 'frames.json', '--ledger', current).metrics;
  const c = cli(0, 'trace', 'frames.json', '--ledger', current).metrics;
  const group = cli(0, 'metrics', base, current).groups[0];
  assert.equal(group.deltaMs, Number(((b.ms + c.ms) / 2 - a.ms).toFixed(3)));
  assert.equal(group.deltaCalls, 0);
  assert.equal(group.after.passed, 2);
  cli(0, 'trace', 'frames.json', '--label', 'other', '--ledger', current);
  assert.equal(cli(2, 'metrics', base, current).groups.filter(g => !g.comparable).length, 1);
  cli(1, 'trace', put('bad-frames.json', [{ atMs: 1, state: { token: 'SECRET_MARKER' } }]),
    '--ledger', current);
  const rows = readFileSync(current, 'utf8');
  assert.doesNotMatch(rows, /SECRET_MARKER|timeline|bad-frames/);
  assert.equal(cli(1, 'metrics', base, current).groups.find(g => g.after.failed).deltaMs, null);
  writeFileSync(base, 'junk');
  assert.equal(cli(1, 'trace', 'frames.json', '--ledger', base).ledgerWritten, false);
  assert.equal(readFileSync(base, 'utf8'), 'junk');
});

function change(file, sql) {
  const db = new DatabaseSync(file);
  try { db.exec(sql); } finally { db.close(); }
}

test('closed WAL snapshot remains byte-identical and sidecar free, review and damage are distinct', async () => {
  const file = path('qa #1.db');
  await snapshot(file);
  const before = readFileSync(file), names = readdirSync(temp);
  assert.equal(cli(0, 'library', file).version, 3);
  assert.deepEqual(readFileSync(file), before);
  assert.deepEqual(readdirSync(temp), names);
  change(file, `
    INSERT INTO library_series VALUES ('t','SECRET_MARKER',NULL,NULL,'{"bangumi":" 42 "}','0','0');
    INSERT INTO source_items(endpoint_id,provider_item_id,kind,series_id,episode_key)
      VALUES ('p','u','localFile','s','9'), ('p','v','localFile',NULL,NULL);
  `);
  const review = cli(2, 'library', file).review;
  assert.equal(review.duplicateBangumiGroups, 1);
  assert.equal(review.unboundSources, 1);
  assert.equal(review.unresolvedBindings, 1);
  change(file, `
    PRAGMA foreign_keys=OFF;
    DELETE FROM media_source_endpoints;
    DELETE FROM library_series WHERE canonical_id='s';
    UPDATE library_series SET external_ids='broken SECRET_MARKER';
  `);
  const errors = cli(1, 'library', file).errors;
  assert.equal(errors.orphanEpisodes, 1);
  assert.equal(errors.orphanSources, 3);
  assert.equal(errors.brokenForeignKeys, 4);
  assert.equal(errors.invalidMetadata, 1);
});

test('reject live filename, sidecars, unknown schema, missing and corrupt files', async () => {
  const file = path('reject.db');
  await snapshot(file);
  change(file, 'PRAGMA user_version=99');
  assert.equal(cli(1, 'library', file).code, 'unsupported_schema');
  for (const suffix of ['-wal', '-shm', '-journal']) {
    writeFileSync(file + suffix, 'synthetic');
    assert.equal(cli(1, 'library', file).code, 'standalone_snapshot_required');
    rmSync(file + suffix);
  }
  assert.equal(cli(1, 'library', put('vela.db', {})).code, 'standalone_snapshot_required');
  assert.equal(cli(1, 'library', path('missing.db')).code, 'ENOENT');
  assert.equal(cli(1, 'library', put('corrupt.db', 'SECRET_MARKER')).code, 'ERR_SQLITE_ERROR');
});

test('visual batch includes identical, changed, missing, corrupt and dimension mismatch pairs', () => {
  const a = path('base'), b = path('candidate');
  mkdirSync(a);
  mkdirSync(b);
  assert.equal(cli(1, 'visual', a, b).code, 'no_png');
  const black = png([[[0, 0, 0]]]);
  for (const folder of [a, b]) writeFileSync(join(folder, 'ok.PNG'), black);
  assert.equal(cli(0, 'visual', a, b).total, 1);
  for (const name of ['diff', 'bad', 'size', 'onlyA']) writeFileSync(join(a, name + '.png'), black);
  writeFileSync(join(b, 'diff.png'), png([[[0, 1, 0]]]));
  writeFileSync(join(b, 'bad.png'), 'invalid');
  writeFileSync(join(b, 'size.png'), png([[[0, 0, 0], [0, 0, 0]]]));
  writeFileSync(join(b, 'onlyB.png'), black);
  const batch = cli(1, 'visual', a, b);
  assert.equal(batch.failed, 5);
  assert.equal(batch.metrics.calls, 4);
  assert.equal(batch.items.find(i => i.name === 'diff.png').changedPixelCount, 1);
  assert.deepEqual(batch.items.filter(i => i.code).map(i => i.code),
    ['invalid_png', 'missing_candidate', 'missing_baseline', 'size_mismatch']);
  assert.deepEqual(readFileSync(join(a, 'diff.png')), black);
});
