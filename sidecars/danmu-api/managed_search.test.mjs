// Run from a disposable, hardened sidecar root with production dependencies.
// The test imports the real server factory without starting platform services.
import test from 'node:test';
import assert from 'node:assert/strict';
import {registerHooks} from 'node:module';
import {pathToFileURL} from 'node:url';
import {resolve} from 'node:path';
import {Socket} from 'node:net';
import {once} from 'node:events';
import {channel} from 'node:diagnostics_channel';
import {constants} from 'node:os';
import {setTimeout as delay} from 'node:timers/promises';

const origin = pathToFileURL(resolve('danmu_api/server.js')).href;
const feeds = ['renren','dandan','bilibili','bahamut'];
const format = 'application/vnd.vela.search+ndjson';
const connect = Socket.prototype.connect;
Socket.prototype.connect = function (...args) {
  const opts = Array.isArray(args[0]) ? args[0][0] : args[0];
  assert.equal(opts.host, '127.0.0.1', 'fixture network restricted to loopback');
  return connect.apply(this, args);
};
process.env = {
  NODE_TEST_CONTEXT:process.env.NODE_TEST_CONTEXT,
  SOURCE_ORDER:feeds.join(','), VELA_ADMIN_TOKEN:'isolated-fixture',
  USE_BANGUMI_DATA:'false', DANMU_API_SOURCE_TIMEOUT_MS:'3500',
  LOCAL_CACHE:'false', LOG_LEVEL:'error',
};
registerHooks({load(url, context, next) {
  const loaded = next(url, context);
  if (url !== origin) return loaded;
  let code = Buffer.from(loaded.source).toString('utf8');
  const startup = code.indexOf('\nstartServer().catch(');
  assert.ok(startup > 0);
  code = code.slice(0,startup).replace('\ncheckAndCopyConfigFiles();','')
    .replace('\nloadEnv();','');
  return {...loaded, source:code + '\nexport {createServer};'};
}});
const {createServer} = await import(origin);
const {getSourceMetaByKey} = await import(new URL('./sources/registry.js',origin));
const {globals} = await import(new URL('./configs/globals.js',origin));
const {addAnime} = await import(new URL('./utils/cache-util.js',origin));
const api = await import(new URL('./apis/dandan-api.js',origin));
const safeCodes = new Set([...Object.keys(constants.errno), 'INJECTED', 'ABORT_ERR',
  'UND_ERR_SOCKET', 'UND_ERR_ABORTED', 'UND_ERR_CLOSED', 'UND_ERR_DESTROYED',
  'UND_ERR_CONNECT_TIMEOUT', 'UND_ERR_HEADERS_TIMEOUT', 'UND_ERR_BODY_TIMEOUT',
  'Error', 'TypeError', 'AbortError', 'TimeoutError']);
