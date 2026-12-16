import { createReadStream } from 'node:fs';
import { readdir, realpath, stat } from 'node:fs/promises';
import { createServer } from 'node:http';
import { extname, join, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const HOST = '127.0.0.1', USER = 'vela', PASS = 'test-pass', USER_ID = 'user-vela';
const MODIFIED = 'Mon, 01 Jan 2024 00:00:00 GMT';
const TINY_PNG = Buffer.from(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
  'base64',
);
const FAULTS = new Set(['none', 'auth_401', 'http_500', 'missing_404', 'redirect_302', 'slow_bytes', 'timeout', 'drop_connection']);
const SCOPES = new Set(['all', 'webdav', 'emby', 'jellyfin']);
const ASS_BODY = Buffer.from(
  '[Script Info]\nTitle: Vela Mock Subtitle\nScriptType: v4.00+\n\n[V4+ Styles]\n' +
  'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n' +
  'Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,10,10,10,1\n\n' +
  '[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n' +
  'Dialogue: 0,0:00:01.00,0:00:05.00,Default,,0,0,0,,Vela Mock ASS Subtitle\n', 'utf8',
);
const SRT_BODY = Buffer.from('1\n00:00:01,000 --> 00:00:05,000\nVela Mock SRT Subtitle\n', 'utf8');

function makeVideoBytes(size, seed = 1) {
  const buf = Buffer.alloc(size);
  buf[0] = 0x1a; buf[1] = 0x45; buf[2] = 0xdf; buf[3] = 0xa3;
  for (let i = 4; i < size; i++) buf[i] = (i * 31 + seed) & 0xff;
  return buf;
}

const DAV_FILES = new Map([
  ['/番剧/[Sub] 冰之城墙/01 [1080p HEVC].mkv', { body: makeVideoBytes(4096, 11), type: 'video/x-matroska', etag: 'dav-ice-01-mkv' }],
  ['/番剧/[Sub] 冰之城墙/01 [1080p HEVC].ass', { body: ASS_BODY, type: 'text/plain; charset=utf-8', etag: 'dav-ice-01-ass' }],
  ['/番剧/[Sub] 冰之城墙/01 [1080p HEVC].srt', { body: SRT_BODY, type: 'text/plain; charset=utf-8', etag: 'dav-ice-01-srt' }],
  ['/电影/剧场版测试电影.mkv', { body: makeVideoBytes(6144, 29), type: 'video/x-matroska', etag: 'dav-movie-mkv' }],
]);
const DAV_DIRS = new Map([
  ['/', ['番剧', '电影']],
  ['/番剧', ['[Sub] 冰之城墙']],
  ['/番剧/[Sub] 冰之城墙', ['01 [1080p HEVC].mkv', '01 [1080p HEVC].ass', '01 [1080p HEVC].srt']],
  ['/电影', ['剧场版测试电影.mkv']],
]);

function createLibrary(brand) {
  const isJf = brand === 'jellyfin', sizeEp = isJf ? 12288 : 8192, wEp = isJf ? 3840 : 1920, hEp = isJf ? 2160 : 1080;
  const views = [
    { Id: `${brand}-view-anime`, Name: '新番动画', CollectionType: 'tvshows', Type: 'CollectionFolder' },
    { Id: `${brand}-view-movies`, Name: '剧场版', CollectionType: 'movies', Type: 'CollectionFolder' },
  ];
  const src = (id, size, w, h, sub) => [{
    Id: `${id}-src`, Name: `${h}p HEVC`, Container: 'mkv', Size: size, Path: `/media/${id}.mkv`,
    SupportsDirectPlay: true, SupportsDirectStream: true,
    DirectStreamUrl: `/${brand}/Videos/${id}/stream?static=true&mediaSourceId=${id}-src`,
    MediaStreams: [
      { Type: 'Video', Codec: 'hevc', Width: w, Height: h, Index: 0 },
      { Type: 'Audio', Codec: 'aac', Language: 'jpn', Index: 1 },
      { Type: 'Subtitle', Codec: 'ass', Language: 'chi', DisplayTitle: sub, IsExternal: true,
        DeliveryMethod: 'External', DeliveryUrl: `/${brand}/Videos/${id}/${id}-src/Subtitles/2/Stream.ass`, Index: 2 },
    ],
  }];
  const userData = () => ({ PlaybackPositionTicks: 0, Played: false, PlayCount: 0 });
  const items = [
    { Id: `${brand}-series-ice`, Name: '冰之城墙', Type: 'Series', ParentId: `${brand}-view-anime`,
      ProviderIds: { Bangumi: '483677', Tmdb: '245001' }, ImageTags: { Primary: 'tag-ice' }, UserData: userData() },
    { Id: `${brand}-ep-ice-1`, Name: '第1集', Type: 'Episode', ParentId: `${brand}-series-ice`,
      SeriesId: `${brand}-series-ice`, SeriesName: '冰之城墙', IndexNumber: 1, ParentIndexNumber: 1,
      RunTimeTicks: 14400000000, ProviderIds: { Bangumi: '483677', Tmdb: '245001' }, ImageTags: { Primary: 'tag-ice-1' },
      MediaSources: src(`${brand}-ep-ice-1`, sizeEp, wEp, hEp, '简体中文 ASS'), UserData: userData(),
      _body: makeVideoBytes(sizeEp, isJf ? 37 : 23) },
    { Id: `${brand}-movie-1`, Name: '剧场版测试电影', Type: 'Movie', ParentId: `${brand}-view-movies`,
      RunTimeTicks: 54000000000, ProviderIds: { Bangumi: '499999', Tmdb: '999999' }, ImageTags: { Primary: 'tag-movie-1' },
      MediaSources: src(`${brand}-movie-1`, 10240, 1920, 1080, '电影字幕 ASS'), UserData: userData(),
      _body: makeVideoBytes(10240, 53) },
  ];
  if (!isJf) items.push(
    { Id: `${brand}-series-star`, Name: '星尘物语', Type: 'Series', ParentId: `${brand}-view-anime`,
      ProviderIds: { Bangumi: '400001' }, ImageTags: { Primary: 'tag-star' }, UserData: userData() },
    { Id: `${brand}-ep-star-1`, Name: '第1集', Type: 'Episode', ParentId: `${brand}-series-star`,
      SeriesId: `${brand}-series-star`, SeriesName: '星尘物语', IndexNumber: 1, ParentIndexNumber: 1,
      RunTimeTicks: 14400000000, ProviderIds: { Bangumi: '400001' }, ImageTags: { Primary: 'tag-star-1' },
      MediaSources: src(`${brand}-ep-star-1`, 5120, 1920, 1080, '星尘 ASS'), UserData: userData(),
      _body: makeVideoBytes(5120, 71) },
  );
  return { views, items };
}

const state = {
  server: null, port: null, mediaRoot: null, sampleVideo: null, fault: 'none', scope: 'all', delayMs: 0,
  tokens: new Set(), scrobbleEvents: [], streamRequests: [], sockets: new Set(), timers: new Set(),
  libraries: { emby: createLibrary('emby'), jellyfin: createLibrary('jellyfin') },
};

const xmlEsc = s => String(s).replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;').replaceAll("'", '&apos;');
const encodeDavHref = p => '/webdav' + (p === '/' ? '/' : p.split('/').map(s => encodeURIComponent(s)).join('/'));

function statusPayload() {
  const base = state.port ? `http://${HOST}:${state.port}` : null;
  return {
    running: !!state.server, port: state.port,
    webdavUrl: base ? `${base}/webdav` : null, embyUrl: base ? `${base}/emby` : null, jellyfinUrl: base ? `${base}/jellyfin` : null,
    credentials: { username: USER, password: PASS },
    fault: state.fault, scope: state.scope, delayMs: state.delayMs,
    scrobbleCount: state.scrobbleEvents.length, recentScrobbles: state.scrobbleEvents.slice(-10),
  };
}

function addTimer(fn, ms) {
  const id = setTimeout(() => { state.timers.delete(id); fn(); }, ms);
  state.timers.add(id);
  return id;
}

function parseRange(header, size) {
  if (!header) return null;
  const m = /^bytes=(\d*)-(\d*)$/i.exec(header.trim());
  if (!m || (!m[1] && !m[2]) || size <= 0) return { error: true };
  if (!m[1]) {
    const suffix = Number(m[2]);
    return Number.isSafeInteger(suffix) && suffix > 0 ? { start: Math.max(0, size - suffix), end: size - 1 } : { error: true };
  }
  const start = Number(m[1]), end = m[2] ? Math.min(Number(m[2]), size - 1) : size - 1;
  return Number.isSafeInteger(start) && Number.isSafeInteger(end) && start < size && start <= end ? { start, end } : { error: true };
}

function sendBodyOrFile(req, res, source, size, contentType, extra = {}) {
  const range = parseRange(req.headers.range, size);
  const headers = { 'Accept-Ranges': 'bytes', 'Content-Type': contentType, ...extra };
  if (range?.error) {
    res.writeHead(416, { ...headers, 'Content-Range': `bytes */${size}` });
    return res.end();
  }
  const len = range ? range.end - range.start + 1 : size;
  if (range) headers['Content-Range'] = `bytes ${range.start}-${range.end}/${size}`;
  headers['Content-Length'] = String(len);
  res.writeHead(range ? 206 : 200, headers);
  if (req.method === 'HEAD' || len === 0) return res.end();
  if (Buffer.isBuffer(source)) return res.end(range ? source.subarray(range.start, range.end + 1) : source);
  const stream = createReadStream(source, range ? { start: range.start, end: range.end } : undefined);
  stream.on('error', () => { if (!res.destroyed) res.destroy(); });
  stream.pipe(res);
}

function readJson(req) {
  return new Promise((resolveBody, rejectBody) => {
    let raw = '';
    req.setEncoding('utf8');
    req.on('data', c => { raw += c; if (raw.length > 65536) rejectBody(new Error('payload_too_large')); });
    req.on('end', () => { try { resolveBody(raw ? JSON.parse(raw) : {}); } catch { rejectBody(new Error('invalid_json')); } });
    req.on('error', rejectBody);
  });
}

function decodeSafeWebdavPath(rawUrlPath) {
  if (/[\0\\]|(?:^|\/)\.\.(?:\/|$)|%2e%2e/i.test(rawUrlPath)) return null;
  const segs = [];
  for (const s of (rawUrlPath.slice('/webdav'.length) || '/').split('/').filter(Boolean)) {
    let dec;
    try { dec = decodeURIComponent(s); } catch { return null; }
    if (!dec || dec === '.' || dec === '..' || /[/\\\0]/.test(dec)) return null;
    segs.push(dec);
  }
  return segs;
}

const safeReal = p => realpath(resolve(p)).catch(() => resolve(p));
const videoContentType = p => extname(p).toLowerCase() === '.mp4' ? 'video/mp4' : 'video/x-matroska';
const isSampleVideoFile = name => {
  const ext = extname(name).toLowerCase();
  return ext === '.mkv' || ext === '.mp4';
};

async function findSampleVideo(rootDir, currentDir = rootDir) {
  let entries;
  try {
    entries = await readdir(currentDir, { withFileTypes: true });
  } catch {
    return null;
  }
  entries.sort((a, b) => a.name.localeCompare(b.name));
  const subdirs = [];
  for (const ent of entries) {
    const full = join(currentDir, ent.name);
    if (ent.isDirectory()) {
      subdirs.push(full);
      continue;
    }
    if (!ent.isFile() || !isSampleVideoFile(ent.name)) continue;
    const real = await safeReal(full);
    if (real !== rootDir && !real.startsWith(rootDir + sep)) continue;
    try {
      const st = await stat(real);
      if (st.isFile()) return { path: real, size: st.size, contentType: videoContentType(real) };
    } catch { /* ignore unreadable file */ }
  }
  for (const dir of subdirs) {
    const realDir = await safeReal(dir);
    if (realDir !== rootDir && !realDir.startsWith(rootDir + sep)) continue;
    const found = await findSampleVideo(rootDir, realDir);
    if (found) return found;
  }
  return null;
}

async function resolveSampleVideo({ sampleVideoPath, mediaRoot }) {
  if (sampleVideoPath) {
    const resolved = await safeReal(sampleVideoPath);
    const st = await stat(resolved);
    if (st.isFile()) return { path: resolved, size: st.size, contentType: videoContentType(resolved) };
    if (st.isDirectory()) return findSampleVideo(resolved);
    throw new Error('sampleVideoPath_not_found');
  }
  if (mediaRoot) return findSampleVideo(mediaRoot);
  return null;
}

async function resolveDiskTarget(segs) {
  if (!state.mediaRoot) return null;
  const full = resolve(state.mediaRoot, ...segs);
  if (full !== state.mediaRoot && !full.startsWith(state.mediaRoot + sep)) return { forbidden: true };
  try {
    const st = await stat(full);
    const real = await safeReal(full);
    if (real !== state.mediaRoot && !real.startsWith(state.mediaRoot + sep)) return { forbidden: true };
    return { path: real, stats: st };
  } catch { return null; }
}

function propXml(href, name, isDir, size, mtime, etag, contentType) {
  const props = [
    `<d:displayname>${xmlEsc(name)}</d:displayname>`,
    isDir ? '<d:resourcetype><d:collection/></d:resourcetype>' : '<d:resourcetype/>',
    `<d:getlastmodified>${mtime}</d:getlastmodified>`,
    ...(!isDir ? [`<d:getcontentlength>${size}</d:getcontentlength>`, `<d:getetag>"${xmlEsc(etag)}"</d:getetag>`,
      ...(contentType ? [`<d:getcontenttype>${xmlEsc(contentType)}</d:getcontenttype>`] : [])] : []),
  ];
  return `<d:response><d:href>${xmlEsc(href)}</d:href><d:propstat><d:prop>${props.join('')}</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>`;
}

async function handleWebdav(req, res, rawPath) {
  if ((req.headers.authorization ?? '') !== 'Basic ' + Buffer.from(`${USER}:${PASS}`).toString('base64')) {
    res.writeHead(401, { 'WWW-Authenticate': 'Basic realm="vela-mock-nas"' });
    return res.end('Unauthorized');
  }
  const segs = decodeSafeWebdavPath(rawPath);
  if (!segs) { res.writeHead(403); return res.end('Forbidden'); }
  const relPath = segs.length ? '/' + segs.join('/') : '/';
  const disk = await resolveDiskTarget(segs);
  if (disk?.forbidden) { res.writeHead(403); return res.end('Forbidden'); }

  if (req.method === 'OPTIONS') {
    res.writeHead(200, { Allow: 'OPTIONS, GET, HEAD, PROPFIND', DAV: '1' });
    return res.end();
  }
  if (req.method === 'PROPFIND') {
    const depthZero = req.headers.depth === '0', entries = [];
    if (disk) {
      const isDir = disk.stats.isDirectory();
      entries.push(propXml(encodeDavHref(relPath) + (isDir && relPath !== '/' ? '/' : ''),
        segs.at(-1) ?? 'webdav', isDir, disk.stats.size, disk.stats.mtime.toUTCString(), `disk-${disk.stats.size}`, 'application/octet-stream'));
      if (isDir && !depthZero) {
        for (const ent of await readdir(disk.path, { withFileTypes: true })) {
          const childRel = relPath === '/' ? `/${ent.name}` : `${relPath}/${ent.name}`;
          const st = await stat(join(disk.path, ent.name));
          entries.push(propXml(encodeDavHref(childRel) + (ent.isDirectory() ? '/' : ''),
            ent.name, ent.isDirectory(), st.size, st.mtime.toUTCString(), `disk-${st.size}`, 'application/octet-stream'));
        }
      }
    } else if (DAV_DIRS.has(relPath)) {
      entries.push(propXml(encodeDavHref(relPath) + (relPath === '/' ? '' : '/'), segs.at(-1) ?? 'webdav', true, 0, MODIFIED, 'dir', null));
      if (!depthZero) {
        for (const child of DAV_DIRS.get(relPath)) {
          const childRel = relPath === '/' ? `/${child}` : `${relPath}/${child}`;
          const file = DAV_FILES.get(childRel);
          entries.push(file
            ? propXml(encodeDavHref(childRel), child, false, file.body.length, MODIFIED, file.etag, file.type)
            : propXml(encodeDavHref(childRel) + '/', child, true, 0, MODIFIED, 'dir', null));
        }
      }
    } else if (DAV_FILES.has(relPath)) {
      const file = DAV_FILES.get(relPath);
      entries.push(propXml(encodeDavHref(relPath), segs.at(-1), false, file.body.length, MODIFIED, file.etag, file.type));
    } else { res.writeHead(404); return res.end('Not Found'); }
    const xml = `<?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:">${entries.join('')}</d:multistatus>`;
    res.writeHead(207, { 'Content-Type': 'application/xml; charset=utf-8', 'Content-Length': Buffer.byteLength(xml) });
    return res.end(xml);
  }
  if (req.method !== 'GET' && req.method !== 'HEAD') { res.writeHead(405); return res.end('Method Not Allowed'); }
  if (disk?.stats.isFile()) return sendBodyOrFile(req, res, disk.path, disk.stats.size, 'application/octet-stream');
  const vfile = DAV_FILES.get(relPath);
  if (!vfile) { res.writeHead(404); return res.end('Not Found'); }
  return sendBodyOrFile(req, res, vfile.body, vfile.body.length, vfile.type, { ETag: `"${vfile.etag}"`, 'Last-Modified': MODIFIED });
}

function extractToken(req, url) {
  const hdr = req.headers['x-emby-token'] ?? req.headers['x-mediabrowser-token'];
  if (typeof hdr === 'string' && hdr) return hdr;
  const m = /^(?:MediaBrowser|Emby)\b.*?\bToken="([^"]+)"/i.exec(req.headers.authorization ?? '');
  return m ? m[1] : url.searchParams.get('api_key');
}

