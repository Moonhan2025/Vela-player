import { test } from 'node:test';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { command, workspace, flat } from './fixtures.mjs';

test('CLI usage and argument errors are distinct from lint failures', async t => {
  const w = workspace(t), input = w.put('a.json', flat);
  for (const args of [[], ['bogus', input], ['lint', input, '--strict-v116', '--v117'],
    ['convert', input], ['lint', input, '--format', 'txt'], ['lint', input, '--out'],
    ['health', input], ['health', input, '--live', '--concurrency', '7'],
    ['health', input, '--live', '--timeout-ms', '-1'], ['index', input, '--verify', 'x', '--write', 'y']]) {
    assert.equal((await command(...args)).code, 2, args.join(' '));
  }
  assert.equal((await command('--help')).code, 0);
  assert.equal((await command('lint', input)).code, 0);
  assert.equal((await command('lint', w.put('bad.json', '{'))).code, 1);
  assert.match((await command('lint', w.put('duplicate.json', '{"Cookie":"x","\\u0043ookie":0}'))).out, /duplicate_key/);
});
test('recursive lint reports field paths, code counts, profiles and Markdown', async t => {
  const w = workspace(t);
  w.put('rules/a.json', flat);
  const b = w.put('rules/sub/b.json', { ...flat, headers: { 'X-Bangumi-App': 'viewer' } });
  const strict = await command('lint', w.path('rules'), '--format', 'json', '--strict-v116');
  assert.equal(strict.code, 1);
  const data = JSON.parse(strict.out);
  assert.equal(data.summary.files, 2);
  assert.equal(data.byCode.header_not_allowed, 1);
  assert.equal(data.rules[1].diagnostics[0].path, '$.headers.X-Bangumi-App');
  assert.equal((await command('lint', b, '--v117', '--format', 'md', '--out', w.path('audit.md'))).code, 0);
  assert.match(w.read('audit.md'), /header_not_allowed.*1/);
  assert.match(w.read('audit.md'), /headers.X-Bangumi-App/);
});
test('conversion preview, aliases, CSS, explicit deprecation removal and second pass', async t => {
  const w = workspace(t);
  const { searchResult, chapterRoads, ...rest } = flat;
  const source = w.put('src.json', { ...rest, SEARCH_link: searchResult, chapterList: chapterRoads,
    chapterRoadsName: 'text()', muliSources: true, deprecated: true, searchList: "//a[@title*='a']", note: "[@x*='unchanged']" });
  const args = ['convert', source, '--out', w.path('new'), '--rewrite-css-xpath', '--strip-deprecated'];
  const preview = await command(...args, '--dry-run');
  assert.equal(preview.code, 0);
  assert.equal(JSON.parse(preview.out).rules[0].changes.length, 6);
  assert.ok(!existsSync(w.path('new')));
  assert.equal((await command(...args)).code, 0);
  const converted = JSON.parse(w.read('new/src.json'));
  assert.deepEqual(converted, { ...flat, multiSources: true, chapterRoadName: 'text()', searchList: "//a[contains(@title, 'a')]", note: "[@x*='unchanged']" });
  const second = await command('convert', w.path('new/src.json'), '--out', w.path('second.json'), '--rewrite-css-xpath');
  assert.deepEqual(JSON.parse(second.out).rules[0].changes, []);
  assert.equal(w.read('second.json'), w.read('new/src.json'));
});
test('block whole conversion and index before writing any unsafe payload', async t => {
  const w = workspace(t);
  w.put('rules/a.json', flat);
  w.put('rules/sub/b.json', { ...flat, deprecated: { customScript: 'SENSITIVE_DUMMY', cookie: 'SENSITIVE_DUMMY' } });
  const dest = w.path('dest');
  for (const args of [['convert', w.path('rules'), '--out', dest, '--strip-deprecated'], ['index', w.path('rules'), '--write', dest]]) {
    const result = await command(...args);
    assert.equal(result.code, 1);
    assert.match(result.out, /secret_field/);
    assert.match(result.out, /dangerous_field/);
    assert.doesNotMatch(result.out + result.err, /SENSITIVE_DUMMY/);
    assert.ok(!existsSync(dest));
  }
});
test('deterministic index, index lint and byte-level drift detection', async t => {
  const w = workspace(t);
  const rules = w.path('rules'), index = w.path('index.json');
  w.put('rules/z.json', { ...flat, id: ' A b ', tags: ['y', 'x', 'y'], headers: { 'X-Bangumi-App': 'viewer' } });
  w.put('rules/nested/a.json', { ...flat, id: 'Z' });
  const run = action => command('index', rules, action, index);
  assert.equal((await run('--write')).code, 0);
  const content = w.read('index.json');
  const entries = JSON.parse(content).rules;
  assert.deepEqual(entries.map(e => e.id), ['a-b', 'z']);
  assert.deepEqual(entries[0].tags, ['x', 'y']);
  assert.equal(entries[0].compatLevel, 'v1.1.7');
  assert.equal(entries[0].warningsCount, 1);
  assert.match(entries[1].sha256, /^[a-f0-9]{64}$/);
  assert.equal((await run('--verify')).code, 0);
  assert.equal((await command('lint', index, '--v117')).code, 0);
  assert.equal(JSON.parse((await command('lint', w.path('.'), '--v117')).out).summary.files, 2);
  w.put('index.json', content + ' ');
  assert.equal((await run('--verify')).code, 1);
  w.put('index.json', content);
  w.put('rules/nested/a.json', w.read('rules/nested/a.json') + '\n');
  assert.match((await run('--verify')).out, /index_drift/);
  assert.match((await command('lint', index, '--v117')).out, /digest_mismatch/);
  assert.equal(w.read('index.json'), content);
});
test('invalid paths, missing files and normalized id collisions fail closed', async t => {
  const w = workspace(t);
  const index = w.put('index.json', { rules: ['../outside.json', 'missing.json', 'index.json'] });
  const result = await command('lint', index);
  assert.equal(result.code, 1);
  assert.match(result.out, /invalid_index_path/);
  assert.match(result.out, /missing_rule/);
  w.put('rules/a.json', { ...flat, id: 'A' });
  w.put('rules/b.json', { ...flat, id: 'a' });
  assert.match((await command('index', w.path('rules'))).out, /invalid_id/);
});
