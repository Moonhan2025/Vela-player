import { lstatSync, readFileSync } from 'node:fs';
import { extname, join } from 'node:path';
import { mockNas } from './mock_nas.mjs';
import { decode, names, sha256 } from './lab_fixtures.mjs';
import { DevError, requireThat } from './metrics.mjs';

const mime = { '.mp4': 'video/mp4', '.ts': 'video/mp2t', '.m4s': 'video/iso.segment',
  '.mpd': 'application/dash+xml', '.m3u8': 'application/vnd.apple.mpegurl' };
const faults = ['none', 'wrong', 'down', 'expired', 'first', 'slow', 'timeout', 'cut'];
const show = { id: 'lab', title: 'Test Pattern' };
const episode = { number: 1, lines: [...names, 'vod.m3u8', 'vod.mpd'].map((file, i) => ({
  path: '/media/' + file, offsetMs: i < 3 ? 2000 * i : 0,
})) };

// Never use a URL path to read disk. Only the fixed, generated asset set is served.
function assets(dir) {
  requireThat(lstatSync(dir).isDirectory(), 'invalid_fixture_dir');
  const read = name => {
    const path = join(dir, name), stat = lstatSync(path);
    requireThat(stat.isFile() && stat.nlink === 1 && stat.size <= 8 * 1024 * 1024, 'invalid_asset');
    return readFileSync(path);
  };
  const truth = JSON.parse(read('truth.json'));
  requireThat(truth.version === 1 && truth.media[0].name === 'one.mp4', 'invalid_truth');
  const files = new Map();
  const allowed = [...names, 'vod.m3u8', 'vod.mpd', 'init-stream0.m4s'];
  for (let i = 0; i < 15; i++) {
    allowed.push('vod' + String(i).padStart(2, '0') + '.ts',
      'chunk-stream0-' + String(i + 1).padStart(5, '0') + '.m4s');
  }
  for (const name of allowed) {
    const data = read(name);
    requireThat(sha256(data) === truth.hashes[name], 'asset_hash');
    files.set('/media/' + name, data);
  }
  const hls = files.get('/media/vod.m3u8').toString();
  const dash = files.get('/media/vod.mpd').toString();
  requireThat(hls.includes('#EXT-X-ENDLIST') &&
    hls.trim().split(/\r?\n/).every(l => /^vod\d\d\.ts$|^#[A-Z0-9:.,-]+$/.test(l)) &&
    !/BaseURL|Location>|<!|href=|sourceURL=|<SegmentURL|<UTCTiming/i.test(dash) &&
    /initialization="init-stream\$RepresentationID\$\.m4s" media="chunk-stream\$RepresentationID\$-\$Number%05d\$\.m4s"/.test(dash),
    'invalid_manifest');
  return { truth, files };
}

export async function startSource(dir) {
  const { truth, files } = assets(dir);
  const stats = { requests: 0, range: 0, byCode: {}, byFault: {}, aborted: 0 };
  function route(req, res, url, { sendBodyOrFile, addTimer, timeout }) {
    const fault = url.searchParams.get('fault') ?? 'none';
    const endpoint = url.pathname;
    const bump = (m, k) => { m[k] = (m[k] ?? 0) + 1; };
    stats.requests++;
    if (req.headers.range) stats.range++;
    bump(stats.byFault, faults.includes(fault) ? fault : 'invalid');
    res.once('close', () => {
      if (!res.writableFinished) stats.aborted++;
      else bump(stats.byCode, res.statusCode);
    });
    const json = (data, code = 200) => {
      res.writeHead(code, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify(data));
    };
    if (!['HEAD', 'GET'].includes(req.method)) return json({}, 405);
    if (!faults.includes(fault)) return json({}, 400);
    if (fault === 'down') return json({ error: 'offline' }, 503);
    if (fault === 'expired') return json({ error: 'expired' }, 410);
    if (fault === 'timeout') return timeout();
    if (endpoint === '/stats') return json(stats);
    if (endpoint === '/search') {
      const q = url.searchParams.get('q') ?? '';
      return json({ items: show.title.toLowerCase().includes(q.toLowerCase()) ? [show] : [] });
    }
    if (endpoint === '/show/lab') return json({ ...show, episodeCount: 1 });
    if (endpoint === '/show/lab/episodes') return json({ episodes: [
      fault === 'wrong' ? { ...episode, number: 99 } : episode,
    ] });
    const data = files.get(endpoint);
    if (!data) return json({}, 404);
    const type = mime[extname(endpoint)];
    const normal = () => sendBodyOrFile(req, res, data, data.length, type);
    const later = cb => addTimer(() => { if (!res.destroyed) cb(); }, 160);
    if (fault === 'first') return later(normal);
    if (fault !== 'slow' && fault !== 'cut') return normal();
    if (req.method !== 'GET' || req.headers.range) return json({}, 400);
    res.writeHead(200, { 'Content-Type': type, 'Content-Length': data.length });
    const cut = Math.ceil(data.length / 2);
    res.write(data.subarray(0, cut));
    later(() => fault === 'cut' ? res.destroy() : res.end(data.subarray(cut)));
  }
  requireThat(!(await mockNas({ action: 'status' })).running, 'nas_in_use');
  const server = await mockNas({ action: 'start' }, route);
  requireThat(server.running, server.error ?? 'nas_start');
  const stop = () => mockNas({ action: 'stop' }, route);
  return { url: 'http://127.0.0.1:' + server.port, stats, stop, truth };
}

export async function source(dir, countCall = () => {}) {
  const lab = await startSource(dir);
  const checks = [], decoded = {};
  const get = (path, opts = {}) => {
    countCall('http');
    return fetch(lab.url + path, { redirect: 'error', signal: AbortSignal.timeout(3000), ...opts });
  };
  const check = (id, ok) => {
    checks.push({ id, status: ok ? 'PASS' : 'FAIL' });
    requireThat(ok, id);
  };
  const result = { status: 'FAIL', checks, decoded, stats: lab.stats };
  try {
    const read = async path => (await get(path)).json();
    check('search', (await read('/search?q=pattern')).items[0]?.id === 'lab');
    check('empty', !(await read('/search?q=missing')).items.length);
    check('detail', (await read('/show/lab')).episodeCount === 1);
    const list = '/show/lab/episodes';
    const ep = (await read(list)).episodes[0];
    check('lines', ep.number === 1 && ep.lines.length === 5);
    check('wrong', (await read(list + '?fault=wrong')).episodes[0].number === 99);
    const path = ep.lines[0].path;
    const req = await get(path, { headers: { Range: 'bytes=0-31' } });
    check('range', req.status === 206 && /^bytes 0-31\//.test(req.headers.get('content-range')) &&
      Buffer.from(await req.arrayBuffer()).equals(readFileSync(join(dir, 'one.mp4')).subarray(0, 32)));
    check('range_unsatisfied', (await get(path, { headers: { Range: 'bytes=99999999-' } })).status === 416);
    for (const [fault, status] of [['down', 503], ['expired', 410]]) {
      const response = await get(path + '?fault=' + fault);
      await response.arrayBuffer();
      check(fault, response.status === status);
    }
    for (const fault of ['first', 'slow']) {
      const start = performance.now();
      const response = await get(path + '?fault=' + fault);
      const firstMs = performance.now() - start;
      const hash = sha256(Buffer.from(await response.arrayBuffer()));
      const totalMs = performance.now() - start;
      check(fault, hash === lab.truth.hashes['one.mp4'] &&
        (fault === 'first' ? firstMs : totalMs - firstMs) >= 120);
      Object.assign(checks.at(-1), { firstMs: Math.round(firstMs), totalMs: Math.round(totalMs) });
    }
    const timedOut = await get(path + '?fault=timeout', { signal: AbortSignal.timeout(200) })
      .then(() => false, e => e.name === 'TimeoutError');
    check('timeout', timedOut);
    const cut = await get(path + '?fault=cut');
    let bytes = 0, aborted = false;
    try { for await (const part of cut.body) bytes += part.length; }
    catch (e) { aborted = e.cause?.code === 'UND_ERR_SOCKET'; }
    check('cut', aborted && bytes > 0 && bytes < Number(cut.headers.get('content-length')));
    check('recovery', sha256(Buffer.from(await (await get(path)).arrayBuffer())) === lab.truth.hashes['one.mp4']);
    for (const [i, line] of ep.lines.entries()) {
      const ref = lab.truth.media[i < 3 ? i : 0];
      countCall('decode');
      const actual = await decode(lab.url + line.path, dir, ref.seconds);
      const file = line.path.slice('/media/'.length);
      decoded[file] = actual;
      check('decode_' + file, actual.hash === ref.hash);
    }
    result.status = 'PASS';
  } catch (e) {
    result.code = e instanceof DevError ? e.message : typeof e.code === 'string' ? e.code : 'source_probe';
  } finally { await lab.stop(); }
  return result;
}
