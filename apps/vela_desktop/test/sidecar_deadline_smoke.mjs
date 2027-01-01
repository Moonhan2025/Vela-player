// Run with the staged Node executable from a disposable preview's danmu_api
// directory. Only the three providers are simulated. Use the shipped search,
// timeout, breaker and management code without loading an installed .env.
import assert from 'node:assert/strict';
import net from 'node:net';
import { pathToFileURL } from 'node:url';
import { resolve } from 'node:path';

net.Socket.prototype.connect = () => { throw Error('offline fixture'); };
process.env.VELA_OUTBOUND_PROXY_URL = 'socks5h://fixture.invalid:1234';
delete process.env.DANMU_API_SOURCE_TIMEOUT_MS;
const load = path => import(pathToFileURL(resolve('danmu_api', path)).href);
const { Globals, globals } = await load('configs/globals.js');
const api = await load('apis/dandan-api.js');
const { getSourceMetaByKey } = await load('sources/registry.js');
const http = await load('utils/http-util.js');
assert.equal(http.getVelaOutboundProxyUrl(), process.env.VELA_OUTBOUND_PROXY_URL);
assert.equal(http.getOutboundAgentForUrl(new URL('http://localhost/')), undefined);

const order = ['renren', 'animeko', 'bahamut'];
Globals.init({ SOURCE_ORDER: order.join(',') });
globals.enableAnimeEpisodeFilter = false;
assert.deepEqual(globals.sourceOrderArr, order);
let attempts = 0;
for (const [i, source] of order.entries()) {
  const meta = getSourceMetaByKey(source);
  meta.instance.search = async () => {
    if (source === 'bahamut') {
      attempts++;
      return new Promise(() => {});
    }
    if (source === 'animeko') {
      return Promise.reject(Error('primary timeout')).catch(() => [{ id: i + 1 }]);
    }
    return [{ id: i + 1 }];
  };
  meta.handleAdapter = async (_, data, title, list) => list.push({
    animeId: data[0].id, bangumiId: String(data[0].id), animeTitle: title, source, episodeCount: 1,
  });
}

for (const [index, state] of ['timeout', 'cooldown', 'cooldown'].entries()) {
  const url = new URL('http://localhost/api/v2/search/anime');
  url.searchParams.set('keyword', '黑暗召唤师在地下恋爱中' + index);
  const started = Date.now();
  const watchdog = setTimeout(() => process.exit(2), 8000);
  const response = await api.searchAnime(url);
  const rows = (await response.json()).animes;
  clearTimeout(watchdog);
  const elapsed = Date.now() - started;
  const status = api.getVelaAdminSourcesSnapshot().sources[2];
  assert.deepEqual(rows.map(row => row.source), order.slice(0, 2));
  assert.equal(status.state, state);
  assert.equal(attempts, Math.min(index + 1, 2));
  assert.ok(index === 2 ? elapsed < 1000 : elapsed >= 5900 && elapsed < 8000);
  console.log({ elapsed, providers: rows.map(row => row.source), bahamut: status.state });
}
