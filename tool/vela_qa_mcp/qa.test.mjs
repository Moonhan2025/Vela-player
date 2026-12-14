import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { request as httpRequest, Agent as HttpAgent } from 'node:http';
import { mkdir, mkdtemp, readFile, rm, writeFile, unlink } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import { parseBench } from './checks.mjs';
import { runArchGuard } from './arch_guard.mjs';
import { inspectPng } from './session.mjs';
import { crc32, deflateSync } from 'node:zlib';

const client = new Client({ name: 'probe', version: '1' });
const root = await mkdtemp(join(tmpdir(), 'vela-test-'));
const call = async (name, args = {}) =>
  (await client.callTool({ name: 'vela_' + name, arguments: args })).structuredContent;

test.before(() => client.connect(new StdioClientTransport({
  command: process.execPath, args: [join(import.meta.dirname, 'index.mjs')],
})));
test.after(async () => {
  await call('mock_nas', { action: 'stop' }).catch(() => {});
  await client.close();
  await rm(root, { recursive: true });
});

test('stdio inventory and offline QA', async () => {
  const { tools } = await client.listTools();
  assert.deepEqual(tools.map(t => t.name), ['session','capture','mpv_log','bench_cold_start',
    'sentinels','package_audit','state','action','mock_nas'].map(n => 'vela_' + n));
  console.log('inventory bytes', Buffer.byteLength(JSON.stringify(tools)));
  assert.ok(JSON.stringify(tools).length < 4000);
  assert.equal(tools.length, 9);
  assert.equal((await call('capture', { outputPath: 'unused.png', sampleStats: true })).error, 'no_session');
  assert.equal((await call('capture', { outputPath: 'unused.png', sampleStats: 1 })).error, 'invalid_arguments');
  assert.equal((await call('state')).error, 'bridge_unavailable');
  assert.equal((await call('action', { action: 'play_pause' })).error, 'bridge_unavailable');
  assert.equal((await call('session', { action: 'status' })).running, false);
  assert.equal((await call('mock_nas', { action: 'status' })).running, false);
});

