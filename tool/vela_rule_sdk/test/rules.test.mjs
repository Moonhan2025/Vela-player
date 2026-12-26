import { test } from 'node:test';
import assert from 'node:assert/strict';
import { inspectRule } from '../rules.mjs';
import { inspectXPath } from '../xpath.mjs';
import { urlError, publicAddress } from '../safety.mjs';
import { searchURL } from '../templates.mjs';
import { flat, api, base } from './fixtures.mjs';

const codes = (item, newer = false) => inspectRule(item, { newer }).diagnostics.map(d => d.code);
const check = (item, code) => assert.ok(codes(item).includes(code), JSON.stringify(codes(item)));
const unsafe = (value, code) => {
  const result = inspectRule({ ...flat, extension: value }, { newer: true, strip: true });
  assert.equal(result.blocked, true);
  assert.equal(result.output, undefined);
  assert.ok(result.diagnostics.some(d => d.code === code && d.security));
};

test('K1, envelope, nested API and stage documents', () => {
  const stage = { request: { url: '/list' }, response: { list: '//a', fields: { title: '.', href: '@href' } } };
  for (const doc of [flat, { schema: 'vela.stream_rule.v1', rule: flat }, api,
    { name: 'Stages', baseUrl: base, search: stage, detail: { url: '/detail', chapters: stage, play: stage, fields: { name: '//h1' } } }])
    assert.deepEqual(codes(doc), []);
  assert.equal(searchURL(inspectRule(api).search, 'a & b').searchParams.get('q'), 'a & b');
  assert.equal(searchURL(inspectRule(flat).search, 'a#&').searchParams.get('name'), 'a#&');
});

