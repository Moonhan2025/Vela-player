// Direct pre-DevTools workflow. Only window placement is shared with the candidate. Baseline modules are exported by bench.mjs.
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';

async function stdio({ baseline, count, output }, run) {
  const { Client } = await import('@modelcontextprotocol/sdk/client/index.js');
  const { StdioClientTransport } = await import('@modelcontextprotocol/sdk/client/stdio.js');
  const client = new Client({ name: 'probe', version: '1' });
  const transport = new StdioClientTransport({ command: process.execPath,
    args: [join(baseline, 'index.mjs')], stderr: 'ignore', ...(output.includes('B02-') ? { env: { TEMP: output, TMP: output } } : {}) });
  const call = async (name, args = {}) => {
    count('vela_' + name);
    const result = await client.callTool({ name: 'vela_' + name, arguments: args }, undefined,
      { timeout: name === 'state' ? 5000 : 10000 });
    return result.structuredContent;
  };
  try {
    count('initialize');
    await client.connect(transport, { timeout: 10000 });
    return await run(call, client);
  } finally { await transport.close(); }
}

export async function B01(ctx) {
  const pwsh = execFileSync('pwsh', ['-NoProfile', '-NonInteractive', '-Command',
    '$PSVersionTable.PSVersion.ToString()'], { encoding: 'utf8', windowsHide: true, timeout: 5000 }).trim();
  const { DatabaseSync } = await import('node:sqlite');
  const db = new DatabaseSync(':memory:');
  let sqlite;
  try { sqlite = db.prepare("SELECT json_valid('{}') as v").get().v === 1; } finally { db.close(); }
  return stdio(ctx, async (call, client) => {
    ctx.count('listTools');
    const { tools } = await client.listTools({}, { timeout: 10000 });
    const inventoryChars = JSON.stringify(tools).length;
    const names = 'session capture mpv_log bench_cold_start sentinels package_audit state action mock_nas pixel_diff'.split(' ');
    const checks = { node: parseInt(process.versions.node) >= 22, pwsh: parseInt(pwsh) >= 7, sqlite,
      mcp: (await call('mock_nas', { action: 'status' })).running === false,
      inventory: tools.length === names.length && inventoryChars < 4500 &&
        tools.every((t, i) => t.name === 'vela_' + names[i]) };
    return { checks, pwsh, node: process.version, platform: process.platform, inventoryChars,
      toolCount: tools.length, status: Object.values(checks).every(Boolean) ? 'PASS' : 'FAIL' };
  });
}

export async function B02(ctx) {
  const { exe, media, output } = ctx;
  mkdirSync(output);
  const sha256 = createHash('sha256').update(readFileSync(exe)).digest('hex');
  return stdio(ctx, async call => {
    const report = { sha256 };
    const wait = async condition => {
      const end = performance.now() + 15000;
      do {
        const state = await call('state');
        if (state.error && !(await call('session', { action: 'status' })).running) throw Error('start_failed');
        if (!state.error && condition(state)) return state;
        await delay(150);
      } while (performance.now() < end);
      throw Error('state_timeout');
    };
    try {
      const start = await call('session', { action: 'start', exePath: exe, isolated: true, bridge: true });
      if (!start.running || start.exePath !== exe || dirname(start.isolatedRoot) !== output || !start.bridgeRequested) throw Error('start_failed');
      const home = await wait(s => s.initialized);
      const { place } = await import('./live.mjs');
      await place(start.pid);
      const open = await call('action', { action: 'open_media', path: media });
      if (open.error) throw Error('open_failed');
      const playing = s => s.playback?.status === 'playing' && s.mediaVisible && s.mpv?.vo === 'gpu-next';
      const x = await wait(playing);
      const y = await wait(s => playing(s) &&
        s.playback.positionMs >= x.playback.positionMs + 300);
      if (x.playback.generation !== y.playback.generation || y.playback.generation <= home.playback.generation) {
        throw Error('generation_changed');
      }
      const shot = await call('capture', { outputPath: join(output, 'player.png'), sampleStats: true });
      if (shot.error) report.code = 'capture_failed';
      else ctx.captured();
      Object.assign(report, { generation: y.playback.generation, visible: y.mediaVisible, vo: y.mpv.vo,
        positions: [x.playback.positionMs, y.playback.positionMs],
        capture: shot.stats?.nonBlackRatio > 0.1 && shot.stats?.maxLuma > 80 });
    } finally {
      const stop = await call('session', { action: 'stop' });
      report.stopped = (await call('session', { action: 'status' })).running === false && stop.running === false;
    }
    return { ...report, status: report.stopped && report.capture ? 'PASS' : 'FAIL' };
  });
}

