import { lstatSync, readFileSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { extname, join, posix } from 'node:path';
import { gzipSync } from 'node:zlib';
import { mockNas } from './mock_nas.mjs';
import { decode, names, sha256 } from './lab_fixtures.mjs';
import { DevError, requireThat } from './metrics.mjs';

const mime = { '.mp4': 'video/mp4', '.ts': 'video/mp2t', '.m4s': 'video/iso.segment',
  '.mpd': 'application/dash+xml', '.m3u8': 'application/vnd.apple.mpegurl',
  '.json': 'application/json', '.xml': 'application/xml' };
const v110Faults = ['none', 'wrong', 'down', 'expired', 'first', 'slow', 'timeout', 'cut',
  'short', 'badeof', 'delay', 'redirect'];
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
  if (truth.version === 3) return assetsKazumi(truth, read);
  if (truth.version === 2) return assetsV110(truth, read);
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

function assetsV110(truth, read) {
  requireThat(truth.profile === 'v110-v1' && truth.series?.seasons === 2 &&
    truth.series?.episodesPerSeason === 3 && Array.isArray(truth.seasons) &&
    truth.seasons.length === 2 && truth.seasons.every((s, i) => s.number === i + 1 &&
      Array.isArray(s.episodes) && s.episodes.length === 3), 'invalid_truth');
  const fileHashes = truth.files || {};
  const keys = Object.keys(fileHashes);
  requireThat(keys.length > 0, 'invalid_truth');
  const files = new Map();
  for (const key of keys) {
    requireThat(typeof key === 'string' &&
      /^(?:[a-z0-9][a-z0-9_.-]*\/)*[a-z0-9][a-z0-9_.-]*$/i.test(key), 'invalid_asset');
    const data = read(key);
    requireThat(sha256(data) === fileHashes[key], 'asset_hash');
    files.set(key, data);
  }
  const episodes = truth.seasons.flatMap(s => s.episodes);
  requireThat(episodes.length === 6, 'invalid_truth');
  for (const ep of episodes) {
    requireThat(typeof ep.id === 'string' && files.has(ep.file) &&
      sha256(files.get(ep.file)) === ep.hash && ep.mediaPath === '/media/' + ep.file &&
      ep.marker && Array.isArray(ep.marker.rgb) && ep.marker.rgb.length === 3, 'invalid_truth');
  }
  requireThat(new Set(episodes.map(e => e.id)).size === 6 &&
    new Set(episodes.map(e => e.marker.id)).size === 6 &&
    new Set(episodes.map(e => e.marker.toneHz)).size === 6 &&
    new Set(episodes.map(e => e.marker.rgb.join(','))).size === 6 &&
    new Set(episodes.map(e => e.marker.frameHash)).size === 6, 'invalid_markers');
  requireThat(typeof truth.rules === 'string' && files.has(truth.rules), 'invalid_rules');
  const rulesDoc = JSON.parse(files.get(truth.rules).toString('utf8'));
  const rules = rulesDoc.rules;
  requireThat(rulesDoc.version === 1 && rulesDoc.defaultMode === 'xpath' &&
    Array.isArray(rules) && rules.length === 5, 'invalid_rules');
  requireThat(!('mode' in rules[0]) && rules[1].mode === 'xpath' &&
    rules[2].mode === 'api-xpath' && rules[3].mode === 'api-api' &&
    rules[4].mode === 'api-api' && rules[3].variant !== rules[4].variant, 'invalid_rules');
  const selectorRe = /^\/\/([a-zA-Z][\w-]*)\[@([\w-]+)=['"]([^'"]*)['"]\]\/@([\w-]+)$/;
  for (const rule of rules) {
    requireThat(typeof rule.id === 'string', 'invalid_rules');
    const mode = rule.mode ?? rulesDoc.defaultMode;
    if (mode === 'xpath' || mode === 'api-xpath') {
      requireThat(typeof rule.selector === 'string' &&
        selectorRe.test(rule.selector.replaceAll('{episode}', 'x')), 'invalid_rules');
    }
    for (const field of ['page', 'api']) {
      if (rule[field] !== undefined) {
        requireThat(rule[field].startsWith('/v110/') &&
          files.has(rule[field].slice('/v110/'.length)), 'invalid_rules');
      }
    }
  }
  requireThat(truth.hls?.master === '/media/hls/master.m3u8' && files.has('hls/master.m3u8') &&
    Array.isArray(truth.hls.variants), 'invalid_manifest');
  const masterText = files.get('hls/master.m3u8').toString('utf8');
  requireThat(masterText.includes('#EXTM3U') && masterText.includes('#EXT-X-STREAM-INF'),
    'invalid_manifest');
  for (const key of keys.filter(k => k.endsWith('.m3u8'))) {
    const text = files.get(key).toString('utf8');
    requireThat(text.includes('#EXTM3U') &&
      (key === 'hls/master.m3u8' || text.includes('#EXT-X-ENDLIST')), 'invalid_manifest');
    for (const rawLine of text.split(/\r?\n/)) {
      const line = rawLine.trim();
      if (!line || line.startsWith('#')) continue;
      requireThat(!/^[a-z][a-z0-9+.-]*:/i.test(line) && !line.startsWith('//') &&
        !line.startsWith('/') && !line.includes('\\'), 'invalid_manifest');
      const normalized = posix.normalize(posix.join(posix.dirname(key), line));
      requireThat(normalized.startsWith('hls/') && !normalized.split('/').includes('..') &&
        files.has(normalized), 'invalid_manifest');
    }
  }
  for (const variant of truth.hls.variants) {
    requireThat(typeof variant.episodeId === 'string' && files.has('hls/' + variant.uri) &&
      Array.isArray(variant.segments) && variant.segments.length > 0 &&
      variant.segments.every(s => files.has('hls/' + s)), 'invalid_manifest');
  }
  const aliases = truth.aliases;
  requireThat(aliases?.sameUrl?.path === '/v110/alias/same-url' &&
    Array.isArray(aliases.sameUrl.sequence) && aliases.sameUrl.sequence.length >= 2 &&
    aliases.sameUrl.sequence.every(id => episodes.some(e => e.id === id)), 'invalid_truth');
  const sameEp = aliases.sameEpisode;
  requireThat(sameEp?.path === '/v110/alias/same-episode' &&
    episodes.some(e => e.id === sameEp.episodeId) && Array.isArray(sameEp.addresses) &&
    sameEp.addresses.length >= 2 && sameEp.addresses.every(a => typeof a.path === 'string' &&
      a.path.startsWith('/media/') &&
      episodes.some(e => e.id === sameEp.episodeId && e.file === a.file)) &&
    new Set(sameEp.addresses.map(a => a.path)).size === sameEp.addresses.length, 'invalid_truth');
  requireThat(truth.protected?.path?.startsWith('/media/') &&
    episodes.some(e => e.id === truth.protected.episodeId &&
      e.file === truth.protected.file) && files.has(truth.protected.file), 'invalid_truth');
  requireThat(Array.isArray(truth.forbiddenDomains) && truth.forbiddenDomains.length > 0 &&
    truth.forbiddenDomains.every(d => typeof d === 'string' && d.length > 0), 'invalid_truth');
  requireThat(truth.ruleTruth?.primary && truth.ruleTruth?.secondary, 'invalid_truth');
  return { truth, files, rules, rulesDoc, v2: true };
}

function assetsKazumi(truth, read) {
  requireThat(truth.profile === 'v110-kazumi' && truth.word === '星 海&+' &&
    truth.series?.seasons === 2 && truth.series?.episodesPerSeason === 3 &&
    Array.isArray(truth.seasons) && truth.seasons.length === 2 &&
    truth.seasons.every((s, i) => s.number === i + 1 && Array.isArray(s.episodes) &&
      s.episodes.length === 3), 'invalid_truth');
  const fileHashes = truth.files || {};
  const keys = Object.keys(fileHashes);
  requireThat(keys.length > 0, 'invalid_truth');
  const files = new Map();
  for (const key of keys) {
    requireThat(typeof key === 'string' &&
      /^(?:[a-z0-9][a-z0-9_.-]*\/)*[a-z0-9][a-z0-9_.-]*$/i.test(key), 'invalid_asset');
    const data = read(key);
    requireThat(sha256(data) === fileHashes[key], 'asset_hash');
    files.set(key, data);
  }
  const episodes = truth.seasons.flatMap(s => s.episodes);
  requireThat(episodes.length === 6, 'invalid_truth');
  for (const ep of episodes) {
    requireThat(typeof ep.id === 'string' && files.has(ep.file) &&
      sha256(files.get(ep.file)) === ep.hash && ep.mediaPath === '/media/' + ep.file &&
      ep.marker && Array.isArray(ep.marker.rgb) && ep.marker.rgb.length === 3, 'invalid_truth');
  }
  requireThat(new Set(episodes.map(e => e.id)).size === 6 &&
    new Set(episodes.map(e => e.marker.id)).size === 6 &&
    new Set(episodes.map(e => e.marker.toneHz)).size === 6 &&
    new Set(episodes.map(e => e.marker.rgb.join(','))).size === 6 &&
    new Set(episodes.map(e => e.marker.frameHash)).size === 6, 'invalid_markers');
  const k = truth.kazumi;
  requireThat(k && typeof k.importFile === 'string' &&
    /^[a-z0-9][a-z0-9_.-]*\.json$/i.test(k.importFile) &&
    typeof k.sourceSwitchFile === 'string' && files.has(k.sourceSwitchFile) &&
    sha256(files.get(k.sourceSwitchFile)) === k.sourceSwitchHash &&
    k.word === truth.word && k.titles && k.titles[101] === truth.word + ' S1' &&
    k.titles[201] === truth.word + ' S2' && k.cases, 'invalid_truth');
  requireThat(k.cases.primarySearch?.keyword === truth.word &&
    Array.isArray(k.cases.primarySearch.expected) &&
    k.cases.primarySearch.expected.length === 4 &&
    k.cases.sourceSwitch?.version === '1' &&
    k.cases.chapterMismatch?.detailPath && Array.isArray(k.cases.chapterMismatch.episodes) &&
    k.cases.sameUrlDifferentEpisode?.path &&
    Array.isArray(k.cases.sameUrlDifferentEpisode.expectedEpisodes), 'invalid_truth');
  for (const [id, path] of Object.entries(truth.hls?.byEpisode || {})) {
    requireThat(episodes.some(e => e.id === id) && typeof path === 'string' &&
      path.startsWith('/media/') && files.has(path.slice('/media/'.length)),
    'invalid_manifest');
  }
  return { truth, files, v3: true };
}

export function buildKazumiRules(origin, truth) {
  return [1, 2, 3, 4, 5].map(i => {
    const baseURL = origin + '/k' + i + '/';
    const rule = {
      name: 'S' + i, version: '1', api: '10', type: 'anime', baseURL,
      muliSources: true, useWebview: false, useNativePlayer: true,
      searchURL: baseURL + 'find?q=@keyword', searchList: '//article', searchName: '//a',
      searchResult: '//a', chapterRoads: '//section', chapterResult: '//a', userAgent: '',
    };
    if (i > 1) {
      Object.assign(rule, { searchMode: i > 2 ? 'api' : 'xpath',
        chapterMode: i > 3 ? 'api' : 'xpath' });
    }
    if (i > 2) {
      rule.searchApiConfig = {
        request: { method: i === 5 ? 'POST' : 'GET', url: baseURL + 'find',
          ...(i === 5 ? { bodyType: 'json', body: { keyword: '@keyword' } } :
            { query: { q: '@keyword' } }) },
        listPath: '$.list[*]', namePath: '$.name', sourcePath: '$.id',
        sourceTemplate: i === 3 ? baseURL + 'detail/@source' : '',
      };
    }
    if (i > 3) {
      rule.chapterApiConfig = {
        request: { method: 'GET', url: baseURL + 'detail/@source' },
        episodePage: { url: baseURL + 'play/@source/@roadNumber/@episodeUrl', query: {} },
        ...(i === 4 ? { format: 'delimited', roadNamesPath: '$.data.vod_play_from',
          roadEpisodesPath: '$.data.vod_play_url', roadSeparator: '$$$',
          episodeSeparator: '#', fieldSeparator: '$' } :
          { format: 'nested', roadsPath: '$.roads[*]', roadNamePath: '$.name',
            episodesPath: '$.eps[*]', episodeNamePath: '$.num',
            episodeUrlPath: '$.key' }),
      };
    }
    return rule;
  });
}

function parseRange(header, size) {
  if (!header) return null;
  const m = /^bytes=(\d*)-(\d*)$/i.exec(header.trim());
  if (!m || (!m[1] && !m[2]) || size <= 0) return { error: true };
  if (!m[1]) {
    const suffix = Number(m[2]);
    return Number.isSafeInteger(suffix) && suffix > 0 ?
      { start: Math.max(0, size - suffix), end: size - 1 } : { error: true };
  }
  const start = Number(m[1]), end = m[2] ? Math.min(Number(m[2]), size - 1) : size - 1;
  return Number.isSafeInteger(start) && Number.isSafeInteger(end) &&
    start < size && start <= end ? { start, end } : { error: true };
}

function sendData(req, res, data, type) {
  const range = parseRange(req.headers.range, data.length);
  const headers = {
    'Accept-Ranges': 'bytes',
    'Content-Type': type,
    ETag: '"' + sha256(data) + '"',
  };
  if (range?.error) {
    res.writeHead(416, { ...headers, 'Content-Range': `bytes */${data.length}` });
    return res.end();
  }
  const len = range ? range.end - range.start + 1 : data.length;
  if (range) headers['Content-Range'] = `bytes ${range.start}-${range.end}/${data.length}`;
  headers['Content-Length'] = String(len);
  res.writeHead(range ? 206 : 200, headers);
  if (req.method === 'HEAD' || len === 0) return res.end();
  res.end(range ? data.subarray(range.start, range.end + 1) : data);
}

function readJsonBody(req) {
  return new Promise((resolveBody, rejectBody) => {
    let raw = '';
    req.setEncoding('utf8');
    req.on('data', chunk => {
      raw += chunk;
      if (raw.length > 4096) rejectBody(Error('too_large'));
    });
    req.on('end', () => {
      try { resolveBody(raw ? JSON.parse(raw) : {}); } catch (e) { rejectBody(e); }
    });
    req.on('error', rejectBody);
  });
}

export async function startSource(dir) {
  const loaded = assets(dir);
  if (loaded.v3) return startKazumiSource(loaded, dir);
  if (loaded.v2) return startV110Source(loaded);
  const { truth, files } = loaded;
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

const restrictedPorts = new Set([1719, 1720, 1723, 2049, 3659, 4045, 5060, 5061, 6000,
  6566, 6665, 6666, 6667, 6668, 6669, 6697, 10080]);
const v110Mime = key => mime[extname(key).toLowerCase()] || 'application/octet-stream';

async function listenLoopback(server) {
  for (let n = 0; n < 16; n++) {
    await new Promise((resolveListen, rejectListen) => {
      const onError = e => { server.off('listening', onListen); rejectListen(e); };
      const onListen = () => { server.off('error', onError); resolveListen(); };
      server.once('error', onError);
      server.once('listening', onListen);
      server.listen(0, '127.0.0.1');
    });
    const port = server.address().port;
    if (port >= 1024 && !restrictedPorts.has(port)) return port;
    await new Promise(resolveClose => server.close(resolveClose));
  }
  throw Object.assign(Error('no_http_port'), { code: 'no_http_port' });
}

const xpathPattern = /^\/\/([a-zA-Z][\w-]*)\[@([\w-]+)=['"]([^'"]*)['"]\]\/@([\w-]+)$/;
function evaluateXPath(xmlText, selector, episode) {
  const match = xpathPattern.exec(selector.replaceAll('{episode}', episode));
  if (!match) return { matched: false, reason: 'unsupported_selector' };
  const [, tag, attr, value, outAttr] = match;
  const tagRe = new RegExp('<' + tag + '\\b([^>]*?)\\/?>', 'gi');
  for (const found of xmlText.matchAll(tagRe)) {
    const attrs = {};
    for (const a of found[1].matchAll(/([\w-]+)\s*=\s*['"]([^'"]*)['"]/g)) attrs[a[1]] = a[2];
    if (attrs[attr] === value && attrs[outAttr]) return { matched: true, value: attrs[outAttr] };
  }
  return { matched: false, reason: 'selector_miss' };
}

function readPath(value, path) {
  let current = value;
  for (const part of String(path).split('.')) {
    if (current === null || current === undefined) return undefined;
    current = current[part];
  }
  return current;
}

async function startV110Source({ truth, files, rules, rulesDoc }) {
  const stats = {
    requests: 0, range: 0, byCode: {}, byFault: {}, aborted: 0, cancelled: 0,
    business: 0, segments: 0, media: 0, manifests: 0,
    byKind: { business: 0, segment: 0, media: 0, manifest: 0 },
    byEndpoint: { primary: 0, secondary: 0 },
    redirects: 0, secondaryHits: 0,
    expired: 0, resigned: 0, authorized: 0, resignRejected: 0,
    forbiddenAttempts: 0, forbiddenHits: 0,
    aliases: { sameUrl: 0, sameEpisode: 0 },
    ruleResolves: 0, logs: [],
  };
  const episodes = truth.seasons.flatMap(s => s.episodes);
  const episodesById = new Map(episodes.map(e => [e.id, e]));
  const episodeByMediaPath = new Map(episodes.map(e => [e.mediaPath, e]));
  const aliasPaths = new Map(truth.aliases.sameEpisode.addresses.map(a => [a.path, a.file]));
  const forbiddenDomains = new Set(truth.forbiddenDomains);
  const tokens = new Map();
  const timers = new Set();
  const secondarySockets = new Set();
  const allowedFaults = new Set(v110Faults);
  let tokenCounter = 0, sameUrlCounter = 0, sameEpisodeCounter = 0, sequence = 0;
  let secondaryServer = null, secondaryUrl = null, baseUrl = '';
  const bump = (map, key) => { map[key] = (map[key] ?? 0) + 1; };
  const pushLog = entry => {
    stats.logs.push(entry);
    if (stats.logs.length > 200) stats.logs.shift();
  };
  const kindOf = pathname => {
    if (!pathname.startsWith('/media/')) return 'business';
    const ext = extname(pathname).toLowerCase();
    if (ext === '.ts' || ext === '.m4s') return 'segment';
    if (ext === '.m3u8' || ext === '.mpd') return 'manifest';
    return 'media';
  };
  const json = (res, code, data) => {
    if (res.destroyed) return;
    const body = Buffer.from(JSON.stringify(data));
    res.writeHead(code, { 'Content-Type': 'application/json', 'Content-Length': body.length,
      'Cache-Control': 'no-store' });
    res.end(body);
  };
  const delayed = (ms, res, fn) => {
    let fired = false;
    const timer = setTimeout(() => {
      fired = true;
      timers.delete(timer);
      if (res.destroyed || res.writableEnded) return;
      Promise.resolve().then(fn).catch(() => {
        if (!res.destroyed) {
          if (!res.headersSent) res.writeHead(500);
          res.end();
        }
      });
    }, ms);
    timers.add(timer);
    res.once('close', () => {
      if (!fired) { clearTimeout(timer); timers.delete(timer); stats.cancelled++; }
    });
  };
  const serveFile = (req, res, data, type, fault) => {
    const method = req.method || 'GET';
    if (!['GET', 'HEAD'].includes(method)) return json(res, 405, { error: 'method' });
    if (fault === 'short' || fault === 'badeof') {
      if (method !== 'GET' || req.headers.range || !data.length) {
        return json(res, 400, { error: 'fault_requires_get_without_range' });
      }
      const cut = Math.ceil(data.length / 2);
      if (fault === 'short') {
        res.writeHead(200, { 'Content-Type': type, 'Content-Length': String(data.length),
          'Accept-Ranges': 'bytes' });
        return res.write(data.subarray(0, cut), () => {
          if (res.socket && !res.socket.destroyed) res.socket.end();
        });
      }
      res.writeHead(200, { 'Content-Type': type, 'Transfer-Encoding': 'chunked',
        'Accept-Ranges': 'bytes' });
      return res.write(data.subarray(0, cut), () => { if (!res.destroyed) res.destroy(); });
    }
    if (fault === 'slow' || fault === 'cut') {
      if (method !== 'GET' || req.headers.range) {
        return json(res, 400, { error: 'fault_requires_get_without_range' });
      }
      res.writeHead(200, { 'Content-Type': type, 'Content-Length': String(data.length) });
      const cut = Math.ceil(data.length / 2);
      res.write(data.subarray(0, cut));
      const timer = setTimeout(() => {
        timers.delete(timer);
        if (res.destroyed) return;
        if (fault === 'cut') res.destroy();
        else res.end(data.subarray(cut));
      }, 160);
      timers.add(timer);
      res.once('close', () => { clearTimeout(timer); timers.delete(timer); });
      return;
    }
    if (fault === 'first') return delayed(160, res, () => serveFile(req, res, data, type, 'none'));
    return sendData(req, res, data, type);
  };
  const fetchLocal = async path => {
    requireThat(typeof path === 'string' && path.startsWith('/') && !path.startsWith('//') &&
      !/^[a-z][a-z0-9+.-]*:/i.test(path) && !path.includes('\\') &&
      !path.split('/').includes('..'), 'invalid_rule_url');
    const target = new URL(path, baseUrl);
    requireThat(target.origin === new URL(baseUrl).origin && target.hostname === '127.0.0.1',
      'invalid_rule_url');
    if (forbiddenDomains.has(target.hostname)) {
      stats.forbiddenAttempts++;
      throw Error('forbidden_domain');
    }
    const response = await fetch(target, { redirect: 'error', signal: AbortSignal.timeout(3000) });
    const text = await response.text();
    if (!response.ok) return { ok: false, status: response.status, text };
    const type = response.headers.get('content-type') || '';
    return { ok: true, status: response.status, text,
      json: type.includes('json') ? JSON.parse(text) : null };
  };

  const resolveRules = async targetEpisode => {
    const attempts = [];
    for (const rule of rules) {
      const mode = rule.mode ?? rulesDoc.defaultMode ?? 'xpath';
      const attempt = { ruleId: rule.id, mode, status: 'miss' };
      if (rule.variant) attempt.variant = rule.variant;
      try {
        let candidate = null;
        let reason = null;
        if (mode === 'xpath') {
          const page = await fetchLocal(rule.page);
          if (!page.ok) reason = 'http_' + page.status;
          else {
            const selected = evaluateXPath(page.text, rule.selector, targetEpisode);
            if (selected.matched) candidate = selected.value;
            else reason = selected.reason;
          }
        } else if (mode === 'api-xpath') {
          const api = await fetchLocal(rule.api);
          if (!api.ok || !api.json) reason = 'api_' + api.status;
          else {
            const pagePath = readPath(api.json, rule.apiField ?? 'page');
            const page = await fetchLocal(pagePath);
            if (!page.ok) reason = 'http_' + page.status;
            else {
              const selected = evaluateXPath(page.text, rule.selector, targetEpisode);
              if (selected.matched) candidate = selected.value;
              else reason = selected.reason;
            }
          }
        } else if (mode === 'api-api') {
          if (rule.variant === 'direct') {
            const first = await fetchLocal(rule.api);
            if (!first.ok || !first.json) reason = 'api_' + first.status;
            else {
              const nextPath = readPath(first.json, rule.nextField);
              const second = await fetchLocal(nextPath);
              if (!second.ok || !second.json) reason = 'api_' + second.status;
              else {
                const returnedEpisode = readPath(second.json, rule.episodeField ?? 'episodeId');
                const stream = readPath(second.json, rule.streamField);
                if (returnedEpisode !== targetEpisode) reason = 'episode_mismatch';
                else candidate = stream;
              }
            }
          } else if (rule.variant === 'list-lookup') {
            const first = await fetchLocal(rule.api);
            if (!first.ok || !first.json) reason = 'api_' + first.status;
            else {
              const list = readPath(first.json, rule.indexListPath);
              const entry = Array.isArray(list) ?
                list.find(item => item?.[rule.indexMatchField] === targetEpisode) : null;
              if (!entry) reason = 'index_miss';
              else {
                const detail = await fetchLocal(entry[rule.indexApiField]);
                if (!detail.ok || !detail.json) reason = 'api_' + detail.status;
                else {
                  const details = readPath(detail.json, rule.detailListPath);
                  const item = Array.isArray(details) ?
                    details.find(row => row?.[rule.detailMatchField] === targetEpisode) : null;
                  if (!item) reason = 'detail_miss';
                  else candidate = item[rule.detailUrlField];
                }
              }
            }
          } else reason = 'unsupported_variant';
        } else reason = 'unsupported_mode';
        if (!reason) {
          const media = typeof candidate === 'string' ? episodeByMediaPath.get(candidate) : null;
          if (!media) reason = 'unknown_media';
          else if (media.id !== targetEpisode) reason = 'episode_mismatch';
          if (!reason) {
            attempt.status = 'hit';
            attempt.mediaPath = candidate;
            attempts.push(attempt);
            return { episodeId: targetEpisode, matchedRule: rule.id, attempts,
              media: { episodeId: media.id, path: media.mediaPath, marker: media.marker } };
          }
        }
        attempt.reason = reason;
        attempts.push(attempt);
      } catch (e) {
        attempt.status = 'miss';
        attempt.reason = e?.message === 'invalid_rule_url' ? 'blocked_url' : 'rule_error';
        attempts.push(attempt);
      }
    }
    return { episodeId: targetEpisode, matchedRule: null, attempts, media: null };
  };

  const safeDecodePath = pathname => {
    let decoded;
    try { decoded = decodeURIComponent(pathname); } catch { return null; }
    if (decoded.includes('\\') || decoded.includes('\0') ||
      decoded.split('/').some(part => part === '..' || part === '.')) return null;
    return decoded;
  };

  async function routeNormal(req, res, url, fault) {
    const method = req.method || 'GET';
    const decoded = safeDecodePath(url.pathname);
    if (!decoded) return json(res, 404, { error: 'not_found' });
    if (decoded === '/v110/catalog') {
      if (method !== 'GET' && method !== 'HEAD') return json(res, 405, { error: 'method' });
      return json(res, 200, {
        series: truth.series,
        seasons: truth.seasons.map(season => ({ number: season.number,
          episodes: season.episodes.map(({ id, season: s, episode, mediaPath, size, seconds,
            frames, marker }) => ({ id, season: s, episode, mediaPath, size, seconds, frames,
            marker })) })),
        hls: truth.hls,
      });
    }
    if (decoded === '/v110/rules/resolve') {
      if (method !== 'GET') return json(res, 405, { error: 'method' });
      const target = url.searchParams.get('episode') || '';
      const result = await resolveRules(target);
      stats.ruleResolves++;
      return json(res, result.matchedRule ? 200 : 404, result);
    }
    if (decoded === '/v110/auth/sign') {
      if (method !== 'POST') return json(res, 405, { error: 'method' });
      req.resume();
      const token = 'v110-tok-' + (++tokenCounter);
      tokens.set(token, { state: 'expired', consumed: false });
      return json(res, 200, { token });
    }
    if (decoded === '/v110/auth/resign') {
      if (method !== 'POST') return json(res, 405, { error: 'method' });
      let body;
      try { body = await readJsonBody(req); } catch { return json(res, 400, { error: 'invalid_body' }); }
      const entry = tokens.get(body?.token);
      if (!entry || entry.state !== 'expired') {
        stats.resignRejected++;
        return json(res, 401, { error: 'unauthorized' });
      }
      if (entry.consumed) {
        stats.resignRejected++;
        return json(res, 409, { error: 'resign_limit' });
      }
      entry.consumed = true;
      const token = 'v110-tok-' + (++tokenCounter);
      tokens.set(token, { state: 'active', consumed: false });
      stats.resigned++;
      return json(res, 200, { token });
    }
    if (decoded === '/v110/guard') {
      if (method !== 'GET') return json(res, 405, { error: 'method' });
      const target = url.searchParams.get('target') || '';
      let host = '';
      try { host = new URL(target).hostname.toLowerCase(); }
      catch { host = target.split('/')[0].toLowerCase(); }
      stats.forbiddenAttempts++;
      if (forbiddenDomains.has(host) || !['127.0.0.1', 'localhost'].includes(host)) {
        return json(res, 403, { error: 'forbidden_domain', blocked: true, hits: 0 });
      }
      return json(res, 403, { error: 'forwarding_disabled', blocked: true, hits: 0 });
    }
    if (decoded === '/v110/alias/same-url') {
      if (method !== 'GET') return json(res, 405, { error: 'method' });
      sameUrlCounter++;
      stats.aliases.sameUrl++;
      const seqList = truth.aliases.sameUrl.sequence;
      const ep = episodesById.get(seqList[(sameUrlCounter - 1) % seqList.length]);
      return json(res, 200, { request: sameUrlCounter, episodeId: ep.id, season: ep.season,
        episode: ep.episode, mediaPath: ep.mediaPath, marker: ep.marker });
    }
    if (decoded === '/v110/alias/same-episode') {
      if (method !== 'GET') return json(res, 405, { error: 'method' });
      sameEpisodeCounter++;
      stats.aliases.sameEpisode++;
      const alias = truth.aliases.sameEpisode;
      const ep = episodesById.get(alias.episodeId);
      const address = alias.addresses[(sameEpisodeCounter - 1) % alias.addresses.length];
      return json(res, 200, { request: sameEpisodeCounter, episodeId: ep.id, season: ep.season,
        episode: ep.episode, mediaPath: address.path, marker: ep.marker });
    }
    if (decoded === truth.protected.path) {
      if (method !== 'GET' && method !== 'HEAD') return json(res, 405, { error: 'method' });
      const token = url.searchParams.get('token') || '';
      const entry = tokens.get(token);
      if (!entry) return json(res, 401, { error: 'unauthorized' });
      if (entry.state === 'expired') {
        stats.expired++;
        return json(res, 410, { error: 'expired', resign: '/v110/auth/resign' });
      }
      stats.authorized++;
      const data = files.get(truth.protected.file);
      return serveFile(req, res, data, 'video/mp4', fault);
    }
    if (decoded.startsWith('/media/')) {
      const key = decoded.slice('/media/'.length);
      const fileKey = aliasPaths.get(decoded) ?? key;
      const data = files.get(fileKey);
      if (!data) return json(res, 404, { error: 'not_found' });
      return serveFile(req, res, data, v110Mime(fileKey), fault);
    }
    if (decoded.startsWith('/v110/')) {
      const key = decoded.slice('/v110/'.length);
      const data = files.get(key);
      if (!data) return json(res, 404, { error: 'not_found' });
      return serveFile(req, res, data, v110Mime(key), fault);
    }
    return json(res, 404, { error: 'not_found' });
  }
  const handleRequest = async (req, res, url, helpers, endpoint) => {
    try {
      const pathname = url.pathname;
      if (pathname === '/stats' && (req.method === 'GET' || req.method === 'HEAD')) {
        return json(res, 200, stats);
      }
      const method = req.method || 'GET';
      const faultRaw = url.searchParams.get('fault') ?? 'none';
      const fault = allowedFaults.has(faultRaw) ? faultRaw : 'invalid';
      const kind = kindOf(pathname);
      const started = performance.now();
      const log = { seq: ++sequence, endpoint, kind, method, path: pathname, fault,
        range: !!req.headers.range, status: 0, aborted: false, ms: 0 };
      stats.requests++;
      stats.byEndpoint[endpoint]++;
      if (endpoint === 'secondary') stats.secondaryHits++;
      stats.byKind[kind]++;
      if (kind === 'business') stats.business++;
      else if (kind === 'segment') stats.segments++;
      else if (kind === 'media') stats.media++;
      else if (kind === 'manifest') stats.manifests++;
      if (req.headers.range) stats.range++;
      bump(stats.byFault, fault);
      res.once('close', () => {
        if (!res.writableFinished) {
          stats.aborted++;
          log.aborted = true;
        } else {
          bump(stats.byCode, res.statusCode);
        }
        log.status = res.headersSent ? res.statusCode : 0;
        log.ms = Math.round(performance.now() - started);
        pushLog(log);
      });
      if (!['GET', 'HEAD', 'POST'].includes(method)) return json(res, 405, { error: 'method' });
      if (fault === 'invalid') return json(res, 400, { error: 'invalid_fault' });
      if (fault === 'down') return json(res, 503, { error: 'offline' });
      if (fault === 'expired') {
        stats.expired++;
        return json(res, 410, { error: 'expired' });
      }
      if (fault === 'timeout') return helpers.timeout();
      if (fault === 'redirect') {
        if (endpoint !== 'primary' || !pathname.startsWith('/media/') || !secondaryUrl ||
          (method !== 'GET' && method !== 'HEAD')) {
          return json(res, 400, { error: 'redirect_unavailable' });
        }
        stats.redirects++;
        res.writeHead(302, { Location: secondaryUrl + pathname, 'Cache-Control': 'no-store',
          'Content-Length': '0' });
        return res.end();
      }
      if (fault === 'delay') {
        const raw = Number(url.searchParams.get('delayMs'));
        const ms = Math.max(1, Math.min(3000, Number.isFinite(raw) && raw > 0 ? raw : 300));
        return delayed(ms, res, () => routeNormal(req, res, url, 'none'));
      }
      return await routeNormal(req, res, url, fault);
    } catch {
      if (!res.destroyed) {
        if (!res.headersSent) json(res, 500, { error: 'lab_internal' });
        else res.destroy();
      }
    }
  };

  const route = (req, res, url, helpers) => handleRequest(req, res, url, helpers, 'primary');
  requireThat(!(await mockNas({ action: 'status' })).running, 'nas_in_use');
  const server = await mockNas({ action: 'start' }, route);
  requireThat(server.running, server.error ?? 'nas_start');
  baseUrl = 'http://127.0.0.1:' + server.port;
  try {
    secondaryServer = createServer((req, res) => {
      const url = new URL(req.url || '/', 'http://127.0.0.1');
      void handleRequest(req, res, url,
        { timeout: () => json(res, 504, { error: 'timeout' }) }, 'secondary');
    });
    secondaryServer.on('connection', sock => {
      secondarySockets.add(sock);
      sock.once('close', () => secondarySockets.delete(sock));
    });
    secondaryUrl = 'http://127.0.0.1:' + await listenLoopback(secondaryServer);
  } catch (e) {
    await mockNas({ action: 'stop' }, route);
    throw e;
  }
  let stopped = false;
  const stop = async () => {
    if (stopped) return { running: false };
    stopped = true;
    for (const id of timers) clearTimeout(id);
    timers.clear();
    for (const sock of secondarySockets) sock.destroy();
    secondarySockets.clear();
    if (secondaryServer) {
      secondaryServer.closeAllConnections?.();
      await new Promise(resolveClose => secondaryServer.close(() => resolveClose()));
      secondaryServer = null;
    }
    return mockNas({ action: 'stop' }, route);
  };
  return { url: baseUrl, secondaryUrl, stats, stop, truth, rules };
}

const repositoryIndexFields = ['antiCrawlerEnabled', 'author', 'lastUpdate', 'name',
  'useNativePlayer', 'version'];
const repositoryFaults = ['none', 'missing', 'challenge', 'gzip-valid', 'gzip-corrupt',
  'gzip-bomb', 'redirect-external', 'redirect-cross-repo'];
const repositoryGzipBombBytes = 512 * 1024;

function repoFlatRule(origin, name, kind, options = {}) {
  const {
    version = '1', useNativePlayer = true, antiCrawlerEnabled = false,
    author = 'Vela Lab', lastUpdate = '2026-01-02T00:00:00Z', userAgent = '',
    useWebview = false, description,
  } = options;
  const baseURL = origin + '/k' + kind + '/';
  const rule = {
    name, version, api: '10', type: 'anime', baseURL, muliSources: true,
    useWebview, useNativePlayer, antiCrawlerEnabled, author, lastUpdate,
    searchURL: baseURL + 'find?q=@keyword', searchList: '//article',
    searchName: '//a', searchResult: '//a', chapterRoads: '//section',
    chapterResult: '//a', userAgent,
  };
  if (description) rule.description = description;
  if (kind >= 2) {
    rule.searchMode = kind === 2 ? 'xpath' : 'api';
    rule.chapterMode = kind >= 4 ? 'api' : 'xpath';
  }
  if (kind >= 3) {
    rule.searchApiConfig = {
      request: {
        method: kind === 5 ? 'POST' : 'GET', url: baseURL + 'find',
        ...(kind === 5 ? { bodyType: 'json', body: { keyword: '@keyword' } }
          : { query: { q: '@keyword' } }),
      },
      listPath: '$.list[*]', namePath: '$.name', sourcePath: '$.id',
      sourceTemplate: kind === 3 ? baseURL + 'detail/@source' : '',
    };
  }
  if (kind >= 4) {
    rule.chapterApiConfig = {
      request: { method: 'GET', url: baseURL + 'detail/@source' },
      episodePage: { url: baseURL + 'play/@source/@roadNumber/@episodeUrl', query: {} },
      ...(kind === 4
        ? { format: 'delimited', roadNamesPath: '$.data.vod_play_from',
          roadEpisodesPath: '$.data.vod_play_url', roadSeparator: '$$$',
          episodeSeparator: '#', fieldSeparator: '$' }
        : { format: 'nested', roadsPath: '$.roads[*]', roadNamePath: '$.name',
          episodesPath: '$.eps[*]', episodeNamePath: '$.num',
          episodeUrlPath: '$.key' }),
    };
  }
  return rule;
}

function buildRepositoryData(origin) {
  const baseDate = '2026-01-02T00:00:00Z';
  const newDate = '2026-06-02T00:00:00Z';
  const bDate = '2026-02-02T00:00:00Z';
  const meta = (name, overrides = {}) => ({
    name, version: '1', useNativePlayer: true, antiCrawlerEnabled: false,
    author: 'Vela Lab', lastUpdate: baseDate, ...overrides,
  });
  const serializeRule = rule => JSON.stringify(rule);
  const entryOrderA1 = ['xpath-miss', 'xpath-miss', 'api-hit', 'api-xpath-miss',
    'api-nested-hit', 'rename-old', 'delisted', 'expand', 'extended',
    'unsupported-mode', 'broken-json', 'missing-file', '../escape'];
  const entryOrderA2 = ['extended', 'api-hit', 'xpath-miss', 'unsupported-mode', '../escape',
    'rev2-added', 'api-nested-hit', 'missing-file', 'expand', 'rename-new', 'xpath-miss',
    'broken-json', 'api-xpath-miss'];
  const entryOrderB = [...entryOrderA1];

  const a1Rules = new Map();
  a1Rules.set('xpath-miss', serializeRule(repoFlatRule(origin, 'xpath-miss', 1)));
  a1Rules.set('api-hit', serializeRule(repoFlatRule(origin, 'api-hit', 4)));
  a1Rules.set('api-xpath-miss', serializeRule(repoFlatRule(origin, 'api-xpath-miss', 3)));
  a1Rules.set('api-nested-hit', serializeRule(repoFlatRule(origin, 'api-nested-hit', 5)));
  a1Rules.set('rename-old', serializeRule(repoFlatRule(origin, 'rename-old', 2)));
  a1Rules.set('delisted', serializeRule(repoFlatRule(origin, 'delisted', 1)));
  a1Rules.set('expand', serializeRule(repoFlatRule(origin, 'expand', 1)));
  a1Rules.set('extended', serializeRule(repoFlatRule(origin, 'extended', 3)));
  const unsupportedRule = repoFlatRule(origin, 'unsupported-mode', 3);
  unsupportedRule.searchMode = 'graphql';
  a1Rules.set('unsupported-mode', serializeRule(unsupportedRule));
  a1Rules.set('broken-json', '{"name":"broken-json","version":"1",');

  const a2Rules = new Map(a1Rules);
  a2Rules.delete('rename-old');
  a2Rules.delete('delisted');
  a2Rules.set('api-hit', serializeRule(repoFlatRule(origin, 'api-hit', 4,
    { userAgent: 'VelaRepoA/rev2', description: 'same version text edit' })));
  a2Rules.set('rename-new', serializeRule(repoFlatRule(origin, 'rename-new', 2)));
  a2Rules.set('rev2-added', serializeRule(repoFlatRule(origin, 'rev2-added', 2)));
  a2Rules.set('expand', serializeRule(repoFlatRule(origin, 'expand', 3,
    { useWebview: true, useNativePlayer: false, antiCrawlerEnabled: true,
      userAgent: 'VelaRepoA-expanded/1' })));

  const bRules = new Map();
  const bOptions = { author: 'Repo B', antiCrawlerEnabled: true, lastUpdate: bDate,
    userAgent: 'VelaRepoB/1' };
  bRules.set('xpath-miss', serializeRule(repoFlatRule(origin, 'xpath-miss', 2, bOptions)));
  bRules.set('api-hit', serializeRule(repoFlatRule(origin, 'api-hit', 5, bOptions)));
  bRules.set('api-xpath-miss', serializeRule(repoFlatRule(origin, 'api-xpath-miss', 4, bOptions)));
  bRules.set('api-nested-hit', serializeRule(repoFlatRule(origin, 'api-nested-hit', 3, bOptions)));
  bRules.set('rename-old', serializeRule(repoFlatRule(origin, 'rename-old', 2, bOptions)));
  bRules.set('delisted', serializeRule(repoFlatRule(origin, 'delisted', 2, bOptions)));
  bRules.set('expand', serializeRule(repoFlatRule(origin, 'expand', 2, bOptions)));
  bRules.set('extended', serializeRule(repoFlatRule(origin, 'extended', 5, bOptions)));
  bRules.set('unsupported-mode', serializeRule(repoFlatRule(origin, 'unsupported-mode', 2, bOptions)));
  bRules.set('broken-json', serializeRule(repoFlatRule(origin, 'broken-json', 2, bOptions)));
  bRules.set('missing-file', serializeRule(repoFlatRule(origin, 'missing-file', 1, bOptions)));

  const a1Meta = {
    'xpath-miss': meta('xpath-miss'), 'api-hit': meta('api-hit'),
    'api-xpath-miss': meta('api-xpath-miss'), 'api-nested-hit': meta('api-nested-hit'),
    'rename-old': meta('rename-old'), 'delisted': meta('delisted'),
    'expand': meta('expand'), 'extended': meta('extended'),
    'unsupported-mode': meta('unsupported-mode'), 'broken-json': meta('broken-json'),
    'missing-file': meta('missing-file'), '../escape': meta('../escape'),
  };
  const a2Meta = {
    ...a1Meta,
    'rename-new': meta('rename-new'), 'rev2-added': meta('rev2-added'),
    'expand': meta('expand', { useNativePlayer: false, antiCrawlerEnabled: true }),
    'extended': meta('extended', { lastUpdate: newDate }),
  };
  delete a2Meta['rename-old'];
  delete a2Meta.delisted;
  const bMeta = {};
  for (const name of entryOrderB) {
    bMeta[name] = meta(name, { author: 'Repo B', antiCrawlerEnabled: true, lastUpdate: bDate });
  }

  const buildIndex = (order, metadata) => {
    const entries = order.map(name => metadata[name]);
    const buffer = Buffer.from(JSON.stringify(entries));
    return { order, entries, buffer, sha256: sha256(buffer) };
  };
  const makeRevision = (index, rules) => {
    const ruleMap = new Map();
    for (const [name, text] of rules) {
      const buffer = Buffer.from(text);
      ruleMap.set(name, { buffer, sha256: sha256(buffer) });
    }
    const ruleHashes = {};
    for (const [name, item] of ruleMap) ruleHashes[name] = item.sha256;
    return { index, rules: ruleMap, ruleHashes };
  };

  const aRev1 = makeRevision(buildIndex(entryOrderA1, a1Meta), a1Rules);
  const aRev2 = makeRevision(buildIndex(entryOrderA2, a2Meta), a2Rules);
  const bRev1 = makeRevision(buildIndex(entryOrderB, bMeta), bRules);
  const gzipValidSample = gzipSync(aRev1.index.buffer);
  const gzipValidPct = Math.round((gzipValidSample.length / aRev1.index.buffer.length) * 100);
  const hitOldHash = aRev1.ruleHashes['api-hit'];
  const hitNewHash = aRev2.ruleHashes['api-hit'];
  const expandOldHash = aRev1.ruleHashes.expand;
  const expandNewHash = aRev2.ruleHashes.expand;
  const extendedOldHash = aRev1.ruleHashes.extended;
  const extendedNewHash = aRev2.ruleHashes.extended;
  const truth = {
    indexFields: repositoryIndexFields,
    indexCount: 13,
    noDefaultRepository: true,
    noRecommendations: true,
    paths: { control: '/repos/control', state: '/repos/state',
      aIndex: '/repos/a/index.json', bIndex: '/repos/b/index.json' },
    a: {
      basePath: '/repos/a/',
      rulePath: '/repos/a/<name>.json',
      revisions: {
        1: { indexSha256: aRev1.index.sha256, order: entryOrderA1,
          uniqueNames: new Set(entryOrderA1).size, duplicateName: 'xpath-miss',
          valid: ['xpath-miss', 'api-hit', 'api-xpath-miss', 'api-nested-hit', 'rename-old',
            'delisted', 'expand', 'extended'],
          duplicate: ['xpath-miss'], unsupported: ['unsupported-mode'],
          parseError: ['broken-json'], missing: ['missing-file'], malicious: ['../escape'],
          ruleHashes: aRev1.ruleHashes },
        2: { indexSha256: aRev2.index.sha256, order: entryOrderA2,
          uniqueNames: new Set(entryOrderA2).size, ruleHashes: aRev2.ruleHashes },
      },
      lifecycle: {
        sameVersionTextChange: { name: 'api-hit', version: '1',
          indexEntryUnchanged: true, oldHash: hitOldHash, newHash: hitNewHash,
          changed: hitOldHash !== hitNewHash },
        rename: { from: 'rename-old', to: 'rename-new', oldGone: true, newPresent: true },
        delist: { name: 'delisted', removedFromIndex: true, fileStatus: 404 },
        added: ['rev2-added'],
        expand: { name: 'expand', versionUnchanged: true,
          oldHash: expandOldHash, newHash: expandNewHash, expanded: true },
        extend: { name: 'extended', oldLastUpdate: baseDate, newLastUpdate: newDate,
          oldHash: extendedOldHash, newHash: extendedNewHash,
          ruleUnchanged: extendedOldHash === extendedNewHash },
        indexChanged: { oldSha256: aRev1.index.sha256, newSha256: aRev2.index.sha256,
          changed: aRev1.index.sha256 !== aRev2.index.sha256 },
      },
      faults: { allowed: repositoryFaults, gzipValidPct,
        gzipBombBytes: repositoryGzipBombBytes,
        redirectExternalHost: 'forbidden.invalid', redirectCrossRepo: '/repos/b/index.json' },
    },
    b: {
      basePath: '/repos/b/',
      rulePath: '/repos/b/<name>.json',
      revisions: {
        1: { indexSha256: bRev1.index.sha256, order: entryOrderB,
          uniqueNames: new Set(entryOrderB).size, duplicateName: 'xpath-miss',
          ruleHashes: bRev1.ruleHashes },
      },
      sameNameIsolation: { names: ['xpath-miss', 'api-hit', 'rename-old', 'broken-json',
        'missing-file'], doesNotTakeOver: true },
    },
  };
  return { a: { revisions: { 1: aRev1, 2: aRev2 } }, b: { revisions: { 1: bRev1 } }, truth };
}

// Rules use a synthetic public name. Only the lab harness maps it to loopback.
export async function routeKazumiPlus(req, res, url, mp4, hls) {
  const send = (data, status = 200) => {
    res.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
    res.end(JSON.stringify(data));
  };
  const path = url.pathname.slice('/plus/'.length);
  const modes = ['get', 'post', 'chain', 'script', 'unsafe'];
  const index = /^(?:(rules|sources|items|data)\/)?index\.json$/.exec(path);
  if (index && req.method === 'GET') {
    const entries = modes.map((name, i) => ({
      name, version: 1, api: 9, tags: ['lab'], weight: i,
      [['url', 'file', 'path'][i % 3]]: './rules/' + name + '.json',
    }));
    return send(index[1] ? { [index[1]]: entries } : entries);
  }
  const rule = /^(?:(?:rules|sources|items|data)\/)?rules\/([a-z]+)\.json$/.exec(path);
  if (rule && modes.includes(rule[1]) && req.method === 'GET') {
    const name = rule[1];
    const post = { url: '/plus/post', method: 'POST', bodyType: 'json',
      body: { vid: '{vid}', nid: '{nid}' }, urlPath: '$.data.urls[0].src' };
    const chain = { steps: [
      { url: '/plus/resolve?id={id}', extract: { vid: 'data.vid' } },
      { url: '/plus/form', method: 'POST', bodyType: 'form',
        body: { vid: '{vid}' }, urlPath: 'data.playUrl' },
    ] };
    return send({
      name, version: 1, api: 9, baseURL: 'https://example.invalid',
      searchMode: 'api', searchApiConfig: { request: { url: '/plus/search?q={keyword}' },
        listPath: 'items', namePath: 'name', sourcePath: 'id' },
      chapterMode: 'api', chapterApiConfig: { request: { url: '/plus/episodes?id={source}' },
        episodesPath: 'episodes', episodeNamePath: 'name', episodeUrlPath: 'url' },
      playMode: 'api', playApiConfig: name === 'post' ? post : name === 'chain' ? chain :
        { request: { url: '/plus/' + (name === 'unsafe' ? 'unsafe' : 'get') + '?id={id}' },
          urlPath: '$.data.url' },
      ...(name === 'script' ? { metadata: [{ cUsToMsCrIpT: '' }] } : {}),
    });
  }
  if (req.method === 'GET') {
    if (path === 'search') return send({ items: [{ name: 'Lab', id: '7' }] });
    if (path === 'episodes') return send({ episodes: [{ name: '1', url: '/watch?id=7&vid=v1&nid=1' }] });
    if (path === 'unsafe') return send({ data: { url: 'http://127.0.0.1/blocked.mp4' } });
    if (path === 'resolve' && url.searchParams.get('id') === '7') return send({ data: { vid: 'v+2' } });
    if (path === 'get' && url.searchParams.get('id') === '7') return send({ data: { url: hls } });
  }
  if (req.method === 'POST' && (path === 'post' || path === 'form')) {
    const mime = req.headers['content-type']?.split(';')[0];
    try {
      if (path === 'post' && mime === 'application/json') {
        const body = await readJsonBody(req);
        if (body.vid === 'v1' && body.nid === '1') return send({ data: { urls: [{ src: mp4 }] } });
      } else if (path === 'form' && mime === 'application/x-www-form-urlencoded') {
        let raw = '';
        for await (const chunk of req) {
          raw += chunk;
          if (raw.length > 4096) return send({}, 413);
        }
        if (new URLSearchParams(raw).get('vid') === 'v+2') return send({ data: { playUrl: mp4 } });
      }
    } catch { return send({}, 400); }
    return send({}, 400);
  }
  return send({}, 404);
}

async function startKazumiSource({ truth, files }, dir) {
  const stats = {
    requests: 0, range: 0, byCode: {}, byFault: {}, aborted: 0,
    business: 0, segments: 0, media: 0, manifests: 0,
    byKind: { business: 0, segment: 0, media: 0, manifest: 0 },
    aliasRequests: 0, logs: [],
    repo: { requests: 0, index: 0, rules: 0, control: 0, byRepo: { a: 0, b: 0 },
      pathRejected: 0, traversalRejected: 0, notFound: 0, gzip: 0, redirects: 0,
      faults: {}, forbiddenHits: 0, externalRequests: 0, bytes: 0 },
  };
  const episodes = truth.seasons.flatMap(s => s.episodes);
  const episodesById = new Map(episodes.map(e => [e.id, e]));
  const mediaByEpisode = new Map(episodes.map(e => [e.id, e.mediaPath]));
  const titles = truth.kazumi.titles;
  const word = truth.word;
  let repositoryData = null;
  let repositoryTruth = null;
  let repoARevision = 1;
  let sequence = 0, aliasCounter = 0, stopped = false;
  const bump = (map, key) => { map[key] = (map[key] ?? 0) + 1; };
  const pushLog = entry => {
    stats.logs.push(entry);
    if (stats.logs.length > 200) stats.logs.shift();
  };
  const kindOf = pathname => {
    if (!pathname.startsWith('/media/')) return 'business';
    const ext = extname(pathname).toLowerCase();
    if (ext === '.ts' || ext === '.m4s') return 'segment';
    if (ext === '.m3u8' || ext === '.mpd') return 'manifest';
    return 'media';
  };
  const sendText = (res, code, text, type) => {
    if (res.destroyed) return;
    const body = Buffer.from(text);
    res.writeHead(code, { 'Content-Type': type, 'Content-Length': body.length,
      'Cache-Control': 'no-store' });
    res.end(body);
  };
  const json = (res, code, data) =>
    sendText(res, code, JSON.stringify(data), 'application/json; charset=utf-8');
  const html = (res, code, body) =>
    sendText(res, code, '<!doctype html><html><body>' + body + '</body></html>',
      'text/html; charset=utf-8');
  const xml = (res, code, body) =>
    sendText(res, code, '<?xml version="1.0" encoding="UTF-8"?>\n' + body,
      'application/xml; charset=utf-8');
  const videoHtml = src => `<video src="${src}" controls></video>`;
  const mediaSrcFor = token => {
    if (token === 'mm-1') return mediaByEpisode.get('s1e1');
    if (token === 'mm-2') return mediaByEpisode.get('s1e3');
    if (token === 'mm-3') return mediaByEpisode.get('s2e2');
    if (token === 'ep1') return mediaByEpisode.get('s1e1');
    if (token === 'ep2') return mediaByEpisode.get('s1e2');
    if (token === 'ep3') return mediaByEpisode.get('s1e3');
    if (token.startsWith('mp4-')) {
      const ep = episodesById.get(token.slice(4));
      return ep ? ep.mediaPath : null;
    }
    if (token.startsWith('hls-')) return truth.hls.byEpisode?.[token.slice(4)] || null;
    return null;
  };
  const detailDelimited = source => {
    if (source === '199') {
      return { data: { vod_play_from: '错配线',
        vod_play_url: '第1集$mm-1#第2集$mm-2#第3集$mm-3' } };
    }
    const season = source === '101' ? 1 : source === '201' ? 2 : null;
    if (!season) return null;
    const eps = truth.seasons.find(s => s.number === season).episodes;
    const roadMp4 = eps.map((ep, idx) => `第${idx + 1}集$mp4-${ep.id}`).join('#');
    const roadHls = eps.map((ep, idx) =>
      `第${idx + 1}集$${idx === 0 ? 'hls' : 'mp4'}-${ep.id}`).join('#');
    return { data: { vod_play_from: '直连MP4线$$$HLS备用线',
      vod_play_url: roadMp4 + '$$$' + roadHls } };
  };
  const detailNested = source => {
    const season = source === '101' ? 1 : source === '201' ? 2 : null;
    if (!season) return null;
    const eps = truth.seasons.find(s => s.number === season).episodes;
    const make = (name, preferHls) => ({ name,
      eps: eps.map((ep, idx) => ({ num: `第${idx + 1}集`,
        key: `${preferHls && idx === 0 ? 'hls' : 'mp4'}-${ep.id}` })) });
    return { roads: [make('HLS主线', true), make('MP4备用线', false)] };
  };
  const detailXpathHtml = (ruleIndex, source) => {
    const escaped = encodeURIComponent(source);
    const links = [1, 2, 3].map(n =>
      `<a href="../../k${ruleIndex}/play/${escaped}/1/ep${n}">第${n}集</a>`).join('');
    return `<section>${links}</section>`;
  };
  const unrelatedRows = [
    { id: '901', name: '其他作品 S1' },
    { id: '902', name: '其他作品 S2' },
  ];
  const targetRows = [
    { id: '101', name: titles[101] },
    { id: '201', name: titles[201] },
  ];
  const decodePath = pathname => {
    let decoded;
    try { decoded = decodeURIComponent(pathname); } catch { return null; }
    if (decoded.includes('\\') || decoded.includes('\0') ||
      decoded.split('/').some(part => part === '..' || part === '.')) return null;
    return decoded;
  };
  const sendRepoBody = (req, res, buffer, fault) => {
    const method = req.method || 'GET';
    const headers = { 'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store' };
    let body = buffer;
    if (fault === 'gzip-valid') {
      body = gzipSync(buffer);
      headers['Content-Encoding'] = 'gzip';
      stats.repo.gzip++;
    } else if (fault === 'gzip-corrupt') {
      body = gzipSync(buffer).subarray(0, 10);
      headers['Content-Encoding'] = 'gzip';
      stats.repo.gzip++;
    } else if (fault === 'gzip-bomb') {
      body = gzipSync(Buffer.alloc(repositoryGzipBombBytes, 0x20));
      headers['Content-Encoding'] = 'gzip';
      stats.repo.gzip++;
    } else if (fault === 'challenge') {
      body = Buffer.from('<!doctype html><html><body>challenge required</body></html>');
      headers['Content-Type'] = 'text/html; charset=utf-8';
    }
    headers.ETag = '"' + sha256(body) + '"';
    headers['Content-Length'] = String(body.length);
    stats.repo.bytes += body.length;
    res.writeHead(200, headers);
    if (method === 'HEAD') return res.end();
    return res.end(body);
  };
  async function routeRepo(req, res, url, decoded) {
    const method = req.method || 'GET';
    stats.repo.requests++;
    if (decoded === '/repos/control') {
      if (method !== 'POST') return json(res, 405, { error: 'method' });
      let body;
      try { body = await readJsonBody(req); } catch { return json(res, 400, { error: 'invalid_body' }); }
      if (body?.repository !== 'a' && body?.repository !== 'b') {
        return json(res, 400, { error: 'invalid_repository' });
      }
      const maxRevision = body.repository === 'a' ? 2 : 1;
      const revision = body.revision;
      if (!Number.isInteger(revision) || revision < 1 || revision > maxRevision) {
        return json(res, 400, { error: 'invalid_revision' });
      }
      if (body.repository === 'a') repoARevision = revision;
      stats.repo.control++;
      return json(res, 200, { ok: true, repository: body.repository, revision });
    }
    if (decoded === '/repos/state') {
      if (method !== 'GET' && method !== 'HEAD') return json(res, 405, { error: 'method' });
      return json(res, 200, { a: { revision: repoARevision }, b: { revision: 1 } });
    }
    const match = /^\/repos\/(a|b)\/(index\.json|[^/]+\.json)$/.exec(decoded);
    if (!match || !repositoryData) {
      stats.repo.notFound++;
      return json(res, 404, { error: 'not_found' });
    }
    const repoId = match[1];
    const fileName = match[2];
    const fault = url.searchParams.get('fault') || 'none';
    if (!repositoryFaults.includes(fault)) return json(res, 400, { error: 'invalid_fault' });
    bump(stats.repo.faults, fault);
    if (fault === 'missing') {
      stats.repo.notFound++;
      return json(res, 404, { error: 'not_found' });
    }
    let revision = repoId === 'a' ? repoARevision : 1;
    const revisionRaw = url.searchParams.get('revision');
    if (revisionRaw !== null) {
      revision = Number(revisionRaw);
      const maxRevision = repoId === 'a' ? 2 : 1;
      if (!Number.isInteger(revision) || revision < 1 || revision > maxRevision) {
        return json(res, 400, { error: 'invalid_revision' });
      }
    }
    const target = repositoryData[repoId].revisions[revision];
    if (!target) {
      stats.repo.notFound++;
      return json(res, 404, { error: 'not_found' });
    }
    stats.repo.byRepo[repoId]++;
    if (fault === 'redirect-external') {
      stats.repo.redirects++;
      res.writeHead(302, {
        Location: 'https://forbidden.invalid/repos/' + repoId + '/' + fileName,
        'Cache-Control': 'no-store', 'Content-Length': '0',
      });
      return res.end();
    }
    if (fault === 'redirect-cross-repo') {
      stats.repo.redirects++;
      res.writeHead(302, {
        Location: '/repos/' + (repoId === 'a' ? 'b' : 'a') + '/index.json',
        'Cache-Control': 'no-store', 'Content-Length': '0',
      });
      return res.end();
    }
    if (method !== 'GET' && method !== 'HEAD') return json(res, 405, { error: 'method' });
    if (fileName === 'index.json') {
      stats.repo.index++;
      return sendRepoBody(req, res, target.index.buffer, fault);
    }
    const name = fileName.slice(0, -'.json'.length);
    if (!name || name === '.' || name === '..' || name.includes('/') ||
      name.includes('\\') || name.includes('\0')) {
      stats.repo.pathRejected++;
      return json(res, 404, { error: 'not_found' });
    }
    const item = target.rules.get(name);
    if (!item) {
      stats.repo.notFound++;
      return json(res, 404, { error: 'not_found' });
    }
    stats.repo.rules++;
    return sendRepoBody(req, res, item.buffer, fault);
  }
  async function routeKazumi(req, res, url) {
    const rawPath = url.pathname;
    const decoded = decodePath(rawPath);
    if (!decoded) {
      if (rawPath === '/repos' || rawPath.startsWith('/repos/')) {
        stats.repo.pathRejected++;
        if (/%(?:2e|2E)|\.\.|%(?:5c|5C)|\/\//.test(rawPath)) stats.repo.traversalRejected++;
      }
      return json(res, 404, { error: 'not_found' });
    }
    if (decoded.startsWith('/plus/')) {
      return routeKazumiPlus(req, res, url, mediaByEpisode.get('s1e1'), truth.hls.byEpisode.s1e1);
    }
    if (decoded === '/repos' || decoded.startsWith('/repos/')) {
      return routeRepo(req, res, url, decoded);
    }
    const method = req.method || 'GET';
    if (decoded.startsWith('/media/')) {
      const key = decoded.slice('/media/'.length);
      const data = files.get(key);
      if (!data) return json(res, 404, { error: 'not_found' });
      return sendData(req, res, data, v110Mime(key));
    }
    const match = /^\/k([1-5])\/(.+)$/.exec(decoded);
    if (!match) return json(res, 404, { error: 'not_found' });
    const index = Number(match[1]);
    const rest = match[2];
    if (rest === 'find') {
      if (index === 5) {
        if (method !== 'POST') return json(res, 405, { error: 'method' });
        let body;
        try { body = await readJsonBody(req); } catch { return json(res, 400, { error: 'invalid_body' }); }
        return json(res, 200, { list: body?.keyword === word ? targetRows : [] });
      }
      if (method !== 'GET') return json(res, 405, { error: 'method' });
      const keyword = url.searchParams.get('q') || '';
      if (index === 1 || index === 2) {
        const items = unrelatedRows.map(row =>
          `<article><a href="detail/${row.id}">${row.name}</a></article>`).join('\n');
        return xml(res, 200, `<results>\n${items}\n</results>`);
      }
      if (index === 3) return json(res, 200, { list: unrelatedRows });
      return json(res, 200, { list: keyword === word ? targetRows : [] });
    }
    const detail = /^detail\/([^/]+)$/.exec(rest);
    if (detail) {
      const source = decodeURIComponent(detail[1]);
      if (index <= 3) {
        if (method !== 'GET' && method !== 'HEAD') return json(res, 405, { error: 'method' });
        return html(res, 200, detailXpathHtml(index, source));
      }
      if (index === 4) {
        const payload = detailDelimited(source);
        return payload ? json(res, 200, payload) : json(res, 404, { error: 'not_found' });
      }
      const payload = detailNested(source);
      return payload ? json(res, 200, payload) : json(res, 404, { error: 'not_found' });
    }
    const play = /^play\/([^/]+)\/([^/]+)\/([^/]+)$/.exec(rest);
    if (play) {
      if (method !== 'GET' && method !== 'HEAD') return json(res, 405, { error: 'method' });
      const source = decodeURIComponent(play[1]);
      const token = decodeURIComponent(play[3]);
      if (index === 4 && source === 'alias' && token === 'same-url') {
        aliasCounter++;
        stats.aliasRequests++;
        const episodeId = aliasCounter % 2 === 1 ? 's1e1' : 's2e3';
        return html(res, 200, videoHtml(mediaByEpisode.get(episodeId)));
      }
      const src = mediaSrcFor(token);
      if (!src) return json(res, 404, { error: 'unknown_episode' });
      return html(res, 200, videoHtml(src));
    }
    return json(res, 404, { error: 'not_found' });
  }
  const handleRequest = async (req, res, url) => {
    try {
      const pathname = url.pathname;
      const method = req.method || 'GET';
      if (pathname === '/stats' && (method === 'GET' || method === 'HEAD')) {
        return json(res, 200, stats);
      }
      const kind = kindOf(pathname);
      const started = performance.now();
      const log = { seq: ++sequence, endpoint: 'primary', kind, method, path: pathname,
        fault: 'none', range: !!req.headers.range, status: 0, aborted: false, ms: 0 };
      stats.requests++;
      stats.byKind[kind]++;
      if (kind === 'business') stats.business++;
      else if (kind === 'segment') stats.segments++;
      else if (kind === 'media') stats.media++;
      else if (kind === 'manifest') stats.manifests++;
      if (req.headers.range) stats.range++;
      bump(stats.byFault, 'none');
      res.once('close', () => {
        if (!res.writableFinished) {
          stats.aborted++;
          log.aborted = true;
        } else {
          bump(stats.byCode, res.statusCode);
        }
        log.status = res.headersSent ? res.statusCode : 0;
        log.ms = Math.round(performance.now() - started);
        pushLog(log);
      });
      if (!['GET', 'HEAD', 'POST'].includes(method)) {
        return json(res, 405, { error: 'method' });
      }
      return await routeKazumi(req, res, url);
    } catch {
      if (!res.destroyed) {
        if (!res.headersSent) json(res, 500, { error: 'lab_internal' });
        else res.destroy();
      }
    }
  };
  const route = (req, res, url) => handleRequest(req, res, url);
  requireThat(!(await mockNas({ action: 'status' })).running, 'nas_in_use');
  const server = await mockNas({ action: 'start' }, route);
  requireThat(server.running, server.error ?? 'nas_start');
  const baseUrl = 'http://127.0.0.1:' + server.port;
  repositoryData = buildRepositoryData(baseUrl);
  repositoryTruth = repositoryData.truth;
  let importRules;
  try {
    importRules = buildKazumiRules(baseUrl, truth);
    writeFileSync(join(dir, truth.kazumi.importFile),
      JSON.stringify(importRules, null, 2) + '\n');
  } catch (e) {
    await mockNas({ action: 'stop' }, route);
    throw e;
  }
  const stop = async () => {
    if (stopped) return { running: false };
    stopped = true;
    return mockNas({ action: 'stop' }, route);
  };
  const repository = {
    paths: repositoryTruth.paths,
    baseUrls: {
      a: baseUrl + repositoryTruth.a.basePath,
      b: baseUrl + repositoryTruth.b.basePath,
    },
    truth: repositoryTruth,
  };
  return { url: baseUrl, stats, stop, truth, importRules, repository, repoTruth: repositoryTruth };
}

async function sourceV110(dir, countCall = () => {}) {
  const lab = await startSource(dir);
  const checks = [];
  const check = (id, ok) => {
    checks.push({ id, status: ok ? 'PASS' : 'FAIL' });
    requireThat(ok, id);
  };
  const result = { status: 'FAIL', profile: lab.truth.profile, checks, stats: lab.stats,
    truth: { seasons: lab.truth.seasons.length,
      episodes: lab.truth.seasons.reduce((n, s) => n + s.episodes.length, 0),
      rules: lab.rules.length } };
  const get = (path, opts = {}) => {
    countCall('http');
    return fetch(lab.url + path, { redirect: 'error', signal: AbortSignal.timeout(3000), ...opts });
  };
  try {
    const catalog = await (await get('/v110/catalog')).json();
    check('catalog', catalog.seasons.length === 2 &&
      catalog.seasons.every(s => s.episodes.length === 3) &&
      new Set(catalog.seasons.flatMap(s => s.episodes.map(e => e.marker.id))).size === 6);
    const episode = lab.truth.seasons[0].episodes[0];
    const ranged = await get(episode.mediaPath, { headers: { Range: 'bytes=0-15' } });
    const rangeBody = Buffer.from(await ranged.arrayBuffer());
    check('mp4_range', ranged.status === 206 && rangeBody.length === 16 &&
      sha256(rangeBody) === sha256(readFileSync(join(dir, episode.file)).subarray(0, 16)));
    const masterUrl = new URL(lab.truth.hls.master, lab.url);
    countCall('http');
    const master = await (await fetch(masterUrl, { redirect: 'error',
      signal: AbortSignal.timeout(3000) })).text();
    const variant = master.split(/\r?\n/).find(line => line && !line.startsWith('#'));
    check('hls_master_relative', !!variant && !/^(?:[a-z]+:|\/\/|\/)/i.test(variant));
    const playlistUrl = new URL(variant, masterUrl);
    countCall('http');
    const playlist = await (await fetch(playlistUrl, { redirect: 'error',
      signal: AbortSignal.timeout(3000) })).text();
    const segment = playlist.split(/\r?\n/).find(line => line && !line.startsWith('#'));
    check('hls_media_relative', playlist.includes('#EXT-X-ENDLIST') &&
      !!segment && !/^(?:[a-z]+:|\/\/|\/)/i.test(segment));
    const segmentUrl = new URL(segment, playlistUrl);
    countCall('http');
    const segmentBody = Buffer.from(await (await fetch(segmentUrl, { redirect: 'error',
      signal: AbortSignal.timeout(3000) })).arrayBuffer());
    const segmentKey = decodeURIComponent(segmentUrl.pathname).slice('/media/'.length);
    check('hls_segment_hash', sha256(segmentBody) === lab.truth.files[segmentKey]);
    const aliasFirst = await (await get(lab.truth.aliases.sameUrl.path)).json();
    const aliasSecond = await (await get(lab.truth.aliases.sameUrl.path)).json();
    check('same_url_different_episode', aliasFirst.episodeId !== aliasSecond.episodeId);
    const addrFirst = await (await get(lab.truth.aliases.sameEpisode.path)).json();
    const addrSecond = await (await get(lab.truth.aliases.sameEpisode.path)).json();
    check('same_episode_different_address', addrFirst.episodeId === addrSecond.episodeId &&
      addrFirst.mediaPath !== addrSecond.mediaPath);
    const primary = await (await get('/v110/rules/resolve?episode=' +
      lab.truth.ruleTruth.primary.episodeId)).json();
    check('rules_primary', primary.matchedRule === lab.truth.ruleTruth.primary.matchedRule &&
      primary.attempts.map(a => a.ruleId).join(',') ===
        lab.truth.ruleTruth.primary.attempts.join(',') &&
      primary.attempts.slice(0, 3).every(a => a.status === 'miss') &&
      primary.attempts[3]?.status === 'hit');
    const secondary = await (await get('/v110/rules/resolve?episode=' +
      lab.truth.ruleTruth.secondary.episodeId)).json();
    check('rules_secondary', secondary.matchedRule === lab.truth.ruleTruth.secondary.matchedRule &&
      secondary.attempts.length === 5 &&
      secondary.attempts.slice(0, 4).every(a => a.status === 'miss') &&
      secondary.attempts[4]?.status === 'hit');
    const redirect = await get('/media/' + episode.file + '?fault=redirect', { redirect: 'manual' });
    const location = redirect.headers.get('location') || '';
    check('redirect_secondary', redirect.status === 302 && location.startsWith(lab.secondaryUrl));
    countCall('http');
    const followed = await fetch(location, { redirect: 'error', signal: AbortSignal.timeout(3000) });
    check('redirect_bytes', followed.status === 200 &&
      sha256(Buffer.from(await followed.arrayBuffer())) === lab.truth.files[episode.file]);
    const guard = await get('/v110/guard?target=' + encodeURIComponent('https://forbidden.invalid/'));
    const guardBody = await guard.json();
    check('forbidden_zero_hits', guard.status === 403 && guardBody.blocked === true &&
      guardBody.hits === 0 && lab.stats.forbiddenHits === 0);
    result.status = 'PASS';
  } catch (e) {
    result.code = e instanceof DevError ? e.message : typeof e.code === 'string' ? e.code : 'source_probe';
  } finally {
    await lab.stop();
  }
  return result;
}

export async function source(dir, countCall = () => {}) {
  if (assets(dir).v2) return sourceV110(dir, countCall);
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
