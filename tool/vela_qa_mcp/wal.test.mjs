import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { spawnSync } from 'node:child_process';
import { DatabaseSync } from 'node:sqlite';
import * as fixtures from './fixtures.mjs';
import { crosscheck } from './snapshot.mjs';

const dir = mkdtempSync(join(tmpdir(), 'vela-library-'));
test.after(() => rmSync(dir, { recursive: true, force: true }));
const path = name => join(dir, name + '.db');

function cli(command, file) {
  const r = spawnSync(process.execPath, ['dev.mjs', command, file], {
    cwd: import.meta.dirname, encoding: 'utf8', timeout: 20000, windowsHide: true,
  });
  assert.ifError(r.error);
  const report = JSON.parse(r.stdout);
  assert.equal(r.status, { PASS: 0, FAIL: 1, REVIEW: 2 }[report.status]);
  return report;
}

function change(file, sql) {
  const db = new DatabaseSync(file);
  try { db.exec(sql); } finally { db.close(); }
}

const file = path('original');
await fixtures.snapshot(file);
const main = readFileSync(file);
const writer = new DatabaseSync(file);
let wal, pending;
try {
  writer.exec(`PRAGMA wal_autocheckpoint=0;
    UPDATE library_series SET cover_uri='new';
    INSERT INTO library_series VALUES ('t','synthetic',NULL,'mock','{"bangumi":"42"}','0','0');`);
  wal = readFileSync(file + '-wal');
  writer.exec(`PRAGMA cache_size=2; BEGIN; UPDATE library_series SET cover_uri=hex(zeroblob(100000));`);
  pending = readFileSync(file + '-wal');
  assert.ok(pending.length > wal.length);
  writer.exec('ROLLBACK');
} finally { writer.close(); }

function pair(name, data, db = main) {
  const f = path(name);
  writeFileSync(f, db, { flag: 'wx' });
  writeFileSync(f + '-wal', data, { flag: 'wx' });
  const result = cli('crosscheck', f);
  assert.deepEqual(readFileSync(f), db);
  assert.deepEqual(readFileSync(f + '-wal'), data);
  return result;
}

test('DT-01 WAL contains two committed transactions and one duplicate group', () => {
  const r = pair('complete', wal);
  assert.equal(r.status, 'REVIEW');
  assert.equal(r.independently.duplicateBangumiGroups, 1);
  assert.equal(r.audit.review.duplicateBangumiGroups, 1);
  assert.equal(r.agree && r.unchanged && r.includedWal, true);
  assert.equal(r.wal.verified, true);
  assert.equal(r.wal.includedCommits, 2);
  assert.equal(r.wal.includedFrames, r.wal.frames);
});

for (const [name, bytes] of [
  ['truncated', wal.subarray(0, -1)],
  ['checksum', Buffer.from(wal).fill(wal.at(-1) ^ 1, wal.length - 1)],
  ['header', Buffer.from(wal).fill(0, 0, 4)],
  ['junk', Buffer.from('junk')],
]) test('DT-01 rejects damaged WAL ' + name, () => {
  const r = pair(name, bytes);
  assert.equal(r.status, 'FAIL');
  assert.equal(r.includedWal, false);
  assert.equal(r.wal.present, true);
  assert.equal(r.wal.verified, false);
  assert.equal(r.unchanged, true);
});

test('DT-01 empty WAL is present without any recovered commit', () => {
  const r = pair('empty', Buffer.alloc(0));
  assert.equal(r.includedWal, false);
  assert.equal(r.wal.present, true);
  assert.equal(r.wal.includedCommits, 0);
  assert.equal(r.status, 'PASS');
});

test('DT-01 normal spill pages do not become committed rows', () => {
  const r = pair('pending', pending);
  assert.equal(r.status, 'REVIEW');
  assert.ok(r.wal.frames > r.wal.includedFrames);
  assert.equal(r.wal.verified, false);
  assert.equal(r.wal.includedCommits, 2);
  assert.equal(r.independently.duplicateBangumiGroups, 1);
});

