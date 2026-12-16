import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { crc32, deflateSync } from 'node:zlib';

// Use the baseline's own DDL so fixture drift fails at test time.
export function schemaSql(version) {
  const sourcePath = join(import.meta.dirname, '../../apps/vela_desktop/lib/src/storage/vela_sqlite_schema.dart');
  // Isolated agent trials ship the same frozen source next to this module.
  const source = readFileSync(existsSync(sourcePath) ? sourcePath :
    join(import.meta.dirname, 'vela_sqlite_schema.dart'), 'utf8');
  const ddl = ['_schema', '_upgradeToV2', '_upgradeToV3'].slice(0, version).map(key => {
    const sql = source.split("const " + key + " = '''")[1]?.split("'''")[0];
    if (!sql) throw Error('fixture_schema_missing');
    return sql;
  });
  return ddl.join('\n') + (version === 1 ? '\nPRAGMA user_version = 1;' : '');
}

export async function snapshot(file) {
  const { DatabaseSync } = await import('node:sqlite');
  const db = new DatabaseSync(file);
  try {
    db.exec('PRAGMA journal_mode=WAL');
    db.exec(schemaSql(3));
    db.exec(`
      INSERT INTO library_series VALUES ('s','synthetic',NULL,'mock','{"bangumi":"42"}','2026-01-01T00:00:00Z','2026-01-01T00:00:00Z');
      INSERT INTO library_episodes(series_id,episode_key,title,position_ms,duration_ms,completed,updated_at)
        VALUES ('s','1','synthetic',0,100,0,'2026-01-01T00:00:00Z');
      INSERT INTO media_source_endpoints(endpoint_id,kind,display_name,base_uri,read_only,supports_search,supports_browse)
        VALUES ('p','localFile','synthetic','file:///vela-fixture/',1,0,1);
      INSERT INTO source_items(endpoint_id,provider_item_id,kind,series_id,episode_key)
        VALUES ('p','i','localFile','s','1');
    `);
  } finally { db.close(); }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const dir = process.argv[2];
  mkdirSync(dir); // refuse to reuse an existing directory
  await snapshot(join(dir, 'snapshot.db'));
  for (const name of ['base', 'same', 'changed']) {
    const path = join(dir, name);
    mkdirSync(path);
    writeFileSync(join(path, 'home.png'), png([[[1, 2, 3]]]), { flag: 'wx' });
    writeFileSync(join(path, 'player.png'), png([[[1, 2, name === 'changed' ? 4 : 3]]]), { flag: 'wx' });
  }
}

export function png(rows, rgba = false) {
  return rawPng(rows[0].length, rows.length, Buffer.from(rows.flatMap(row => [0, ...row.flat()])), rgba);
}
export function rawPng(width, height, raw, rgba = false) {
  function chunk(name, data) {
    const bytes = Buffer.alloc(data.length + 12);
    bytes.writeUInt32BE(data.length);
    bytes.write(name, 4);
    data.copy(bytes, 8);
    bytes.writeUInt32BE(crc32(bytes.subarray(4, -4)), bytes.length - 4);
    return bytes;
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width, 0);
  header.writeUInt32BE(height, 4);
  header.set([8, rgba ? 6 : 2], 8);
  return Buffer.concat([Buffer.from('89504e470d0a1a0a', 'hex'), chunk('IHDR', header),
    chunk('IDAT', deflateSync(raw)),
    chunk('IEND', Buffer.alloc(0))]);
}
