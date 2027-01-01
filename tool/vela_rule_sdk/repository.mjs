import { readFileSync, readdirSync, lstatSync, existsSync, mkdirSync, writeFileSync } from 'node:fs';
import { resolve, dirname, basename, relative, join, sep } from 'node:path';
import { createHash } from 'node:crypto';
import { inspectRule } from './rules.mjs';
import { record, scanSafety } from './safety.mjs';

export const json = data => JSON.stringify(data, null, 2) + '\n';
const portable = name => name.split(sep).join('/');
const hash = bytes => createHash('sha256').update(bytes).digest('hex');
const compare = (a, b) => a < b ? -1 : a > b ? 1 : 0;
const problem = (file, code, suggestion, path = '$') => ({
  file, blocked: true, compatLevel: 'incompatible', changes: [],
  diagnostics: [{ code, path, severity: 'error', suggestion }],
});

function read(file, manifest = false) {
  const stat = lstatSync(file);
  if (!stat.isFile() || stat.size > (manifest ? 4 * 1024 : 256) * 1024) throw new Error('invalid_file');
  const bytes = readFileSync(file);
  const text = new TextDecoder('utf-8', { fatal: true }).decode(bytes);
  // JSON.parse silently discards earlier duplicate properties. Reject shadowing
  // even for escaped key spellings, before performing any transformations.
  const data = JSON.parse(text);
  const stack = [];
  for (const [token] of text.matchAll(/"(?:[^"\\]|\\.)*"\s*:?|[{}]/g)) {
    if (token === '{') stack.push(new Set());
    else if (token === '}') stack.pop();
    else if (token.endsWith(':')) {
      const key = JSON.parse(token.slice(0, -1));
      if (stack.at(-1).has(key)) throw new Error('duplicate_key');
      stack.at(-1).add(key);
    }
  }
  return { data, sha256: hash(bytes) };
}
function badFile(file, error) {
  return problem(file, ['invalid_file', 'duplicate_key'].includes(error.message) ? error.message : 'invalid_json',
    'Check UTF-8 JSON, unique keys, size and file type.');
}

function discover(root, omit) {
  const files = [];
  function walk(dir) {
    for (const entry of readdirSync(dir, { withFileTypes: true })) {
      if (entry.name.startsWith('.') || entry.name === 'node_modules') continue;
      const path = join(dir, entry.name);
      if (entry.isSymbolicLink()) throw new Error('symlink_in_repository');
      if (entry.isDirectory()) walk(path);
      else if (/\.json$/i.test(entry.name) && !omit.has(path)) files.push(path);
    }
  }
  walk(root);
  return files.sort(compare);
}

function manifestEntries(file, name, issues) {
  let data;
  try { data = read(file, true).data; } catch (e) { issues.push(badFile(name, e)); return []; }
  const rules = Array.isArray(data) ? data : data?.rules;
  if (!Array.isArray(rules) || !rules.length) {
    issues.push(problem(name, 'invalid_index', 'Supply a non-empty rules array.'));
    return [];
  }
  const diagnostics = [];
  scanSafety(data, undefined, (code, path, suggestion, severity) => diagnostics.push({ code, path, suggestion, severity }), true);
  if (diagnostics.length) issues.push({ file: name, diagnostics, blocked: true, compatLevel: 'incompatible', changes: [] });
  const root = dirname(file);
  const paths = new Set();
  const entries = [];
  for (const [i, item] of rules.entries()) {
    const path = (Array.isArray(data) ? '$' : '$.rules') + '[' + i + ']';
    const ref = typeof item === 'string' ? item : item?.path ?? item?.file;
    if (typeof ref !== 'string' || !/\.json$/i.test(ref) || /[\\:\0]/.test(ref) ||
        ref.split('/').some(part => !part || part.startsWith('.')) || paths.has(ref) || basename(ref).toLowerCase() === 'index.json') {
      issues.push(problem(name, 'invalid_index_path', 'Use unique relative JSON paths inside the repository.', path));
      continue;
    }
    paths.add(ref);
    let current = root;
    try {
      for (const part of ref.split('/')) {
        current = join(current, part);
        if (lstatSync(current).isSymbolicLink()) throw new Error('link');
      }
    } catch {
      issues.push(problem(name, 'missing_rule', 'Restore the referenced regular file.', path));
      continue;
    }
    entries.push({ file: current, name, path, item });
  }
  return entries;
}

