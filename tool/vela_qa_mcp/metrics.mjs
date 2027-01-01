import { appendFileSync, closeSync, lstatSync, openSync, readdirSync, readFileSync, unlinkSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { join } from 'node:path';

export class DevError extends Error {}
export function requireThat(ok, code) {
  if (!ok) throw new DevError(code);
}

export const commands = ['doctor', 'scenario', 'library', 'visual', 'trace'];

function readRows(file) {
  const raw = readFileSync(file, 'utf8');
  requireThat(raw.endsWith('\n'), 'invalid_ledger');
  const rows = raw.slice(0, -1).split('\n').map(line => JSON.parse(line));
  for (const r of rows) {
    requireThat((r?.version === 1 || r?.version === 2) &&
      (r.version!==2 || !['library','visual'].includes(r.command) ||
        (r.status==='FAIL' && !r.input) || (typeof r.input==='string' && /^[a-f0-9]{64}$/.test(r.input))) &&
      commands.includes(r.command) &&
      ['PASS', 'FAIL', 'REVIEW'].includes(r.status) &&
      Number.isFinite(r.ms) && r.ms >= 0 && Number.isSafeInteger(r.calls) && r.calls >= 0 &&
      typeof r.workload === 'string' && /^[a-f0-9]{64}$/.test(r.workload) &&
      r.counts && typeof r.counts === 'object' && !Array.isArray(r.counts) &&
      Object.values(r.counts).every(n => Number.isSafeInteger(n) && n >= 0) &&
      Object.values(r.counts).reduce((a, b) => a + b, 0) === r.calls, 'invalid_ledger');
  }
  return rows;
}

export function append(file, row) {
  requireThat(file.endsWith('.jsonl'), 'expected_jsonl');
  // Serialize validation + creation + append. Never steal an existing writer's lock.
  const lock=file+'.lock', end=performance.now()+5000;
  let fd;
  while(fd===undefined) {
    try { fd=openSync(lock,'wx'); }
    catch(e) {
      if(e.code!=='EEXIST') throw e;
      requireThat(performance.now()<end,'ledger_busy');
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,15);
    }
  }
  try {
    const stat = lstatSync(file, { throwIfNoEntry: false });
    if (stat) {
      requireThat(stat.isFile() && stat.nlink === 1, 'invalid_ledger');
      if (stat.size) readRows(file);
    }
    appendFileSync(file, JSON.stringify(row) + '\n', { flag: stat ? 'a' : 'wx' });
  } finally { closeSync(fd); unlinkSync(lock); }
}

// Hash ordered, named PNG contents without persisting any filenames or paths.
export function fingerprint(command,args) {
  const hash=file=>{
    requireThat(lstatSync(file).isFile(),'not_file');
    return createHash('sha256').update(readFileSync(file)).digest('hex');
  };
  if(command==='library') return hash(args[0]);
  const inputs=args.map(dir=>{
    requireThat(lstatSync(dir).isDirectory(),'invalid_directory');
    return readdirSync(dir).filter(n=>/\.png$/i.test(n)).sort().map(n=>[n,hash(join(dir,n))]);
  });
  return createHash('sha256').update(JSON.stringify(inputs)).digest('hex');
}

function summarize(rows) {
  const passed = rows.filter(r => r.status === 'PASS');
  const median = key => {
    if (!passed.length) return null;
    const sorted = passed.map(r => r[key]).sort((a, b) => a - b);
    const mid = Math.floor(sorted.length / 2);
    return sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
  };
  return {
    runs: rows.length, passed: passed.length,
    failed: rows.filter(r => r.status === 'FAIL').length,
    review: rows.filter(r => r.status === 'REVIEW').length,
    medianMs: median('ms'), medianCalls: median('calls'),
  };
}

export function compare(baseline, current) {
  const a = readRows(baseline), b = readRows(current);
  const key = r => r.command + '/' + r.workload + (r.version===2 && r.input?'/'+r.input:'');
  const groups = [...new Set([...a, ...b].map(key))].sort().map(id => {
    const before = summarize(a.filter(r => key(r) === id));
    const after = summarize(b.filter(r => key(r) === id));
    const unbound=[...a,...b].some(r=>key(r)===id && ['library','visual'].includes(r.command) &&
      (r.version!==2 || !r.input));
    const comparable = !unbound && before.passed>0 && after.passed>0 &&
      before.runs===before.passed && after.runs===after.passed;
    return { id, before, after, comparable, ...(unbound?{code:'input_unverified'}:{}),
      deltaMs: comparable ? Number((after.medianMs - before.medianMs).toFixed(3)) : null,
      deltaCalls: comparable ? after.medianCalls - before.medianCalls : null };
  });
  return { timing:'internal_ms',calls:'instrumented_steps',status: groups.some(g => g.after.failed) ? 'FAIL'
    : groups.some(g => !g.comparable || g.after.review || g.before.review || g.before.failed)
      ? 'REVIEW' : 'PASS', groups };
}
