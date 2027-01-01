import { spawnSync } from 'node:child_process';
import { cpSync, existsSync, mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { request as httpRequest } from 'node:http';
import { dirname, join } from 'node:path';
import { gunzipSync } from 'node:zlib';
import { metadata, sha256 } from './lab_fixtures.mjs';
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

const v110Root = join(import.meta.dirname, 'runs', 'v110', 'V1');
const v110Fixture = join(v110Root, 'fixtures');
const v110Truth = existsSync(join(v110Fixture, 'truth.json'))
  ? JSON.parse(readFileSync(join(v110Fixture, 'truth.json'), 'utf8')) : null;
const v110Episodes = v110Truth ? v110Truth.seasons.flatMap(season => season.episodes) : [];
const refused = url => fetch(url, { signal: AbortSignal.timeout(1500) }).then(() => false, () => true);
const tick = ms => new Promise(resolve => setTimeout(resolve, ms));

function decodeMarker(file) {
  const result = spawnSync(process.env.VELA_FFMPEG, ['-hide_banner', '-loglevel', 'error', '-nostdin',
    '-xerror', '-threads', '1', '-i', join(v110Fixture, file), '-frames:v', '1',
    '-vf', 'format=rgb24', '-f', 'rawvideo', '-'],
  { encoding: 'buffer', windowsHide: true, timeout: 45000 });
  assert.equal(result.status, 0, 'ffmpeg_marker_decode');
  const offset = (45 * 160 + 80) * 3;
  return [result.stdout[offset], result.stdout[offset + 1], result.stdout[offset + 2]];
}

async function readPartial(response) {
  let bytes = 0, error = null;
  try {
    for await (const chunk of response.body) bytes += chunk.length;
  } catch (e) {
    error = e;
  }
  return { bytes, error };
}

function writeTinyV110Fixture(dir, primaryBytes) {
  const put = (rel, body) => {
    const path = join(dir, ...rel.split('/'));
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, body);
    return sha256(Buffer.isBuffer(body) ? body : Buffer.from(body));
  };
  const ids = ['s1e1', 's1e2', 's1e3', 's2e1', 's2e2', 's2e3'];
  const files = {};
  const seasons = [1, 2].map(number => ({ number, episodes: [] }));
  for (const [index, id] of ids.entries()) {
    const bytes = id === 's1e1' ? primaryBytes : Buffer.concat([primaryBytes, Buffer.from('-' + id)]);
    const file = id + '.mp4';
    files[file] = put(file, bytes);
    seasons[Math.floor(index / 3)].episodes.push({
      id, season: Math.floor(index / 3) + 1, episode: index % 3 + 1,
      file, hash: files[file], mediaPath: '/media/' + file,
      size: bytes.length, seconds: 1, frames: 1,
      marker: {
        id: 'marker-' + id,
        toneHz: 100 + index,
        rgb: [10 + index, 20 + index, 30 + index],
        frameHash: 'frame-' + id,
      },
    });
  }
  files['rules.json'] = put('rules.json', JSON.stringify({
    version: 1, defaultMode: 'xpath',
    rules: [
      { id: 'r1', selector: "//a[@id='x']/@href" },
      { id: 'r2', mode: 'xpath', selector: "//a[@id='x']/@href" },
      { id: 'r3', mode: 'api-xpath', selector: "//a[@id='x']/@href" },
      { id: 'r4', mode: 'api-api', variant: 'direct' },
      { id: 'r5', mode: 'api-api', variant: 'lookup' },
    ],
  }));
  files['hls/master.m3u8'] = put('hls/master.m3u8',
    '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nv1/index.m3u8\n');
  files['hls/v1/index.m3u8'] = put('hls/v1/index.m3u8',
    '#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nseg.ts\n#EXT-X-ENDLIST\n');
  files['hls/v1/seg.ts'] = put('hls/v1/seg.ts', Buffer.from('tiny-segment'));
  const truth = {
    version: 2, profile: 'v110-v1',
    series: { seasons: 2, episodesPerSeason: 3 },
    seasons, files, rules: 'rules.json',
    hls: {
      master: '/media/hls/master.m3u8',
      variants: [{ episodeId: 's1e1', uri: 'v1/index.m3u8', segments: ['v1/seg.ts'] }],
    },
    aliases: {
      sameUrl: { path: '/v110/alias/same-url', sequence: ['s1e1', 's2e3'] },
      sameEpisode: {
        path: '/v110/alias/same-episode', episodeId: 's1e2',
        addresses: [
          { path: '/media/s1e2.mp4', file: 's1e2.mp4' },
          { path: '/media/s1e2-alias.mp4', file: 's1e2.mp4' },
        ],
      },
    },
    protected: { path: '/media/protected/s1e1.mp4', episodeId: 's1e1', file: 's1e1.mp4' },
    forbiddenDomains: ['forbidden.invalid'],
    ruleTruth: { primary: { attempts: [] }, secondary: { attempts: [] } },
  };
  put('truth.json', JSON.stringify(truth));
  return truth;
}

test('synthetic media strong ETag is content SHA256 and changes on entity mutation', async t => {
  const dir = folder(t);
  const original = Buffer.from('synthetic-etag-media-body-v1');
  const truth = writeTinyV110Fixture(dir, original);
  const originalEtag = '"' + sha256(original) + '"';
  assert.match(originalEtag, /^"[0-9a-f]{64}"$/);
  const first = await startSource(dir);
  try {
    const full = await fetch(first.url + '/media/s1e1.mp4');
    assert.equal(full.status, 200);
    assert.equal(full.headers.get('etag'), originalEtag);
    assert.deepEqual(Buffer.from(await full.arrayBuffer()), original);
    const ranged = await fetch(first.url + '/media/s1e1.mp4',
      { headers: { Range: 'bytes=0-7' } });
    assert.equal(ranged.status, 206);
    assert.equal(ranged.headers.get('etag'), originalEtag);
    assert.deepEqual(Buffer.from(await ranged.arrayBuffer()), original.subarray(0, 8));
    const head = await fetch(first.url + '/media/s1e1.mp4', { method: 'HEAD' });
    assert.equal(head.headers.get('etag'), originalEtag);
    const unsatisfied = await fetch(first.url + '/media/s1e1.mp4',
      { headers: { Range: 'bytes=99999999-' } });
    assert.equal(unsatisfied.status, 416);
    assert.equal(unsatisfied.headers.get('etag'), originalEtag);
    const other = await fetch(first.url + '/media/s1e2.mp4');
    assert.equal(other.headers.get('etag'), '"' + truth.files['s1e2.mp4'] + '"');
    assert.notEqual(other.headers.get('etag'), originalEtag);
    const aliasA = await fetch(first.url + '/media/s1e2.mp4');
    const aliasB = await fetch(first.url + '/media/s1e2-alias.mp4');
    assert.equal(aliasA.headers.get('etag'), aliasB.headers.get('etag'));
    assert.equal(aliasA.headers.get('etag'), '"' + truth.files['s1e2.mp4'] + '"');
  } finally {
    await first.stop();
  }

  const mutated = Buffer.from('synthetic-etag-media-body-v2-malicious-change');
  const mutatedEtag = '"' + sha256(mutated) + '"';
  const truthPath = join(dir, 'truth.json');
  const doc = JSON.parse(readFileSync(truthPath, 'utf8'));
  doc.files['s1e1.mp4'] = sha256(mutated);
  doc.seasons[0].episodes[0].hash = sha256(mutated);
  writeFileSync(join(dir, 's1e1.mp4'), mutated);
  writeFileSync(truthPath, JSON.stringify(doc));
  const second = await startSource(dir);
  t.after(() => second.stop());
  const changedFull = await fetch(second.url + '/media/s1e1.mp4');
  assert.equal(changedFull.status, 200);
  assert.equal(changedFull.headers.get('etag'), mutatedEtag);
  assert.notEqual(mutatedEtag, originalEtag);
  assert.deepEqual(Buffer.from(await changedFull.arrayBuffer()), mutated);
  const changedRange = await fetch(second.url + '/media/s1e1.mp4',
    { headers: { Range: 'bytes=0-3' } });
  assert.equal(changedRange.status, 206);
  assert.equal(changedRange.headers.get('etag'), mutatedEtag);
  assert.deepEqual(Buffer.from(await changedRange.arrayBuffer()), mutated.subarray(0, 4));
  const tamperedDir = folder(t);
  writeTinyV110Fixture(tamperedDir, original);
  writeFileSync(join(tamperedDir, 's1e1.mp4'), mutated);
  await assert.rejects(startSource(tamperedDir), /asset_hash/);
});

