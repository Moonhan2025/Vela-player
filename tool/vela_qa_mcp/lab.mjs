import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { fixtures } from './lab_fixtures.mjs';
import { source, startSource } from './lab_source.mjs';
import { DevError, requireThat } from './metrics.mjs';

export async function runLab(action, dir, countCall = () => {}) {
  requireThat(dir && ['fixtures', 'source'].includes(action), 'lab_usage');
  if (action === 'source') return source(dir, countCall);
  countCall('fixtures');
  return fixtures(dir);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [, , action, dir] = process.argv;
  try {
    requireThat(process.argv.length === 4, 'lab_usage');
    if (action === 'serve') {
      const lab = await startSource(dir);
      const stop = async () => { await lab.stop(); console.log(JSON.stringify(lab.stats)); };
      process.once('SIGINT', stop);
      process.once('SIGTERM', stop);
      console.log(JSON.stringify({ url: lab.url, status: 'LISTENING' }));
    } else {
      const report = await runLab(action, dir);
      console.log(JSON.stringify(report));
      if (report.status !== 'PASS') process.exitCode = 1;
    }
  } catch (e) {
    console.log(JSON.stringify({ status: 'FAIL', code: e instanceof DevError ? e.message :
      typeof e.code === 'string' ? e.code : 'lab_failed' }));
    process.exitCode = 1;
  }
}
