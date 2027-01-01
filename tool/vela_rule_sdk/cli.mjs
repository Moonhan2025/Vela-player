#!/usr/bin/env node
import { existsSync, readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { scan, buildIndex, convert, write, json } from './repository.mjs';
import { health } from './health.mjs';

const usage = [
  'node tool/vela_rule_sdk/cli.mjs <command>',
  'lint <input> [--format json|md] [--strict-v116 | --v117] [--out file]',
  'convert <input> --out <destination> [--rewrite-css-xpath] [--strip-deprecated] [--dry-run]',
  'health <input> --live [--concurrency 2] [--timeout-ms 10000] [--keyword word] [--out file]',
  'index <rules-dir> [--write index.json | --verify index.json]',
].join('\n');
const flags = {
  lint: ['format', 'strict-v116', 'v117', 'out'],
  convert: ['out', 'rewrite-css-xpath', 'strip-deprecated', 'dry-run'],
  health: ['live', 'concurrency', 'timeout-ms', 'keyword', 'out'],
  index: ['write', 'verify'],
};
const switches = new Set(['strict-v116', 'v117', 'rewrite-css-xpath', 'strip-deprecated', 'dry-run', 'live']);
function parse([cmd, input, ...args]) {
  const options = Object.create(null);
  if (!Object.hasOwn(flags, cmd) || !input || input.startsWith('--')) throw new Error('invalid_arguments');
  while (args.length) {
    const arg = args.shift(), key = arg.slice(2);
    if (!arg.startsWith('--') || !flags[cmd].includes(key) || key in options) throw new Error('invalid_option');
    if (switches.has(key)) options[key] = true;
    else {
      if (!args[0] || args[0].startsWith('--')) throw new Error('missing_option_value');
      options[key] = args.shift();
    }
  }
  if (options.write && options.verify || options.v117 && options['strict-v116'] ||
      cmd === 'convert' && !options.out || options.format && !['json', 'md'].includes(options.format))
    throw new Error('invalid_options');
  if (cmd === 'health' && !options.live) throw new Error('live_required');
  return { cmd, input, options };
}

function report(entries, profile) {
  const counts = new Map();
  const summary = { files: entries.length, errors: 0, warnings: 0, info: 0 };
  const rules = entries.map(({ file, diagnostics, compatLevel, changes, blocked }) => {
    for (const d of diagnostics) {
      summary[d.severity === 'info' ? 'info' : d.severity + 's']++;
      counts.set(d.code, (counts.get(d.code) ?? 0) + 1);
    }
    return { file, compatLevel, diagnostics, ...(profile === 'convert' && { blocked, changes }) };
  });
  return { profile, summary, byCode: Object.fromEntries([...counts].sort()), rules };
}

const cell = value => String(value).replace(/[&<>]/g, c => '&#' + c.charCodeAt(0) + ';')
  .replace(/[|\\[\]*!]/g, '\\$&').replace(/[\r\n]/g, ' ');
function markdown(data) {
  const { summary, profile, rules, byCode } = data;
  const lines = ['# Vela · ' + profile, '', summary.files + ' files · ' + summary.errors + ' errors · ' + summary.warnings + ' warnings', '',
    '| Code | Count |', '|---|---:|', ...Object.entries(byCode).map(([code, count]) => '| ' + code + ' | ' + count + ' |')];
  for (const row of rules) {
    lines.push('', '## ' + cell(row.file) + ' · ' + (row.grade ?? row.compatLevel), '');
    if (row.probes?.length) {
      lines.push('| Stage | Outcome | HTTP | DNS ms | TCP ms | TLS ms | TTFB ms | Total ms |', '|---|---|---:|---:|---:|---:|---:|---:|');
      for (const p of row.probes) lines.push('| ' + [p.stage, p.outcome, p.status, ...['dns', 'tcp', 'tls', 'ttfb', 'total']
        .map(k => p.timings?.[k])].map(v => v ?? '—').join(' | ') + ' |');
      lines.push('');
    }
    for (const d of row.diagnostics) lines.push('- ' + [d.severity, d.code, d.path, d.suggestion].map(cell).join(' · '));
  }
  return lines.join('\n') + '\n';
}

export async function main(argv, emit = text => process.stdout.write(text), error = text => process.stderr.write(text)) {
  if (argv.length === 1 && ['-h', '--help'].includes(argv[0])) { emit(usage + '\n'); return 0; }
  try {
    const { cmd, input, options: o } = parse(argv);
    if (cmd === 'index') {
      const { entries, index } = buildIndex(input, o.write ?? o.verify);
      const checks = report(entries, 'index');
      if (checks.summary.errors) { emit(json(checks)); return 1; }
      const content = json(index);
      if (o.verify) {
        const equal = existsSync(o.verify) && readFileSync(o.verify).equals(Buffer.from(content));
        emit(json({ status: equal ? 'ok' : 'index_drift', count: index.rules.length }));
        return equal ? 0 : 1;
      }
      if (o.write) write(o.write, content);
      else emit(content);
      return 0;
    }
    if (cmd === 'convert') {
      const entries = convert(input, o.out, { rewrite: o['rewrite-css-xpath'], strip: o['strip-deprecated'], dryRun: o['dry-run'] });
      const data = report(entries, cmd);
      emit(json({ dryRun: !!o['dry-run'], written: !o['dry-run'] && !entries.some(e => e.blocked), ...data }));
      return data.summary.errors ? 1 : 0;
    }
    const { entries } = scan(input, { newer: !!o.v117 || cmd === 'health' });
    const data = report(entries, cmd === 'health' ? cmd : o.v117 ? 'v1.1.7' : 'v1.1.6');
    if (cmd === 'health') {
      data.rules = await health(entries, { live: o.live, keyword: o.keyword,
        concurrency: Number(o.concurrency ?? 2), timeoutMs: Number(o['timeout-ms'] ?? 10000) });
      for (const row of data.rules) for (const p of row.probes) data.byCode[p.outcome] = (data.byCode[p.outcome] ?? 0) + 1;
      if (o.out) {
        const stem = o.out.replace(/\.(?:json|md)$/i, '');
        write(stem + '.json', json(data));
        write(stem + '.md', markdown(data));
      } else {
        emit(json(data));
        error(markdown(data));
      }
      return data.rules.every(row => row.grade === 'healthy') ? 0 : 1;
    }
    const content = o.format === 'md' ? markdown(data) : json(data);
    if (o.out) write(o.out, content);
    else emit(content);
    return data.summary.errors ? 1 : 0;
  } catch (cause) {
    const code = cause.code ?? cause.message;
    error((/^[\w-]+$/.test(code) ? code : 'operation_failed') + '\n' + usage + '\n');
    return 2;
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href)
  process.exitCode = await main(process.argv.slice(2));