export async function B03({ files, count }) {
  const { DatabaseSync } = await import('node:sqlite');
  return files.map(file => {
    const db = new DatabaseSync(pathToFileURL(file).href + '?mode=ro&immutable=1', { readOnly: true });
    const scalar = sql => { count('query'); return Object.values(db.prepare(sql).get())[0]; };
    const n = sql => scalar('SELECT count(*) FROM ' + sql);
    try {
      db.exec('PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY; BEGIN');
      const version = scalar('PRAGMA user_version');
      const tables = ['library_series', 'library_episodes', 'source_items', 'media_source_endpoints'];
      const totals = Object.fromEntries(tables.map(t => [t, n(t)]));
      const errors = {
        integrity: Number(scalar('PRAGMA quick_check(1)') !== 'ok'),
        brokenForeignKeys: n('pragma_foreign_key_check'),
        invalidMetadata: n(`library_series WHERE CASE WHEN json_valid(external_ids) THEN
          json_type(external_ids)<>'object' OR EXISTS(SELECT * FROM json_each(external_ids) WHERE type<>'text') ELSE 1 END`),
        invalidLocalEndpoints: n("media_source_endpoints WHERE kind='localFile' AND lower(substr(base_uri,1,6)) <> 'file:/'"),
        orphanEpisodes: n('library_episodes WHERE series_id NOT IN(SELECT canonical_id FROM library_series)'),
        orphanSources: n('source_items WHERE endpoint_id NOT IN(SELECT endpoint_id FROM media_source_endpoints)'),
      };
      const review = {
        missingCovers: n("library_series WHERE cover_uri IS NULL OR trim(cover_uri)=''"),
        duplicateBangumiGroups: n(`(SELECT trim(json_extract(external_ids,'$.bangumi')) AS id
          FROM library_series WHERE json_valid(external_ids) GROUP BY id HAVING id<>'' AND count(*)>1)`),
        unboundSources: n('source_items WHERE episode_key IS NULL OR series_id IS NULL'),
        unresolvedBindings: n(`source_items s WHERE s.series_id IS NOT NULL AND s.episode_key IS NOT NULL AND
          NOT EXISTS(SELECT * FROM library_episodes e WHERE s.series_id=e.series_id AND e.episode_key=s.episode_key)`),
        episodesWithoutDirectSource: n(`library_episodes e LEFT JOIN source_items s USING(series_id,episode_key)
          WHERE s.endpoint_id IS NULL`),
        emptyCatalog: Number(!totals.library_series),
      };
      const status = Object.values(errors).some(Boolean) ? 'FAIL' : Object.values(review).some(Boolean) ? 'REVIEW' : 'PASS';
      return { version, totals, errors, review, status };
    } finally { db.close(); }
  });
}