if (v110Truth) {
  test('v110 catalog exposes two seasons of three distinguishable media markers', async t => {
    const lab = await startSource(v110Fixture);
    t.after(() => lab.stop());
    const catalog = await (await fetch(lab.url + '/v110/catalog')).json();
    assert.equal(catalog.seasons.length, 2);
    assert.deepEqual(catalog.seasons.map(s => s.episodes.length), [3, 3]);
    const ids = catalog.seasons.flatMap(s => s.episodes.map(e => e.id));
    assert.equal(new Set(ids).size, 6);
    assert.equal(v110Episodes.length, 6);
    assert.equal(new Set(v110Episodes.map(e => e.marker.id)).size, 6);
    assert.equal(new Set(v110Episodes.map(e => e.marker.toneHz)).size, 6);
    assert.equal(new Set(v110Episodes.map(e => e.marker.rgb.join(','))).size, 6);
    assert.equal(new Set(v110Episodes.map(e => e.marker.frameHash)).size, 6);
    for (const episode of v110Episodes) {
      const item = catalog.seasons.flatMap(s => s.episodes).find(e => e.id === episode.id);
      assert.ok(item);
      assert.deepEqual(item.marker, episode.marker);
      assert.equal(item.mediaPath, episode.mediaPath);
      const media = await fetch(lab.url + episode.mediaPath);
      assert.equal(media.status, 200);
      assert.equal(media.headers.get('accept-ranges'), 'bytes');
      assert.equal(sha256(Buffer.from(await media.arrayBuffer())), v110Truth.files[episode.file]);
      if (process.env.VELA_FFMPEG) {
        assert.deepEqual(decodeMarker(episode.file), episode.marker.rgb);
      }
    }
  });

  test('v110 serves MP4 Range and relative HLS master and media playlists', async t => {
    const lab = await startSource(v110Fixture);
    t.after(() => lab.stop());
    const file = readFileSync(join(v110Fixture, 's1e1.mp4'));
    const expectedEtag = '"' + sha256(file) + '"';
    const full = await fetch(lab.url + '/media/s1e1.mp4');
    assert.equal(full.status, 200);
    assert.equal(full.headers.get('etag'), expectedEtag);
    assert.match(full.headers.get('etag'), /^"[0-9a-f]{64}"$/);
    assert.deepEqual(Buffer.from(await full.arrayBuffer()), file);
    const ranged = await fetch(lab.url + '/media/s1e1.mp4', { headers: { Range: 'bytes=0-31' } });
    assert.equal(ranged.status, 206);
    assert.equal(ranged.headers.get('content-range'), 'bytes 0-31/' + file.length);
    assert.equal(ranged.headers.get('etag'), expectedEtag);
    assert.deepEqual(Buffer.from(await ranged.arrayBuffer()), file.subarray(0, 32));
    const suffix = await fetch(lab.url + '/media/s1e1.mp4', { headers: { Range: 'bytes=-16' } });
    assert.equal(suffix.status, 206);
    assert.equal(suffix.headers.get('content-range'), `bytes ${file.length - 16}-${file.length - 1}/${file.length}`);
    assert.equal(suffix.headers.get('etag'), expectedEtag);
    assert.deepEqual(Buffer.from(await suffix.arrayBuffer()), file.subarray(file.length - 16));
    const unsatisfied = await fetch(lab.url + '/media/s1e1.mp4',
      { headers: { Range: 'bytes=99999999-' } });
    assert.equal(unsatisfied.status, 416);
    assert.equal(unsatisfied.headers.get('etag'), expectedEtag);
    const head = await fetch(lab.url + '/media/s1e1.mp4', { method: 'HEAD' });
    assert.equal(head.status, 200);
    assert.equal(head.headers.get('content-length'), String(file.length));
    assert.equal(head.headers.get('etag'), expectedEtag);
    const other = await fetch(lab.url + '/media/s1e2.mp4');
    assert.equal(other.headers.get('etag'), '"' + v110Truth.files['s1e2.mp4'] + '"');
    assert.notEqual(other.headers.get('etag'), expectedEtag);
    assert.equal((await fetch(lab.url + '/media/../truth.json')).status, 404);

    const masterUrl = new URL('/media/hls/master.m3u8', lab.url);
    const master = await (await fetch(masterUrl)).text();
    const variants = master.split(/\r?\n/).filter(line => line && !line.startsWith('#'));
    assert.equal(variants.length, 2);
    assert.ok(master.includes('#EXT-X-STREAM-INF'));
    for (const uri of variants) {
      assert.ok(!/^(?:[a-z]+:|\/\/|\/)/i.test(uri), 'master variant must be relative');
      const playlistUrl = new URL(uri, masterUrl);
      const playlist = await (await fetch(playlistUrl)).text();
      assert.ok(playlist.includes('#EXT-X-ENDLIST'));
      const segments = playlist.split(/\r?\n/).filter(line => line && !line.startsWith('#'));
      assert.ok(segments.length >= 2);
      const dirKey = decodeURIComponent(playlistUrl.pathname).slice('/media/'.length)
        .split('/').slice(0, -1).join('/') + '/';
      for (const segment of segments) {
        assert.ok(!/^(?:[a-z]+:|\/\/|\/)/i.test(segment), 'media segment must be relative');
        const response = await fetch(new URL(segment, playlistUrl));
        assert.equal(response.status, 200);
        assert.equal(sha256(Buffer.from(await response.arrayBuffer())), v110Truth.files[dirKey + segment]);
      }
    }
  });

  test('v110 transport faults cover short read, bad EOF, delay cancellation and controlled redirect', async t => {
    const lab = await startSource(v110Fixture);
    t.after(() => lab.stop());
    const full = readFileSync(join(v110Fixture, 's1e1.mp4'));
    let short = { bytes: 0, error: null };
    try {
      short = await readPartial(await fetch(lab.url + '/media/s1e1.mp4?fault=short'));
    } catch (e) {
      short.error = e;
    }
    assert.ok(short.error, 'short read must fail the client');
    assert.ok(short.bytes > 0 && short.bytes < full.length, 'short read must deliver a partial body');
    let badEof = { bytes: 0, error: null };
    try {
      badEof = await readPartial(await fetch(lab.url + '/media/s1e1.mp4?fault=badeof'));
    } catch (e) {
      badEof.error = e;
    }
    assert.ok(badEof.error, 'bad EOF must fail the client');
    assert.ok(badEof.bytes > 0 && badEof.bytes < full.length, 'bad EOF must deliver a partial body');
    await tick(40);
    assert.ok(lab.stats.byFault.short >= 1);
    assert.ok(lab.stats.byFault.badeof >= 1);
    assert.ok(lab.stats.aborted >= 1);

    const started = performance.now();
    const delayed = await fetch(lab.url + '/media/s1e1.mp4?fault=delay&delayMs=120');
    assert.equal(delayed.headers.get('etag'), '"' + sha256(full) + '"');
    const delayedBytes = Buffer.from(await delayed.arrayBuffer());
    assert.ok(performance.now() - started >= 100);
    assert.equal(sha256(delayedBytes), v110Truth.files['s1e1.mp4']);
    const cancelledBefore = lab.stats.cancelled;
    const abortedBefore = lab.stats.aborted;
    const controller = new AbortController();
    const pending = fetch(lab.url + '/media/s1e1.mp4?fault=delay&delayMs=500', { signal: controller.signal });
    setTimeout(() => controller.abort(), 50);
    await assert.rejects(pending, e => e.name === 'AbortError');
    await tick(80);
    assert.ok(lab.stats.cancelled >= cancelledBefore + 1);
    assert.ok(lab.stats.aborted >= abortedBefore + 1);

    const primaryPort = Number(new URL(lab.url).port);
    const secondaryPort = Number(new URL(lab.secondaryUrl).port);
    assert.ok(primaryPort >= 1024 && secondaryPort >= 1024);
    assert.notEqual(primaryPort, secondaryPort);
    const redirect = await fetch(lab.url + '/media/s2e2.mp4?fault=redirect', { redirect: 'manual' });
    assert.equal(redirect.status, 302);
    const location = new URL(redirect.headers.get('location'));
    assert.equal(location.hostname, '127.0.0.1');
    assert.equal(Number(location.port), secondaryPort);
    assert.equal(location.pathname, '/media/s2e2.mp4');
    const followed = await fetch(location);
    assert.equal(followed.status, 200);
    assert.equal(sha256(Buffer.from(await followed.arrayBuffer())), v110Truth.files['s2e2.mp4']);
    assert.ok(lab.stats.redirects >= 1);
    assert.ok(lab.stats.secondaryHits >= 1);
  });

  test('v110 auth returns 410 and re-signs once while forbidden domains get zero hits', async t => {
    const lab = await startSource(v110Fixture);
    t.after(() => lab.stop());
    const signed = await (await fetch(lab.url + '/v110/auth/sign', { method: 'POST' })).json();
    assert.ok(signed.token);
    const expired = await fetch(lab.url + '/media/protected/s1e1.mp4?token=' + encodeURIComponent(signed.token));
    assert.equal(expired.status, 410);
    const expiredText = await expired.text();
    assert.ok(!expiredText.includes(signed.token));
    assert.equal(lab.stats.expired, 1);
    const resign = await fetch(lab.url + '/v110/auth/resign', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ token: signed.token }),
    });
    assert.equal(resign.status, 200);
    const renewed = await resign.json();
    assert.notEqual(renewed.token, signed.token);
    assert.equal(lab.stats.resigned, 1);
    const allowed = await fetch(lab.url + '/media/protected/s1e1.mp4?token=' + encodeURIComponent(renewed.token),
      { headers: { Range: 'bytes=0-15' } });
    assert.equal(allowed.status, 206);
    assert.equal(sha256(Buffer.from(await allowed.arrayBuffer())),
      sha256(readFileSync(join(v110Fixture, 's1e1.mp4')).subarray(0, 16)));
    const again = await fetch(lab.url + '/v110/auth/resign', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ token: signed.token }),
    });
    assert.ok(again.status >= 400 && again.status < 500);
    assert.equal(lab.stats.resigned, 1);
    const guard = await fetch(lab.url + '/v110/guard?target=' +
      encodeURIComponent('https://forbidden.invalid/stream'));
    assert.equal(guard.status, 403);
    const guardBody = await guard.json();
    assert.equal(guardBody.blocked, true);
    assert.equal(guardBody.hits, 0);
    assert.ok(lab.stats.forbiddenAttempts >= 1);
    assert.equal(lab.stats.forbiddenHits, 0);
  });

  test('v110 aliases model same URL different episodes and same episode changing address', async t => {
    const lab = await startSource(v110Fixture);
    t.after(() => lab.stop());
    const first = await (await fetch(lab.url + '/v110/alias/same-url')).json();
    const second = await (await fetch(lab.url + '/v110/alias/same-url')).json();
    assert.equal(first.episodeId, 's1e1');
    assert.equal(second.episodeId, 's2e3');
    assert.notEqual(first.mediaPath, second.mediaPath);
    const firstMedia = await fetch(lab.url + first.mediaPath);
    const secondMedia = await fetch(lab.url + second.mediaPath);
    assert.equal(sha256(Buffer.from(await firstMedia.arrayBuffer())), v110Truth.files['s1e1.mp4']);
    assert.equal(sha256(Buffer.from(await secondMedia.arrayBuffer())), v110Truth.files['s2e3.mp4']);
    assert.notDeepEqual(first.marker.rgb, second.marker.rgb);
    const aliasA = await (await fetch(lab.url + '/v110/alias/same-episode')).json();
    const aliasB = await (await fetch(lab.url + '/v110/alias/same-episode')).json();
    assert.equal(aliasA.episodeId, 's1e2');
    assert.equal(aliasB.episodeId, 's1e2');
    assert.notEqual(aliasA.mediaPath, aliasB.mediaPath);
    let aliasEtag = null;
    for (const alias of [aliasA, aliasB]) {
      const response = await fetch(lab.url + alias.mediaPath);
      assert.equal(response.status, 200);
      assert.equal(response.headers.get('etag'), '"' + v110Truth.files['s1e2.mp4'] + '"');
      if (aliasEtag === null) aliasEtag = response.headers.get('etag');
      assert.equal(response.headers.get('etag'), aliasEtag);
      assert.equal(sha256(Buffer.from(await response.arrayBuffer())), v110Truth.files['s1e2.mp4']);
    }
    const differ = await fetch(lab.url + '/media/s1e1.mp4');
    assert.notEqual(differ.headers.get('etag'), aliasEtag);
    assert.equal(lab.stats.aliases.sameUrl, 2);
    assert.equal(lab.stats.aliases.sameEpisode, 2);
  });

  test('v110 declarative rules include five modes and first three miss before fourth hits', async t => {
    const lab = await startSource(v110Fixture);
    t.after(() => lab.stop());
    const rulesFile = JSON.parse(readFileSync(join(v110Fixture, 'rules.json'), 'utf8'));
    assert.equal(rulesFile.rules.length, 5);
    assert.equal(rulesFile.rules[0].mode, undefined);
    assert.equal(rulesFile.rules[1].mode, 'xpath');
    assert.equal(rulesFile.rules[2].mode, 'api-xpath');
    assert.equal(rulesFile.rules[3].mode, 'api-api');
    assert.equal(rulesFile.rules[4].mode, 'api-api');
    assert.notEqual(rulesFile.rules[3].variant, rulesFile.rules[4].variant);
    const primary = await (await fetch(lab.url + '/v110/rules/resolve?episode=s1e1')).json();
    assert.equal(primary.matchedRule, 'r4-api-api-direct');
    assert.deepEqual(primary.attempts.map(a => a.ruleId), v110Truth.ruleTruth.primary.attempts);
    assert.deepEqual(primary.attempts.map(a => a.status), ['miss', 'miss', 'miss', 'hit']);
    assert.equal(primary.media.episodeId, 's1e1');
    assert.equal(primary.media.path, '/media/s1e1.mp4');
    assert.deepEqual(primary.media.marker.rgb, v110Episodes.find(e => e.id === 's1e1').marker.rgb);
    const secondary = await (await fetch(lab.url + '/v110/rules/resolve?episode=s2e2')).json();
    assert.equal(secondary.matchedRule, 'r5-api-api-lookup');
    assert.deepEqual(secondary.attempts.map(a => a.ruleId), v110Truth.ruleTruth.secondary.attempts);
    assert.deepEqual(secondary.attempts.map(a => a.status), ['miss', 'miss', 'miss', 'miss', 'hit']);
    assert.equal(secondary.media.episodeId, 's2e2');
    assert.equal(secondary.media.path, '/media/s2e2.mp4');
  });

  test('v110 separates business requests from segments and redacts logs', async t => {
    const lab = await startSource(v110Fixture);
    t.after(() => lab.stop());
    await (await fetch(lab.url + '/v110/catalog')).json();
    assert.equal(lab.stats.business, 1);
    assert.equal(lab.stats.segments, 0);
    await (await fetch(lab.url + '/media/hls/s1e1/seg000.ts')).arrayBuffer();
    assert.equal(lab.stats.business, 1);
    assert.equal(lab.stats.segments, 1);
    await (await fetch(lab.url + '/media/hls/s1e1/media.m3u8')).text();
    assert.equal(lab.stats.business, 1);
    assert.equal(lab.stats.segments, 1);
    assert.equal(lab.stats.manifests, 1);
    assert.equal(lab.stats.byKind.business, lab.stats.business);
    assert.equal(lab.stats.byKind.segment, lab.stats.segments);
    const secrets = ['token-secret-9001', 'query-secret-9002', 'header-secret-9003', 'cookie-secret-9004', 'api-secret-9005'];
    const secretMedia = await fetch(lab.url + '/media/s1e1.mp4?fault=none&token=' + secrets[0] + '&q=' + secrets[1], {
      headers: {
        Authorization: 'Bearer ' + secrets[2],
        Cookie: 'session=' + secrets[3],
        'X-Api-Key': secrets[4],
      },
    });
    assert.equal(sha256(Buffer.from(await secretMedia.arrayBuffer())), v110Truth.files['s1e1.mp4']);
    const statsText = await (await fetch(lab.url + '/stats')).text();
    for (const secret of secrets) assert.ok(!statsText.includes(secret));
    const stats = JSON.parse(statsText);
    assert.ok(stats.logs.some(entry => entry.kind === 'business'));
    assert.ok(stats.logs.some(entry => entry.kind === 'segment'));
    assert.ok(stats.logs.some(entry => entry.kind === 'manifest'));
    for (const entry of stats.logs) {
      assert.ok(!entry.path.includes('?'));
      assert.ok(!('headers' in entry) && !('body' in entry) && !('query' in entry));
    }
    const requests = stats.requests;
    const again = await (await fetch(lab.url + '/stats')).json();
    assert.equal(again.requests, requests);
  });

  test('v110 rejects tampered fixtures before opening a listener', async t => {
    const dir = mkdtempSync(join(v110Root, 'tamper-'));
    t.after(() => rmSync(dir, { recursive: true }));
    cpSync(v110Fixture, dir, { recursive: true });
    writeFileSync(join(dir, 's1e1.mp4'), 'tampered');
    await assert.rejects(startSource(dir), /asset_hash/);
    assert.equal((await mockNas({ action: 'status' })).running, false);
  });

  test('v110 stop closes both listeners and a child process exits without lingering handles', async t => {
    const lab = await startSource(v110Fixture);
    const primaryPort = Number(new URL(lab.url).port);
    const secondaryPort = Number(new URL(lab.secondaryUrl).port);
    const stopped = await lab.stop();
    assert.equal(stopped.running, false);
    assert.equal(await refused('http://127.0.0.1:' + primaryPort + '/stats'), true);
    assert.equal(await refused('http://127.0.0.1:' + secondaryPort + '/stats'), true);
    assert.equal((await mockNas({ action: 'status' })).running, false);
    const probe = `import { startSource } from './lab_source.mjs';
      const lab = await startSource(process.argv[1]);
      console.log(JSON.stringify({ ports: [Number(new URL(lab.url).port), Number(new URL(lab.secondaryUrl).port)] }));
      await lab.stop();`;
    const child = spawnSync(process.execPath, ['--input-type=module', '-e', probe, v110Fixture],
      { cwd: import.meta.dirname, encoding: 'utf8', windowsHide: true, timeout: 8000 });
    assert.equal(child.status, 0, child.stderr);
    assert.equal(child.signal, null);
    const ports = JSON.parse(child.stdout.trim().split(/\r?\n/).at(-1)).ports;
    assert.equal(ports.length, 2);
    assert.notEqual(ports[0], ports[1]);
    for (const port of ports) assert.equal(await refused('http://127.0.0.1:' + port + '/stats'), true);
  });

  test('v110 lab source CLI reports PASS without leaking local paths', async () => {
    const result = spawnSync(process.execPath, ['lab.mjs', 'source', v110Fixture],
      { cwd: import.meta.dirname, encoding: 'utf8', windowsHide: true, timeout: 60000 });
    assert.equal(result.status, 0, result.stdout + result.stderr);
    const report = JSON.parse(result.stdout.trim().split(/\r?\n/).at(-1));
    assert.equal(report.status, 'PASS');
    assert.equal(report.profile, 'v110-v1');
    assert.ok(report.checks.length >= 5 && report.checks.every(check => check.status === 'PASS'));
    assert.equal(report.truth.seasons, 2);
    assert.equal(report.truth.episodes, 6);
    assert.equal(report.truth.rules, 5);
    assert.ok(!result.stdout.includes(import.meta.dirname));
  });
}

