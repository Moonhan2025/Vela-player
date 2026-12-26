import test from 'node:test';
import assert from 'node:assert/strict';
import { inspectRule } from '../rules.mjs';
import * as safety from '../safety.mjs';
import * as xpath from '../xpath.mjs';
import { api, base, flat } from './fixtures.mjs';

test('effective request limit and combined play conflicts are case-insensitive', () => {
  const headers = Object.fromEntries(Array.from({length: 23}, (_, i) => ['X-' + i, 'ok']));
  const request = { ...api.searchApiConfig.request, headers: { 'x-0': 'new' } };
  const doc = { ...api, userAgent: 'viewer', searchApiConfig: { ...api.searchApiConfig, headers, request } };
  assert.equal(inspectRule(doc, { newer: true }).blocked, false);
  request.headers.Accept = 'text/plain';
  assert.ok(inspectRule(doc, { newer: true }).diagnostics.some(d => d.code === 'too_many_headers' && d.security));
  const page = { url: '/watch', headers: { 'X-Client': 'viewer' } };
  const play = { request: { headers: { 'x-client': 'viewer' } }, urlPath: 'video' };
  const merged = { ...api, chapterApiConfig: { ...api.chapterApiConfig, episodePage: page, play } };
  assert.equal(inspectRule(merged, { newer: true }).compatLevel, 'v1.1.7');
  play.request.headers['x-client'] = 'different';
  assert.equal(inspectRule(merged, { newer: true }).blocked, true);
});

const current = patch => inspectRule({ ...flat, ...patch }, { newer: true });
test('selector exemptions require a valid API path in the right context', () => {
  const check = tokenPath => inspectRule({ ...api,
    searchApiConfig: { ...api.searchApiConfig, response: { tokenPath } } }, { newer: true });
  for (const path of ['$.items[].id', '$..items[?(@.enabled == true)].id', '$.items[1:5:2]'])
    assert.equal(check(path).blocked, false, path);
  for (const path of ['$.items[?(unknown)]', '$.items[::0]', '$.*', '$[2147483648]', '$..a..b..c'])
    assert.ok(check(path).diagnostics.some(d => d.security && d.code === 'secret_field'), path);
  assert.ok(current({ response: { tokenPath: '$.id' } }).blocked);
  assert.equal(current({ auth: { enabled: false }, antiCrawlerConfig: { captchaScript: '' } }).blocked, false);
  assert.ok(current({ extension: { antiCrawlerConfig: { captchaScript: '' } } }).blocked);
  assert.ok(current({ auth: true }).diagnostics.some(d => d.code === 'auth_required'));
  assert.ok(current({ extension: { command: 'x', payload: 'file:demo' } }).diagnostics.some(d => d.code === 'dangerous_value'));
});

test('suffix comparisons accept XPath operands without changing node-set or empty semantics', () => {
  for (const source of ['a$=b', '42$="2"', '"row"$=b', 'true()$="ue"', '@*$="x"',
    '//a[foo/@x$="z"]', '//a[text()$=concat("x","y")]', '//li[@id$=""]']) {
    const parsed = xpath.inspectXPath(source, true);
    assert.equal(parsed.error, undefined, source);
    assert.equal(parsed.output, source);
    assert.equal(parsed.comparisons.length, 1);
    assert.equal(current({ searchList: source }).compatLevel, 'v1.1.7');
  }
  for (const source of ['@id$', '@id$ "x"', '@id$=="x"', '@id$="x"="y"', '//a[@id$=]'])
    assert.ok(xpath.inspectXPath(source).error, source);
  assert.deepEqual(xpath.inspectXPath('@literal="$=*="').comparisons, []);
  for (const [left, right, expected] of [['arrow', 'row', true], ['row', 'ro', false], ['row', 'Row', false],
    ['x', '', false], [[], 'x', false], ['x', [], false], [42, '2', true], ['42', 42, true],
    [true, 'ue', true], ['false', false, true], [['x', 'arrow'], ['no', 'row'], true]])
    assert.equal(xpath.matchesSuffix(left, right), expected);
});

