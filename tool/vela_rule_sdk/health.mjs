import http from 'node:http';
import https from 'node:https';
import { publicAddress, urlError } from './safety.mjs';
import { searchURL } from './templates.mjs';

export function failure(code, handshake = false) {
  if (/CERT|SELF_SIGNED|UNABLE_TO_VERIFY|UNABLE_TO_GET_ISSUER|INVALID_CA|CRL/.test(code))
    return 'tls_missing_intermediate_or_cert_error';
  if (/^(ENOTFOUND|EAI_|ENODATA|ESERVFAIL)/.test(code)) return 'dns_error';
  if (/TIMEDOUT|TIMEOUT/.test(code)) return 'timeout';
  if (handshake && /ECONNRESET|EPROTO|ERR_SSL|ERR_TLS/.test(code)) return 'tls_sni_reset';
  if (code === 'UNSAFE_ADDRESS') return 'unsafe_url';
  return 'network_error';
}

export function classify(status, body, api, type = '') {
  if (/cf-chl-|challenge-platform|captcha|verify (?:that )?you are human|just a moment\.\.\.|人机验证|安全验证|访问验证/i.test(body))
    return 'challenge_detected';
  if (status === 403) return 'http_403_waf';
  if (status < 200 || status >= 300 || !body.trim() || body.includes('\0')) return 'invalid_payload';
  if (api || /\bjson\b/i.test(type)) {
    try {
      const parsed = JSON.parse(body);
      return parsed && typeof parsed === 'object' ? 'ok' : 'invalid_payload';
    } catch { return 'invalid_payload'; }
  }
  return /<[a-z][\w:-]*(?:\s|\/?>)/i.test(body) ? 'ok' : 'invalid_payload';
}

// One fresh connection per probe. No redirects, cookies, proxy or rule-defined
// transport settings. Node emits lookup before connecting to the chosen IP.
export function probe(target, { timeoutMs = 10000, api = false } = {}) {
  const start = performance.now();
  const timings = { dns: null, tcp: null, tls: null, ttfb: null, total: null };
  const elapsed = () => Math.round((performance.now() - start) * 10) / 10;
  return new Promise(resolve => {
    let req, timer, status, finished = false, secure = false;
    const encrypted = target.protocol === 'https:';
    function finish(outcome) {
      if (finished) return;
      finished = true;
      clearTimeout(timer);
      timings.total = elapsed();
      resolve({ outcome, status: status ?? null, timings });
      req?.destroy();
    }
    if (urlError(target.href)) return finish('unsafe_url');
    timer = setTimeout(() => finish('timeout'), timeoutMs);
    try {
      const transport = encrypted ? https : http;
      const agent = new transport.Agent({ keepAlive: false });
      const connect = agent.createConnection.bind(agent);
      // Attach synchronously, before a fast resolver can emit lookup and
      // before ClientRequest schedules its socket event on the next tick.
      agent.createConnection = (options, callback) => {
        const socket = connect(options, callback);
        socket.once('lookup', (err, ip) => {
          timings.dns = elapsed();
          if (!err && !publicAddress(ip)) {
            socket.destroy();
            finish('unsafe_url');
          }
        });
        socket.once('connect', () => {
          timings.tcp = Math.max(0, +(elapsed() - (timings.dns ?? 0)).toFixed(1));
        });
        if (encrypted) socket.once('secureConnect', () => {
          secure = true;
          timings.tls = Math.max(0, +(elapsed() - (timings.dns ?? 0) - timings.tcp).toFixed(1));
        });
        return socket;
      };
      req = transport.request(target, {
        method: 'GET', agent, autoSelectFamily: false, rejectUnauthorized: true,
        headers: { Accept: api ? 'application/json' : 'text/html,application/xhtml+xml', 'Accept-Encoding': 'identity' },
      });
      req.once('error', error => finish(failure(error.code, encrypted && !secure)));
      req.once('response', response => {
        timings.ttfb = elapsed();
        status = response.statusCode;
        let size = 0;
        const chunks = [];
        response.on('data', chunk => {
          if (finished) return;
          size += chunk.length;
          if (size > 2 * 1024 * 1024) return finish('invalid_payload');
          chunks.push(chunk);
        });
        response.once('error', () => finish('invalid_payload'));
        response.once('aborted', () => finish('invalid_payload'));
        response.once('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          finish(classify(status, text, api, response.headers['content-type']));
        });
      });
      req.end();
    } catch { finish('invalid_payload'); }
  });
}

export async function health(entries, { live, concurrency = 2, timeoutMs = 10000, keyword = 'test' } = {}) {
  if (live !== true) throw new Error('live_required');
  if (!Number.isInteger(concurrency) || concurrency < 1 || concurrency > 6 ||
      !Number.isInteger(timeoutMs) || timeoutMs < 1 || timeoutMs > 120000 ||
      typeof keyword !== 'string' || !keyword || keyword.length > 256) throw new Error('invalid_probe_options');
  const results = entries.map(({ file, diagnostics }) => ({ file, diagnostics, probes: [] }));
  // A broken manifest cannot authorize probes of the files it describes.
  if (entries.some(entry => entry.blocked && /(?:^|\/)index\.json$/i.test(entry.file)))
    return results.map(row => ({ ...row, grade: 'blocked' }));
  let cursor = 0;
  async function worker() {
    while (cursor < entries.length) {
      const i = cursor++, entry = entries[i], row = results[i];
      if (entry.compatLevel === 'incompatible' || !entry.search) { row.grade = 'blocked'; continue; }
      const plan = entry.search;
      let target;
      try { target = searchURL(plan, keyword); }
      catch { row.grade = 'blocked'; row.probes.push({ stage: 'search', outcome: 'unsafe_url' }); continue; }
      const home = new URL(plan.base ?? '/', target);
      const first = await probe(home, { timeoutMs });
      row.probes.push({ stage: 'home', ...first });
      if (plan.method !== 'GET') row.probes.push({ stage: 'search', outcome: 'post_not_probed' });
      else if (['challenge_detected', 'http_403_waf', 'unsafe_url'].includes(first.outcome))
        row.probes.push({ stage: 'search', outcome: 'stopped' });
      else row.probes.push({ stage: 'search', ...await probe(target, { timeoutMs, api: plan.api }) });
      const successes = row.probes.filter(p => p.outcome === 'ok').length;
      row.grade = ['unhealthy', 'partial', 'healthy'][successes];
    }
  }
  await Promise.all(Array.from({ length: concurrency }, worker));
  return results;
}