test('DT-01 structurally compatible but unproven WAL pairing cannot pass', async () => {
  const f = path('other');
  await fixtures.snapshot(f);
  change(f, "UPDATE library_series SET cover_uri='other'");
  const firstCommit = wal.subarray(0, 32 + 24 + wal.readUInt32BE(8));
  const r = pair('mismatch', firstCommit, readFileSync(f));
  assert.equal(r.status, 'REVIEW');
  assert.equal(r.wal.pairing, 'unconfirmed');
  assert.equal(r.audit.status, 'PASS');
});

test('DT-01 an unconfirmed pair never reaches a benchmark callback', async () => {
  const f = path('no-bench');
  writeFileSync(f, main);
  writeFileSync(f + '-wal', wal);
  await assert.rejects(crosscheck(f, undefined, () => assert.fail('unverified export')),
    /wal_pairing_unconfirmed/);
});

test('DT-01 detects source modification during private snapshot processing', async () => {
  const f = path('changed');
  writeFileSync(f, main);
  const r = await crosscheck(f, undefined, () => writeFileSync(f, Buffer.alloc(0)));
  assert.equal(r.status, 'FAIL');
  assert.equal(r.unchanged, false);
});

for (const [name, sql] of [
  ['missing-column', 'ALTER TABLE library_series DROP COLUMN original_title'],
  ['missing-table', 'DROP TABLE series_preferences'],
  ['unknown-version', 'PRAGMA user_version=99'],
  ['wrong-type', 'ALTER TABLE library_series DROP COLUMN original_title; ALTER TABLE library_series ADD COLUMN original_title INTEGER'],
  ['missing-fk', `PRAGMA foreign_keys=OFF;
    CREATE TABLE loose(
      endpoint_id TEXT, provider_item_id TEXT, kind TEXT NOT NULL,
      locator TEXT, series_id TEXT, episode_key TEXT, last_seen_scan_id TEXT,
      PRIMARY KEY(endpoint_id, provider_item_id)) STRICT;
    INSERT INTO loose SELECT * FROM source_items;
    DROP TABLE source_items; ALTER TABLE loose RENAME TO source_items;`],
  ['nulls', `PRAGMA foreign_keys=OFF;
    CREATE TABLE loose AS SELECT * FROM library_series;
    DROP TABLE library_series; ALTER TABLE loose RENAME TO library_series;
    UPDATE library_series SET external_ids=NULL;
    CREATE TABLE loose AS SELECT * FROM media_source_endpoints;
    DROP TABLE media_source_endpoints; ALTER TABLE loose RENAME TO media_source_endpoints;
    UPDATE media_source_endpoints SET base_uri=NULL;`],
]) test('DT-03 rejects ' + name + ' for both audit commands', () => {
  const f = path(name);
  writeFileSync(f, main);
  change(f, sql);
  for (const cmd of ['library', 'crosscheck']) {
    const r = cli(cmd, f);
    assert.equal(r.status, 'FAIL', cmd);
    assert.equal(r.code, 'unsupported_schema', cmd);
  }
});

// The migration-test v2 fixture omits a cascade present in the actual v2 upgrade.
// Retain the unmodified historical fixture as a separate negative control.
for (const [version,legacy] of [[1,false],[2,false],[2,true],[3,false]]) test('DT-03 ' +
  (legacy?'reviews simplified historical fixture v':'accepts complete v') + version + ' and preserves catalog semantics', () => {
  const f = path((legacy?'legacy-v':'v') + version);
  if (version === 3) writeFileSync(f, main);
  else {
    const [source, key] = version === 1 ? ['m2_sqlite_v2_w2a_test.dart', '_v1'] :
      ['m3_w2a_storage_test.dart', '_v2Schema'];
    const ddl = version===2 && !legacy ? fixtures.schemaSql(2) : readFileSync(join(import.meta.dirname, '../../apps/vela_desktop/test', source), 'utf8')
      .split("const " + key + " = '''")[1].split("'''")[0];
    change(f, ddl + `
      CREATE TABLE legacy_migration(completed_us INTEGER PRIMARY KEY) STRICT;
      INSERT INTO library_series VALUES ('s','synthetic',NULL,'mock','{"bangumi":"42"}','0','0');
      INSERT INTO library_episodes(series_id,episode_key,title,position_ms,duration_ms,completed,updated_at)
        VALUES ('s','1','synthetic',0,100,0,'0');
      INSERT INTO media_source_endpoints(endpoint_id,kind,display_name,base_uri,read_only,supports_search,supports_browse)
        VALUES ('p','localFile','synthetic','file:///vela-fixture/',1,0,1);
      INSERT INTO source_items(endpoint_id,provider_item_id,kind,series_id,episode_key)
        VALUES ('p','i','localFile','s','1');`);
  }
  change(f, `INSERT INTO source_items(endpoint_id,provider_item_id,kind,series_id,episode_key)
    VALUES ('p','second','localFile','s','1')`);
  for (const cmd of ['library', 'crosscheck']) {
    const r = cli(cmd, f);
    assert.equal(r.status, legacy?'REVIEW':'PASS', cmd + ' ' + r.code);
    if(legacy)assert.equal(r.code,'missing_facts_cascade');
    assert.equal((r.audit ?? r).totals.source_items, 2);
    assert.equal((r.audit ?? r).version, version);
  }
  change(f, 'DELETE FROM source_items');
  assert.equal(cli('crosscheck', f).status, 'REVIEW');
  change(f, 'DELETE FROM library_episodes; DELETE FROM library_series; DELETE FROM media_source_endpoints');
  assert.equal(cli('library', f).review.emptyCatalog, 1);
});