export function scan(input, options = {}) {
  const path = resolve(input), stat = lstatSync(path);
  if (stat.isSymbolicLink()) throw new Error('symlink_input');
  const directory = stat.isDirectory(), root = directory ? path : dirname(path);
  const omit = new Set((options.omit ?? []).filter(Boolean).map(p => resolve(p)));
  const files = directory ? discover(root, omit) : [path];
  const label = file => portable(relative(root, file));
  const issues = [], refs = [], bodies = new Set();
  for (const file of files) {
    if (basename(file).toLowerCase() !== 'index.json') bodies.add(file);
    else if (!options.buildIndex) refs.push(...manifestEntries(file, label(file), issues));
  }
  for (const ref of refs) bodies.add(ref.file);
  const results = new Map();
  for (const file of [...bodies].sort(compare)) {
    let loaded;
    try { loaded = read(file); } catch (error) { issues.push(badFile(label(file), error)); continue; }
    const { data, sha256 } = loaded;
    const result = inspectRule(data, options);
    results.set(file, { file: label(file), sha256, ...result });
  }
  for (const { file, name, path, item } of refs) {
    const entry = results.get(file);
    if (!entry || !record(item)) continue;
    if (item.sha256 !== undefined && item.sha256 !== entry.sha256)
      issues.push(problem(name, 'digest_mismatch', 'Regenerate SHA-256 from the exact file bytes.', path + '.sha256'));
    if (!entry.rule) continue;
    const expected = metadata(entry);
    for (const key of ['id', 'name', 'version', 'tags']) {
      if (Object.hasOwn(item, key) && JSON.stringify(item[key]) !== JSON.stringify(expected[key]))
        issues.push(problem(name, 'metadata_mismatch', 'Regenerate metadata from the rule.', path + '.' + key));
    }
  }
  if (!results.size && !issues.length) issues.push(problem('.', 'empty_repository', 'Supply at least one JSON rule.'));
  return { directory, root, entries: [...results.values(), ...issues] };
}

function metadata(entry) {
  const { rule, output, sha256, compatLevel, diagnostics } = entry;
  const name = String(rule.name ?? rule.title ?? '').trim();
  const id = String(output.id ?? rule.id ?? rule.identifier ?? name).normalize('NFKC').trim().toLowerCase()
    .replace(/[^\p{L}\p{N}._-]+/gu, '-').replace(/^[._-]+|[._-]+$/g, '');
  const tags = output.tags ?? rule.tags ?? [];
  return {
    id, name, version: String(rule.version ?? output.version ?? '0').trim().replace(/^(\d+)\.0$/, '$1'),
    sha256, compatLevel, tags: Array.isArray(tags) ? [...new Set(tags.filter(t => typeof t === 'string').map(t => t.trim()).filter(Boolean))].sort(compare) : [],
    warningsCount: diagnostics.filter(d => d.severity === 'warning').length,
  };
}

export function buildIndex(input, target) {
  const { root, entries, directory } = scan(input, { newer: true, buildIndex: true, omit: [target] });
  if (!directory) throw new Error('expected_rules_directory');
  const ids = new Set(), rules = [];
  const parent = target ? dirname(resolve(target)) : root;
  for (const entry of entries) {
    if (entry.compatLevel === 'incompatible') continue;
    const id = entry.output.id ?? entry.rule.id ?? entry.rule.identifier;
    const tags = entry.output.tags ?? entry.rule.tags;
    if (id != null && !['string', 'number'].includes(typeof id) ||
        tags != null && (!Array.isArray(tags) || !tags.every(tag => typeof tag === 'string'))) {
      entry.diagnostics.push(...problem(entry.file, 'invalid_metadata', 'Use a text id and a list of text tags.').diagnostics);
      continue;
    }
    const meta = metadata(entry);
    if (!meta.id || ids.has(meta.id)) {
      entry.diagnostics.push(...problem(entry.file, 'invalid_id', 'Provide a unique normalized id.', '$.id').diagnostics);
      continue;
    }
    ids.add(meta.id);
    const path = portable(relative(parent, join(root, entry.file)));
    if (path.startsWith('../') || path.includes(':')) throw new Error('index_must_contain_rules');
    rules.push({ ...meta, path });
  }
  rules.sort((a, b) => compare(a.id, b.id));
  return { entries, index: { schema: 'vela.rule_index.v1', rules } };
}

export function write(file, content) {
  mkdirSync(dirname(resolve(file)), { recursive: true });
  if (existsSync(file) && !lstatSync(file).isFile()) throw new Error('invalid_destination');
  writeFileSync(file, content, 'utf8');
}

export function convert(input, out, options) {
  const { entries, root, directory } = scan(input, { ...options, newer: true });
  if (options.dryRun || entries.some(e => e.blocked)) return entries;
  if (!directory && basename(input).toLowerCase() === 'index.json') throw new Error('convert_rule_bodies_only');
  const folder = directory || (existsSync(out) ? lstatSync(out).isDirectory() : !/\.json$/i.test(out));
  const rel = relative(root, resolve(out));
  if (directory && rel !== '..' && !rel.startsWith('..' + sep) && !rel.includes(':')) throw new Error('output_inside_source');
  for (const entry of entries) {
    const destination = folder ? join(out, entry.file) : out;
    if (resolve(destination) === resolve(input)) throw new Error('refusing_in_place_conversion');
    write(destination, json(entry.output));
  }
  return entries;
}