async function handleMediaServer(req, res, brand, subPath, url) {
  const lib = state.libraries[brand], isJf = brand === 'jellyfin';
  const info = { Id: `mock-${brand}-id`, ServerName: isJf ? 'Vela Mock Jellyfin' : 'Vela Mock Emby',
    ProductName: isJf ? 'Jellyfin Server' : 'Emby Server', Version: isJf ? '10.9.11' : '4.8.10.0', StartupWizardCompleted: true };
  const sendJson = (code, data) => {
    const body = Buffer.from(JSON.stringify(data), 'utf8');
    res.writeHead(code, { 'Content-Type': 'application/json; charset=utf-8', 'Content-Length': body.length });
    res.end(body);
  };
  if (req.method === 'GET' && subPath === '/System/Info/Public') return sendJson(200, info);
  if (req.method === 'POST' && subPath === '/Users/AuthenticateByName') {
    let body;
    try { body = await readJson(req); } catch { return sendJson(400, { error: 'bad_json' }); }
    if (body.Username !== USER || (body.Pw ?? body.Password) !== PASS) return sendJson(401, { error: 'invalid_credentials' });
    const token = `${brand}-token-${state.tokens.size + 1}`;
    state.tokens.add(token);
    return sendJson(200, { User: { Id: USER_ID, Name: USER, ServerId: info.Id }, AccessToken: token, ServerId: info.Id });
  }
  const token = extractToken(req, url);
  if (!token || !state.tokens.has(token)) return sendJson(401, { error: 'unauthorized' });
  if (req.method === 'GET' && subPath === '/System/Info') return sendJson(200, { ...info, OperatingSystem: 'Linux', HasPendingRestart: false });
  if (req.method === 'GET' && /^\/Users\/[^/]+\/Views$/.test(subPath)) return sendJson(200, { Items: lib.views, TotalRecordCount: lib.views.length });

  let m;
  if (req.method === 'GET' && /^\/Users\/[^/]+\/Items$/.test(subPath)) {
    const parentId = url.searchParams.get('ParentId');
    const types = url.searchParams.get('IncludeItemTypes')?.split(',').map(s => s.trim().toLowerCase()).filter(Boolean);
    const recursive = url.searchParams.get('Recursive') === 'true';
    const search = url.searchParams.get('SearchTerm')?.trim().toLowerCase();
    const sample = state.sampleVideo;
    const list = lib.items.filter(it => {
      if (parentId && it.ParentId !== parentId) return false;
      if (!parentId && !recursive && it.Type === 'Episode') return false;
      if (types?.length && !types.includes(it.Type.toLowerCase())) return false;
      if (search && !it.Name.toLowerCase().includes(search) && !(it.SeriesName ?? '').toLowerCase().includes(search)) return false;
      return true;
    }).map(({ _body, ...pub }) => (sample && Array.isArray(pub.MediaSources)
      ? { ...pub, MediaSources: pub.MediaSources.map((src, idx) => idx === 0 ? { ...src, Size: sample.size } : src) }
      : pub));
    return sendJson(200, { Items: list, TotalRecordCount: list.length });
  }
  if (req.method === 'GET' && (m = /^\/Items\/([^/]+)\/Images\/Primary$/.exec(subPath))) {
    const found = lib.items.find(it => it.Id === m[1]) || lib.views.find(v => v.Id === m[1]);
    return found ? sendBodyOrFile(req, res, TINY_PNG, TINY_PNG.length, 'image/png') : sendJson(404, { error: 'not_found' });
  }
  if ((req.method === 'GET' || req.method === 'HEAD') && (m = /^\/Videos\/([^/]+)\/stream$/.exec(subPath))) {
    const item = lib.items.find(it => it.Id === m[1] && it._body);
    if (!item) return sendJson(404, { error: 'not_found' });
    const query = Object.fromEntries(url.searchParams.entries());
    state.streamRequests.push({ brand, itemId: item.Id, query, timestamp: Date.now() });
    const sample = state.sampleVideo;
    if (sample) {
      return sendBodyOrFile(req, res, sample.path, sample.size, sample.contentType, { 'X-Mock-Stream-Static': String(query.static === 'true') });
    }
    return sendBodyOrFile(req, res, item._body, item._body.length, 'video/x-matroska', { 'X-Mock-Stream-Static': String(query.static === 'true') });
  }
  if (req.method === 'GET' && (m = /^\/Videos\/([^/]+)\/([^/]+)\/Subtitles\/(\d+)\/Stream\.ass$/.exec(subPath))) {
    const item = lib.items.find(it => it.Id === m[1] && it.MediaSources?.some(s => s.Id === m[2]));
    return item && m[3] === '2' ? sendBodyOrFile(req, res, ASS_BODY, ASS_BODY.length, 'text/plain; charset=utf-8') : sendJson(404, { error: 'not_found' });
  }
  if (req.method === 'POST' && (m = /^\/Sessions\/Playing(?:\/(Progress|Stopped))?$/.exec(subPath))) {
    let body;
    try { body = await readJson(req); } catch { return sendJson(400, { error: 'bad_json' }); }
    const kind = m[1] ? m[1].toLowerCase() : 'start', item = lib.items.find(it => it.Id === body.ItemId), ticks = Number(body.PositionTicks ?? 0);
    if (item) {
      item.UserData.PlaybackPositionTicks = ticks;
      if (kind === 'stopped' && (body.Played || (item.RunTimeTicks && ticks >= item.RunTimeTicks * 0.9))) {
        item.UserData.Played = true;
        item.UserData.PlayCount += 1;
      }
    }
    state.scrobbleEvents.push({ brand, event: kind, itemId: body.ItemId ?? null, positionTicks: ticks, isPaused: !!body.IsPaused, timestamp: Date.now() });
    res.writeHead(204);
    return res.end();
  }
  return sendJson(404, { error: 'unknown_route' });
}