const fk = 'FOREIGN KEY(endpoint_id, provider_item_id)\n    REFERENCES source_items(endpoint_id, provider_item_id) ON DELETE CASCADE';
const unique = 'sequence INTEGER NOT NULL UNIQUE';
const variants = [
  ['no-unique', sql=>sql.replace(unique,'sequence INTEGER NOT NULL')],
  ['ordinary-index',sql=>sql.replace(unique,'sequence INTEGER NOT NULL')+
    '; CREATE INDEX ordinary ON identity_overrides(sequence)'],
  ['partial',sql=>sql.replace(unique,'sequence INTEGER NOT NULL')+
    '; CREATE UNIQUE INDEX partial ON identity_overrides(sequence) WHERE sequence>0'],
  ['multi',sql=>sql.replace(unique,'sequence INTEGER NOT NULL')+
    '; CREATE UNIQUE INDEX multi ON identity_overrides(sequence,kind)'],
  ['expression',sql=>sql.replace(unique,'sequence INTEGER NOT NULL')+
    '; CREATE UNIQUE INDEX expr ON identity_overrides(sequence,lower(kind))'],
  ['equivalent',sql=>sql.replace(unique,'sequence INTEGER NOT NULL')+
    '; CREATE UNIQUE INDEX alternate ON identity_overrides(sequence DESC)', 'REVIEW'],
  ['extra-table',sql=>sql+'; CREATE TABLE old_x(id TEXT REFERENCES library_series(canonical_id)) STRICT','REVIEW'],
  ['missing-cascade',sql=>sql.replace(',\n  '+fk,'' )],
  ['wrong-action',sql=>sql.replace(fk,fk.replace('CASCADE','RESTRICT'))],
  ['wrong-columns',sql=>sql.replace(fk,fk.replace('REFERENCES source_items(endpoint_id, provider_item_id)',
    'REFERENCES source_items(provider_item_id, endpoint_id)'))],
  ['split',sql=>sql.replace(fk,'FOREIGN KEY(endpoint_id) REFERENCES source_items(endpoint_id) ON DELETE CASCADE,'+
    'FOREIGN KEY(provider_item_id) REFERENCES source_items(provider_item_id) ON DELETE CASCADE')],
];
for(const [name,mutate,status='FAIL'] of variants) test('DT03 empty schema '+name,()=>{
  const f=path('constraint-'+name), sql=fixtures.schemaSql(3).replaceAll('\r','');
  const altered=mutate(sql);
  assert.notEqual(altered,sql);
  change(f,altered);
  for(const cmd of ['library','crosscheck']){
    const r=cli(cmd,f);
    assert.equal(r.status,status,cmd+' '+r.code);
    if(status==='FAIL')assert.equal(r.code,'unsupported_schema');
    else assert.equal((r.audit??r).review.emptyCatalog,1);
  }
});
for(const version of [1,2])test('DT03 v'+version+' missing sequence uniqueness',()=>{
  const f=path('no-unique-v'+version);
  change(f,fixtures.schemaSql(version).replace(unique,'sequence INTEGER NOT NULL'));
  for(const cmd of ['library','crosscheck'])assert.equal(cli(cmd,f).code,'unsupported_schema');
});
