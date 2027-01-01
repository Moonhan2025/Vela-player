import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { snapshot } from './fixtures.mjs';
import { library } from './audit.mjs';
import { DevError, requireThat } from './metrics.mjs';

const expected = (series, episodes, items, endpoints, errors = {}, review = {}) => ({
  status: Object.keys(errors).length ? 'FAIL' : Object.keys(review).length ? 'REVIEW' : 'PASS',
  totals: { library_series: series, library_episodes: episodes, source_items: items,
    media_source_endpoints: endpoints },
  errors, review,
});
const truth = {
  'empty.db': expected(0, 0, 0, 0, {}, { emptyCatalog: 1 }),
  'large.db': expected(100, 1200, 1200, 1),
  'cases.db': expected(2, 6, 9, 1, { brokenForeignKeys: 1, orphanSources: 1 },
    { duplicateBangumiGroups: 1, unresolvedBindings: 1 }),
};

function populate(db, name) {
  db.exec('PRAGMA foreign_keys=OFF; BEGIN; DELETE FROM source_items; DELETE FROM library_episodes; DELETE FROM library_series');
  const series = db.prepare("INSERT INTO library_series VALUES (?,?,NULL,'mock',?,'2026-01-01T00:00:00Z','2026-01-01T00:00:00Z')");
  const episode = db.prepare(`INSERT INTO library_episodes(series_id,episode_key,title,position_ms,
    duration_ms,completed,updated_at,season_number) VALUES (?,?,?,0,30000,0,'2026-01-01T00:00:00Z',?)`);
  const item = db.prepare(`INSERT INTO source_items(endpoint_id,provider_item_id,kind,series_id,
    episode_key,locator) VALUES (?,?,'localFile',?,?,?)`);
  if (name === 'empty.db') {
    db.exec('DELETE FROM media_source_endpoints');
  } else if (name === 'large.db') {
    for (let s = 1; s <= 100; s++) {
      const id = 'show-' + s;
      series.run(id, id, JSON.stringify({ bangumi: String(1000 + s) }));
      for (let n = 1; n <= 12; n++) {
        const key = 'E' + n;
        episode.run(id, key, key, 1);
        item.run('p', id + key, id, key, id + '/' + key + '.mkv');
      }
    }
  } else {
    series.run('a', '秋の物語 🍁', '{"bangumi":"7"}');
    series.run('b', '重复作品', '{"bangumi":"7"}');
    for (const key of ['S01E01', 'S02E01', 'SP', 'OVA', 'NCOP', 'NCED']) {
      episode.run('a', key, key, key === 'S02E01' ? 2 : key === 'S01E01' ? 1 : 0);
      item.run('p', key, 'a', key, '[组甲] 秋の物語 🍁 ' + key + ' WEB.mkv');
    }
    item.run('p', 'v2', 'a', 'S01E01', '[组乙] ' + '番'.repeat(260) + ' S01E01 BD.mkv');
    item.run('p', 'unknown', 'a', 'S99E99', 'bad-reference.mkv');
    item.run('gone', 'orphan', 'a', 'SP', 'orphan.mkv');
  }
  db.exec('COMMIT');
}

export async function metadata(dir) {
  const { DatabaseSync } = await import('node:sqlite');
  for (const [name, target] of Object.entries(truth)) {
    const file = join(dir, name);
    writeFileSync(file, '', { flag: 'wx' });
    await snapshot(file);
    const db = new DatabaseSync(file);
    try { populate(db, name); } finally { db.close(); }
    const report = await library(file, () => {});
    requireThat(report.status === target.status, 'fixture_status');
    for (const section of ['totals', 'errors', 'review']) {
      for (const key of new Set([...Object.keys(report[section]), ...Object.keys(target[section])])) {
        requireThat(report[section][key] === (target[section][key] ?? 0), 'fixture_' + key);
      }
    }
  }
  return truth;
}

const run = promisify(execFile);
export const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');

async function mediaTool(program, args, cwd, encoding = 'utf8') {
  const cmd = process.env['VELA_' + program.toUpperCase()] || program;
  const env = { ...process.env };
  for (const key in env) if (/^(http_proxy|https_proxy|all_proxy|ffreport)$/i.test(key)) delete env[key];
  try {
    const { stdout } = await run(cmd, ['-hide_banner', '-loglevel', 'error', ...args],
      { cwd, env, windowsHide: true, timeout: 45000, encoding });
    return stdout;
  } catch (e) {
    throw new DevError(program + (e.code === 'ENOENT' ? '_missing' : e.killed ? '_timeout' : '_failed'));
  }
}