function applyFault(req, res, scopeName, url, options = state) {
  if (options.fault === 'none' || (options.scope !== 'all' && options.scope !== scopeName)) return false;
  if (options.fault === 'redirect_302' && url.searchParams.get('_redirected') === '1') return false;
  switch (options.fault) {
    case 'auth_401':
      res.writeHead(401, scopeName === 'webdav' ? { 'WWW-Authenticate': 'Basic realm="vela-mock-nas"' } : {});
      res.end('Injected 401');
      return true;
    case 'http_500':
      res.writeHead(500, { 'Content-Type': 'application/json' });
      res.end('{"error":"injected_http_500"}');
      return true;
    case 'missing_404':
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end('{"error":"injected_missing_404"}');
      return true;
    case 'redirect_302': {
      const target = new URL(`http://${HOST}:${state.port}${url.pathname}${url.search}`);
      target.searchParams.set('_redirected', '1');
      if (scopeName !== 'webdav' && url.pathname.endsWith('/stream') && !target.searchParams.has('static')) target.searchParams.set('static', 'true');
      res.writeHead(302, { Location: target.toString() });
      res.end();
      return true;
    }
    case 'drop_connection':
      req.socket.destroy();
      return true;
    case 'timeout': {
      const timer = addTimer(() => { if (!res.writableEnded && !res.destroyed) { res.writeHead(504); res.end('Injected timeout'); } }, options.delayMs || 30000);
      res.once('close', () => { clearTimeout(timer); state.timers.delete(timer); });
      return true;
    }
    case 'slow_bytes': {
      const payload = Buffer.from('vela-slow-stream-chunk-payload'), stepMs = Math.max(1, Math.floor((options.delayMs || 100) / 3)), chunkLen = Math.ceil(payload.length / 3);
      res.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Content-Length': payload.length });
      let offset = 0, activeTimer;
      const pump = () => {
        if (res.destroyed || res.writableEnded) return;
        const next = payload.subarray(offset, offset + chunkLen);
        offset += chunkLen;
        if (offset >= payload.length) return res.end(next);
        res.write(next);
        activeTimer = addTimer(pump, stepMs);
      };
      activeTimer = addTimer(pump, stepMs);
      res.once('close', () => { clearTimeout(activeTimer); state.timers.delete(activeTimer); });
      return true;
    }
    default: return false;
  }
}

