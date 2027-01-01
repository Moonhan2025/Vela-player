import { lstatSync, readdirSync } from 'node:fs';
import { basename, join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { isDeepStrictEqual } from 'node:util';
import { schemaSql } from './fixtures.mjs';
import { pixelDiff } from './checks.mjs';
import { requireThat } from './metrics.mjs';

const tables = ['library_series', 'library_episodes', 'source_items', 'media_source_endpoints'];
const schemas = new Map();

// Use SQLite's own metadata, not textual DDL equality. Historical migrations
// can leave extra tables and a different layout of CREATE/ALTER statements.
function describe(db, countCall, metric) {
  const query = sql => { countCall(metric); return db.prepare(sql).all(); };
  const columns = query(`SELECT t.name AS tbl,t.strict,c.cid,c.name,c.type,c."notnull",
      c.dflt_value,c.pk,c.hidden
    FROM pragma_table_list AS t JOIN pragma_table_xinfo(t.name,'main') AS c
    WHERE t.schema='main' AND t.type='table' AND t.name NOT LIKE 'sqlite_%'
    ORDER BY t.name,c.cid`);
  // SQLite numbers FK declarations locally. Preserve composite boundaries and
  // seq within each constraint, independent of the declarations' order.
  const rows = query(`SELECT t.name AS tbl,f.id,f.seq,f."table",f."from",f."to",f.on_update,f.on_delete
    FROM pragma_table_list AS t JOIN pragma_foreign_key_list(t.name,'main') AS f
    WHERE t.schema='main' AND t.type='table' AND t.name NOT LIKE 'sqlite_%'
    ORDER BY t.name,f.id,f.seq`);
  const foreignKeys = [];
  for (const {tbl,id,...mapping} of rows) {
    if (mapping.seq===0) foreignKeys.push({tbl,parts:[]});
    foreignKeys.at(-1).parts.push(mapping);
  }
  // COUNT(*) includes expression keys. Auxiliary rowid/PK columns are not keys.
  const sequenceUnique = query(`SELECT i.name
    FROM pragma_index_list('identity_overrides','main') AS i
    JOIN pragma_index_xinfo(i.name,'main') AS x
    WHERE i."unique"=1 AND i.partial=0 AND x."key"=1
    GROUP BY i.name HAVING count(*)=1 AND max(x.name)='sequence' LIMIT 1`).length===1;
  return { columns, foreignKeys, sequenceUnique };
}

export async function checkSchema(db, countCall, metric = 'query') {
  countCall(metric);
  const version = db.prepare('PRAGMA user_version').get().user_version;
  requireThat([1, 2, 3].includes(version), 'unsupported_schema');
  if (!schemas.has(version)) {
    const { DatabaseSync } = await import('node:sqlite');
    const reference = new DatabaseSync(':memory:');
    try {
      countCall('schemaInit');
      reference.exec(schemaSql(version));
      schemas.set(version, describe(reference, countCall, 'referenceQuery'));
    } finally { reference.close(); }
  }
  const expected = schemas.get(version), actual = describe(db, countCall, metric);
  const required = new Set(expected.columns.map(c => c.tbl));
  requireThat(isDeepStrictEqual(actual.columns.filter(c => required.has(c.tbl)), expected.columns)
    && expected.sequenceUnique && actual.sequenceUnique, 'unsupported_schema');
  const keys = list => list.filter(f=>required.has(f.tbl)).map(f=>JSON.stringify(f)).sort();
  const observed = keys(actual.foreignKeys);
  if (isDeepStrictEqual(observed,keys(expected.foreignKeys))) return {version};
  // The simplified v2 migration fixture lacks this FK. Keep its statistics
  // available, but never certify it or use it to feed a benchmark.
  const withoutFacts = expected.foreignKeys.filter(f=>f.tbl!=='source_item_facts');
  requireThat(version===2 && isDeepStrictEqual(observed,keys(withoutFacts)), 'unsupported_schema');
  return {version,warning:'missing_facts_cascade'};
}

// A closed, self-contained snapshot only. Even readOnly alone can create WAL sidecars.
export async function library(file, countCall) {
  const path = resolve(file);
  const stat = lstatSync(path);
  requireThat(stat.isFile() && stat.nlink === 1 && basename(path).toLowerCase() !== 'vela.db'
    && ['-wal', '-shm', '-journal'].every(s => !lstatSync(path + s, { throwIfNoEntry: false })),
    'standalone_snapshot_required');
  const { DatabaseSync } = await import('node:sqlite');
  const db = new DatabaseSync(pathToFileURL(path).href + '?mode=ro&immutable=1', { readOnly: true });
  try {
    db.exec('PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; PRAGMA temp_store=MEMORY; BEGIN');
    const scalar = sql => {
      countCall('query');
      return Object.values(db.prepare(sql).get())[0];
    };
    const count = sql => scalar('SELECT count(*) FROM ' + sql);
    const {version,warning} = await checkSchema(db, countCall);
    const totals = Object.fromEntries(tables.map(t => [t, count(t)]));
    const errors = {
      integrity: Number(scalar('PRAGMA quick_check(1)') !== 'ok'),
      brokenForeignKeys: count('pragma_foreign_key_check'),
      invalidMetadata: count(`library_series WHERE CASE
        WHEN external_ids IS NULL OR NOT json_valid(external_ids) THEN 1
        WHEN json_type(external_ids) <> 'object' THEN 1
        ELSE EXISTS (SELECT 1 FROM json_each(external_ids) WHERE type <> 'text') END`),
      invalidLocalEndpoints: count(`media_source_endpoints WHERE base_uri IS NULL OR
        (kind='localFile' AND lower(substr(base_uri,1,6)) <> 'file:/')`),
      orphanEpisodes: count(`library_episodes e LEFT JOIN library_series s
        ON s.canonical_id=e.series_id WHERE s.canonical_id IS NULL`),
      orphanSources: count(`source_items i LEFT JOIN media_source_endpoints p
        ON p.endpoint_id=i.endpoint_id WHERE p.endpoint_id IS NULL`),
    };
    // Multiple providers for one episode and historical references can be intentional.
    const review = {
      missingCovers: count("library_series WHERE trim(coalesce(cover_uri,''))=''"),
      duplicateBangumiGroups: count(`(SELECT CASE WHEN json_valid(external_ids)
        THEN trim(json_extract(external_ids,'$.bangumi')) END AS bid
        FROM library_series GROUP BY bid HAVING bid<>'' AND count(*)>1)`),
      unboundSources: count('source_items WHERE series_id IS NULL OR episode_key IS NULL'),
      unresolvedBindings: count(`source_items s LEFT JOIN library_episodes e
        ON e.series_id=s.series_id AND e.episode_key=s.episode_key
        WHERE s.series_id IS NOT NULL AND s.episode_key IS NOT NULL AND e.series_id IS NULL`),
      episodesWithoutDirectSource: count(`library_episodes e WHERE NOT EXISTS (
        SELECT 1 FROM source_items s WHERE e.series_id=s.series_id AND e.episode_key=s.episode_key)`),
      emptyCatalog: Number(totals.library_series === 0),
    };
    return { status: Object.values(errors).some(Boolean) ? 'FAIL'
      : warning || Object.values(review).some(Boolean) ? 'REVIEW' : 'PASS',
      ...(warning?{code:warning}:{}), version, totals, errors, review };
  } finally { db.close(); }
}

export async function visual(a, b, countCall) {
  const files = dir => {
    requireThat(lstatSync(dir).isDirectory(), 'invalid_directory');
    return new Set(readdirSync(dir).filter(name => /\.png$/i.test(name)));
  };
  const left = files(a), right = files(b);
  const names = [...new Set([...left, ...right])].sort();
  requireThat(names.length, 'no_png');
  const items = [];
  for (const name of names) {
    if (!left.has(name) || !right.has(name)) {
      items.push({ name, status: 'FAIL', code: left.has(name) ? 'missing_candidate' : 'missing_baseline' });
      continue;
    }
    const baselinePath = join(a, name), candidatePath = join(b, name);
    try {
      if (![baselinePath, candidatePath].every(p => lstatSync(p).isFile())) {
        items.push({ name, status: 'FAIL', code: 'not_file' });
        continue;
      }
      countCall('pixelDiff');
      const diff = await pixelDiff({ baselinePath, candidatePath });
      items.push({ name, status: diff.changedPixelCount ? 'FAIL' : 'PASS', ...diff });
    } catch (e) {
      items.push({ name, status: 'FAIL', code: e.code ?? 'unreadable' });
    }
  }
  const failed = items.filter(item => item.status === 'FAIL').length;
  return { status: failed ? 'FAIL' : 'PASS', total: items.length, failed, items };
}
