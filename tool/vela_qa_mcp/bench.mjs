import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { appendFileSync, existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from 'node:fs';
import { arch, cpus, release } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { isDeepStrictEqual as same, parseArgs } from 'node:util';
import { decodePng } from './checks.mjs';
import { png } from './fixtures.mjs';
import { metadata } from './lab_fixtures.mjs';
import { score, summarize, pairedB02 } from './bench_score.mjs';

const root = import.meta.dirname;
const { values: options } = parseArgs({ options: Object.fromEntries(
  ['retired', 'expected', 'screens', 'frames', 'media', 'exe-sha', 'aot-sha', 'tasks', 'rounds'].map(name => [name, { type: 'string' }])) });
const tasks = (options.tasks || 'B01,B02,B03,B04,B05,B06,B07').split(',');
const rounds = Number(options.rounds || 5);
if (tasks.some(t => !/^B0[1-7]$/.test(t)) || tasks.length !== new Set(tasks).size ||
    ![1, 3, 5].includes(rounds)) throw Error('invalid_plan');
const git = (...args) => execFileSync('git', ['--no-optional-locks', ...args], { cwd: root, windowsHide: true });
const read = file => JSON.parse(readFileSync(file, 'utf8').replace(/^\uFEFF/, ''));
const write = (file, value) => writeFileSync(file, JSON.stringify(value, null, 2) + '\n', { flag: 'wx' });
const hash = file => createHash('sha256').update(readFileSync(file)).digest('hex');
const ms = value => +value.toFixed(3);
const dir = join(root, 'runs', 'bench-' + new Date().toISOString().replace(/\D/g, ''));
const input = join(dir, 'input');
const file = name => join(input, name);
const head = git('rev-parse', 'HEAD').toString().trim();
const dirty = !!git('status', '--porcelain').length;
mkdirSync(join(root, 'runs'), { recursive: true });
mkdirSync(dir);
mkdirSync(input);
const baseline = join(dir, 'baseline', 'tool', 'vela_qa_mcp');
mkdirSync(baseline, { recursive: true });
const original = '7d43dec5b7a5ae33a29a723e2cfdaac5fcf964cb';
for (const f of ['arch_guard.mjs', 'checks.mjs', 'index.mjs', 'mock_nas.mjs', 'session.mjs', 'window.ps1']) {
  writeFileSync(join(baseline, f), git('show', original + ':tool/vela_qa_mcp/' + f), { flag: 'wx' });
}

function prepareTrace() {
  // Only trusted state primitives needed for detection enter the timed experiment.
  const frames = read(options.frames || join(root, 'frames.json')).map(({ atMs, state }) => {
    const safe = {};
    for (const [name, keys] of Object.entries({ playback: ['generation', 'positionMs', 'status'],
      mpv: ['frameDropCount', 'decoderFrameDropCount'], library: ['failed'],
      quality: ['filterFailed'], danmaku: ['sidecarError'] })) {
      for (const key of keys) {
        const x = state[name]?.[key];
        if (typeof x === 'boolean' || Number.isSafeInteger(x) ||
          (key === 'status' && ['uninitialized', 'idle', 'opening', 'playing', 'paused',
            'buffering', 'completed', 'error'].includes(x))) (safe[name] ??= {})[key] = x;
      }
    }
    if (!Number.isSafeInteger(atMs) || atMs < 0) throw Error('invalid_frame_time');
    return { atMs, state: safe };
  }).filter(f => Object.keys(f.state).length);
  if (!frames.length) throw Error('no_input_frames');
  const start = frames.at(-1).atMs + 100;
  const generation = Math.max(...frames.map(f => f.state.playback?.generation ?? 0)) + 1;
  for (let i = 0; i < 3; i++) {
    const fault = i === 1;
    frames.push({ atMs: start + i * 100, state: {
      playback: { generation: generation + Number(i === 2), status: fault ? 'error' : 'playing' },
      mpv: { frameDropCount: [0, 3, 20][i], decoderFrameDropCount: [0, 2, 30][i] },
      quality: { filterFailed: fault }, danmaku: { sidecarError: fault }, library: { failed: fault },
    } });
  }
  write(file('frames.json'), frames);
  return { start, samples: frames.length, prefix: options.frames ? 'supplied' : 'synthetic', injectedTail: 3 };
}

function prepareImages() {
  for (const name of ['left', 'right']) mkdirSync(file(name));
  const synthetic = Array.from({ length: 180 }, (_, y) => Array.from({ length: 320 },
    (_, x) => [x % 256, y, (x + y) % 256]));
  for (let i = 0; i < 6; i++) {
    let pixels = synthetic;
    if (options.screens) {
      if (!/^bench-[0-9]{17}$/.test(options.screens)) throw Error('invalid_screen_run');
      const key = 'B02-' + (1 + Math.floor(i / 2)) + '-' + (i % 2 ? 'B' : 'A');
      const path = join(root, 'runs', options.screens, key, 'player.png');
      if (realpathSync(path) !== path) throw Error('unexpected_screen_path');
      const { width, height, rgb } = decodePng(readFileSync(path));
      if (width < 320 || height < 180) throw Error('source_too_small');
      // Sample six spatial regions. A synthetic test pattern can be identical across runs.
      const left = Math.floor((width - 320) * (1 + 2 * (i % 3)) / 6);
      const top = Math.floor((height - 180) * (i < 3 ? 1 : 3) / 4);
      pixels = Array.from({ length: 180 }, (_, y) => Array.from({ length: 320 }, (_, x) => {
        const j = 3 * ((y + top) * width + x + left);
        return [rgb[j], rgb[j + 1], rgb[j + 2]];
      }));
      (truth.screens ??= []).push({ key, left, top, width, height, sha256: hash(path) });
    } else pixels[1][1][0] = i;
    writeFileSync(file('left/' + i + '.png'), png(pixels));
    pixels[1][1][0] += (i % 2) * (pixels[1][1][0] === 255 ? -1 : 1);
    writeFileSync(file('right/' + i + '.png'), png(pixels));
  }
}

const truth = { db: await metadata(input), ...prepareTrace(), payload: {
  command: 'accept', environment: { head, dirty, toolVersion: 'bench-v1' },
  metrics: { calls: 12, ms: 100 },
  assertions: ['PASS','FAIL','REVIEW','BLOCKED','NOT_RUN'].map((status, i) =>
    ({ id: 'R0' + (i + 1), status, code: 'synthetic' })),
} };
write(file('payload.json'), truth.payload);
write(file('nas.json'), read(join(root, 'nas.json')));
prepareImages();
const exe = join(root, 'runs/q/apps/vela_desktop/build/windows/x64/runner/Release/vela_desktop.exe');
const aot = join(dirname(exe), 'data/app.so');
const media = join(root, 'runs/lab-media/one.mp4');
if (options.media) {
  const receipt = read(join(root, 'runs/eval/build.json'));
  if (receipt.define !== 'VELA_TEST_BRIDGE=true' ||
      receipt.target.sha256.toLowerCase() !== options['exe-sha']?.toLowerCase() ||
      receipt.target.aot.toLowerCase() !== options['aot-sha']?.toLowerCase()) throw Error('unverified_build');
  if (resolve(options.media) !== media || realpathSync(media) !== media || realpathSync(exe) !== exe ||
    realpathSync(aot) !== aot) throw Error('unexpected_qa_target');
  truth.runId = basename(dir);
  truth.exe = options['exe-sha']?.toLowerCase();
  truth.aot = options['aot-sha']?.toLowerCase();
  truth.media = hash(media);
}
function ready() {
  if (!options.media) return 'no_qa_opt_in';
  if (hash(exe) !== truth.exe || hash(aot) !== truth.aot || hash(media) !== truth.media) return 'hash_changed';
  const count = execFileSync('pwsh', ['-NoProfile', '-NonInteractive', '-Command',
    '([array]@(Get-Process -Name vela_desktop -ErrorAction SilentlyContinue)).Count'],
    { encoding: 'utf8', windowsHide: true, timeout: 5000 });
  return count.trim() === '0' ? null : 'instance_busy';
}
if (options.retired || options.expected) {
  if (tasks.join(',') !== 'B03' || !options.retired || !options.expected) throw Error('require_B03_and_prior_crosscheck');
  const ref = read(options.expected);
  const { crosscheck } = await import('./snapshot.mjs');
  const result = await crosscheck(options.retired, undefined, (sealed, digest) => {
    if (!ref.agree || !ref.unchanged || ref.sha256 !== digest || ref.audit.version !== 3)
      throw Error('reference_mismatch');
    truth.db['large.db'] = ref.audit;
    truth.retired = digest;
    benchmark(sealed);
  });
  if (!result.agree || !result.unchanged) throw Error('snapshot_changed');
} else benchmark();

function benchmark(sealed) {
const fingerprints = () => Object.fromEntries(['large.db', 'cases.db', 'frames.json', 'nas.json', 'payload.json',
  ...['left', 'right'].flatMap(d => Array.from({ length: 6 }, (_, i) => d + '/' + i + '.png'))]
  .map(f => [f, hash(f === 'large.db' && sealed ? sealed : file(f))]));
const inputs = fingerprints();
const source = ['fixtures.mjs','lab_fixtures.mjs','../../apps/vela_desktop/lib/src/storage/vela_sqlite_schema.dart',
  'arch_guard.mjs', 'metrics.mjs', 'window.ps1', 'place.ps1', 'bench.mjs', 'bench_a.mjs', 'bench_score.mjs', 'bench_worker.mjs', 'scenario.mjs',
  'index.mjs', 'mock_nas.mjs', 'checks.mjs', 'audit.mjs', 'trace.mjs', 'evidence.mjs', 'live.mjs', 'session.mjs', 'snapshot.mjs', 'watch.ps1'];
const sources = () => Object.fromEntries(source.filter(f => existsSync(join(root, f))).map(f => [f, hash(join(root, f))]));
const candidate = sources();
write(join(dir, 'manifest.json'), { head, dirty, original, candidate, inputs, truth, rounds, tasks,
  os: release(), arch: arch(), cpu: cpus()[0]?.model, node: process.version,
  mode: 'cold Node workers, shared OS caches, alternating scripted workflow', timedSetup: false });

const rows = [];
const fields = ['utc','task','round','order','arm','status','ms','initMs','jobMs','calls','steps','manual',
  'retry','tempScripts','tempLOC','agentTurns','tokens','coverage','tp','fp','fn','evidence','summary','reason'];
if(tasks.includes('B02'))fields.push('binding');
const ledger = join(dir, 'ledger.csv');
writeFileSync(ledger, fields.join(',') + '\n', { flag: 'wx' });
let halted;
function sample(task, round, order, arm) {
  const key = task + '-' + round + '-' + arm;
  const row = { task, round, order, arm, status: 'FAIL', evidence: key + '.json' };
  const path = join(dir, row.evidence);
  if (task === 'B02') {
    halted ||= ready();
    if (halted) {
      write(path, { status: 'BLOCKED', reason: halted });
      return { ...row, status: 'BLOCKED', reason: halted };
    }
  }
  const env = { ...process.env, TMP: dir, TEMP: dir };
  delete env.VELA_BENCH_SEALED;
  if (sealed) env.VELA_BENCH_SEALED = sealed;
  if (task === 'B02') Object.assign(env, { BENCH_EXE: exe, BENCH_MEDIA: media });
  const start = performance.now();
  const worker = spawnSync(process.execPath, ['bench_worker.mjs', dir, task, arm, key],
    { cwd: root, encoding: 'utf8', env, windowsHide: true, timeout: task === 'B02' ? 150000 : 45000 });
  row.ms = ms(performance.now() - start);
  Object.assign(row, { manual: 0, retry: 0, tempScripts: 0, tempLOC: 0 });
  if (task === 'B02') halted = ready();
  if (!existsSync(path)) write(path, { error: worker.error?.code ?? 'worker_failed', exit: worker.status });
  const result = read(path);
  if (worker.status !== 0 || result.error || !result.report || halted && task === 'B02') {
    row.reason = result.error ?? halted ?? 'invalid_output';
    if (task === 'B02') halted ||= 'previous_live_failure';
    return row;
  }
  const { counts, report } = result;
  row.initMs = ms(result.entered);
  row.jobMs = ms(result.end - result.begin);
  row.calls = 1 + Number(task === 'B01' || task === 'B02') + Object.entries(counts)
    .reduce((n, [k, v]) => n + (/^(vela_|initialize|listTools|propfind)/.test(k) ? v : 0), 0);
  row.steps = Object.values(counts).reduce((a, b) => a + b, 0) +
    ({ B01: 2, B02: 1, B07: 5 }[task] ?? 0);
  row.summary = Array.isArray(report) ? report.map(r => r.status).join('+') : report.status;
  try {
    const verdict = score(task, report, truth, join(dir, key));
    if(task==='B02')row.binding=verdict.binding;
    Object.assign(row, { status: verdict.status, tp: verdict.tp, fp: verdict.fp, fn: verdict.fn,
      coverage: Object.values(verdict.checks).filter(Boolean).length + '/' + Object.keys(verdict.checks).length });
    write(join(dir, key + '.checks.json'), verdict);
    if (row.status !== 'PASS') row.reason = report.code ?? 'assertion_failed';
  } catch { row.reason = 'incomplete_evidence'; }
  if (task === 'B02' && row.status !== 'PASS') halted ||= 'previous_live_failure';
  return row;
}

for (const [index, task] of tasks.entries()) {
  for (let round = 1; round <= rounds; round++) {
    const order = (index + round) % 2 ? 'AB' : 'BA';
    for (const arm of order) {
      const row = sample(task, round, order, arm);
      row.utc = new Date().toISOString();
      appendFileSync(ledger, fields.map(k => row[k] ?? 'N/A').join(',') + '\n', { flush: true });
      rows.push(row);
    }
  }
}
const stable = same(inputs, fingerprints()) && same(candidate, sources());
const summary = summarize(rows);
for (const item of summary) {
  const samples=rows.filter(r=>r.task===item.task);
  if(item.task==='B02') {
    item.pairedEvidence=pairedB02(dir,samples,truth,rounds);
  } else {
    if(!item.comparable) continue;
    const reports=samples.map(r=>read(join(dir,r.evidence)).report);
    item.pairedEvidence=reports.every(r=>same(r,reports[0]));
  }
  if (!item.pairedEvidence || !stable) {
    item.comparable = false;
    item.timeSavedPct = item.callsSavedPct = null;
  }
}
const status = !stable || rows.some(r => r.status === 'FAIL') ? 'FAIL'
  : rows.some(r => r.status === 'BLOCKED') ? 'BLOCKED' : summary.every(s => s.comparable) ? 'PASS' : 'REVIEW';
write(join(dir, 'summary.json'), { status, stable, summary });
writeFileSync(join(dir, 'report.md'), [
  '# Scripted A/B benchmark', '', 'Status ' + status + '. Cold processes with shared OS caches. Token usage and Agent turns unavailable.',
  '', '|Task|A median ms|B median ms|Time saved %|Calls saved %|PASS A/B|',
  '|---|---:|---:|---:|---:|---:|',
  ...summary.map(r => '|' + [r.task, r.A.ms?.median, r.B.ms?.median, r.timeSavedPct, r.callsSavedPct,
    r.A.pass + '/' + r.B.pass].map(x => x ?? 'N/A').join('|') + '|'),
  '', 'See ledger.csv for raw timings and summary.json for bounds. FAIL in a report can be the expected detection.',
].join('\n') + '\n');
console.log(JSON.stringify({ status, stable, run: dir.slice(root.length + 1), rows: rows.length }));
process.exitCode = { PASS: 0, FAIL: 1, REVIEW: 2, BLOCKED: 3 }[status];
}
