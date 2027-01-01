import { test } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import https from 'node:https';
import { command, workspace, flat, api } from './fixtures.mjs';
import { classify, failure, probe, health } from '../health.mjs';
import { inspectRule } from '../rules.mjs';

const origin = 'http://anime.example.test';
async function server(t, handler) {
  const instance = http.createServer((req, res) => {
    if (req.url === '/fixture-check') return res.end('ready');
    handler(req, res);
  });
  t.after(() => { instance.closeAllConnections(); instance.close(); });
  const listen = (...args) => new Promise((resolve, reject) => instance.once('error', reject).listen(...args, resolve));
  await listen(0, '127.0.0.1');
  const request = http.request;
  let endpoint = { hostname: '127.0.0.1', port: instance.address().port };
  try {
    await new Promise((resolve, reject) => {
      const req = request({ ...endpoint, path: '/fixture-check', agent: false }, res => res.resume().on('end', resolve));
      req.once('error', reject).end();
    });
  } catch (error) {
    if (error.code !== 'EACCES' || process.platform !== 'win32') throw error;
    t.diagnostic('TCP loopback denied (EACCES). Using the same HTTP server over local Windows IPC.');
    await new Promise(resolve => instance.close(resolve));
    endpoint = { socketPath: '\\\\.\\pipe\\vela-sdk-' + process.pid + '-' + crypto.randomUUID() };
    await listen(endpoint.socketPath);
  }
  // Remap only in this fixture. The production CLI has no local address exception.
  t.mock.method(http, 'request', (target, options) => {
    assert.equal(target.origin, origin);
    return request({ ...options, ...endpoint, path: target.pathname + target.search });
  });
}

test('CLI probes a real loopback server using GET only and writes both reports', async t => {
  const w = workspace(t), seen = [];
  await server(t, (req, res) => {
    seen.push([req.method, req.url]);
    if (req.url === '/') res.end('<html>Home</html>');
    else { res.setHeader('Content-Type', 'application/json'); res.end('{"items":[]}'); }
  });
  const file = w.put('a.json', { ...api, baseUrl: origin });
  assert.equal((await command('health', file)).code, 2);
  assert.deepEqual(seen, []);
  const result = await command('health', file, '--live', '--keyword', 'a & b', '--out', w.path('report.json'));
  assert.equal(result.code, 0, result.err);
  assert.deepEqual(seen, [['GET', '/'], ['GET', '/search?q=a+%26+b']]);
  const row = JSON.parse(w.read('report.json')).rules[0];
  assert.equal(row.grade, 'healthy');
  for (const p of row.probes) {
    assert.equal(p.status, 200);
    assert.deepEqual(Object.keys(p.timings), ['dns', 'tcp', 'tls', 'ttfb', 'total']);
    assert.ok(p.timings.total >= p.timings.ttfb);
  }
  assert.match(w.read('report.md'), /TTFB ms/);
});
test('403, challenge, redirects, payload limits and hard timeout', async t => {
  await server(t, (req, res) => {
    switch (req.url) {
      case '/deny': res.writeHead(403); return res.end('Forbidden');
      case '/check': res.writeHead(403); return res.end('<html>captcha</html>');
      case '/redirect': res.writeHead(302, { Location: '/deny' }); return res.end();
      case '/bad': return res.end('not markup');
      case '/limit': return res.end(Buffer.alloc(2097153));
      case '/hang': return;
      default: return res.end('<html>OK</html>');
    }
  });
  for (const [path, expected] of Object.entries({ deny: 'http_403_waf', check: 'challenge_detected',
    redirect: 'invalid_payload', bad: 'invalid_payload', limit: 'invalid_payload', hang: 'timeout' })) {
    const response = await probe(new URL(origin + '/' + path), { timeoutMs: path === 'hang' ? 50 : 3000 });
    assert.equal(response.outcome, expected);
  }
  assert.equal(http.request.mock.callCount(), 6);
});
test('no network for unsafe rules, loopback URL or private DNS answer', async t => {
  const w = workspace(t);
  const file = w.put('a.json', { ...flat, baseUrl: origin, Cookie: 'dummy' });
  const original = http.request;
  t.mock.method(http, 'request', (url, options) => original(url, {
    ...options, lookup: (_, opts, callback) => queueMicrotask(() => callback(null, '127.0.0.1', 4)),
  }));
  assert.equal((await command('health', file, '--live')).code, 1);
  assert.equal((await probe(new URL('http://127.0.0.1/'))).outcome, 'unsafe_url');
  assert.equal(http.request.mock.callCount(), 0);
  assert.equal((await probe(new URL(origin))).outcome, 'unsafe_url');
});
test('a broken manifest blocks even individually valid targets', async t => {
  const w = workspace(t);
  w.put('rules/ok.json', { ...flat, baseUrl: origin });
  const manifest = w.put('index.json', { rules: [{ path: 'rules/ok.json', sha256: '0'.repeat(64) }] });
  t.mock.method(http, 'request', () => { throw new Error('unexpected request'); });
  const result = await command('health', manifest, '--live');
  assert.equal(result.code, 1);
  assert.match(result.out, /digest_mismatch/);
  assert.equal(http.request.mock.callCount(), 0);
});
test('TLS verification stays on, failures are classified without dialing', async t => {
  t.mock.method(https, 'request', (url, options) => {
    assert.equal(options.rejectUnauthorized, true);
    throw new Error('stop');
  });
  await probe(new URL(flat.baseUrl));
  assert.equal(https.request.mock.callCount(), 1);
  for (const code of ['UNABLE_TO_VERIFY_LEAF_SIGNATURE', 'CERT_HAS_EXPIRED', 'ERR_TLS_CERT_ALTNAME_INVALID'])
    assert.equal(failure(code, true), 'tls_missing_intermediate_or_cert_error');
  assert.equal(failure('ECONNRESET', true), 'tls_sni_reset');
  assert.equal(failure('ENOTFOUND'), 'dns_error');
  assert.equal(failure('ETIMEDOUT'), 'timeout');
  assert.equal(classify(200, '{', true), 'invalid_payload');
});
test('concurrency cap, POST abstention, and no follow-up after challenge', async t => {
  let active = 0, peak = 0;
  await server(t, (req, res) => {
    peak = Math.max(peak, ++active);
    setTimeout(() => { active--; res.end(req.url === '/challenge' ? 'captcha' : '<html>ok</html>'); }, 15);
  });
  const entry = rule => inspectRule({ ...flat, baseUrl: origin, ...rule });
  const items = Array.from({ length: 4 }, () => entry({}));
  items.push(entry({ usePost: true }), entry({ baseUrl: origin + '/challenge' }));
  await assert.rejects(health(items), /live_required/);
  const rows = await health(items, { live: true });
  assert.equal(peak, 2);
  assert.equal(rows.at(-2).probes[1].outcome, 'post_not_probed');
  assert.equal(rows.at(-1).probes[1].outcome, 'stopped');
  assert.equal(http.request.mock.callCount(), 10);
});