const kazumiRoot = join(import.meta.dirname, 'runs', 'v110', 'V1-REWORK2');
const kazumiFixture = join(kazumiRoot, 'fixtures');
const kazumiTruth = existsSync(join(kazumiFixture, 'truth.json'))
  ? JSON.parse(readFileSync(join(kazumiFixture, 'truth.json'), 'utf8')) : null;
const kazumiEpisodes = kazumiTruth ? kazumiTruth.seasons.flatMap(s => s.episodes) : [];

function kzPick(obj, path) {
  let cur = obj;
  for (const part of String(path).replace(/^\$\.?/, '').split('.').filter(Boolean)) {
    if (cur === null || cur === undefined) return undefined;
    cur = cur[part];
  }
  return cur;
}

function kzList(obj, path) {
  const match = /^(.*)\[\*\]$/.exec(String(path));
  const list = match ? kzPick(obj, match[1]) : kzPick(obj, path);
  return Array.isArray(list) ? list : [];
}

const kzDecode = s => String(s).replaceAll('&amp;', '&').replaceAll('&lt;', '<')
  .replaceAll('&gt;', '>').replaceAll('&quot;', '"').replaceAll('&apos;', "'");
const kzText = s => kzDecode(String(s).replace(/<[^>]+>/g, '').trim());