async function onRequest(req, res, labRoute) {
  const url = new URL(req.url || '/', `http://${HOST}:${state.port ?? 80}`);
  // Only an in-process caller may supply an isolated route. No MCP parameter is added.
  if (labRoute) return labRoute(req, res, url, {
    sendBodyOrFile, addTimer,
    timeout: () => applyFault(req, res, 'lab', url, { scope: 'lab', fault: 'timeout', delayMs: 1500 }),
  });
  const rawPath = (req.url || '/').split('?')[0];
  const scopeName = rawPath === '/webdav' || rawPath.startsWith('/webdav/') ? 'webdav'
    : rawPath.startsWith('/emby/') ? 'emby' : rawPath.startsWith('/jellyfin/') ? 'jellyfin' : null;
  if (!scopeName) { res.writeHead(404); return res.end('Not Found'); }
  if (applyFault(req, res, scopeName, url)) return;
  if (scopeName === 'webdav') return handleWebdav(req, res, rawPath);
  return handleMediaServer(req, res, scopeName, url.pathname.slice(scopeName.length + 1) || '/', url);
}

// Windows can use a custom ephemeral range starting at 1024. Some TCP
// allocations cannot be used by Fetch. Never advertise one to an HTTP client.
const restricted = new Set([1719,1720,1723,2049,3659,4045,5060,5061,6000,
  6566,6665,6666,6667,6668,6669,6697,10080]);