test('architecture boundaries, nested comments, raw multiline strings and physical lines', async () => {
  const repoRoot = await mkdtemp(join(root, 'guard-'));
  const core = 'packages/vela_core', app = 'apps/vela_desktop/lib/src';
  const pub = core + '/pubspec.yaml', lib = core + '/lib/a.dart';
  const ui = app + '/ui/a.dart', controller = app + '/app/vela_player_controller.dart';
  async function put(file, source) {
    await mkdir(join(repoRoot, file, '..'), { recursive: true });
    await writeFile(join(repoRoot, file), source);
  }
  const drive = 'H' + ':\\secret';
  await put(pub, 'dependencies:\n  meta: any\ndev_dependencies:\n  test: any');
  await put(lib, "// import 'dart:ffi';\nexport 'dart:async';");
  await put(ui, [
    "/* nested /* test */ BackdropFilter('侧车') */",
    "final DPAPI = RegExp(r'^[A-Za-z]:[\\\\/]'); // BackdropFilter()",
    "const k = ValueKey<String>('BYOR');",
    "final time = RegExp(r'\\d:\\d');",
    "final sys = Platform.environment['WINDIR'] ?? r'C" + ":\\Windows';",
    "Text('https://example.org'); // 'DPAPI'",
    "final text = 'BackdropFilter';",
    "final redactedDiagnosticExport = 'DPAPI';",
    "Text('用户 $BYOR');",
  ].join('\n'));
  await put(app + '/ui/diagnostics_pane.dart', "Text('侧车 DPAPI');");
  await put('packaging/a.ps1', "# " + drive + "\n$x = \"$env:LOCALAPPDATA\\app\"\n'y@users.noreply.github.com'");
  await put(controller, '// line\r\n'.repeat(1350));
  const check = () => runArchGuard({ repoRoot });
  assert.deepEqual(check().violations, []);
  assert.deepEqual(check().checks.controllerLineGuard, { lines: 1350, warnThreshold: 1200, failThreshold: 1350 });
  for (const [file, source, rule, lines] of [
    [lib, "import 'dart:io';\nexport 'stub.dart'\n if (dart.library.io) 'package:http/http.dart';", 'corePurity', [1,3]],
    [pub, "dependencies:\n  meta: any\n  flutter:\n    sdk: flutter", 'corePurity', [3]],
    [pub, 'dependencies: { meta: any, sqlite3: any }', 'corePurity', [1]],
    [ui, "// BackdropFilter\nBackdropFilter.blur();", 'noBackdropFilter', [2]],
    [ui, "Text(r'''https://example.org\n侧车 /* raw */\nDPAPI''');", 'noUiJargon', [2,3]],
    [ui, "Text('${ok ? 'DPAPI' : 'ok'}');", 'noUiJargon', [1]],
    [ui, "final p = r'" + drive + "';", 'noHardcodedSecretsOrDrives', [1]],
    [ui, "final p = RegExp(r'" + drive + "');", 'noHardcodedSecretsOrDrives', [1]],
    [ui, "Text('VelaDataDir BYOR');\nText('Plan B');\nText('conf overlay');\nText('rehost');\n" +
      "Text('M5b');\nText('backend=TensorRT');\nText('（Reduce Motion）');\nText('（Pre-release / RC / Beta）');",
      'noUiJargon', [1,2,3,4,5,6,7,8]],
    ['packaging/a.ps1', "# ok\n'person@example.org'", 'noHardcodedSecretsOrDrives', [2]],
    [controller, '// line\n'.repeat(1350) + 'end', 'controllerLineGuard', [1351]],
  ]) {
    const path = join(repoRoot, file);
    const original = await readFile(path);
    await put(file, source);
    const result = check();
    assert.equal(result.status, 'FAIL', source.slice(0, 60));
    assert.deepEqual(result.violations.map(v => [v.rule, v.file, v.line]), lines.map(n => [rule, file, n]));
    assert.ok(result.violations.every(v => v.snippet));
    await put(file, original);
  }
  assert.equal(check().status, 'PASS');
  await unlink(join(repoRoot, controller));
  assert.equal(check().status, 'FAIL');
});

test('audit runs the real repository guard separately from package hits', async () => {
  const targetDir = await mkdtemp(join(root, 'package-'));
  assert.equal((await call('package_audit', { targetDir })).archGuard, undefined);
  const result = await call('package_audit', { targetDir, runArchGuard: true });
  assert.equal(result.archGuard.status, 'PASS', JSON.stringify(result.archGuard));
  assert.equal(result.status, 'PASS');
  assert.ok(result.archGuard.checks.controllerLineGuard.lines > 0);
  const defaults = await call('package_audit', { runArchGuard: true });
  console.log('default audit', defaults.status, 'hits', defaults.hits.length);
  assert.deepEqual(defaults.archGuard, result.archGuard);
  await writeFile(join(targetDir, 'model.onnx'), '');
  const badPackage = await call('package_audit', { targetDir, runArchGuard: true });
  assert.equal(badPackage.status, 'FAIL');
  assert.equal(badPackage.archGuard.status, 'PASS');
  await unlink(join(targetDir, 'model.onnx'));
});

