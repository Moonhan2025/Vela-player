import { request } from 'node:http';
import { fileURLToPath } from 'node:url';
import { resolve } from 'node:path';
import { withServer } from './scenario.mjs';

const protocols = ['webdav', 'emby', 'jellyfin'];
const faults = {
  auth_401: 401, http_500: 500, missing_404: 404, redirect_302: 302,
  slow_bytes: 200, timeout: 'deadline', drop_connection: 'ECONNRESET',
};
const host = '127.0.0.1';

// Use a fresh connection per request so a pooled socket reset cannot pass a drop test.
function observe(port, path, headers, deadline) {
  return new Promise(resolveResult => {
    const start = performance.now();
    let connected = false, late = false;
    const req = request({ host, port, path, headers, agent: false,
      method: headers ? 'PROPFIND' : 'GET' });
    const timer = setTimeout(() => { late = true; req.destroy(Error('deadline')); }, deadline);
    const done = result => {
      clearTimeout(timer);
      resolveResult({ ...result, connected, ms: Math.round(performance.now() - start) });
    };
    req.once('socket', s => s.once('connect', () => { connected = true; }));
    req.once('error', e => done({ outcome: late ? 'deadline' : e.code || 'request_error' }));
    req.once('response', res => {
      const parts = [];
      let first;
      res.on('data', chunk => {
        first ??= performance.now();
        parts.push(chunk);
      });
      res.once('error', () => done({ outcome: 'incomplete' }));
      res.once('end', () => done({ outcome: res.statusCode, body: Buffer.concat(parts).toString(),
        location: res.headers.location, chunks: parts.length,
        firstMs: first === undefined ? null : Math.round(first - start) }));
    });
    req.end();
  });
}

export async function noListener(port) {
  return (await observe(port, '/', undefined, 1000)).outcome === 'ECONNREFUSED';
}

export async function matrix(countCall = () => {}) {
  const checks = [];
  const report = { status: 'FAIL', scope: 'mock_http', player: 'NOT_RUN', checks };
  const check = (name, ok, detail = {}) => checks.push({ name, ...detail, status: ok ? 'PASS' : 'FAIL' });
  try {
    await withServer(countCall, async (_, call) => {
      const nas = (action, args) => call('vela_mock_nas', action, args);
      let port;
      try {
        const server = await nas('start');
        port = server.port;
        if (!server.running || !Number.isInteger(port)) throw Error('start');
        const { username, password } = server.credentials;
        const headers = { Depth: '1', Authorization: 'Basic ' + Buffer.from(username + ':' + password).toString('base64') };
        const probe = async (scope, phase, fault = 'none') => {
          countCall('http');
          const dav = scope === 'webdav';
          const path = dav ? '/webdav/' : '/' + scope + '/System/Info/Public';
          const r = await observe(port, path, dav ? headers : undefined, fault === 'timeout' ? 180 : 3000);
          const expected = faults[fault] ?? (dav ? 207 : 200);
          let ok = r.connected && r.outcome === expected;
          if (ok) switch (fault) {
            case 'none':
              if (dav) ok = r.body.includes('<d:multistatus') && r.body.includes('/webdav/');
              else {
                try { ok = JSON.parse(r.body).Id === 'mock-' + scope + '-id'; }
                catch { ok = false; }
              }
              break;
            case 'auth_401': ok = r.body === 'Injected 401'; break;
            case 'http_500': ok = r.body.includes('injected_http_500'); break;
            case 'missing_404': ok = r.body.includes('injected_missing_404'); break;
            case 'slow_bytes':
              ok = r.body === 'vela-slow-stream-chunk-payload' && r.firstMs >= 35 &&
                r.ms >= 115 && r.chunks >= 2;
              break;
            case 'redirect_302':
              ok = r.location === 'http://' + host + ':' + port + path + '?_redirected=1';
              break;
            case 'timeout': ok = r.ms >= 155; break;
          }
          check(phase + '/' + scope, ok, { expected, observed: r.outcome, ms: r.ms,
            ...(fault === 'slow_bytes' && { firstMs: r.firstMs, chunks: r.chunks }) });
          if (fault === 'redirect_302' && ok) {
            countCall('http');
            const follow = await observe(port, path + '?_redirected=1', dav ? headers : undefined, 3000);
            const good = dav ? follow.outcome === 207 && follow.body.includes('<d:multistatus')
              : follow.outcome === 200 && follow.body.includes('mock-' + scope + '-id');
            check(phase + '/follow', good, { observed: follow.outcome });
          }
        };
        for (const scope of protocols) await probe(scope, 'baseline');
        for (const scope of protocols) for (const fault of Object.keys(faults)) {
          const id = scope + '/' + fault;
          const delayMs = fault === 'slow_bytes' ? 150 : fault === 'timeout' ? 3000 : 0;
          const set = await nas('set_fault', { scope, fault, delayMs });
          check(id + '/set', set.scope === scope && set.fault === fault && set.delayMs === delayMs);
          await probe(scope, id + '/target', fault);
          for (const other of protocols) if (scope !== other) await probe(other, id + '/isolated');
          const reset = await nas('set_fault', { scope: 'all', fault: 'none', delayMs: 0 });
          check(id + '/clear', reset.fault === 'none');
          await probe(scope, id + '/recovery');
        }
      } finally {
        const stopped = await nas('stop');
        const status = await nas('status');
        countCall('http');
        report.stopped = stopped.running === false && status.running === false &&
          Number.isInteger(port) && await noListener(port);
        check('cleanup', report.stopped);
      }
    });
    if (report.stopped && checks.every(c => c.status === 'PASS')) report.status = 'PASS';
  } catch {
    report.code = 'network_matrix_interrupted';
    report.hint = 'Check doctor and the last completed probe, then rerun with localhost available.';
  }
  return report;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const result = await matrix();
  console.log(JSON.stringify(result));
  process.exitCode = result.status === 'PASS' ? 0 : 1;
}