async function listenHttp(server) {
  for (let n=0; n<16; n++) {
    await new Promise((resolve,reject)=>{
      server.once('error',reject);
      server.listen(0,HOST,()=>{
        server.off('error',reject);
        resolve();
      });
    });
    const port=server.address().port;
    if (port>=1024 && !restricted.has(port)) return port;
    await new Promise(resolve=>server.close(resolve));
  }
  throw Object.assign(Error('no_http_port'),{code:'no_http_port'});
}

// Serialize transitions, including starts awaiting filesystem I/O and the listen callback.
// A rejected start must not prevent the next caller from stopping or retrying.
let pending = Promise.resolve();
export function mockNas(options, labRoute) {
  const job = pending.then(() => dispatch(options, labRoute));
  pending = job.catch(() => {});
  return job;
}

async function dispatch({ action, mediaRoot, sampleVideoPath, fault, scope, delayMs } = {}, labRoute) {
  if (state.server && state.labRoute !== labRoute && action !== 'status') return { error: 'nas_in_use' };
  if (action === 'status') return statusPayload();
  if (action === 'reset_state') {
    state.scrobbleEvents.length = 0;
    state.streamRequests.length = 0;
    for (const lib of Object.values(state.libraries)) {
      for (const item of lib.items) item.UserData = { PlaybackPositionTicks: 0, Played: false, PlayCount: 0 };
    }
    return statusPayload();
  }
  if (action === 'set_fault') {
    if (fault !== undefined) { if (!FAULTS.has(fault)) return { error: 'invalid_fault' }; state.fault = fault; }
    if (scope !== undefined) { if (!SCOPES.has(scope)) return { error: 'invalid_scope' }; state.scope = scope; }
    if (delayMs !== undefined) state.delayMs = Math.max(0, Math.min(30000, Number(delayMs) || 0));
    return statusPayload();
  }
  if (action === 'start') {
    if (state.server) return statusPayload();
    const root = mediaRoot ? await safeReal(mediaRoot) : null;
    if (root && !(await stat(root)).isDirectory()) throw new Error('mediaRoot_not_directory');
    const sample = await resolveSampleVideo({ sampleVideoPath, mediaRoot: root });
    const server = createServer((req, res) => { void onRequest(req, res, labRoute).catch(() => { if (!res.headersSent) res.writeHead(500); if (!res.destroyed) res.end(); }); });
    server.on('connection', sock => { state.sockets.add(sock); sock.once('close', () => state.sockets.delete(sock)); });
    const port = await listenHttp(server);
    state.mediaRoot = root;
    state.sampleVideo = sample;
    state.labRoute = labRoute;
    state.server = server;
    state.port = port;
    return statusPayload();
  }
  if (action === 'stop') {
    const server = state.server;
    for (const id of state.timers) clearTimeout(id);
    state.timers.clear();
    for (const sock of state.sockets) sock.destroy();
    state.sockets.clear();
    state.tokens.clear();
    state.fault = 'none'; state.scope = 'all'; state.delayMs = 0;
    state.server = null; state.port = null; state.mediaRoot = null; state.sampleVideo = null;
    if (server) {
      server.closeAllConnections?.();
      await new Promise(resC => server.close(() => resC()));
    }
    state.labRoute = undefined;
    return dispatch({ action: 'reset_state' });
  }
  return { error: 'invalid_action' };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const idx = process.argv.indexOf('--media-root');
  const sampleIdx = process.argv.indexOf('--sample-video');
  const info = await mockNas({
    action: 'start',
    mediaRoot: idx !== -1 ? process.argv[idx + 1] : undefined,
    sampleVideoPath: sampleIdx !== -1 ? process.argv[sampleIdx + 1] : undefined,
  });
  console.log(JSON.stringify(info));
  const shutdown = async () => { await mockNas({ action: 'stop' }); process.exit(0); };
  process.once('SIGINT', () => { void shutdown(); });
  process.once('SIGTERM', () => { void shutdown(); });
}
