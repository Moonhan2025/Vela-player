import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import test from 'node:test';
import { routeKazumiPlus } from './lab_source.mjs';

async function start(t) {
  const server = createServer((req, res) => routeKazumiPlus(req, res,
    new URL(req.url, 'https://example.invalid'), '/media/one.mp4', '/media/one.m3u8'));
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => server.close(resolve)));
  return 'http://127.0.0.1:' + server.address().port;
}

test('K1 index variants resolve nested files and reject unknown routes', async t => {
  const origin = await start(t);
  for (const wrapper of ['', 'rules', 'sources', 'items', 'data']) {
    const index = origin + '/plus/' + (wrapper ? wrapper + '/' : '') + 'index.json';
    const doc = await (await fetch(index)).json();
    const entries = wrapper ? doc[wrapper] : doc;
    assert.equal(entries.length, 5);
    for (const entry of entries) {
      const url = new URL(entry.url ?? entry.path ?? entry.file, index);
      assert.equal(url.origin, origin);
      const rule = await (await fetch(url)).json();
      assert.equal(rule.api, 9);
      assert.equal(rule.name, entry.name);
      assert.equal(rule.playMode, 'api');
      if (entry.name === 'script') assert.equal(rule.metadata[0].cUsToMsCrIpT, '');
    }
  }
  assert.equal((await fetch(origin + '/plus/missing.json')).status, 404);
});

test('K1 loopback GET, JSON POST, form chain and unsafe candidate', async t => {
  const origin = await start(t);
  const get = async path => (await fetch(origin + '/plus/' + path)).json();
  const post = (path, type, body) => fetch(origin + '/plus/' + path, {
    method: 'POST', headers: { 'Content-Type': type }, body,
  });
  const { id } = (await get('search?q=Lab')).items[0];
  const { url } = (await get('episodes?id=' + id)).episodes[0];
  const params = new URL(url, origin).searchParams;
  assert.equal((await get('get?id=' + id)).data.url, '/media/one.m3u8');
  const json = await post('post', 'application/json', JSON.stringify(Object.fromEntries(params)));
  assert.equal((await json.json()).data.urls[0].src, '/media/one.mp4');
  const { vid } = (await get('resolve?id=' + id)).data;
  const form = await post('form', 'application/x-www-form-urlencoded', new URLSearchParams({ vid }));
  assert.equal((await form.json()).data.playUrl, '/media/one.mp4');
  assert.equal((await post('post', 'application/json', '{')).status, 400);
  assert.equal(new URL((await get('unsafe')).data.url).hostname, '127.0.0.1');
});