test('declarative headers validate type, budgets, casing, labels and controls', () => {
  const check = headers => safety.headerRejectionCode(headers, base);
  for (const key of ['Accept', 'Accept-Language', 'User-Agent', 'Content-Type'])
    assert.equal(safety.headerRejectionCode({ [key]: 'ok' }), null);
  for (const key of ['X-App-Id', 'X-Unknown', 'X-Bangumi-App', 'x-Video', 'X-' + 'g'.repeat(62)]) {
    assert.equal(check({ [key]: 'ok' }), null);
    assert.equal(safety.headerRejectionCode({ [key]: 'ok' }), 'header_not_allowed');
  }
  const fields = n => Object.fromEntries(Array.from({length:n}, (_, i) => ['X-' + i, 'ok']));
  assert.equal(check(fields(24)), null);
  assert.equal(check(fields(25)), 'too_many_headers');
  assert.equal(check({ 'X-Video': 'g'.repeat(512) }), null);
  for (const headers of [null, [], { Accept: 1 }, { Accept: 'a', accept: 'a' }, { 'X-Bangumi-App': 'v+2' },
    { 'X-Bangumi-App': 'a'.repeat(65) }, { ['X-' + 'g'.repeat(63)]: 'a' }, { 'X--App': 'x' }])
    assert.equal(check(headers), 'invalid_header');
  for (const value of ['', ' ', 'a'.repeat(513), 'a\\b', '\x85', '%ZZ', '%FF', '%0D%0A', '%250A', '%5c', '%25252541', 'a%20猫'])
    assert.equal(check({ Accept: value }), 'invalid_header', value);
  assert.equal(check({ Accept: '%252541' }), null);
  for (const value of ['Token a', 'Digest a', 'private_key=1', 'X-Auth-Token', '%74oken%3Dx',
    'sig=x', 'aB2cD3eF4gH5iJ6k', '0123456789abcdef0123456789abcdef'])
    assert.equal(check({ 'X-Video': value }), 'secret_field', value);
  assert.equal(check({ 'X-Video': '%256Aavascript:bad' }), 'dangerous_value');
  assert.equal(check({ 'X-Command': 'ok' }), 'dangerous_field');
  assert.equal(check({ Origin: base }), 'header_not_allowed');
});

test('all control names and header aliases use the same storage boundary', () => {
  for (const name of ('Host Range If-Range Content-Range Expect Content-Length Transfer-Encoding Connection ' +
    'Proxy-Connection Upgrade TE Trailer Keep-Alive Cookie Set-Cookie Authorization Proxy-Authorization ' +
    'Proxy-Authenticate WWW-Authenticate ApiKey API-Key X-API-Key Forwarded Via X-Real-IP Client-IP True-Client-IP ' +
    'CF-Connecting-IP X-Original-URL X-Rewrite-URL X-HTTP-Method-Override X-Host X-Sec-Fetch X-Forwarded-For ' +
    'X-Proxy-New X-Referer X-Origin X-T-o-k-e-n X-Access-Key X-Sig X-Csrf X-Method-Override').split(' ')) {
    assert.equal(safety.forbiddenHeader(name), true, name);
    assert.ok(current({ headers: { [name]: 'ok' } }).blocked, name);
  }
  for (const key of ['header', 'headers', 'request_header', 'requestHeaders', 'HTTP-Header', 'httpHeaders', 'x_headers']) {
    assert.ok(current({ request: { [key]: { 'X-Host': 'other' } } }).blocked, key);
    assert.ok(current({ extension: JSON.stringify({ [key]: { 'Keep-Alive': '1' } }) }).blocked);
  }
});

test('Referer uses owning rule origin, including history, default aliases and expanded mode', () => {
  const other = 'https://other.invalid';
  for (const value of [base, base + '/home', base.toUpperCase() + ':443/watch', '{baseURL}/watch/{vid}', '{baseUrl}/'])
    assert.equal(safety.headerRejectionCode({ Referer: value }, base), null);
  assert.equal(safety.headerRejectionCode({ Referer: '{baseUrl}/' }, base, true), 'unsafe_referer');
  for (const value of [other, base + '?', base + '/#', base + ':8443/', base + '/%2f', base + '/%252f',
    '{baseUrl}.evil.invalid', 'https://{vid}/', 'http://anime.example.test'])
    assert.equal(safety.headerRejectionCode({ Referer: value }, base), 'unsafe_referer', value);
  for (const url of ['https://8.8.8.8/', 'https://host.internal/', 'https://localhost/', 'https://a.test./'])
    assert.equal(safety.headerRejectionCode({ 'X-Video': 'ok' }, url), 'header_not_allowed');
  for (const key of ['re_ferer', 'REFERER', 'Referer']) assert.ok(current({ [key]: other }).blocked);
  const row = (origin, ref) => ({ document: { schema: 'vela.stream_rule.v1',
    rule: { baseURL: origin, request: { baseUrl: other, headers: { Referer: ref } } } } });
  assert.ok(current(row(base, other)).blocked);
  assert.equal(current({ rules: [{ ...row(base, base), history: [row(other, other)] }] }).blocked, false);
  assert.ok(current({ rules: [{ ...row(base, base), history: [row(other, base)] }] }).blocked);
});