export function B04(ctx) {
  return stdio(ctx, async call => {
    const mock = (action, args) => call('mock_nas', { action, ...args });
    const steps = [];
    let stopped;
    try {
      const { credentials, webdavUrl } = await mock('start');
      const auth = Buffer.from(credentials.username + ':' + credentials.password).toString('base64');
      for (const { fault, expect } of ctx.nas.steps) {
        if ((await mock('set_fault', { fault, scope: 'webdav' })).fault !== fault) throw Error('set_fault');
        ctx.count('propfind');
        const r = await fetch(webdavUrl + '/', { method: 'PROPFIND', redirect: 'error',
          signal: AbortSignal.timeout(3000), headers: { Authorization: 'Basic ' + auth, Depth: '1' } });
        const body = await r.text();
        const ok = r.status === expect && (expect !== 207 || /multistatus/i.test(body));
        steps.push({ fault, expected: expect, actual: r.status, ok });
        if (!ok) break;
      }
    } finally {
      stopped = (await mock('stop')).running === false && (await mock('status')).running === false;
    }
    return { status: stopped && steps.every(s => s.ok) ? 'PASS' : 'FAIL', steps, stopped };
  });
}

export function B05({ frames, count }) {
  const anomalies = [], timeline = [], coverage = {};
  let prev;
  for (const { atMs, state } of frames) {
    count('frame');
    const values = {};
    for (const [group, obj] of Object.entries(state)) {
      for (const [key, value] of Object.entries(obj)) values[group + '.' + key] = value;
    }
    timeline.push({ atMs, values });
    const mark = k => { coverage[k] = (coverage[k] || 0) + 1; };
    const hit = code => anomalies.push({ code, atMs });
    if (state.playback?.status) mark('playback.status');
    if (state.playback?.status === 'error') hit('playback_error');
    for (const key of ['quality.filterFailed', 'danmaku.sidecarError', 'library.failed']) {
      if (key in values) mark(key);
      if (values[key]) hit(key);
    }
    if (state.playback?.generation != null && state.playback.generation === prev?.playback?.generation) {
      for (const key of ['frameDropCount', 'decoderFrameDropCount']) {
        const delta = state.mpv?.[key] - prev.mpv?.[key];
        if (Number.isFinite(delta)) mark('mpv.' + key);
        if (delta > 0) anomalies.push({ code: 'mpv.' + key, atMs, delta });
      }
    }
    prev = state;
  }
  return { timeline, coverage, anomalies, status: anomalies.length ? 'FAIL' : 'PASS' };
}

export async function B06({ left, right, baseline, count }) {
  const { pixelDiff } = await import(pathToFileURL(join(baseline, 'checks.mjs')));
  const items = [];
  for (const name of [...new Set([...readdirSync(left), ...readdirSync(right)])].sort()) {
    count('pixelDiff');
    const diff = await pixelDiff({ baselinePath: join(left, name), candidatePath: join(right, name) });
    items.push({ name, ...diff, status: diff.changedPixelCount ? 'FAIL' : 'PASS' });
  }
  const failed = items.filter(i => i.status === 'FAIL').length;
  return { status: failed ? 'FAIL' : 'PASS', total: items.length, items, failed };
}

export function B07({ output, payload }) {
  const { command, environment, metrics, assertions } = payload;
  const status = ['FAIL', 'BLOCKED', 'REVIEW', 'NOT_RUN', 'PASS'].find(v => assertions.some(a => a.status === v));
  mkdirSync(output);
  const manifest = { command, status, toolVersion: environment.toolVersion, created: new Date().toISOString(),
    files: ['environment.json', 'metrics.json', 'assertions.json', 'report.md'] };
  for (const [name, obj] of Object.entries({ manifest, environment, metrics, assertions })) {
    writeFileSync(join(output, name + '.json'), JSON.stringify(obj, null, 2) + '\n', { flag: 'wx' });
  }
  writeFileSync(join(output, 'report.md'), ['# ' + command + ' ' + status,
    'Git ' + environment.head + ' dirty ' + environment.dirty,
    ...assertions.map(a => '- ' + a.id + ' ' + a.status + ' ' + (a.code ?? ''))].join('\n') + '\n', { flag: 'wx' });
  return { status };
}