test('secret keys, tuple, named cookies and serialized credentials are fatal', () => {
  for (const key of ['Cookie', 'Authorization', 'pRoXy-Authorization', 'apikey', 'x-api-key', 'API_KEY',
    'accessToken', 'session_id', 'privateKey', 'X-Auth', 'X-Signature', 'jwt', 'bearer', '%43ookie']) {
    unsafe({ [key]: 'dummy' }, 'secret_field');
  }
  for (const value of [
    ['Authorization', 'dummy'], { name: 'Cookie', value: 'dummy' }, { key: 'ApiKey', value: 'dummy' },
    { name: 'session-test', value: 'dummy', secure: true }, { body: { username: 'dummy' } },
    '{"nested":[{"cookie":"dummy"}]}', 'Bearer dummy', 'sid=dummy', 'Authorization: dummy',
    'api%5Fkey%3Ddummy', base + '/?token=dummy', base + '/?foo=bar&api%4Bey=dummy',
    'https://user:dummy@anime.example.test', 'token=dummy&x=2',
  ]) unsafe(value, 'secret_field');
});
test('reject executable fields and dangerous values without stripping', () => {
  for (const value of [{ customJS: '' }, { playScript: '' }, { command: [] }, { expression: {} },
    { antiCrawlerConfig: { captchaScript: 'dummy' } }])
    unsafe(value, 'dangerous_field');
  for (const value of ['javascript:dummy', '<script>', 'eval(dummy)']) unsafe(value, 'dangerous_value');
  assert.deepEqual(codes({ ...flat, antiCrawlerConfig: { captchaScript: '' }, auth: { enabled: false } }), []);
});
test('bounded traversal and encoded extension fields fail closed', () => {
  unsafe(JSON.stringify({ headers: { Cookie: 'dummy' } }), 'secret_field');
  unsafe(Array.from({ length: 10001 }, () => 0), 'payload_too_large');
  unsafe(Array.from({ length: 42 }).reduce(value => ({ child: value }), 0), 'payload_too_large');
  unsafe({ body: Array.from({ length: 17 }).reduce(value => [value], 0) }, 'payload_too_large');
  const request = { url: '/query', method: 'POST', contentType: 'application/x-protobuf' };
  const doc = { ...api, searchApiConfig: { ...api.searchApiConfig, request } };
  check(doc, 'unsupported_protocol');
  request.contentType = 'text/plain; charset=other';
  check(doc, 'unsupported_charset');
});
test('public hosts only, including non-canonical IPv4 and reserved IPv6', () => {
  for (const host of ['127.1', '127.0.0.1', '0177.0.0.1', '0x7f000001', '2130706433', '10.0.0.1',
    '100.64.0.1', '172.31.0.1', '169.254.1.2', '192.168.2.2', '0', '[::1]', '[::ffff:127.0.0.1]',
    '[fd00::1]', '[fe80::1]', '[2001:db8::1]', 'localhost', 'host.local', 'host.internal', '127.0.0.1.']) {
    const url = 'https://' + host + '/';
    assert.equal(urlError(url), 'unsafe_url', host);
    check({ ...flat, baseUrl: url }, 'unsafe_url');
    check({ ...flat, searchURL: url + '?q={keyword}' }, 'unsafe_url');
  }
  for (const url of ['//127.1/path', '//{source}/path', 'http:127.1', 'file:///a', 'https://@keyword.example.test/'])
    assert.ok(inspectRule({ ...flat, searchURL: url }).blocked);
  assert.equal(publicAddress('::ffff:127.0.0.1'), false);
  assert.equal(urlError(base), undefined);
});
test('v116 storage vs v117 business headers and Referer boundary', () => {
  for (const headers of [{ 'X-App-Id': 'synthetic' }, { Referer: base + '/home' }, { 'X-Bangumi-App': 'synthetic' }, { Referer: base + '/' }]) {
    const doc = { ...flat, headers };
    assert.equal(inspectRule(doc).compatLevel, 'incompatible');
    assert.equal(inspectRule(doc, { newer: true }).compatLevel, 'v1.1.7');
    assert.deepEqual(codes(doc, true), ['header_not_allowed']);
  }
  assert.deepEqual(codes({ ...flat, headers: { Accept: 'text/html', 'Content-Type': 'application/json', 'Accept-Language': 'en' } }), []);
  assert.deepEqual(codes({ ...flat, referer: base + '/' }), []);
  for (const headers of [{ Referer: base + '/home?' }, { 'X-Bangumi-App': 'not valid' }])
    assert.ok(inspectRule({ ...flat, headers }, { newer: true }).blocked);
  for (const headers of [{ Referer: 'https://else.example.test' }, { 'X-Id': 'a\r\nb' }, { Host: 'other' },
    { 'X-Forwarded-For': 'dummy' }, { 'Proxy-Authorization': 'dummy' }, { 'Sec-Fetch-Site': 'same-origin' }])
    assert.ok(inspectRule({ ...flat, headers }, { newer: true }).blocked);
});
test('template scopes, literal mail, both hyphen tokens and subsequent step bindings', () => {
  const chapter = { ...api.chapterApiConfig, episodeIdPath: 'id', episodeUrlTemplate: '/ep-@episodeNumber-@roadNumber' };
  const doc = { ...api, chapterApiConfig: chapter };
  assert.deepEqual(codes(doc), ['hyphen_template_variable', 'hyphen_template_variable']);
  assert.equal(inspectRule(doc, { newer: true }).compatLevel, 'v1.1.7');
  chapter.episodeUrlTemplate = '/ep-{episodeNumber}-{{roadNumber}}';
  assert.deepEqual(codes(doc), []);
  assert.deepEqual(codes({ ...flat, searchURL: '/s?contact=team-@mail.example.test&x=user@keyword.example.test' }), []);
  for (const token of ['@episodeNumber', '-@undefined', '@unknown', '{missing}', '{{ missing }}', '%s'])
    check({ ...flat, searchURL: '/s?q=' + token }, 'missing_template_variable');
  const steps = [{ url: '/one', extract: { media: 'result' } }, { url: '/two?q={media}', urlPath: 'url' }];
  chapter.play = { steps };
  assert.deepEqual(codes(doc), []);
  steps.reverse();
  check(doc, 'missing_template_variable');
});
test('delimited is a layout, not by itself a play stage', () => {
  const chapter = { request: { url: '@url' }, format: 'delimited', roadNamesPath: 'roads',
    roadEpisodesPath: 'vod_play_url', roadSeparator: '$$$', episodeSeparator: '#', fieldSeparator: '$' };
  const doc = { ...api, chapterApiConfig: chapter };
  check(doc, 'notPlayableDeclaratively');
  assert.deepEqual(codes(doc, true), ['delimited', 'implicit_episode_page']);
  chapter.episodePage = { url: '{chapterUrl}' };
  assert.deepEqual(codes(doc), ['delimited']);
  chapter.play = { url: '/play', urlPath: 'url' };
  check(doc, 'invalid_play_api');
  delete chapter.roadSeparator;
  check(doc, 'invalid_separator');
  for (const playMode of ['protobuf', 'protobufHttp']) check({ ...flat, playMode }, 'unsupported_protocol');
  check({ name: 'Empty' }, 'missing_stage');
  check({ ...flat, searchLink: '.' }, 'alias_conflict');
});