function png(rows, rgba = false) {
  function chunk(name, data) {
    const bytes = Buffer.alloc(data.length + 12);
    bytes.writeUInt32BE(data.length);
    bytes.write(name, 4);
    data.copy(bytes, 8);
    bytes.writeUInt32BE(crc32(bytes.subarray(4, -4)), bytes.length - 4);
    return bytes;
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(rows[0].length, 0);
  header.writeUInt32BE(rows.length, 4);
  header.set([8, rgba ? 6 : 2], 8);
  return Buffer.concat([Buffer.from('89504e470d0a1a0a', 'hex'), chunk('IHDR', header),
    chunk('IDAT', deflateSync(Buffer.from(rows.flatMap(row => [0, ...row.flat()])))),
    chunk('IEND', Buffer.alloc(0))]);
}

test('InspectPath reads odd-width padded RGB rows, RGBA and strict luma > 8', async () => {
  async function sample(name, rows, rgba) {
    const path = join(root, name + '.png');
    await writeFile(path, png(rows, rgba));
    const { width, height, stats } = await inspectPng(path);
    assert.deepEqual([width,height], [rows[0].length, rows.length]);
    return stats;
  }
  for (const n of [0,255]) {
    const rgb = [n,n,n];
    assert.deepEqual(await sample(String(n), [[[...rgb,255]]], true), {
      meanLuma: n, p50Luma: n, p95Luma: n, maxLuma: n,
      meanRgb: rgb, maxRgb: rgb, nonBlackRatio: n / 255,
    });
  }
  const stripes = await sample('odd stripes', [0,1,2].map(i => Array(3).fill([0,1,2].map(j => i === j ? 255 : 0))));
  assert.deepEqual(stripes, { meanRgb: [85,85,85], maxRgb: [255,255,255],
    meanLuma: 85, p50Luma: 54.21, p95Luma: 182.38, maxLuma: 182.38, nonBlackRatio: 1 });
  const edge = await sample('edge', [[[8,8,8],[9,9,9],[0,0,0]]]);
  assert.equal(edge.nonBlackRatio, 0.3333);
  const tail = await sample('tail', [[...Array(19).fill([20,20,20]), [255,255,255]]]);
  assert.equal(tail.p95Luma, 20);
  assert.equal(tail.maxLuma, 255);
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

test('mock_nas WebDAV auth, PROPFIND encoding, Range, traversal & mediaRoot', async () => {
  const mediaDir = join(root, 'media');
  const outsideFile = join(root, 'secret.txt');
  await writeFile(outsideFile, 'TOP_SECRET');
  await mkdir(mediaDir, { recursive: true });
  await writeFile(join(mediaDir, 'local-sample.mkv'), 'REAL_LOCAL_BYTES_0123456789');

  const s1 = await call('mock_nas', { action: 'start', mediaRoot: mediaDir });
  assert.equal(s1.running, true);
  assert.ok(s1.port > 0);
  // Idempotent repeated start
  const s2 = await call('mock_nas', { action: 'start' });
  assert.equal(s2.port, s1.port);

  const basic = 'Basic ' + Buffer.from(`${s1.credentials.username}:${s1.credentials.password}`).toString('base64');
  // Unauthenticated -> 401
  const unauth = await fetch(`${s1.webdavUrl}/`, { method: 'PROPFIND' });
  assert.equal(unauth.status, 401);
  assert.match(unauth.headers.get('www-authenticate') ?? '', /Basic realm="vela-mock-nas"/);

  // Wrong credentials -> 401
  const badAuth = await fetch(`${s1.webdavUrl}/`, {
    method: 'PROPFIND',
    headers: { Authorization: 'Basic ' + Buffer.from('vela:wrong').toString('base64') },
  });
  assert.equal(badAuth.status, 401);

  // PROPFIND special characters + Depth 0 vs 1
  const dirUrl = `${s1.webdavUrl}/${encodeURIComponent('番剧')}/${encodeURIComponent('[Sub] 冰之城墙')}/`;
  const prop1 = await fetch(dirUrl, { method: 'PROPFIND', headers: { Authorization: basic, Depth: '1' } });
  assert.equal(prop1.status, 207);
  const xml1 = await prop1.text();
  assert.match(xml1, /%5BSub%5D%20%E5%86%B0%E4%B9%8B%E5%9F%8E%E5%A2%99/);
  assert.match(xml1, /01%20%5B1080p%20HEVC%5D\.mkv/);
  assert.match(xml1, /01%20%5B1080p%20HEVC%5D\.ass/);
  assert.match(xml1, /01%20%5B1080p%20HEVC%5D\.srt/);

  const prop0 = await fetch(dirUrl, { method: 'PROPFIND', headers: { Authorization: basic, Depth: '0' } });
  assert.equal((await prop0.text()).match(/<d:response>/g)?.length, 1);

  // Range 206 & invalid Range 416
  const mkvUrl = `${dirUrl}${encodeURIComponent('01 [1080p HEVC].mkv')}`;
  const r206 = await fetch(mkvUrl, { headers: { Authorization: basic, Range: 'bytes=0-63' } });
  assert.equal(r206.status, 206);
  assert.equal(r206.headers.get('accept-ranges'), 'bytes');
  assert.equal(r206.headers.get('content-range'), 'bytes 0-63/4096');
  const buf = Buffer.from(await r206.arrayBuffer());
  assert.equal(buf.length, 64);
  assert.deepEqual([...buf.subarray(0, 4)], [0x1a, 0x45, 0xdf, 0xa3]);

  const r416 = await fetch(mkvUrl, { headers: { Authorization: basic, Range: 'bytes=99999-100000' } });
  assert.equal(r416.status, 416);
  assert.equal(r416.headers.get('content-range'), 'bytes */4096');

  // Subtitles
  const assRes = await fetch(`${dirUrl}${encodeURIComponent('01 [1080p HEVC].ass')}`, { headers: { Authorization: basic } });
  assert.match(await assRes.text(), /\[Events\]/);
  const srtRes = await fetch(`${dirUrl}${encodeURIComponent('01 [1080p HEVC].srt')}`, { headers: { Authorization: basic } });
  assert.match(await srtRes.text(), /00:00:01,000 --> 00:00:05,000/);

  // Real mediaRoot file Range
  const localRes = await fetch(`${s1.webdavUrl}/local-sample.mkv`, { headers: { Authorization: basic, Range: 'bytes=5-9' } });
  assert.equal(localRes.status, 206);
  assert.equal(await localRes.text(), 'LOCAL');

  // Path traversal protection (raw unnormalized .., %2e%2e, %2e., backslash)
  for (const evil of ['/webdav/../../secret.txt', '/webdav/sub/../../secret.txt', '/webdav/%2e%2e/secret.txt', '/webdav/%2e./secret.txt', '/webdav/foo/..', '/webdav/foo\\bar']) {
    const status = await new Promise((resolveStatus, rejectStatus) => {
      const req = httpRequest({ host: '127.0.0.1', port: s1.port, path: evil, headers: { Authorization: basic } }, res => {
        res.resume();
        resolveStatus(res.statusCode);
      });
      req.on('error', rejectStatus);
      req.end();
    });
    assert.equal(status, 403, `Expected 403 for ${evil}, got ${status}`);
  }
  await call('mock_nas', { action: 'stop' });
});

test('mock_nas Emby & Jellyfin REST, cross-source fixture & scrobble reset', async () => {
  const s = await call('mock_nas', { action: 'start' });
  const embyPub = await (await fetch(`${s.embyUrl}/System/Info/Public`)).json();
  const jfPub = await (await fetch(`${s.jellyfinUrl}/System/Info/Public`)).json();
  assert.equal(embyPub.ProductName, 'Emby Server');
  assert.equal(jfPub.ProductName, 'Jellyfin Server');

  // Unauth SysInfo -> 401
  assert.equal((await fetch(`${s.embyUrl}/System/Info`)).status, 401);

  // Login Emby & Jellyfin
  const login = async base => {
    const r = await fetch(`${base}/Users/AuthenticateByName`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ Username: 'vela', Pw: 'test-pass' }),
    });
    assert.equal(r.status, 200);
    return r.json();
  };
  const embyAuth = await login(s.embyUrl);
  const jfAuth = await login(s.jellyfinUrl);

  // Auth headers: X-Emby-Token, MediaBrowser Token, api_key query
  assert.equal((await fetch(`${s.embyUrl}/System/Info`, { headers: { 'X-Emby-Token': embyAuth.AccessToken } })).status, 200);
  assert.equal((await fetch(`${s.embyUrl}/System/Info`, {
    headers: { Authorization: `MediaBrowser Client="Vela", Token="${embyAuth.AccessToken}"` },
  })).status, 200);
  assert.equal((await fetch(`${s.jellyfinUrl}/System/Info?api_key=${jfAuth.AccessToken}`)).status, 200);

  // Views
  const views = await (await fetch(`${s.embyUrl}/Users/${embyAuth.User.Id}/Views`, {
    headers: { 'X-Emby-Token': embyAuth.AccessToken },
  })).json();
  assert.deepEqual(views.Items.map(v => v.Name), ['新番动画', '剧场版']);

  // Items + cross-source fixture verification
  const embyEps = await (await fetch(`${s.embyUrl}/Users/${embyAuth.User.Id}/Items?IncludeItemTypes=Episode,Movie&Recursive=true`, {
    headers: { 'X-Emby-Token': embyAuth.AccessToken },
  })).json();
  const jfEps = await (await fetch(`${s.jellyfinUrl}/Users/${jfAuth.User.Id}/Items?IncludeItemTypes=Episode,Movie&Recursive=true`, {
    headers: { 'X-Emby-Token': jfAuth.AccessToken },
  })).json();
  const embyIce = embyEps.Items.find(i => i.SeriesName === '冰之城墙');
  const jfIce = jfEps.Items.find(i => i.SeriesName === '冰之城墙');
  assert.equal(embyIce.ProviderIds.Bangumi, '483677');
  assert.equal(jfIce.ProviderIds.Bangumi, '483677');
  assert.notEqual(embyIce.MediaSources[0].Size, jfIce.MediaSources[0].Size);
  assert.ok(embyEps.Items.some(i => i.SeriesName === '星尘物语'));
  assert.ok(!jfEps.Items.some(i => i.SeriesName === '星尘物语'));
  const movie = embyEps.Items.find(i => i.Type === 'Movie');
  assert.equal(movie.IndexNumber, undefined);

  // Cover PNG, Direct Play Range 206, Subtitle .ass
  const img = await fetch(`${s.embyUrl}/Items/${embyIce.Id}/Images/Primary?api_key=${embyAuth.AccessToken}`);
  assert.equal(img.headers.get('content-type'), 'image/png');
  assert.deepEqual([...Buffer.from(await img.arrayBuffer()).subarray(0, 4)], [0x89, 0x50, 0x4e, 0x47]);

  const stream = await fetch(`${s.embyUrl}/Videos/${embyIce.Id}/stream?static=true&api_key=${embyAuth.AccessToken}`, {
    headers: { Range: 'bytes=0-31' },
  });
  assert.equal(stream.status, 206);
  assert.equal(stream.headers.get('x-mock-stream-static'), 'true');

  const sub = await fetch(`${s.jellyfinUrl}/Videos/${jfIce.Id}/${jfIce.MediaSources[0].Id}/Subtitles/2/Stream.ass?api_key=${jfAuth.AccessToken}`);
  assert.equal(sub.status, 200);
  assert.match(await sub.text(), /Vela Mock ASS Subtitle/);

  // Scrobble & reset_state
  for (const [ep, ticks] of [['Playing', 1000], ['Playing/Progress', 5000000], ['Playing/Stopped', 14400000000]]) {
    const r = await fetch(`${s.embyUrl}/Sessions/${ep}`, {
      method: 'POST',
      headers: { 'X-Emby-Token': embyAuth.AccessToken, 'Content-Type': 'application/json' },
      body: JSON.stringify({ ItemId: embyIce.Id, PositionTicks: ticks }),
    });
    assert.equal(r.status, 204);
  }
  const afterScrobble = await call('mock_nas', { action: 'status' });
  assert.equal(afterScrobble.scrobbleCount, 3);
  const updatedItems = await (await fetch(`${s.embyUrl}/Users/${embyAuth.User.Id}/Items?ParentId=${embyIce.ParentId}`, {
    headers: { 'X-Emby-Token': embyAuth.AccessToken },
  })).json();
  assert.equal(updatedItems.Items[0].UserData.Played, true);
  assert.equal(updatedItems.Items[0].UserData.PlaybackPositionTicks, 14400000000);

  const reset = await call('mock_nas', { action: 'reset_state' });
  assert.equal(reset.scrobbleCount, 0);
  assert.deepEqual(reset.recentScrobbles, []);
  const resetItems = await (await fetch(`${s.embyUrl}/Users/${embyAuth.User.Id}/Items?ParentId=${embyIce.ParentId}`, {
    headers: { 'X-Emby-Token': embyAuth.AccessToken },
  })).json();
  assert.equal(resetItems.Items[0].UserData.Played, false);
  assert.equal(resetItems.Items[0].UserData.PlaybackPositionTicks, 0);
});

