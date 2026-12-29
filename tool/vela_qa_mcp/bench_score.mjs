import { createHash } from 'node:crypto';
import {sha,save,testPicture} from './evidence.mjs';
import { readFileSync } from 'node:fs';
import { basename,dirname,join } from 'node:path';
import { isDeepStrictEqual as same } from 'node:util';

const digest=bytes=>createHash('sha256').update(bytes).digest('hex');
const hex=value=>typeof value==='string' && /^[a-f0-9]{64}$/.test(value);
const readJson=path=>JSON.parse(readFileSync(path,'utf8'));

// The parent creates the run manifest before either arm starts. Take sample
// identity from the expected directory, never from the candidate receipt.
function identity(output, truth) {
  const parent=dirname(output), runId=basename(parent);
  const manifest=readJson(join(parent,'manifest.json'));
  const key=/^B02-([1-9]\d*)-([AB])$/.exec(basename(output));
  if(!key || !/^bench-\d{17}$/.test(runId) || manifest.truth.runId!==runId ||
      !manifest.tasks.includes('B02') || !Number.isSafeInteger(manifest.rounds) ||
      Number(key[1])>manifest.rounds) throw Error('invalid_b02_identity');
  const {exe,aot,media}=manifest.truth;
  if(![exe,aot,media].every(hex) || (truth && ['runId','exe','aot','media'].some(k=>truth[k]!==manifest.truth[k])))
    throw Error('invalid_b02_inputs');
  return {version:1,runId,round:Number(key[1]),arm:key[2],exe,aot,media};
}

// Both workers hash the screenshot at capture, before stop. Bind those bytes
// to the final worker output (including timing and counts) exactly once.
export function sealB02(output,arm,pictureHash) {
  const id=identity(output);
  if(arm!==id.arm || !hex(pictureHash) || sha(join(output,'player.png'))!==pictureHash)
    throw Error('b02_capture_changed');
  save(join(output,'capture.json'),{...id,pictureHash,reportHash:sha(output+'.json')});
}

function verifyB02(output,report,truth,picture) {
  try {
    const sample=readFileSync(output+'.json');
    const receipt=readFileSync(join(output,'capture.json'));
    const expected={...identity(output,truth),pictureHash:digest(picture),reportHash:digest(sample)};
    return same(JSON.parse(sample).report,report) && same(JSON.parse(receipt),expected) ? digest(receipt) : null;
  } catch { return null; }
}

// A/B positions may differ and two correct captures may be byte-identical.
// Re-read the complete pairs and check each seal against the first scoring pass.
export function pairedB02(dir,rows,truth,rounds) {
  if(!Number.isSafeInteger(rounds) || rounds<1 || rows.length!==2*rounds) return false;
  try {
    if(readJson(join(dir,'manifest.json')).rounds!==rounds) return false;
    for(let round=1;round<=rounds;round++) for(const arm of ['A','B']) {
      const key='B02-'+round+'-'+arm, output=join(dir,key);
      const row=rows.find(r=>r.round===round && r.arm===arm);
      if(row?.task!=='B02' || row.status!=='PASS' || row.evidence!==key+'.json') return false;
      const result=score('B02',readJson(output+'.json').report,truth,output);
      if(result.status!=='PASS' || !result.binding || result.binding!==row.binding) return false;
    }
    return true;
  } catch { return false; }
}

