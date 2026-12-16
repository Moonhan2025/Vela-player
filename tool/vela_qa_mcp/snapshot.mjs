import { copyFileSync, existsSync, lstatSync, mkdtempSync, mkdirSync, readFileSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { sha } from './evidence.mjs';
import { checkSchema, library } from './audit.mjs';
import { requireThat } from './metrics.mjs';

// A rebuilt WAL index gives SQLite's checksum-validated commit frontier. Compare
// it to physical frame boundaries BEFORE using any rows. Never copy -shm, which
// could make SQLite trust an old frontier. Only checkpoint the disposable copy.
function recoverWal(path, all) {
  const data = existsSync(path) ? readFileSync(path) : null;
  const wal = {
    present: data !== null, bytes: data?.length ?? 0, verified: null,
    frames: 0, includedFrames: 0, includedCommits: 0,
    pairing: data?.length ? 'unconfirmed' : 'not_applicable',
  };
  if (!data?.length) return wal;
  const fail = code => ({ ...wal, verified: false, code });
  if (data.length < 32 || ![0x377f0682, 0x377f0683].includes(data.readUInt32BE(0))
    || data.readUInt32BE(4) !== 3007000) return fail('wal_header');
  const page = data.readUInt32BE(8), stride = 24 + page;
  if (page < 512 || page > 65536 || (page & (page - 1)) || (data.length - 32) % stride)
    return fail('wal_frame_boundary');
  wal.frames = (data.length - 32) / stride;
  let commits = 0, last = 0;
  for (let i = 0; i < wal.frames; i++) {
    const offset = 32 + i * stride;
    // A reused WAL can have stale frames from a previous salt after the new end.
    if (!data.subarray(offset + 8, offset + 16).equals(data.subarray(16, 24))) break;
    if (data.readUInt32BE(offset + 4)) { commits++; last = i + 1; }
  }
  if (all('PRAGMA journal_mode')[0].journal_mode !== 'wal' ||
      all('PRAGMA page_size')[0].page_size !== page) return fail('wal_database_mismatch');
  const { busy, log, checkpointed } = all('PRAGMA wal_checkpoint(PASSIVE)')[0];
  wal.recoveredFrames = log;
  if (busy || log !== last || checkpointed !== last) return fail('wal_commit_mismatch');
  // Pending spill pages, stale tails and a WAL with no confirmed commits cannot
  // be certified by the checkpoint. Only report the confirmed prefix as included.
  wal.includedFrames = last;
  wal.includedCommits = commits;
  wal.verified = last > 0 && last === wal.frames;
  return wal;
}

// Input is an already retired QA clone. SQLite only opens a disposable copy of the
// whole set. Never reuse an SHM index and never checkpoint the source.
export async function crosscheck(file, count=()=>{}, onSealed) {
  const {DatabaseSync,backup}=await import('node:sqlite');
  file=resolve(file);
  const stamp=()=>{
    const parts=[file,file+'-wal'].filter(p=>existsSync(p));
    requireThat(!existsSync(file+'-journal') && (!existsSync(file+'-shm') || parts.length===2)
      && parts.every(p=>lstatSync(p).isFile() && lstatSync(p).nlink===1), 'closed_clone_required');
    return parts.map(p=>sha(p));
  };
  const before=stamp();
  requireThat(before.length && existsSync(file),'missing_snapshot');
  const base=join(import.meta.dirname,'runs');
  mkdirSync(base,{recursive:true});
  const dir=mkdtempSync(join(base,'private-clone-'));
  const raw=join(dir,'raw.db'), out=join(dir,'sealed.db');
  try {
    copyFileSync(file,raw);
    if(before.length===2) copyFileSync(file+'-wal',raw+'-wal');
    requireThat(before[0]===sha(raw) && (before.length===1 || before[1]===sha(raw+'-wal')) &&
      JSON.stringify(before)===JSON.stringify(stamp()), 'snapshot_changed');
    const db=new DatabaseSync(raw);
    const all=sql=>{count('crossQuery');return db.prepare(sql).all();};
    let independently, wal;
    try {
      db.exec('PRAGMA trusted_schema=OFF');
      wal = recoverWal(raw+'-wal', all);
      if (wal.code) return {status:'FAIL',code:wal.code,wal,includedWal:false,
        unchanged:JSON.stringify(before)===JSON.stringify(stamp())};
      db.exec('PRAGMA query_only=ON; BEGIN');
      const {version} = await checkSchema(db, count, 'crossQuery');
      requireThat(all('PRAGMA integrity_check(1)')[0].integrity_check==='ok','integrity_error');
      const series=all('SELECT canonical_id,external_ids FROM library_series');
      const episodes=all(version === 1 ? 'SELECT series_id,episode_key FROM library_episodes' :
        'SELECT series_id,episode_key,season_number FROM library_episodes');
      const sources=all('SELECT series_id,episode_key,endpoint_id,locator FROM source_items');
      const ids=new Set(series.map(s=>s.canonical_id));
      const endpoints=new Set(all('SELECT endpoint_id FROM media_source_endpoints').map(s=>s.endpoint_id));
      const key=r=>JSON.stringify([r.series_id,r.episode_key]);
      const keys=new Set(episodes.map(key)), bound=new Set(sources.map(key));
      const bindings=new Map(), seasons=new Map();
      for(const row of series){
        const id=String(JSON.parse(row.external_ids)?.bangumi??'').trim();
        if(id) bindings.set(id,(bindings.get(id)??0)+1);
      }
      for(const e of episodes) if(e.season_number!=null) {
        if(!seasons.has(e.series_id)) seasons.set(e.series_id,new Set());
        seasons.get(e.series_id).add(e.season_number);
      }
      independently={series:series.length,episodes:episodes.length,refs:sources.length,
        uniqueLocators:new Set(sources.map(s=>s.locator).filter(Boolean)).size,
        duplicateBangumiGroups:[...bindings.values()].filter(n=>n>1).length,
        withoutBangumi:series.length-[...bindings.values()].reduce((a,b)=>a+b,0),
        orphanEpisodes:episodes.filter(e=>!ids.has(e.series_id)).length,
        orphanSources:sources.filter(s=>!endpoints.has(s.endpoint_id)).length,
        unresolvedBindings:sources.filter(s=>s.series_id!=null && s.episode_key!=null && !keys.has(key(s))).length,
        episodesWithoutDirectSource:episodes.filter(e=>!bound.has(key(e))).length,
        multiSeasonSeries:[...seasons.values()].filter(x=>x.size>1).length,
        spKeys:episodes.filter(e=>e.episode_key.startsWith('sp_')).length,
        foreignKeys:all('PRAGMA foreign_key_check').length};
      await backup(db,out);
    } finally { db.close(); }
    const digest=sha(out), audit=await library(out,count);
    const i=independently, {totals,review,errors}=audit;
    const agree=i.series===totals.library_series && i.episodes===totals.library_episodes &&
      i.refs===totals.source_items && i.foreignKeys===errors.brokenForeignKeys &&
      ['duplicateBangumiGroups','unresolvedBindings','episodesWithoutDirectSource'].every(k=>i[k]===review[k]) &&
      ['orphanEpisodes','orphanSources'].every(k=>i[k]===errors[k]);
    if(agree && onSealed) {
      requireThat(!audit.code, audit.code);
      requireThat(!wal.bytes, 'wal_pairing_unconfirmed');
      await onSealed(out,digest);
    }
    const unchanged=sha(out)===digest && JSON.stringify(before)===JSON.stringify(stamp());
    // WAL salts identify an epoch, not the originating database. Even a complete
    // WAL cannot prove its pairing or that the exporter omitted no transactions.
    const status = !agree || !unchanged || audit.status === 'FAIL' ? 'FAIL' :
      wal.bytes || i.withoutBangumi ? 'REVIEW' : audit.status;
    return {status,...(audit.code?{code:audit.code}:{}),agree,unchanged,sha256:digest,wal,
      includedWal:wal.includedCommits>0,independently,audit};
  } finally { rmSync(dir,{recursive:true,force:true}); }
}