function kzArticles(text) {
  return [...text.matchAll(/<article\b[^>]*>([\s\S]*?)<\/article>/gi)].map(match => {
    const anchor = /<a\b[^>]*href="([^"]+)"[^>]*>([\s\S]*?)<\/a>/i.exec(match[1]);
    if (!anchor) throw Error('kazumi_search_anchor_missing');
    return { href: kzDecode(anchor[1]), name: kzText(anchor[2]) };
  });
}

function kzSections(text) {
  return [...text.matchAll(/<section\b[^>]*>([\s\S]*?)<\/section>/gi)].map(match => ({
    anchors: [...match[1].matchAll(/<a\b[^>]*href="([^"]+)"[^>]*>([\s\S]*?)<\/a>/gi)]
      .map(anchor => ({ href: kzDecode(anchor[1]), name: kzText(anchor[2]) })),
  }));
}

function kzVideoSrc(text) {
  const match = /<video\b[^>]*\bsrc="([^"]+)"[^>]*>/i.exec(text);
  return match ? kzDecode(match[1]) : null;
}

function replaceTokens(value, tokens) {
  if (Array.isArray(value)) return value.map(item => replaceTokens(item, tokens));
  if (value && typeof value === 'object') {
    return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, replaceTokens(v, tokens)]));
  }
  if (typeof value !== 'string') return value;
  let result = value;
  for (const [key, replacement] of Object.entries(tokens)) result = result.replaceAll(key, replacement);
  return result;
}

async function kazumiSearch(rule, keyword) {
  if (rule.searchMode === 'api') {
    const cfg = rule.searchApiConfig;
    const method = cfg.request.method || 'GET';
    const url = new URL(cfg.request.url);
    const init = { method, redirect: 'error', signal: AbortSignal.timeout(3000) };
    if (method === 'POST') {
      init.headers = { 'Content-Type': 'application/json' };
      init.body = JSON.stringify(replaceTokens(cfg.request.body, { '@keyword': keyword }));
    } else if (cfg.request.query) {
      for (const [key, value] of Object.entries(cfg.request.query)) {
        url.searchParams.set(key, String(value).replaceAll('@keyword', keyword));
      }
    }
    const response = await fetch(url, init);
    assert.equal(response.status, 200, rule.name + ' search api status');
    const data = await response.json();
    return kzList(data, cfg.listPath).map(item => {
      const source = String(kzPick(item, cfg.sourcePath) ?? '');
      return { name: String(kzPick(item, cfg.namePath) ?? ''), source,
        detailUrl: cfg.sourceTemplate ? cfg.sourceTemplate.replaceAll('@source',
          encodeURIComponent(source)) : '', raw: item };
    });
  }
  const url = rule.searchURL.replaceAll('@keyword', encodeURIComponent(keyword));
  const response = await fetch(url, { redirect: 'error', signal: AbortSignal.timeout(3000) });
  assert.equal(response.status, 200, rule.name + ' search xpath status');
  return kzArticles(await response.text()).map(item => ({
    ...item, source: item.href, detailUrl: new URL(item.href, url).href,
  }));
}

async function kazumiChapters(rule, item) {
  if (rule.chapterMode === 'api') {
    const cfg = rule.chapterApiConfig;
    const detailUrl = cfg.request.url.replaceAll('@source', encodeURIComponent(item.source));
    const response = await fetch(detailUrl, { redirect: 'error', signal: AbortSignal.timeout(3000) });
    assert.equal(response.status, 200, rule.name + ' detail status');
    const data = await response.json();
    if (cfg.format === 'delimited') {
      const names = String(kzPick(data, cfg.roadNamesPath) ?? '').split(cfg.roadSeparator);
      const roads = String(kzPick(data, cfg.roadEpisodesPath) ?? '').split(cfg.roadSeparator);
      return { detailUrl, roads: roads.map((road, index) => ({
        name: names[index] ?? '',
        episodes: road.split(cfg.episodeSeparator).filter(Boolean).map(part => {
          const at = part.indexOf(cfg.fieldSeparator);
          return { name: part.slice(0, at), key: part.slice(at + cfg.fieldSeparator.length) };
        }),
      })) };
    }
    if (cfg.format === 'nested') {
      return { detailUrl, roads: kzList(data, cfg.roadsPath).map(road => ({
        name: String(kzPick(road, cfg.roadNamePath) ?? ''),
        episodes: kzList(road, cfg.episodesPath).map(ep => ({
          name: String(kzPick(ep, cfg.episodeNamePath) ?? ''),
          key: String(kzPick(ep, cfg.episodeUrlPath) ?? ''),
        })),
      })) };
    }
    throw Error('unsupported_chapter_format');
  }
  const detailUrl = item.detailUrl;
  const response = await fetch(detailUrl, { redirect: 'error', signal: AbortSignal.timeout(3000) });
  assert.equal(response.status, 200, rule.name + ' detail xpath status');
  return { detailUrl, roads: kzSections(await response.text()).map(section => ({
    name: '',
    episodes: section.anchors.map(anchor => ({ name: anchor.name, href: anchor.href,
      playUrl: new URL(anchor.href, detailUrl).href })),
  })) };
}

function kazumiPlayUrl(rule, item, roadIndex, episode) {
  if (rule.chapterMode === 'api') {
    return rule.chapterApiConfig.episodePage.url
      .replaceAll('@source', encodeURIComponent(item.source))
      .replaceAll('@roadNumber', String(roadIndex + 1))
      .replaceAll('@episodeUrl', encodeURIComponent(episode.key));
  }
  return episode.playUrl;
}

async function kazumiPlay(rule, item, roadIndex, episode) {
  const playUrl = kazumiPlayUrl(rule, item, roadIndex, episode);
  const response = await fetch(playUrl, { redirect: 'error', signal: AbortSignal.timeout(3000) });
  assert.equal(response.status, 200, rule.name + ' play status');
  const src = kzVideoSrc(await response.text());
  assert.ok(src, rule.name + ' video src');
  return { playUrl, videoSrcRaw: src, videoUrl: new URL(src, playUrl).href };
}

function kazumiEpisodeFromUrl(url) {
  const path = decodeURIComponent(new URL(url).pathname);
  const byMedia = kazumiEpisodes.find(episode => episode.mediaPath === path);
  if (byMedia) return byMedia.id;
  for (const [id, hlsPath] of Object.entries(kazumiTruth.hls.byEpisode)) {
    if (hlsPath === path) return id;
  }
  return null;
}

async function kazumiResolve(rule, keyword) {
  const items = await kazumiSearch(rule, keyword);
  const titles = Object.values(kazumiTruth.kazumi.titles);
  const matched = items.filter(item => titles.includes(item.name));
  if (!matched.length) return { status: 'miss', rule: rule.name, items, matched };
  const seasons = [];
  for (const item of matched) {
    const seasonNumber = item.name === kazumiTruth.kazumi.titles[101] ? 1 : 2;
    const chapters = await kazumiChapters(rule, item);
    if (!chapters.roads.length || chapters.roads.every(road => !road.episodes.length)) {
      return { status: 'miss', rule: rule.name, items, matched, item, chapters };
    }
    const roads = [];
    for (const [roadIndex, road] of chapters.roads.entries()) {
      const episodes = [];
      for (const episode of road.episodes) {
        const play = await kazumiPlay(rule, item, roadIndex, episode);
        const episodeId = kazumiEpisodeFromUrl(play.videoUrl);
        episodes.push({ name: episode.name, key: episode.key, ...play, episodeId,
          transport: new URL(play.videoUrl).pathname.endsWith('.m3u8') ? 'hls' : 'mp4' });
      }
      roads.push({ name: road.name, episodes });
    }
    seasons.push({ item, season: seasonNumber, detailUrl: chapters.detailUrl, roads });
  }
  return { status: 'hit', rule: rule.name, items, matched, seasons };
}

