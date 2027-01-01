// Cold worker, one procedure per invocation. This is not an independent CLI.
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
const entered = performance.now();
const [dir, task, arm, key] = process.argv.slice(2);
if (task === 'B02' && (process.env.BENCH_EXE !== join(import.meta.dirname,
    'runs/q/apps/vela_desktop/build/windows/x64/runner/Release/vela_desktop.exe') ||
    process.env.BENCH_MEDIA !== join(import.meta.dirname, 'runs/lab-media/one.mp4'))) {
  throw Error('unexpected_qa_target');
}
const read = name => JSON.parse(readFileSync(join(dir, 'input', name + '.json'), 'utf8'));
const output = join(dir, key);
const baseline = join(dir, 'baseline', 'tool', 'vela_qa_mcp');
const counts = {};
const count = name => { counts[name] = (counts[name] ?? 0) + 1; };
const ctx = { baseline, count, output };
const B = {
  B01: async () => (await import('./scenario.mjs')).doctor(count),
  B02: async () => (await import('./live.mjs')).smoke(ctx.exe, ctx.media, output, count, ctx.captured),
  B03: async () => {
    const { library } = await import('./audit.mjs');
    const reports = [];
    for (const f of ctx.files) reports.push(await library(f, count));
    return reports;
  },
  B04: async () => (await import('./scenario.mjs')).scenario(ctx.nas, undefined, count),
  B05: async () => (await import('./trace.mjs')).trace(ctx.frames, count),
  B06: async () => (await import('./audit.mjs')).visual(ctx.left, ctx.right, count),
  B07: async () => (await import('./evidence.mjs')).archive(output, ctx.payload),
};
const result = { counts, entered };
try {
  const file = name => join(dir, 'input', name);
  switch (task) {
    case 'B02': {
      const {sha}=await import('./evidence.mjs');
      Object.assign(ctx,{exe:process.env.BENCH_EXE,media:process.env.BENCH_MEDIA,
        captured:()=>{ctx.pictureHash=sha(join(output,'player.png'));}});
      break;
    }
    case 'B03':
      ctx.files = [process.env.VELA_BENCH_SEALED || file('large.db'), file('cases.db')];
      break;
    case 'B04': ctx.nas = read('nas'); break;
    case 'B05': ctx.frames = read('frames'); break;
    case 'B06': ctx.left = file('left'); ctx.right = file('right'); break;
    case 'B07': ctx.payload = read('payload'); break;
  }
  result.begin = performance.now();
  const run = arm === 'A' ? (await import('./bench_a.mjs'))[task] : B[task];
  const report = await run(ctx);
  // Keep the same evidence contract in each arm. Never persist executable paths.
  if (task === 'B02') {
    const { status, code, sha256, generation, positions, visible, vo, capture, stopped } = report;
    result.report = { status, code, sha256, generation, positions, visible, vo, capture, stopped };
  } else if (task === 'B07') result.report = { status: report.status };
  else result.report = report;
  result.end = performance.now();
} catch (e) {
  result.error = e.code ?? (['start_failed', 'state_timeout', 'generation_changed', 'open_failed', 'set_fault'].includes(e.message)
    ? e.message : 'task_exception');
}
writeFileSync(join(dir, key + '.json'), JSON.stringify(result) + '\n', { flag: 'wx' });

if(task==='B02' && result.report?.capture===true) {
  const {sealB02}=await import('./bench_score.mjs');
  sealB02(output,arm,ctx.pictureHash);
}