// Require the complete sequence and changing decoded pixels, not a successful open.
export async function decode(input, cwd, seconds) {
  const frames = await mediaTool('ffmpeg', ['-nostdin', '-xerror', '-threads', '1', '-i', input,
    '-map', '0:v:0', '-vsync', '0', '-f', 'framemd5', '-'], cwd);
  const hashes = frames.split(/\r?\n/).filter(row => /^0,/.test(row)).map(row => row.split(',').at(-1).trim());
  requireThat(hashes.length === seconds * 12 && new Set(hashes).size > 100, 'decode_incomplete');
  return { frames: hashes.length, hash: sha256(hashes.join(',')) };
}

export const names = ['one.mp4', 'two.mp4', 'three.mp4'];
async function videos(dir) {
  writeFileSync(join(dir, 'chapters.txt'), ';FFMETADATA1\n' +
    [0, 15000].map((start, i) => '[CHAPTER]\nTIMEBASE=1/1000\nSTART=' + start +
      '\nEND=' + (start + 15000) + '\ntitle=Lab ' + (i + 1) + '\n').join(''), { flag: 'wx' });
  const media = [];
  for (const [i, name] of names.entries()) {
    const offset = i * 2, seconds = 30 + offset;
    await mediaTool('ffmpeg', ['-nostdin', '-n', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=12:duration=30',
      '-f', 'lavfi', '-i', 'anullsrc=r=48000:cl=stereo', '-f', 'ffmetadata', '-i', 'chapters.txt',
      '-map', '0:v', '-map', '1:a', '-map_chapters', i === 0 ? '2' : '-1', '-t', String(seconds),
      '-vf', 'tpad=start_duration=' + offset + ':color=black',
      '-c:v', 'libx264', '-threads', '1', '-preset', 'veryfast', '-crf', '23', '-g', '24',
      '-sc_threshold', '0', '-c:a', 'aac', '-movflags', '+faststart', name], dir);
    const probe = JSON.parse(await mediaTool('ffprobe', ['-show_chapters', '-show_entries',
      'format=duration', '-of', 'json', name], dir));
    const chapters = probe.chapters.map(c => [Number(c.start_time), Number(c.end_time)]);
    requireThat(Math.abs(Number(probe.format.duration) - seconds) < 0.1 &&
      JSON.stringify(chapters) === (i ? '[]' : '[[0,15],[15,30]]'), 'unexpected_video_metadata');
    const raw = await mediaTool('ffmpeg', ['-nostdin', '-i', name, '-vf', 'scale=1:1,format=gray',
      '-f', 'rawvideo', '-'], dir, 'buffer');
    requireThat(raw.findIndex(v => v > 8) === offset * 12, 'bad_offset');
    media.push({ name, seconds, offset, chapters, ...await decode(name, dir, seconds) });
  }
  const copy = ['-nostdin', '-n', '-i', names[0], '-map', '0:v', '-c', 'copy'];
  await mediaTool('ffmpeg', [...copy, '-f', 'hls', '-hls_time', '2', '-hls_playlist_type', 'vod',
    '-hls_segment_filename', 'vod%02d.ts', 'vod.m3u8'], dir);
  await mediaTool('ffmpeg', [...copy, '-f', 'dash', '-seg_duration', '2', 'vod.mpd'], dir);
  return media;
}

export async function fixtures(dir) {
  mkdirSync(dir);
  const databases = await metadata(dir);
  const media = await videos(dir);
  const hashes = Object.fromEntries(readdirSync(dir).sort().map(n => [n, sha256(readFileSync(join(dir, n)))]));
  const result = { version: 1, databases, media, hashes, metadataOnly: {
    regular: 'large.db', seasons: ['S01E01', 'S02E01'], specials: ['SP', 'OVA', 'NCOP', 'NCED'],
    variants: ['S01E01', 'v2'], missingEpisode: 'S99E99', missingEndpoint: 'gone',
    duplicateBangumi: '7', unicodeLongName: 'v2',
  } };
  writeFileSync(join(dir, 'truth.json'), JSON.stringify(result, null, 2) + '\n', { flag: 'wx' });
  return { status: 'PASS', version: 1, databases, media, files: Object.keys(hashes).length };
}