if (kazumiTruth) {
  test('v110 kazumi import file is five flat rules with dynamic port and K1 fields', async t => {
    const lab = await startSource(kazumiFixture);
    t.after(() => lab.stop());
    const importFile = join(kazumiFixture, kazumiTruth.kazumi.importFile);
    assert.ok(existsSync(importFile), 'import file written');
    const text = readFileSync(importFile, 'utf8');
    const rules = JSON.parse(text);
    assert.ok(Array.isArray(rules));
    assert.equal(rules.length, 5);
    const origin = new URL(lab.url).origin;
    const port = new URL(lab.url).port;
    assert.ok(Number(port) >= 1024);
    assert.ok(!text.includes('19081/'));
    assert.ok(!text.includes(import.meta.dirname));
    assert.deepEqual(lab.importRules, rules);
    for (const rel of Object.keys(kazumiTruth.files)) {
      assert.equal(sha256(readFileSync(join(kazumiFixture, rel))), kazumiTruth.files[rel]);
    }
    for (let i = 1; i <= 5; i++) {
      const rule = rules[i - 1];
      const base = origin + '/k' + i + '/';
      const common = {
        name: 'S' + i, version: '1', api: '10', type: 'anime', baseURL: base,
        muliSources: true, useWebview: false, useNativePlayer: true,
        searchURL: base + 'find?q=@keyword', searchList: '//article', searchName: '//a',
        searchResult: '//a', chapterRoads: '//section', chapterResult: '//a', userAgent: '',
      };
      for (const [key, value] of Object.entries(common)) {
        assert.deepEqual(rule[key], value, 'rule ' + i + ' ' + key);
      }
      assert.ok(!('rules' in rule));
      assert.ok(!('mode' in rule));
    }
    assert.equal('searchMode' in rules[0], false);
    assert.equal('chapterMode' in rules[0], false);
    assert.equal('searchApiConfig' in rules[0], false);
    assert.equal('chapterApiConfig' in rules[0], false);
    assert.equal(rules[1].searchMode, 'xpath');
    assert.equal(rules[1].chapterMode, 'xpath');
    assert.equal('searchApiConfig' in rules[1], false);
    assert.equal('chapterApiConfig' in rules[1], false);
    assert.equal(rules[2].searchMode, 'api');
    assert.equal(rules[2].chapterMode, 'xpath');
    assert.deepEqual(rules[2].searchApiConfig, {
      request: { method: 'GET', url: origin + '/k3/find', query: { q: '@keyword' } },
      listPath: '$.list[*]', namePath: '$.name', sourcePath: '$.id',
      sourceTemplate: origin + '/k3/detail/@source',
    });
    assert.equal('chapterApiConfig' in rules[2], false);
    assert.equal(rules[3].searchMode, 'api');
    assert.equal(rules[3].chapterMode, 'api');
    assert.deepEqual(rules[3].searchApiConfig, {
      request: { method: 'GET', url: origin + '/k4/find', query: { q: '@keyword' } },
      listPath: '$.list[*]', namePath: '$.name', sourcePath: '$.id', sourceTemplate: '',
    });
    assert.deepEqual(rules[3].chapterApiConfig, {
      request: { method: 'GET', url: origin + '/k4/detail/@source' },
      episodePage: { url: origin + '/k4/play/@source/@roadNumber/@episodeUrl', query: {} },
      format: 'delimited', roadNamesPath: '$.data.vod_play_from',
      roadEpisodesPath: '$.data.vod_play_url', roadSeparator: '$$$',
      episodeSeparator: '#', fieldSeparator: '$',
    });
    assert.equal(rules[4].searchMode, 'api');
    assert.equal(rules[4].chapterMode, 'api');
    assert.deepEqual(rules[4].searchApiConfig, {
      request: { method: 'POST', url: origin + '/k5/find', bodyType: 'json',
        body: { keyword: '@keyword' } },
      listPath: '$.list[*]', namePath: '$.name', sourcePath: '$.id', sourceTemplate: '',
    });
    assert.deepEqual(rules[4].chapterApiConfig, {
      request: { method: 'GET', url: origin + '/k5/detail/@source' },
      episodePage: { url: origin + '/k5/play/@source/@roadNumber/@episodeUrl', query: {} },
      format: 'nested', roadsPath: '$.roads[*]', roadNamePath: '$.name',
      episodesPath: '$.eps[*]', episodeNamePath: '$.num', episodeUrlPath: '$.key',
    });
  });

  test('v110 kazumi routes match XML and JSON fields, relative hrefs, video src and fourth rule hit', async t => {
    const lab = await startSource(kazumiFixture);
    t.after(() => lab.stop());
    const rules = JSON.parse(readFileSync(join(kazumiFixture, kazumiTruth.kazumi.importFile), 'utf8'));
    const keyword = kazumiTruth.kazumi.cases.primarySearch.keyword;
    for (const index of [0, 1, 2]) {
      const rule = rules[index];
      const items = await kazumiSearch(rule, keyword);
      assert.ok(items.length >= 1, rule.name + ' search returns rows');
      assert.ok(items.every(item => item.name && item.name !== kazumiTruth.kazumi.titles[101] &&
        item.name !== kazumiTruth.kazumi.titles[201]), rule.name + ' misses target title');
      const item = items[0];
      if (rule.searchMode !== 'api') {
        assert.ok(item.href && !/^(?:[a-z]+:|\/\/|\/)/i.test(item.href),
          rule.name + ' relative search href');
      }
      const chapters = await kazumiChapters(rule, item);
      assert.ok(chapters.roads.length >= 1 && chapters.roads[0].episodes.length >= 3,
        rule.name + ' chapter route matches fields');
      for (const episode of chapters.roads[0].episodes) {
        if (rule.chapterMode !== 'api') {
          assert.ok(episode.href && !/^(?:[a-z]+:|\/\/|\/)/i.test(episode.href),
            rule.name + ' relative chapter href');
        }
        const play = await kazumiPlay(rule, item, 0, episode);
        assert.ok(kazumiEpisodeFromUrl(play.videoUrl), rule.name + ' play video src maps to media');
        assert.ok(/\.(?:mp4|m3u8)$/.test(new URL(play.videoUrl).pathname));
      }
      const resolved = await kazumiResolve(rule, keyword);
      assert.equal(resolved.status, 'miss', rule.name + ' misses in primary search');
    }
    const fourth = await kazumiResolve(rules[3], keyword);
    assert.equal(fourth.status, 'hit');
    assert.deepEqual(fourth.seasons.map(season => season.season), [1, 2]);
    for (const season of fourth.seasons) {
      assert.equal(season.item.name, kazumiTruth.kazumi.titles[season.season === 1 ? 101 : 201]);
      assert.equal(season.roads.length, 2);
      assert.deepEqual(season.roads.map(road => road.name), ['直连MP4线', 'HLS备用线']);
      const expectedIds = kazumiTruth.seasons.find(s => s.number === season.season)
        .episodes.map(episode => episode.id);
      for (const road of season.roads) {
        assert.equal(road.episodes.length, 3);
        assert.deepEqual(road.episodes.map(episode => episode.episodeId), expectedIds);
        assert.deepEqual(road.episodes.map(episode => episode.name), ['第1集', '第2集', '第3集']);
      }
      assert.ok(season.roads[0].episodes.every(episode => episode.transport === 'mp4'));
      assert.ok(season.roads[1].episodes.some(episode => episode.transport === 'hls'));
    }
    const mp4Url = fourth.seasons[0].roads[0].episodes[0].videoUrl;
    assert.equal(sha256(Buffer.from(await (await fetch(mp4Url)).arrayBuffer())),
      kazumiTruth.files['s1e1.mp4']);
    const hlsUrl = fourth.seasons[0].roads[1].episodes[0].videoUrl;
    const hlsResponse = await fetch(hlsUrl);
    assert.equal(hlsResponse.status, 200);
    const hlsText = await hlsResponse.text();
    assert.ok(hlsText.includes('#EXT-X-ENDLIST'));
    const segmentLine = hlsText.split(/\r?\n/).find(line => line && !line.startsWith('#'));
    assert.ok(segmentLine && !/^(?:[a-z]+:|\/\/|\/)/i.test(segmentLine));
    const segmentUrl = new URL(segmentLine, hlsUrl);
    const segmentKey = decodeURIComponent(segmentUrl.pathname).slice('/media/'.length);
    assert.equal(sha256(Buffer.from(await (await fetch(segmentUrl)).arrayBuffer())),
      kazumiTruth.files[segmentKey]);
    const fifth = await kazumiResolve(rules[4], keyword);
    assert.equal(fifth.status, 'hit');
  });

  test('v110 kazumi independent same-version source-switch input keeps episode identity', async t => {
    const lab = await startSource(kazumiFixture);
    t.after(() => lab.stop());
    const inputPath = join(kazumiFixture, kazumiTruth.kazumi.sourceSwitchFile);
    assert.equal(sha256(readFileSync(inputPath)), kazumiTruth.kazumi.sourceSwitchHash);
    const input = JSON.parse(readFileSync(inputPath, 'utf8'));
    assert.equal(input.version, '1');
    assert.deepEqual(input.rules, ['S4', 'S5']);
    assert.equal(input.keyword, kazumiTruth.kazumi.word);
    const rules = JSON.parse(readFileSync(join(kazumiFixture, kazumiTruth.kazumi.importFile), 'utf8'));
    const selected = rules.filter(rule => input.rules.includes(rule.name));
    assert.equal(selected.length, 2);
    assert.ok(selected.every(rule => rule.version === input.version));
    const results = {};
    for (const rule of selected) {
      const resolved = await kazumiResolve(rule, input.keyword);
      assert.equal(resolved.status, 'hit', rule.name);
      assert.deepEqual(resolved.seasons.map(season => season.season), input.expected.seasons);
      results[rule.name] = resolved;
    }
    const idsByRule = {};
    for (const [name, resolved] of Object.entries(results)) {
      const roads = resolved.seasons.flatMap(season => season.roads);
      assert.ok(roads.every(road => road.episodes.length === input.expected.episodesPerSeason));
      const episodeIds = resolved.seasons.flatMap(season =>
        season.roads[0].episodes.map(episode => episode.episodeId));
      assert.deepEqual(episodeIds, input.expected.episodeIds);
      idsByRule[name] = episodeIds;
      const transports = new Set(resolved.seasons.flatMap(season =>
        season.roads.flatMap(road => road.episodes.map(episode => episode.transport))));
      for (const transport of input.expected.transports[name]) assert.ok(transports.has(transport));
      assert.equal(resolved.seasons[0].detailUrl.includes('/k4/'), name === 'S4');
    }
    assert.deepEqual(idsByRule.S4, idsByRule.S5);
    const s4S1 = results.S4.seasons[0].roads;
    const s5S1 = results.S5.seasons[0].roads;
    const mp4Urls = [
      s4S1.find(road => road.episodes[0].transport === 'mp4').episodes[0].videoUrl,
      s5S1.find(road => road.episodes[0].transport === 'mp4').episodes[0].videoUrl,
    ];
    for (const url of mp4Urls) {
      assert.equal(sha256(Buffer.from(await (await fetch(url)).arrayBuffer())),
        kazumiTruth.files['s1e1.mp4']);
    }
    const hlsUrls = [
      s4S1.find(road => road.episodes[0].transport === 'hls').episodes[0].videoUrl,
      s5S1.find(road => road.episodes[0].transport === 'hls').episodes[0].videoUrl,
    ];
    assert.deepEqual(hlsUrls.map(url => new URL(url).pathname),
      ['/media/hls/s1e1/media.m3u8', '/media/hls/s1e1/media.m3u8']);
  });

  test('v110 kazumi reports chapter mismatch and same URL different episode truth', async t => {
    const lab = await startSource(kazumiFixture);
    t.after(() => lab.stop());
    const rules = JSON.parse(readFileSync(join(kazumiFixture, kazumiTruth.kazumi.importFile), 'utf8'));
    const rule4 = rules[3];
    const mismatchTruth = kazumiTruth.kazumi.cases.chapterMismatch;
    const chapters = await kazumiChapters(rule4, { source: '199' });
    assert.equal(new URL(chapters.detailUrl).pathname, mismatchTruth.detailPath);
    const observations = [];
    for (const [roadIndex, road] of chapters.roads.entries()) {
      for (const [index, episode] of road.episodes.entries()) {
        const play = await kazumiPlay(rule4, { source: '199' }, roadIndex, episode);
        const actualEpisode = kazumiEpisodeFromUrl(play.videoUrl);
        observations.push({ label: episode.name,
          expectedEpisode: mismatchTruth.episodes[index].expectedEpisode,
          actualEpisode, mismatch: actualEpisode !== mismatchTruth.episodes[index].expectedEpisode });
      }
    }
    assert.equal(observations.length, mismatchTruth.episodes.length);
    assert.deepEqual(observations.map(o => o.label), mismatchTruth.episodes.map(e => e.label));
    assert.deepEqual(observations.map(o => o.actualEpisode),
      mismatchTruth.episodes.map(e => e.actualEpisode));
    assert.deepEqual(observations.map(o => o.mismatch), mismatchTruth.episodes.map(e => e.mismatch));
    assert.equal(observations.filter(o => o.mismatch).length, mismatchTruth.mismatchCount);
    const sameUrlTruth = kazumiTruth.kazumi.cases.sameUrlDifferentEpisode;
    const url = lab.url + sameUrlTruth.path;
    const firstHtml = await (await fetch(url)).text();
    const secondHtml = await (await fetch(url)).text();
    const firstSrc = new URL(kzVideoSrc(firstHtml), url).href;
    const secondSrc = new URL(kzVideoSrc(secondHtml), url).href;
    assert.notEqual(firstSrc, secondSrc);
    const episodes = [kazumiEpisodeFromUrl(firstSrc), kazumiEpisodeFromUrl(secondSrc)];
    assert.deepEqual(episodes, sameUrlTruth.expectedEpisodes);
    for (const [index, episodeId] of episodes.entries()) {
      const src = index === 0 ? firstSrc : secondSrc;
      const expected = kazumiEpisodes.find(episode => episode.id === episodeId);
      assert.equal(sha256(Buffer.from(await (await fetch(src)).arrayBuffer())),
        kazumiTruth.files[expected.file]);
    }
    assert.notDeepEqual(kazumiEpisodes.find(e => e.id === episodes[0]).marker.rgb,
      kazumiEpisodes.find(e => e.id === episodes[1]).marker.rgb);
  });

  test('v110 kazumi loopback stop cleans listeners, import rewrites per dynamic port, logs redact', async t => {
    const lab1 = await startSource(kazumiFixture);
    t.after(() => lab1.stop());
    const importPath = join(kazumiFixture, kazumiTruth.kazumi.importFile);
    const port1 = new URL(lab1.url).port;
    let fileText = readFileSync(importPath, 'utf8');
    assert.ok(JSON.parse(fileText).every(rule => new URL(rule.baseURL).port === port1));
    const secrets = ['kazumi-token-secret-1', 'kazumi-query-secret-2', 'kazumi-header-secret-3'];
    const response = await fetch(lab1.url + '/k4/find?q=' + encodeURIComponent(kazumiTruth.word) +
      '&token=' + secrets[0] + '&q2=' + secrets[1], { headers: { 'X-Api-Key': secrets[2] } });
    assert.equal(response.status, 200);
    await response.json();
    const statsText = await (await fetch(lab1.url + '/stats')).text();
    for (const secret of secrets) assert.ok(!statsText.includes(secret));
    const stats = JSON.parse(statsText);
    assert.ok(stats.logs.length > 0);
    for (const entry of stats.logs) {
      assert.ok(!entry.path.includes('?'));
      assert.ok(!('headers' in entry) && !('body' in entry) && !('query' in entry));
    }
    const stopped1 = await lab1.stop();
    assert.equal(stopped1.running, false);
    assert.equal(await refused('http://127.0.0.1:' + port1 + '/stats'), true);
    const lab2 = await startSource(kazumiFixture);
    t.after(() => lab2.stop());
    const port2 = new URL(lab2.url).port;
    fileText = readFileSync(importPath, 'utf8');
    assert.ok(JSON.parse(fileText).every(rule => new URL(rule.baseURL).port === port2));
    assert.ok(!fileText.includes(import.meta.dirname));
  });
}