export function score(task, report, truth, output) {
  const checks = {}, anomalies = {};
  let binding;
  const check = (key, condition) => { checks[key] = condition === true; };
  const detect = (key, expected, actual) => {
    check(key, actual === expected);
    if (Number.isFinite(actual) && actual >= 0) anomalies[key] = { expected, actual };
  };
  switch (task) {
    case 'B01':
      check('status', report.status === 'PASS');
      check('inventoryExact', report.toolCount === 10 && report.inventoryChars === 4065);
      check('dependencies', report.node === process.version && parseInt(report.pwsh) >= 7);
      for (const key of ['node', 'pwsh', 'sqlite', 'inventory', 'mcp']) check(key, report.checks[key]);
      break;
    case 'B02': {
      check('status', report.status === 'PASS');
      check('sha256', report.sha256 === truth.exe);
      check('generation', Number.isSafeInteger(report.generation) && report.generation > 0);
      check('playback', report.vo === 'gpu-next' && report.visible === true);
      check('advance', Array.isArray(report.positions) && report.positions.length===2 &&
        report.positions.every(n=>Number.isSafeInteger(n) && n>=0) && report.positions[1]>=report.positions[0]+300);
      try {
        const picture=readFileSync(join(output,'player.png'));
        binding=verifyB02(output,report,truth,picture);
        check('capture',report.capture===true && picture.subarray(0,8).toString('hex')==='89504e470d0a1a0a' &&
          testPicture(picture));
      } catch { check('capture',false); }
      check('binding',!!binding);
      check('stop', report.stopped);
      break;
    }
    case 'B03':
      for (const [i, name] of ['large.db', 'cases.db'].entries()) {
        const ref = truth.db[name], actual = report[i];
        check(name + '.status', actual.version === 3 && actual.status === ref.status);
        check(name + '.totals', same(actual.totals, ref.totals));
        for (const key of ['integrity', 'brokenForeignKeys', 'invalidMetadata', 'invalidLocalEndpoints', 'orphanEpisodes', 'orphanSources']) {
          detect(name + '.' + key, ref.errors[key] ?? 0, actual.errors[key]);
        }
        for (const key of ['missingCovers', 'duplicateBangumiGroups', 'unboundSources',
          'unresolvedBindings', 'episodesWithoutDirectSource', 'emptyCatalog']) {
          detect(name + '.' + key, ref.review[key] ?? 0, actual.review[key]);
        }
      }
      break;
    case 'B04':
      check('cleanup', report.stopped);
      check('status', report.status === 'PASS' && report.steps.length === 4);
      for (const [i, http] of [207, 401, 500, 207].entries()) {
        const step = report.steps[i];
        check('http' + i, step?.ok && step.actual === http);
        detect('fault' + i, Number(http !== 207), Number(http === 207 ? step?.actual !== 207 : step?.actual === http));
      }
      break;
    case 'B05': {
      check('status', report.status === 'FAIL');
      check('sampleCount', report.timeline.length === truth.samples);
      check('coverage', report.coverage['mpv.frameDropCount'] >= 1 && report.coverage['playback.status'] >= 1);
      // Only the injected tail has independent ground truth. Earlier observations are paired, not labelled.
      const hits = report.anomalies.filter(a => a.atMs >= truth.start);
      for (const code of ['playback_error', 'quality.filterFailed', 'danmaku.sidecarError', 'library.failed',
        'mpv.frameDropCount', 'mpv.decoderFrameDropCount']) {
        const delta = ({ 'mpv.frameDropCount': 3, 'mpv.decoderFrameDropCount': 2 })[code];
        detect(code, 1, hits.filter(h => h.code === code && h.atMs === truth.start + 100 && h.delta === delta).length);
      }
      detect('negativeControl', 0, hits.filter(h => h.atMs !== truth.start + 100).length);
      check('exactHits', hits.length === 6);
      break;
    }
    case 'B06':
      check('status', report.status === 'FAIL' && report.total === 6 && report.failed === 3);
      for (let i = 0; i < 6; i++) {
        const image = report.items.find(x => x.name === i + '.png');
        detect('changed' + i, i % 2, image?.changedPixelCount);
        check('diff' + i, image?.maxAbsDiff === i % 2 && image.totalPixels === 320 * 180 &&
          image.status === (i % 2 ? 'FAIL' : 'PASS') && Number.isFinite(image.baselineMeanLuma));
      }
      break;
    case 'B07': {
      const read = name => JSON.parse(readFileSync(join(output, name + '.json'), 'utf8'));
      const manifest = read('manifest'), text = readFileSync(join(output, 'report.md'), 'utf8');
      const p = truth.payload;
      check('status', report.status === 'FAIL' && manifest.status === 'FAIL');
      check('manifest', manifest.command === p.command && manifest.toolVersion === p.environment.toolVersion &&
        manifest.files?.length === 4 && Number.isFinite(Date.parse(manifest.created)) && text.includes(p.environment.head));
      for (const key of ['environment', 'metrics', 'assertions']) check(key, same(p[key], read(key)));
      for (const a of p.assertions) check(a.id, text.includes(a.id) && text.includes(a.status));
      detect('failure', 1, Number(text.includes('FAIL')));
      break;
    }
    default: throw Error('bad_task');
  }
  const values = Object.values(anomalies);
  const tp = values.filter(v => v.expected > 0 && v.actual > 0).length;
  const fp = values.filter(v => v.expected === 0 && v.actual > 0).length;
  const fn = values.filter(v => v.expected > 0 && !v.actual).length;
  return { checks, anomalies, tp, fp, fn, ...(binding?{binding}:{}), status: Object.values(checks).every(Boolean) ? 'PASS' : 'FAIL' };
}

export function summarize(rows) {
  const stats = list => {
    if (!list.length) return null;
    const a = [...list].sort((x, y) => x - y);
    const median = (a[Math.floor(a.length / 2)] + a[Math.floor((a.length - 1) / 2)]) / 2;
    return { total: +a.reduce((x, y) => x + y).toFixed(3), min: a[0], max: a.at(-1), median: +median.toFixed(3) };
  };
  const result = [];
  const percent = (a, b) => a ? +((1 - b / a) * 100).toFixed(2) : null;
  for (const task of [...new Set(rows.map(r => r.task))].sort()) {
    const group = rows.filter(r => r.task === task);
    const both = {};
    for (const arm of ['A', 'B']) {
      const runs = group.filter(r => r.arm === arm);
      const done = runs.filter(r => Number.isFinite(r.ms));
      both[arm] = { planned: runs.length, pass: runs.filter(r => r.status === 'PASS').length,
        failed: runs.filter(r => r.status === 'FAIL').length, blocked: runs.filter(r => r.status === 'BLOCKED').length,
        ms: stats(done.map(r => r.ms)), init: stats(done.map(r => r.initMs).filter(Number.isFinite)),
        calls: stats(done.map(r => r.calls).filter(Number.isFinite)),
        steps: stats(done.map(r => r.steps).filter(Number.isFinite)),
        job: stats(done.map(r => r.jobMs).filter(Number.isFinite)),
        ...Object.fromEntries(['tp', 'fp', 'fn'].map(k => [k, done.reduce((n, r) => n + (r[k] ?? 0), 0)])) };
    }
    const { A, B } = both;
    const complete = group.every(r => r.status === 'PASS') && A.pass === B.pass && A.pass >= 3;
    result.push({ task, ...both, comparable: complete,
      timeSavedPct: complete ? percent(A.ms.median, B.ms.median) : null,
      callsSavedPct: complete ? percent(A.calls.median, B.calls.median) : null });
  }
  return result;
}