test('mock_nas faults, scope isolation, timeout/keep-alive fast stop & CLI', async () => {
  const s = await call('mock_nas', { action: 'start' });
  const basic = 'Basic ' + Buffer.from(`${s.credentials.username}:${s.credentials.password}`).toString('base64');

  // Scope isolation: jellyfin=http_500, emby & webdav remain 200/207
  await call('mock_nas', { action: 'set_fault', fault: 'http_500', scope: 'jellyfin' });
  assert.equal((await fetch(`${s.jellyfinUrl}/System/Info/Public`)).status, 500);
  assert.equal((await fetch(`${s.embyUrl}/System/Info/Public`)).status, 200);
  assert.equal((await fetch(`${s.webdavUrl}/`, { method: 'PROPFIND', headers: { Authorization: basic } })).status, 207);

  for (const [fault, code] of [['auth_401', 401], ['missing_404', 404]]) {
    await call('mock_nas', { action: 'set_fault', fault, scope: 'all' });
    assert.equal((await fetch(`${s.embyUrl}/System/Info/Public`)).status, code);
  }

  // redirect_302 manual vs follow
  await call('mock_nas', { action: 'set_fault', fault: 'redirect_302', scope: 'emby' });
  const manual = await fetch(`${s.embyUrl}/System/Info/Public`, { redirect: 'manual' });
  assert.equal(manual.status, 302);
  const followed = await fetch(`${s.embyUrl}/System/Info/Public`);
  assert.equal(followed.status, 200);

  // slow_bytes
  await call('mock_nas', { action: 'set_fault', fault: 'slow_bytes', scope: 'emby', delayMs: 90 });
  const t0 = performance.now();
  const slowRes = await fetch(`${s.embyUrl}/System/Info/Public`);
  assert.equal(slowRes.status, 200);
  assert.ok((await slowRes.text()).includes('vela-slow-stream-chunk-payload'));
  assert.ok(performance.now() - t0 >= 40);

  // drop_connection
  await call('mock_nas', { action: 'set_fault', fault: 'drop_connection', scope: 'emby' });
  await assert.rejects(() => fetch(`${s.embyUrl}/System/Info/Public`));

  // Keep-alive idle socket + hanging timeout must NOT block stop (< 500ms)
  await call('mock_nas', { action: 'set_fault', fault: 'none', scope: 'all' });
  const agent = new HttpAgent({ keepAlive: true });
  await new Promise((resolveReq, rejectReq) => {
    const req = httpRequest({ host: '127.0.0.1', port: s.port, path: '/emby/System/Info/Public', agent }, res => {
      res.resume();
      res.on('end', resolveReq);
    });
    req.on('error', rejectReq);
    req.end();
  });

  await call('mock_nas', { action: 'set_fault', fault: 'timeout', scope: 'all', delayMs: 25000 });
  const hanging = fetch(`${s.embyUrl}/System/Info/Public`).catch(() => {});
  await new Promise(r => setTimeout(r, 30));
  const stopStart = performance.now();
  const stopped = await call('mock_nas', { action: 'stop' });
  const stopMs = performance.now() - stopStart;
  await hanging;
  agent.destroy();
  assert.equal(stopped.running, false);
  assert.ok(stopMs < 500, `Expected stop < 500ms, got ${stopMs}ms`);

  // Standalone CLI smoke
  const cli = spawn(process.execPath, [join(import.meta.dirname, 'mock_nas.mjs')], { stdio: ['ignore', 'pipe', 'pipe'] });
  try {
    const line = await new Promise((resolveLine, rejectLine) => {
      const rl = createInterface({ input: cli.stdout });
      rl.once('line', l => { rl.close(); resolveLine(l); });
      cli.once('error', rejectLine);
      cli.once('exit', code => rejectLine(new Error(`cli_exited_${code}`)));
    });
    const info = JSON.parse(line);
    assert.equal(info.running, true);
    assert.equal((await fetch(`${info.embyUrl}/System/Info/Public`)).status, 200);
  } finally {
    cli.kill();
    await new Promise(r => cli.once('exit', r));
  }
});