function writeTinyKazumiFixture(dir) {
  const put = (rel, body) => {
    const path = join(dir, ...rel.split('/'));
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, body);
    return sha256(Buffer.isBuffer(body) ? body : Buffer.from(body));
  };
  const word = '星 海&+';
  const ids = ['s1e1', 's1e2', 's1e3', 's2e1', 's2e2', 's2e3'];
  const files = {};
  const seasons = [1, 2].map(number => ({ number, episodes: [] }));
  for (const [index, id] of ids.entries()) {
    const bytes = Buffer.from('self-made-kazumi-sample-' + id);
    const file = id + '.mp4';
    files[file] = put(file, bytes);
    seasons[Math.floor(index / 3)].episodes.push({
      id, season: Math.floor(index / 3) + 1, episode: index % 3 + 1,
      file, mediaPath: '/media/' + file, hash: files[file], size: bytes.length,
      seconds: 1, frames: 1,
      marker: {
        id: 'S' + (Math.floor(index / 3) + 1) + 'E' + (index % 3 + 1),
        hex: '#' + [30 + index, 60 + index, 90 + index].map(v => v.toString(16).padStart(2, '0')).join(''),
        toneHz: 300 + index * 20,
        rgb: [30 + index, 60 + index, 90 + index],
        frameHash: 'tiny-frame-' + id,
      },
    });
  }
  files['hls/s1e1/media.m3u8'] = put('hls/s1e1/media.m3u8',
    '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nseg0.ts\n#EXT-X-ENDLIST\n');
  files['hls/s1e1/seg0.ts'] = put('hls/s1e1/seg0.ts', Buffer.from('tiny-kazumi-segment'));
  const switchInput = {
    version: '1', keyword: word, rules: ['S4', 'S5'],
    expected: { seasons: [1, 2], episodesPerSeason: 3, episodeIds: ids, transports: { S4: ['mp4', 'hls'], S5: ['mp4', 'hls'] } },
  };
  files['source_switch.json'] = put('source_switch.json', JSON.stringify(switchInput));
  const truth = {
    version: 3, profile: 'v110-kazumi', word,
    series: { seasons: 2, episodesPerSeason: 3 }, seasons, files,
    hls: { byEpisode: { s1e1: '/media/hls/s1e1/media.m3u8' } },
    kazumi: {
      importFile: 'kazumi_import.json',
      sourceSwitchFile: 'source_switch.json',
      sourceSwitchHash: files['source_switch.json'],
      word,
      titles: { 101: word + ' S1', 201: word + ' S2' },
      cases: {
        primarySearch: {
          keyword: word,
          expected: [
            { rule: 'S1', status: 'miss' }, { rule: 'S2', status: 'miss' },
            { rule: 'S3', status: 'miss' }, { rule: 'S4', status: 'hit' },
          ],
        },
        sourceSwitch: { version: '1' },
        chapterMismatch: {
          detailPath: '/k4/detail/199',
          episodes: [{ label: '第1集', expectedEpisode: 's1e1', actualEpisode: 's1e1', mismatch: false }],
        },
        sameUrlDifferentEpisode: {
          path: '/k4/play/alias/0/same-url', expectedEpisodes: ['s1e1', 's2e3'],
        },
      },
    },
  };
  put('truth.json', JSON.stringify(truth));
  return truth;
}

const repoIndexFieldSet = [
  'antiCrawlerEnabled', 'author', 'lastUpdate', 'name', 'useNativePlayer', 'version',
];

function rawHttpGet(url) {
  return new Promise((resolve, reject) => {
    const req = httpRequest(url, { method: 'GET' }, res => {
      const chunks = [];
      res.on('data', chunk => chunks.push(chunk));
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers,
        body: Buffer.concat(chunks) }));
    });
    req.on('error', reject);
    req.end();
  });
}

