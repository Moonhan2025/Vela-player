import { spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { metadata } from './lab_fixtures.mjs';
import { startSource } from './lab_source.mjs';
import test from 'node:test';
import assert from 'node:assert/strict';
import { mockNas } from './mock_nas.mjs';

test('Mock NAS restarts without stale progress or scrobble history', async t => {
  t.after(() => mockNas({ action: 'stop' }));
  const { embyUrl, credentials } = await mockNas({ action: 'start' });
  const login = await fetch(embyUrl + '/Users/AuthenticateByName', { method: 'POST',
    body: JSON.stringify({ Username: credentials.username, Pw: credentials.password }) });
  const { AccessToken } = await login.json();
  const posted = await fetch(embyUrl + '/Sessions/Playing', { method: 'POST',
    headers: { 'X-Emby-Token': AccessToken },
    body: JSON.stringify({ ItemId: 'emby-ep-ice-1', PositionTicks: 1234 }) });
  assert.equal(posted.status, 204);
  assert.equal((await mockNas({ action: 'status' })).scrobbleCount, 1);
  await mockNas({ action: 'stop' });
  assert.equal((await mockNas({ action: 'start' })).scrobbleCount, 0);
});

test('concurrent start returns one owned port and stop closes it', async () => {
  const probe = `
    import { mockNas } from './mock_nas.mjs';
    const ports = await Promise.all([1,2].map(() => mockNas({action:'start'})));
    await mockNas({action:'stop'});
    const closed = await Promise.all(ports.map(s => fetch(s.webdavUrl).then(() => false, () => true)));
    console.log(JSON.stringify({unique: new Set(ports.map(s => s.port)).size, closed}));
    process.exit(0);
  `;
  const result = spawnSync(process.execPath, ['--input-type=module', '-e', probe],
    { cwd: import.meta.dirname, windowsHide: true, encoding: 'utf8', timeout: 5000 });
  assert.equal(result.status, 0);
  assert.deepEqual(JSON.parse(result.stdout), { unique: 1, closed: [true, true] });
});

function folder(t) {
  const root = join(import.meta.dirname, 'runs');
  mkdirSync(root, { recursive: true });
  const dir = mkdtempSync(join(root, 'lab-测试 data-'));
  t.after(() => rmSync(dir, { recursive: true }));
  return dir;
}

test('synthetic snapshots yield known defects and never replace existing files', async t => {
  const dir = folder(t);
  const cases = await metadata(dir);
  assert.equal(cases['large.db'].totals.library_episodes, 1200);
  assert.equal(cases['cases.db'].review.duplicateBangumiGroups, 1);
  assert.equal(cases['empty.db'].status, 'REVIEW');
  await assert.rejects(metadata(dir), { code: 'EEXIST' });
});

test('Source rejects missing fixtures before opening a socket', async t => {
  await assert.rejects(startSource(folder(t)), { code: 'ENOENT' });
  assert.equal((await mockNas({ action: 'status' })).running, false);
});

// Explicit opt-in avoids a new installed dependency for the original Node-only suite.
if (process.env.VELA_FFMPEG && process.env.VELA_FFPROBE) {
  test('actual FFmpeg CPU decode, chapter and offset truth, Source CLI and isolation', async t => {
    const dir = join(folder(t), 'media');
    const cli = command => {
      const result = spawnSync(process.execPath, ['lab.mjs', command, dir],
        { cwd: import.meta.dirname, encoding: 'utf8', windowsHide: true, timeout: 120000 });
      assert.equal(result.status, 0, result.stdout);
      assert.ok(!result.stdout.includes(dir));
      return JSON.parse(result.stdout);
    };
    const fixture = cli('fixtures');
    assert.deepEqual(fixture.media.map(m => m.frames), [360, 384, 408]);
    assert.deepEqual(fixture.media[0].chapters, [[0, 15], [15, 30]]);
    const report = cli('source');
    assert.equal(report.status, 'PASS');
    assert.equal(report.stats.aborted, 2);
    assert.equal(report.decoded['vod.mpd'].hash, fixture.media[0].hash);
    assert.equal(report.decoded['vod.m3u8'].hash, fixture.media[0].hash);
    const lab = await startSource(dir);
    try {
      await assert.rejects(startSource(dir), /nas_in_use/);
      assert.equal((await mockNas({ action: 'stop' })).error, 'nas_in_use');
      for (const path of ['/media/truth.json', '/media/large.db', '/media/%2e%2e/truth.json']) {
        assert.equal((await fetch(lab.url + path)).status, 404);
      }
      assert.equal((await fetch(lab.url + '/stats')).status, 200);
    } finally { await lab.stop(); }
    await assert.rejects(fetch(lab.url + '/stats'));
    writeFileSync(join(dir, 'vod00.ts'), 'tamper');
    await assert.rejects(startSource(dir), /asset_hash/);
  });
}

test('failed start cannot expose a stale mediaRoot on the next start', async t => {
  const dir = folder(t);
  t.after(() => mockNas({ action: 'stop' }));
  writeFileSync(join(dir, 'sentinel.txt'), 'private marker');
  await assert.rejects(mockNas({ action: 'start', mediaRoot: dir,
    sampleVideoPath: join(dir, 'missing.mp4') }), { code: 'ENOENT' });
  const { webdavUrl, credentials } = await mockNas({ action: 'start' });
  const basic = Buffer.from(credentials.username + ':' + credentials.password).toString('base64');
  const result = await fetch(webdavUrl + '/sentinel.txt', { headers: { Authorization: 'Basic ' + basic } });
  assert.equal(result.status, 404);
});