test('v117 combines complementary episode requests but rejects competing endpoints or query values', () => {
  const page = { url: '/p/@source-@episodeNumber-@roadNumber.html', query: { pageNumber: 1 } };
  const play = { request: { url: '', query: { lang: 'zh' } }, urlPath: 'media' };
  const doc = { ...api, chapterApiConfig: { ...api.chapterApiConfig, episodePage: page, play } };
  check(doc, 'invalid_play_api');
  const report = inspectRule(doc, { newer: true });
  assert.equal(report.compatLevel, 'v1.1.7');
  assert.equal(report.diagnostics.filter(d => d.code === 'hyphen_template_variable' && d.path.endsWith('episodePage.url')).length, 2);
  assert.ok(codes(doc, true).includes('combined_play_api'));
  play.request.query.pageNumber = 2;
  assert.ok(codes(doc, true).includes('invalid_play_api'));
  delete play.request.query.pageNumber;
  play.request.url = '/other';
  assert.ok(codes(doc, true).includes('invalid_play_api'));
});
test('CSS extensions in v117 include suffix syntax', () => {
  for (const op of ['*=', '~=', '^=', '$=']) {
    const doc = { ...flat, searchList: "//li[@class" + op + "'a']" };
    assert.equal(inspectRule(doc, { newer: true }).compatLevel, 'v1.1.7');
  }
});

for (const [input, output] of [
  ["//a[@title*='it\"s']", "//a[contains(@title, 'it\"s')]"],
  ['//a[@id^="it\'s"]', '//a[starts-with(@id, "it\'s")]'],
  ["//li[@class~='one']", "//li[contains(concat(' ', normalize-space(@class), ' '), ' one ')]"],
  ['//a[b[@id *= "]"] and @title^="x"]', '//a[b[contains(@id, "]")] and starts-with(@title, "x")]'],
  ["//a[@title=\"[@x*='x']\"][@id*='z']", "//a[@title=\"[@x*='x']\"][contains(@id, 'z')]"],
  ["(//a[@id^='x'] | //b)[1]/@href", "(//a[starts-with(@id, 'x')] | //b)[1]/@href"],
]) test('lossless and idempotent XPath ' + input, () => {
  const parsed = inspectXPath(input, true);
  assert.equal(parsed.output, output);
  assert.deepEqual(inspectXPath(output, true), { output, comparisons: [] });
  check({ ...flat, searchList: input }, 'css_xpath');
});
test('avoid unsafe rewrites and reject malformed XPath without excessive recursion', () => {
  for (const text of ["//li[@a$='x']", "//li[@a~='two words']", "//li[@a*='']"]) {
    assert.equal(inspectXPath(text, true).output, text);
    check({ ...flat, searchList: text }, 'css_xpath');
  }
  for (const text of ['//a[]', '//a[', '///', '//a/', 'bad(1)', 'contains(@id)', '//@', '//a[@x*=]', '//a[foo/@x*="z"]',
    "//*['unfinished]", '//a[@a=]', 'z'.repeat(2049), '/a'.repeat(129), '('.repeat(33) + '.' + ')'.repeat(33)])
    assert.ok(inspectXPath(text, true).error, text);
  for (const text of ['//li[position()=last()-1]', '//a/ancestor::li[not(@hidden)]', "//*[contains(@a, '*=')]"])
    assert.deepEqual(inspectXPath(text).comparisons, []);
});