test('repo indexes are frozen 13-item flat K1 arrays under same origin with ETags', async t => {
  const dir = folder(t);
  writeTinyKazumiFixture(dir);
  const lab = await startSource(dir);
  t.after(() => lab.stop());
  const origin = new URL(lab.url).origin;

  for (const repo of ['a', 'b']) {
    const response = await fetch(lab.url + `/repos/${repo}/index.json`);
    assert.equal(response.status, 200, `repo ${repo} index status`);
    assert.match(response.headers.get('content-type') || '', /application\/json/);
    const bytes = Buffer.from(await response.arrayBuffer());
    assert.equal(response.headers.get('etag'), '"' + sha256(bytes) + '"');
    const index = JSON.parse(bytes.toString('utf8'));
    assert.ok(Array.isArray(index), 'index must be flat JSON array');
    assert.equal(index.length, 13, 'frozen 13 items');
    for (const entry of index) {
      assert.deepEqual(Object.keys(entry).sort(), repoIndexFieldSet);
      assert.equal(typeof entry.name, 'string');
      assert.equal(typeof entry.version, 'string');
      assert.equal(typeof entry.useNativePlayer, 'boolean');
      assert.equal(typeof entry.antiCrawlerEnabled, 'boolean');
      assert.equal(typeof entry.author, 'string');
      assert.equal(typeof entry.lastUpdate, 'string');
      assert.ok(!Number.isNaN(Date.parse(entry.lastUpdate)));
    }
    const names = index.map(entry => entry.name);
    assert.equal(names.filter(name => name === 'xpath-miss').length, 2, 'duplicate row retained');
    assert.equal(new Set(names).size, 12);
    assert.ok(!/"(?:rank|hot|popular|downloads|recommend\w*)"\s*:/.test(bytes.toString('utf8')));
  }
  const truth = lab.repository?.truth;
  assert.ok(truth, 'repository truth descriptor');
  assert.equal(truth.indexFields.join(','), repoIndexFieldSet.join(','));
  assert.equal(truth.noDefaultRepository, true);
  assert.equal(truth.noRecommendations, true);
  assert.deepEqual(Object.keys(lab.repository.paths).sort(),
    ['aIndex', 'bIndex', 'control', 'state']);

  for (const path of ['/repos/index.json', '/repos/default/index.json',
    '/repos/a/recommend.json', '/repos/a/hot.json', '/recommendations/index.json']) {
    assert.equal((await fetch(lab.url + path)).status, 404, path + ' absent');
  }

  const firstRule = await fetch(lab.url + '/repos/a/api-hit.json');
  assert.equal(firstRule.status, 200);
  const firstBytes = Buffer.from(await firstRule.arrayBuffer());
  assert.equal(firstRule.headers.get('etag'), '"' + sha256(firstBytes) + '"');
  const ruleDoc = JSON.parse(firstBytes.toString('utf8'));
  assert.equal(ruleDoc.baseURL, origin + '/k4/');
  assert.ok(!/https?:\/\/(?!127\.0\.0\.1(?::\d+)?(?:\/|$))/i.test(firstBytes.toString('utf8')));
  assert.equal(sha256(firstBytes), truth.a.revisions[1].ruleHashes['api-hit']);

  for (let i = 1; i <= 5; i++) {
    let response;
    if (i === 5) {
      response = await fetch(lab.url + '/k5/find', { method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ keyword: '星 海&+' }) });
    } else {
      response = await fetch(lab.url + `/k${i}/find?q=` + encodeURIComponent('星 海&+'));
    }
    assert.equal(response.status, 200, 'existing k rule route ' + i);
    await response.arrayBuffer();
  }
  const media = await fetch(lab.url + '/media/s1e1.mp4');
  assert.equal(media.status, 200);
  const mediaBytes = Buffer.from(await media.arrayBuffer());
  assert.equal(media.headers.get('etag'), '"' + sha256(mediaBytes) + '"');
  assert.equal(sha256(mediaBytes), (JSON.parse(readFileSync(join(dir, 'truth.json'), 'utf8'))).files['s1e1.mp4']);

  const statsResponse = await fetch(lab.url + '/stats?token=repo-stats-secret-1', {
    headers: { 'X-Api-Key': 'repo-stats-secret-2' },
  });
  const statsText = await statsResponse.text();
  assert.ok(!statsText.includes('repo-stats-secret-1'));
  assert.ok(!statsText.includes('repo-stats-secret-2'));
  const stats = JSON.parse(statsText);
  assert.ok(stats.repo.requests > 0 && stats.repo.index > 0 && stats.repo.rules > 0);
  assert.ok(stats.repo.forbiddenHits === 0 && stats.repo.externalRequests === 0);
  for (const entry of stats.logs) {
    assert.ok(!entry.path.includes('?'));
    assert.ok(!('headers' in entry) && !('body' in entry) && !('query' in entry));
  }
});

test('repo A mixed entries, malicious paths, gzip/redirect negatives and B isolation', async t => {
  const dir = folder(t);
  writeTinyKazumiFixture(dir);
  const lab = await startSource(dir);
  t.after(() => lab.stop());
  const truthDoc = lab.repository?.truth;
  assert.ok(truthDoc, 'repository truth descriptor');

  const indexResponse = await fetch(lab.url + '/repos/a/index.json');
  assert.equal(indexResponse.status, 200);
  const aIndexBytes = Buffer.from(await indexResponse.arrayBuffer());
  const aIndex = JSON.parse(aIndexBytes.toString('utf8'));
  assert.deepEqual(aIndex.map(entry => entry.name), truthDoc.a.revisions[1].order);
  assert.equal(truthDoc.a.revisions[1].indexSha256, sha256(aIndexBytes));

  for (const [name, hash] of Object.entries(truthDoc.a.revisions[1].ruleHashes)) {
    const response = await fetch(lab.url + `/repos/a/${encodeURIComponent(name)}.json`);
    assert.equal(response.status, 200, name);
    const bytes = Buffer.from(await response.arrayBuffer());
    assert.equal(sha256(bytes), hash, name + ' sha');
    assert.equal(response.headers.get('etag'), '"' + hash + '"');
  }
  const hitRule = JSON.parse(Buffer.from(await (await fetch(lab.url + '/repos/a/api-hit.json')).arrayBuffer()).toString('utf8'));
  assert.equal(hitRule.searchMode, 'api');
  assert.equal(hitRule.chapterMode, 'api');
  assert.equal(hitRule['api'], '10');
  const unsupported = JSON.parse(Buffer.from(await (await fetch(lab.url + '/repos/a/unsupported-mode.json')).arrayBuffer()).toString('utf8'));
  assert.equal(unsupported.searchMode, 'graphql');
  assert.equal(truthDoc.a.revisions[1].unsupported.includes('unsupported-mode'), true);
  const broken = await fetch(lab.url + '/repos/a/broken-json.json');
  assert.equal(broken.status, 200);
  const brokenText = Buffer.from(await broken.arrayBuffer()).toString('utf8');
  assert.throws(() => JSON.parse(brokenText));
  assert.equal((await fetch(lab.url + '/repos/a/missing-file.json')).status, 404);

  const maliciousPaths = [
    '/repos/a/..%2fescape.json', '/repos/a/%2e%2e%2fescape.json',
    '/repos/a/..%5cescape.json', '/repos/a/%2e%2e%2fb%2fapi-hit.json',
    '/repos/a/sub%2f..%2f..%2fb%2findex.json',
  ];
  for (const path of maliciousPaths) {
    const response = await fetch(lab.url + path);
    assert.ok(response.status === 400 || response.status === 404, path + ' status');
    const text = await response.text();
    assert.ok(!text.includes('api-hit'), path + ' never serves B rule');
  }
  const afterMalicious = await (await fetch(lab.url + '/stats')).json();
  assert.ok(afterMalicious.repo.pathRejected >= maliciousPaths.length);
  assert.ok(afterMalicious.repo.traversalRejected >= 4);

  const bIndexResponse = await fetch(lab.url + '/repos/b/index.json');
  assert.equal(bIndexResponse.status, 200);
  const bIndex = JSON.parse(Buffer.from(await bIndexResponse.arrayBuffer()).toString('utf8'));
  const sameNames = ['xpath-miss', 'api-hit', 'rename-old', 'broken-json', 'missing-file'];
  for (const name of sameNames) {
    assert.ok(bIndex.some(entry => entry.name === name), 'B same-name index ' + name);
    const aResponse = await fetch(lab.url + `/repos/a/${name}.json`);
    const bResponse = await fetch(lab.url + `/repos/b/${name}.json`);
    assert.equal(bResponse.status, 200, 'B has own file ' + name);
    if (aResponse.status === 200) {
      const aBytes = Buffer.from(await aResponse.arrayBuffer());
      const bBytes = Buffer.from(await bResponse.arrayBuffer());
      assert.notEqual(sha256(aBytes), sha256(bBytes), 'B does not share A bytes ' + name);
    } else {
      const bBytes = Buffer.from(await bResponse.arrayBuffer());
      assert.equal(sha256(bBytes), truthDoc.b.revisions[1].ruleHashes[name]);
    }
  }
  const aHitBefore = Buffer.from(await (await fetch(lab.url + '/repos/a/api-hit.json')).arrayBuffer());
  const bHit = Buffer.from(await (await fetch(lab.url + '/repos/b/api-hit.json')).arrayBuffer());
  const aHitAfter = Buffer.from(await (await fetch(lab.url + '/repos/a/api-hit.json')).arrayBuffer());
  assert.notEqual(sha256(aHitBefore), sha256(bHit));
  assert.deepEqual(aHitBefore, aHitAfter, 'B fetch never takes over A');

  const gzipValid = await rawHttpGet(lab.url + '/repos/a/index.json?fault=gzip-valid');
  assert.equal(gzipValid.status, 200);
  assert.equal(gzipValid.headers['content-encoding'], 'gzip');
  assert.equal(gzipValid.headers.etag, '"' + sha256(gzipValid.body) + '"');
  assert.deepEqual(gunzipSync(gzipValid.body), aIndexBytes);
  assert.ok(truthDoc.a.faults.gzipValidPct > 0 && truthDoc.a.faults.gzipValidPct < 100);

  const gzipCorrupt = await rawHttpGet(lab.url + '/repos/a/index.json?fault=gzip-corrupt');
  assert.equal(gzipCorrupt.status, 200);
  assert.equal(gzipCorrupt.headers['content-encoding'], 'gzip');
  assert.equal(gzipCorrupt.headers.etag, '"' + sha256(gzipCorrupt.body) + '"');
  assert.throws(() => gunzipSync(gzipCorrupt.body));

  const gzipBomb = await rawHttpGet(lab.url + '/repos/a/index.json?fault=gzip-bomb');
  assert.equal(gzipBomb.status, 200);
  assert.equal(gzipBomb.headers['content-encoding'], 'gzip');
  assert.equal(gzipBomb.headers.etag, '"' + sha256(gzipBomb.body) + '"');
  const bombExpanded = gunzipSync(gzipBomb.body);
  assert.equal(bombExpanded.length, truthDoc.a.faults.gzipBombBytes);
  assert.ok(gzipBomb.body.length < 4096 && bombExpanded.length / gzipBomb.body.length > 100);

  const challenge = await fetch(lab.url + '/repos/a/index.json?fault=challenge');
  assert.equal(challenge.status, 200);
  assert.match(challenge.headers.get('content-type') || '', /text\/html/);
  const challengeText = Buffer.from(await challenge.arrayBuffer()).toString('utf8');
  assert.throws(() => JSON.parse(challengeText));

  assert.equal((await fetch(lab.url + '/repos/a/index.json?fault=missing')).status, 404);
  const redirectExternal = await fetch(lab.url + '/repos/a/index.json?fault=redirect-external',
    { redirect: 'manual' });
  assert.equal(redirectExternal.status, 302);
  assert.equal(new URL(redirectExternal.headers.get('location')).hostname, 'forbidden.invalid');
  const redirectCross = await fetch(lab.url + '/repos/a/index.json?fault=redirect-cross-repo',
    { redirect: 'manual' });
  assert.equal(redirectCross.status, 302);
  assert.equal(redirectCross.headers.get('location'), '/repos/b/index.json');
  assert.equal((await fetch(lab.url + '/repos/a/index.json?fault=bogus')).status, 400);

  const statsText = await (await fetch(lab.url + '/stats?token=repo-secret-3', {
    headers: { Authorization: 'Bearer repo-secret-4' },
  })).text();
  assert.ok(!statsText.includes('repo-secret-3') && !statsText.includes('repo-secret-4'));
  const stats = JSON.parse(statsText);
  assert.ok(stats.repo.gzip >= 3);
  assert.ok(stats.repo.redirects >= 2);
  assert.ok(stats.repo.faults['gzip-corrupt'] >= 1);
  assert.equal(stats.repo.forbiddenHits, 0);
  assert.equal(stats.repo.externalRequests, 0);
  assert.ok(stats.repo.byRepo.a > 0 && stats.repo.byRepo.b > 0);
});