const safeCode = e => safeCodes.has(e?.code) ? e.code : safeCodes.has(e?.name) ? e.name : 'unknown';
let epoch = 0;
async function exercise(t, slow, mode='stream') {
  if (mode==='filter') {
    process.env.ENABLE_ANIME_EPISODE_FILTER='true';
    process.env.ANIME_TITLE_FILTER='Fixture';
  }
  const current=()=>api.getVelaAdminSourcesSnapshot().sources.find(e=>e.sourceKey===slow);
  const initial=current();
  const app = createServer();
  const gate = Promise.withResolvers();
  const fast = Promise.withResolvers();
  const visits = [], handled = [];
  const key = 'Fixture' + (++epoch);
  const start = performance.now(), trace = [], sockets = [], stop = new AbortController();
  const mark = stage => trace.push([(performance.now()-start).toFixed(2), stage]);
  const incoming = channel('http.server.request.start');
  let requests = 0, dispatches = 0, attempts = 0;
  const arrival = ({server,socket,response}) => {
    if (server !== app && socket?.server !== app) return;
    const n = ++requests;
    mark('request:'+n);
    response.once('close',()=>mark('responseClose:'+n));
  };
  async function fetch(input, options) {
    const n = ++attempts;
    mark('fetch.pending:'+n);
    try {
      const res = await globalThis.fetch(input,{...options,signal:stop.signal});
      mark('fulfilled:'+n+':'+res.status);
      return res;
    } catch (e) {
      const code = safeCode(e), cause = safeCode(e?.cause);
      const label = (stop.signal.aborted?'cleanup.rejected:':'rejected:')+n+':'+code+':'+cause;
      mark(label);
      throw Object.assign(new Error(label),{code,cause:{code:cause}});
    }
  }
  gate.promise.then(()=>mark('slow.release'));
  const ids = new Map(feeds.map((s,i)=>[s,1000 + epoch*10 + i]));
  const collision = mode.startsWith('collision') || mode==='cross-other' || mode==='cross-cache' || mode==='cross-prior';
  if (collision) ids.set(slow,ids.get('renren'));
  let earlyId, episode, ordinaryId;
  const cache=await import(new URL('./utils/cache-util.js',origin));
  const shared='https://fixture.invalid/'+ids.get('renren')+'/renren';
  const ordinary=()=>{
    const details=new Map();
    assert.equal(addAnime({animeId:91919,bangumiId:'91919',animeTitle:'Plain',
      source:'other',links:[{url:shared,title:'Episode 1'}]},details),true);
    return [...details.values()][0].links[0].id;
  };
  if(mode==='cross-url') ordinaryId=ordinary();
  if(mode==='pressure'){
    const original=new Map(cache.velaSelections);
    t.after(()=>{cache.velaSelections.clear();for(const [id,l] of original) cache.velaSelections.set(id,l);});
    cache.velaSelections.clear();
    for(let i=0;i<511;i++) cache.velaSelections.set('slot'+i,{
      bytes:1,detail:{links:[]},valid:()=>true,until:Date.now()+10000});
  }
  if (mode==='disabled' || mode==='reenable') {
    api.toggleVelaAdminSource(slow,false);
    t.after(()=>api.toggleVelaAdminSource(slow,true));
  }
  t.after(()=>api.resetVelaAdminSourceBreakers());
  for (const feed of feeds) {
    const meta = getSourceMetaByKey(feed);
    meta.instance.search = async () => {
      visits.push(feed);
      mark('source:'+feed);
      if (mode==='reenable' && feed==='bilibili') await gate.promise;
      if (feed === slow && !['collision-late','cross-cancel','cross-throw'].includes(mode)) {
        await gate.promise;
        if (mode === 'limit' && visits.filter(s=>s===slow).length===1) throw new Error('status: 429');
        if (mode === 'empty') return [];
        if (mode === 'failure') throw new Error('temporary outage');
      }
      return [{animeId:ids.get(feed)}];
    };
    meta.handleAdapter = async (_, raw, title, hits, details) => {
      if (['collision-late','cross-cancel','cross-throw'].includes(mode) && feed===slow) {
        await gate.promise;
        if(mode==='cross-throw') throw new Error('status: 429');
      }
      if (mode==='handler' && feed===slow && visits.filter(s=>s===slow).length===1) {
        throw new Error('status: 429');
      }
      if (raw.length === 0) return;
      const animeId = ids.get(feed);
      const row = {animeId, bangumiId:String(animeId), animeTitle:title, source:feed, episodeCount:1};
      const links = [{title:mode==='cross-edit'?title:'Episode 1',url:'https://fixture.invalid/'+animeId+'/'+feed}];
      addAnime({...row, links},details);
      hits.push(row);
      handled.push(feed);
      mark('handled:'+handled.length);
      if (handled.length === (mode==='reenable'?2:3)) fast.resolve();
    };
  }
  app.on('connection',socket=>{
    mark('connection');
    sockets.push(new Promise(resolve=>socket.once('close',resolve)));
  });
  app.prependListener('request',()=>mark('dispatch:'+(++dispatches)));
  incoming.subscribe(arrival);
  t.after(async () => {
    mark('teardown');
    gate.resolve();
    stop.abort();
    try {
      const closed = once(app,'close');
      app.close();
      app.closeAllConnections();
      await closed;
      await Promise.all(sockets);
      mark('closed');
    } finally {
      incoming.unsubscribe(arrival);
      console.log('C2',key,mode,JSON.stringify(trace));
    }
  });
  app.listen(0,'127.0.0.1');
  await once(app,'listening');
  mark('listening');
  const base = 'http://127.0.0.1:'+app.address().port+'/api/v2/';
  const url = base+'search/anime?keyword='+key;
  const opt = {headers:{accept:mode==='legacy'?'application/json':format}};
  if (mode==='cross-prior') {
    const slowMeta=getSourceMetaByKey(slow);
    const saved=slowMeta.instance.search;
    slowMeta.instance.search=async()=>[{animeId:ids.get(slow)}];
    assert.equal((await (await fetch(url)).json()).animes.length,3);
    slowMeta.instance.search=saved;
    visits.length=0;handled.length=0;
  }
  const reply = fetch(url, opt);
  let received = false;
  reply.then(()=>{received=true;},()=>{received=true;});
  const startup = mode==='cross-prior' ? delay(100,'prior100') :
    Promise.race([fast.promise.then(()=>'fast'),delay(750,'startup750')]);
  // Only a rejection may preempt the original handler gate.
  mark(await Promise.race([startup,reply.then(()=>startup)]));
  assert.deepEqual(visits,(mode==='disabled'||mode==='reenable')?feeds.filter(s=>s!==slow):feeds);
  assert.equal(handled.length,mode==='reenable'?2:3);
  if (mode==='filter') {
    assert.equal(received,false);
    gate.resolve();
    assert.deepEqual((await (await reply).json()).animes,[]);
    assert.deepEqual((await (await fetch(url,opt)).json()).animes,[]);
    return;
  }
  if (mode==='legacy') {
    assert.equal(received,false);
    gate.resolve();
    assert.equal((await (await reply).json()).animes.length,4);
    return;
  }
  const res = await Promise.race([reply,delay(500).then(()=>null)]);
  mark(res?'response':'response500');
  assert.ok(res,'fast handlers completed but response is buffered');
  assert.equal(res.headers.get('content-type').split(';')[0],format);
  const reader = res.body.pipeThrough(new TextDecoderStream()).getReader();
  let text = '', framed = false;
  async function frame() {
    while (!text.includes('\n')) {
      const part = await reader.read();
      assert.equal(part.done,false);
      text += part.value;
    }
    const end = text.indexOf('\n');
    const line = JSON.parse(text.slice(0,end));
    text = text.slice(end+1);
    if (!framed) { framed=true; mark('firstFrame'); }
    return line;
  }
  if(mode==='pressure'){
    const first=await frame();
    assert.equal(first.kind,'batch');assert.equal(first.animes.length,1);
    const ref=first.animes[0].bangumiId;
    gate.resolve();
    const result=await frame();
    assert.equal(result.kind,'final');
    assert.equal(result.animes.length,1);
    assert.equal(result.partial,true);
    assert.deepEqual(new Set(result.capacitySources),new Set(feeds.filter(f=>f!==first.animes[0].source)));
    assert.equal((await (await fetch(base+'bangumi/'+ref)).json()).success,true);
    for(const [id,l] of cache.velaSelections) if(id.startsWith('slot')) l.until=0;
    const retry=(await (await fetch(url,opt)).text()).trim().split(String.fromCharCode(10)).map(s=>JSON.parse(s));
    assert.equal(retry.at(-1).animes.length,4);
    assert.equal(retry.at(-1).partial,undefined);
    assert.equal((await (await fetch(base+'bangumi/'+ref)).json()).success,true);
    return;
  }
  const early = new Set();
  if (mode==='reenable') {
    api.toggleVelaAdminSource(slow,true);
    gate.resolve();
  }
  for (let i=0;i<3;i++) {
    const batch = await frame();
    assert.equal(batch.kind,'batch');
    const hit = batch.animes[0];
    assert.equal(hit.links,undefined);
    assert.notEqual(hit.source,slow);
    early.add(hit.source);
    const detail = await (await fetch(base+'bangumi/'+hit.bangumiId)).json();
    assert.equal(detail.success,true);
    assert.ok(detail.bangumi.episodes[0].episodeId);
    if (hit.source==='renren') {
      earlyId = hit.bangumiId;
      episode = detail.bangumi.episodes[0].episodeId;
    }
  }
  assert.equal(early.size,3);
  assert.equal(handled.length,3);
  if (mode.startsWith('cross')) {
    if(mode==='cross-url'||mode==='cross-url-after'){
      if(!ordinaryId) ordinaryId=ordinary();
      assert.equal(cache.findAnimeIdByCommentId(ordinaryId)[1],'other');
      assert.notEqual(ordinaryId,Number(episode));
      assert.equal(cache.findAnimeIdByCommentId(Number(episode))[1],'renren');
      assert.equal(cache.findUrlById(Number(episode)),shared);
      assert.equal(cache.findUrlById(ordinaryId),shared);
      mark('reader.cancel'); await reader.cancel(); mark('cancelled'); await delay(80); gate.resolve();return;
    }
    if(mode==='cross-prior') {
      gate.resolve(); await frame();
      const final=await frame();
      assert.equal(final.animes.length,4);
      assert.equal(new Set(final.animes.map(a=>a.bangumiId)).size,4);
      return;
    }
    if(mode==='cross-toggle') {
      api.toggleVelaAdminSource('renren',false);
      api.toggleVelaAdminSource('renren',true);
      assert.equal((await (await fetch(base+'bangumi/'+earlyId)).json()).success,false);
      gate.resolve(); await frame();
      const final=await frame();
      assert.ok(final.animes.every(a=>a.source!=='renren'));
      return;
    }
    if (['cross-cancel','cross-throw'].includes(mode)) {
      const stats=()=>api.getVelaAdminSourcesSnapshot().sources.find(e=>e.sourceKey===slow);
      const previous=stats();
      mark('reader.cancel'); await reader.cancel(); mark('cancelled'); await delay(90); gate.resolve(); await delay(120);
      assert.equal(stats().hitCount,previous.hitCount);
      assert.deepEqual(stats(),initial);
      assert.equal(globals.lastSelectMap.has(key),false);
      return;
    }
    if (mode==='cross-cache') {
      gate.resolve();
      await frame();
      assert.equal((await frame()).animes.length,4);
      const legacy = await (await fetch(url)).json();
      assert.equal(visits.length,8);
      assert.equal(legacy.animes.length,3);
      assert.ok(legacy.animes.every(a=>!a.bangumiId.startsWith('vl1.')));
      return;
    }
    if (mode==='cross-limit') {
      const {findUrlById}=await import(new URL('./utils/cache-util.js',origin));
      const before=findUrlById(Number(episode));
      assert.ok(before);
      for(let n=0;n<=globals.MAX_ANIMES;n++) addAnime({animeId:900000+n,
        bangumiId:String(900000+n),animeTitle:'Other',source:'dandan',
        links:[{url:'https://fixture.invalid/fill'+n,title:'Episode 2'}]});
      assert.ok(!globals.animes.some(a=>a.animeId===ids.get('renren')));
      assert.equal(findUrlById(Number(episode)),before);
    } else {
      for(const feed of feeds) getSourceMetaByKey(feed).instance.search=async ()=>
        feed===(mode==='cross-edit'?'renren':slow)?[{animeId:ids.get('renren')}]:[];
      const ordinary=await (await fetch(url+'B')).json();
      assert.equal(ordinary.animes.length,1);
      assert.equal(ordinary.animes[0].source,mode==='cross-edit'?'renren':slow);
    }
    mark('reader.cancel'); await reader.cancel(); mark('cancelled'); await delay(80); gate.resolve(); await delay(80);
    for(let i=0;i<2;i++) {
      const detail=await (await fetch(base+'bangumi/'+earlyId)).json();
      assert.equal(detail.success,true);
      assert.equal(detail.bangumi.episodes[0].episodeId,episode);
    }
    return;
  }
  if (collision) {
    if (mode==='collision-cancel'||mode==='collision-late') {
      mark('reader.cancel'); await reader.cancel(); mark('cancelled');
      await delay(70);
    }
    gate.resolve();
    if (mode==='collision') {
      let end = await frame();
      if (end.kind==='batch') end = await frame();
      assert.equal(end.kind,'final');
      assert.equal(end.animes.length,4);
      const second = end.animes.find(row=>row.source===slow);
      assert.notEqual(second.bangumiId,earlyId);
      const other = await (await fetch(base+'bangumi/'+second.bangumiId)).json();
      assert.equal(other.success,true);
      assert.notEqual(other.bangumi.episodes[0].episodeId,episode);
      assert.equal(end.animes.find(row=>row.source==='renren').bangumiId,earlyId);
    }
    await delay(100);
    const detail = await (await fetch(base+'bangumi/'+earlyId)).json();
    assert.equal(detail.success,true);
    assert.equal(detail.bangumi.episodes[0].episodeId,episode);
    if (mode !== 'collision') {
      assert.equal(globals.animes.some(a=>a.animeId===ids.get(slow) && a.source===slow),false);
      assert.equal(globals.episodeIds.some(e=>e.url==='https://fixture.invalid/'+ids.get(slow)+'/'+slow),false);
    }
    return;
  }
  if (mode==='cancel') {
    mark('reader.cancel'); await reader.cancel(); mark('cancelled');
    await delay(70);
    gate.resolve();
    await delay(100);
    assert.equal(handled.length,3);
    return;
  }
  if (mode==='reenable') {
    const end = await frame();
    assert.equal(end.kind,'final');
    gate.resolve();
    await (await fetch(url,opt)).text();
    assert.equal(visits.filter(s=>s===slow).length,1);
    return;
  }
  if (mode==='reset') api.resetVelaAdminSourceBreakers(slow);
  if (mode==='toggle') {
    api.toggleVelaAdminSource(slow,false);
    api.toggleVelaAdminSource(slow,true);
  }
  if (mode!=='timeout') gate.resolve();
  if (mode==='stream') assert.equal((await frame()).animes[0].source,slow);
  const result = await frame();
  assert.equal(result.kind,'final');
  assert.equal(result.success,true);
  assert.equal(result.animes.length,mode==='stream'?4:3);
  if (['empty','disabled','stream'].includes(mode)) assert.equal(result.partial,undefined);
  if (['reset','toggle','failure','timeout'].includes(mode)) {
    assert.equal(result.partial,true);
    assert.equal(result.timedOut,mode==='timeout');
    assert.deepEqual(result.failedSources,[slow]);
    assert.equal(handled.length,3);
  }
  if (mode==='stream') {
    const fresh = await (await fetch(url,opt)).json();
    assert.equal(fresh.animes.length,4);
    assert.equal(visits.length,4);
  }
  if (mode==='limit' || mode==='handler') {
    assert.equal(result.partial,true);
    assert.deepEqual(result.failedSources,[slow]);
    assert.equal(result.timedOut,false);
    assert.deepEqual(result.rateLimitedSources,[slow]);
    const retry = await (await fetch(url,opt)).text();
    assert.equal(visits.filter(s=>s===slow).length,2);
    assert.equal(JSON.parse(retry.trim().split(String.fromCharCode(10)).pop()).animes.length,4);
  }
  assert.equal((await reader.read()).done,true);
}
for (const slow of feeds) {
  test('committed episodes before '+slow,{timeout:5200},t=>exercise(t,slow));
}
for(const mode of ['cross-url','cross-url-after','pressure','cross-cache','cross-prior','cross-toggle','cross-throw','cross-other','cross-edit','cross-limit','cross-cancel','legacy','cancel','limit','disabled','empty','failure','reset','toggle','timeout','handler','collision','collision-cancel','collision-late','reenable','filter']){
  test(mode,{timeout:5200},t=>exercise(t,'bahamut',mode));
}