test('mock_nas Emby & Jellyfin stream real sample MKV from mediaRoot with Range & Size', async () => {
  const realRoot = join(root, 'real-media-root');
  const nestedDir = join(realRoot, '番剧', '[Sub] 冰之城墙');
  await mkdir(nestedDir, { recursive: true });
  const sampleBytes = Buffer.concat([
    Buffer.from([0x1a, 0x45, 0xdf, 0xa3]),
    Buffer.from('REAL_EMBY_JELLYFIN_SAMPLE_STREAM_PAYLOAD_2026_0123456789', 'utf8'),
  ]);
  const samplePath = join(nestedDir, '01.mkv');
  await writeFile(samplePath, sampleBytes);

  const s = await call('mock_nas', { action: 'start', mediaRoot: realRoot });
  const login = async base => {
    const r = await fetch(`${base}/Users/AuthenticateByName`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ Username: 'vela', Pw: 'test-pass' }),
    });
    assert.equal(r.status, 200);
    return r.json();
  };

  for (const [brand, baseUrl] of [['emby', s.embyUrl], ['jellyfin', s.jellyfinUrl]]) {
    const auth = await login(baseUrl);
    const eps = await (await fetch(`${baseUrl}/Users/${auth.User.Id}/Items?IncludeItemTypes=Episode&Recursive=true`, {
      headers: { 'X-Emby-Token': auth.AccessToken },
    })).json();
    const ep = eps.Items[0];
    assert.equal(ep.MediaSources[0].Size, sampleBytes.length, `${brand} MediaSources[0].Size must match real MKV`);

    const headRes = await fetch(`${baseUrl}/Videos/${ep.Id}/stream?static=true&api_key=${auth.AccessToken}`, { method: 'HEAD' });
    assert.equal(headRes.status, 200);
    assert.equal(headRes.headers.get('content-length'), String(sampleBytes.length));
    assert.equal(headRes.headers.get('x-mock-stream-static'), 'true');

    const rangeRes = await fetch(`${baseUrl}/Videos/${ep.Id}/stream?static=true&api_key=${auth.AccessToken}`, {
      headers: { Range: 'bytes=4-19' },
    });
    assert.equal(rangeRes.status, 206);
    assert.equal(rangeRes.headers.get('accept-ranges'), 'bytes');
    assert.equal(rangeRes.headers.get('content-range'), `bytes 4-19/${sampleBytes.length}`);
    assert.equal(rangeRes.headers.get('x-mock-stream-static'), 'true');
    const chunk = Buffer.from(await rangeRes.arrayBuffer());
    assert.deepEqual(chunk, sampleBytes.subarray(4, 20));
  }

  await call('mock_nas', { action: 'stop' });
});