test('repo A revision control covers text edit, rename, delist, expansion, extension and index change', async t => {
  const dir = folder(t);
  writeTinyKazumiFixture(dir);
  const lab = await startSource(dir);
  t.after(() => lab.stop());
  const truthDoc = lab.repository?.truth;
  assert.ok(truthDoc, 'repository truth descriptor');

  const getBytes = async path => {
    const response = await fetch(lab.url + path);
    assert.equal(response.status, 200, path);
    return Buffer.from(await response.arrayBuffer());
  };
  const index1Bytes = await getBytes('/repos/a/index.json');
  const index1 = JSON.parse(index1Bytes.toString('utf8'));
  const bIndexBytes = await getBytes('/repos/b/index.json');
  const bHitBytes = await getBytes('/repos/b/api-hit.json');
  const hitOld = await getBytes('/repos/a/api-hit.json');
  const renameOld = await getBytes('/repos/a/rename-old.json');
  const expandOld = await getBytes('/repos/a/expand.json');
  const extendedOld = await getBytes('/repos/a/extended.json');

  const control = await fetch(lab.url + '/repos/control', {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ repository: 'a', revision: 2 }),
  });
  assert.equal(control.status, 200);
  assert.deepEqual(await control.json(), { ok: true, repository: 'a', revision: 2 });
  assert.deepEqual(await (await fetch(lab.url + '/repos/state')).json(),
    { a: { revision: 2 }, b: { revision: 1 } });

  const index2Bytes = await getBytes('/repos/a/index.json');
  assert.notEqual(sha256(index1Bytes), sha256(index2Bytes));
  assert.equal(sha256(index2Bytes), truthDoc.a.revisions[2].indexSha256);
  const index2 = JSON.parse(index2Bytes.toString('utf8'));
  assert.equal(index2.length, 13);
  assert.deepEqual(index2.map(entry => entry.name), truthDoc.a.revisions[2].order);
  const entry = (list, name) => list.find(item => item.name === name);

  assert.deepEqual(entry(index2, 'api-hit'), entry(index1, 'api-hit'));
  const hitNew = await getBytes('/repos/a/api-hit.json');
  assert.equal(JSON.parse(hitOld).version, '1');
  assert.equal(JSON.parse(hitNew).version, '1');
  assert.notEqual(sha256(hitOld), sha256(hitNew));
  assert.equal(sha256(hitNew), truthDoc.a.lifecycle.sameVersionTextChange.newHash);

  assert.equal(entry(index2, 'rename-old'), undefined);
  assert.ok(entry(index2, 'rename-new'));
  assert.equal((await fetch(lab.url + '/repos/a/rename-old.json')).status, 404);
  const renameNew = await getBytes('/repos/a/rename-new.json');
  assert.notEqual(sha256(renameOld), sha256(renameNew));
  assert.equal(JSON.parse(renameNew).name, 'rename-new');

  assert.equal(entry(index2, 'delisted'), undefined);
  assert.equal((await fetch(lab.url + '/repos/a/delisted.json')).status, 404);
  assert.ok(entry(index2, 'rev2-added'));
  await getBytes('/repos/a/rev2-added.json');

  const expandNewEntry = entry(index2, 'expand');
  const expandOldEntry = entry(index1, 'expand');
  assert.equal(expandNewEntry.version, expandOldEntry.version);
  assert.equal(expandOldEntry.useNativePlayer, true);
  assert.equal(expandOldEntry.antiCrawlerEnabled, false);
  assert.equal(expandNewEntry.useNativePlayer, false);
  assert.equal(expandNewEntry.antiCrawlerEnabled, true);
  const expandNew = await getBytes('/repos/a/expand.json');
  assert.notEqual(sha256(expandOld), sha256(expandNew));
  assert.equal(JSON.parse(expandNew).useWebview, true);
  assert.equal(JSON.parse(expandNew).searchMode, 'api');
  assert.equal(truthDoc.a.lifecycle.expand.expanded, true);

  const extendedNewEntry = entry(index2, 'extended');
  const extendedOldEntry = entry(index1, 'extended');
  assert.equal(extendedNewEntry.lastUpdate, truthDoc.a.lifecycle.extend.newLastUpdate);
  assert.equal(extendedNewEntry.version, extendedOldEntry.version);
  assert.equal(extendedOldEntry.lastUpdate, truthDoc.a.lifecycle.extend.oldLastUpdate);
  assert.equal(sha256(await getBytes('/repos/a/extended.json')), sha256(extendedOld));

  assert.deepEqual(await getBytes('/repos/b/index.json'), bIndexBytes);
  assert.deepEqual(await getBytes('/repos/b/api-hit.json'), bHitBytes);
  const aHitAfterB = await getBytes('/repos/a/api-hit.json');
  assert.deepEqual(aHitAfterB, hitNew);

  const revisionView = await getBytes('/repos/a/index.json?revision=1');
  assert.deepEqual(revisionView, index1Bytes);
  assert.equal((await fetch(lab.url + '/repos/a/delisted.json?revision=1')).status, 200);

  for (const payload of [
    { repository: 'a', revision: 3 }, { repository: 'c', revision: 1 },
    { repository: 'b', revision: 2 },
  ]) {
    const response = await fetch(lab.url + '/repos/control', {
      method: 'POST', headers: { 'content-type': 'application/json' },
      body: JSON.stringify(payload),
    });
    assert.equal(response.status, 400);
  }
  const restore = await fetch(lab.url + '/repos/control', {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ repository: 'a', revision: 1 }),
  });
  assert.equal(restore.status, 200);
  assert.deepEqual(await getBytes('/repos/a/index.json'), index1Bytes);
  assert.deepEqual(await getBytes('/repos/a/api-hit.json'), hitOld);
  assert.equal((await fetch(lab.url + '/repos/a/rename-old.json')).status, 200);

  const existingRoute = await fetch(lab.url + '/k4/find?q=' + encodeURIComponent('星 海&+'));
  assert.equal(existingRoute.status, 200);
  assert.equal(JSON.parse(Buffer.from(await (await fetch(lab.url + '/repos/a/api-hit.json')).arrayBuffer()).toString('utf8')).baseURL,
    new URL(lab.url).origin + '/k4/');
});
