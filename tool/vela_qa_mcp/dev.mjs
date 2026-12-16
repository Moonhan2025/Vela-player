import { join } from 'node:path';
import { mkdirSync } from 'node:fs';
import { randomUUID, createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { parseArgs } from 'node:util';
import { append, commands, compare, fingerprint, DevError, requireThat } from './metrics.mjs';

const usage = [
  'env', 'network', 'clients', 'lab fixtures|source DIR', 'crosscheck RETIRED_COPY',
  'diff LEFT RIGHT OUT', 'accept FIXTURES [RETIRED_COPY]', 'recheck RECORDING FIXTURES [RETIRED_COPY]', 'doctor', 'scenario SPEC.json [FRAMES.json]', 'trace FRAMES.json',
  'library SNAPSHOT.db', 'visual BASE_DIR CURRENT_DIR', 'metrics BASE.jsonl CURRENT.jsonl',
];
const fail = e => ({ status: 'FAIL', code: e instanceof DevError ? e.message :
  e instanceof SyntaxError ? 'invalid_json' : e.code ?? 'operation_failed' });

async function run() {
  const { positionals: [command, ...args], values: { ledger, label, brief } } = parseArgs({
    allowPositionals: true, options: { brief: {type:'boolean'}, ledger: { type: 'string' }, label: { type: 'string' } },
  });
  if (command === 'metrics' && args.length === 2 && ledger == null && label == null) {
    return compare(...args);
  }
  const arity = { env:[0], network:[0], clients:[0], lab:[2], crosscheck:[1], diff:[3], accept:[1,2], recheck:[2,3], doctor: [0], scenario: [1, 2], trace: [1], library: [1], visual: [2] };
  if (!Object.hasOwn(arity,command) || !arity[command].includes(args.length)) {
    return { status: 'FAIL', code: 'usage', usage, optional: '--brief --ledger FILE.jsonl [--label ID]' };
  }
  requireThat(ledger == null || ledger.length, 'expected_jsonl');
  if (ledger) requireThat(commands.includes(command),'use_brief_archive');
  if (ledger && ['library', 'visual'].includes(command)) requireThat(label, 'label_required');
  const digest = createHash('sha256').update(JSON.stringify([command, label ?? '']));
  const load = path => {
    const data = readFileSync(path, 'utf8').replace(/^\uFEFF/, '');
    digest.update('\0').update(data);
    return JSON.parse(data);
  };
  const counts = {};
  const countCall = name => { counts[name] = (counts[name] ?? 0) + 1; };
  const start = performance.now();
  let report, input;
  try {
    if (ledger && ['library','visual'].includes(command)) input=fingerprint(command,args);
    switch (command) {
      case 'env':
        report=await (await import('./accept.mjs')).inspect(countCall);
        break;
      case 'clients':
        report=await (await import('./clients.mjs')).clients(countCall);
        break;
      case 'network':
        report=await (await import('./network.mjs')).matrix(countCall);
        break;
      case 'lab':
        report=await (await import('./lab.mjs')).runLab(args[0],args[1],countCall);
        break;
      case 'diff':
        report=await (await import('./difference.mjs')).difference(...args,countCall);
        break;
      case 'crosscheck':
        report=await (await import('./snapshot.mjs')).crosscheck(args[0],countCall);
        break;
      case 'recheck':
        report=await (await import('./accept.mjs')).accept(args[1],args[2],countCall,args[0]);
        break;
      case 'accept':
        report=await (await import('./accept.mjs')).accept(args[0],args[1],countCall);
        break;
      case 'doctor':
        report = await (await import('./scenario.mjs')).doctor(countCall);
        break;
      case 'scenario':
        report = await (await import('./scenario.mjs')).scenario(load(args[0]),
          args.length === 2 ? load(args[1]) : undefined, countCall);
        break;
      case 'trace':
        report = (await import('./trace.mjs')).trace(load(args[0]), countCall);
        break;
      case 'library':
      case 'visual':
        report = await (await import('./audit.mjs'))[command](...args, countCall);
        break;
    }
    if(input) requireThat(input===fingerprint(command,args),'input_changed');
  } catch (e) { report = fail(e); }
  const row = {
    version: 2, command, input, workload: digest.digest('hex'), status: report.status,
    ms: Number((performance.now() - start).toFixed(3)), counts,
    calls: Object.values(counts).reduce((a, b) => a + b, 0), ended: new Date().toISOString(),
  };
  if (ledger) {
    try { append(ledger, row); }
    catch (e) { return { ...fail(e), ledgerWritten: false, result: report, metrics: row }; }
  }
  if (brief || report.run) {
    const {archive,environment,save}=await import('./evidence.mjs');
    const run=report.run ?? 'runs/'+command+'-'+randomUUID();
    const dir=join(import.meta.dirname,run);
    mkdirSync(dir,{recursive:true});
    const assertions=report.assertions ?? [{id:command,status:report.status,code:report.code,ref:'../result.json'}];
    const {status}=archive(join(dir,'report'),{command,environment:report.environment??environment(),metrics:row,assertions});
    // Never persist user-selected image names in a public report.
    if (report.items) report.items=report.items.map(({name,...rest},index)=>({index,...rest}));
    save(join(dir,'result.json'),report);
    return {status,run,ms:row.ms,calls:row.calls,code:report.code,
      attention:assertions.filter(a=>a.status!=='PASS').map(a=>a.id)};
  }
  return { ...report, metrics: row };
}

const result = await run().catch(fail);
if(result.status!=='PASS') result.hint=({
  ledger_busy:'Check the active ledger writer. Use a new ledger if the writer exited unexpectedly.',
  ENOENT:'Check the input file and tool installation.',
  missing_field:'Inspect Bridge field coverage in the selected frame.',
  invalid_frame:'Use strictly increasing atMs and non-error Bridge states.',
  standalone_snapshot_required:'Export a sealed copy or crosscheck a retired QA clone with its WAL.',
  player_busy:'Wait for a free desktop. Never stop a foreign instance.',
})[result.code] ?? 'Inspect failed checks and the run report before retrying.';
console.log(JSON.stringify(result));
process.exitCode = result.status === 'PASS' ? 0 : result.status === 'FAIL' ? 1 : 2;
