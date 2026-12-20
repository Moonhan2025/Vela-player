part of 'sqlite_library_repository.dart';

const _autoKey = '_vela_auto_bangumi_v1';

bool _serverSeries(LibrarySeriesRecord row) =>
    row.canonicalId.startsWith('emby:') || row.canonicalId.startsWith('jellyfin:');

bool _legacyBangumiCover(LibrarySeriesRecord row) {
  final uri = Uri.tryParse(row.coverUri ?? '');
  if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) return false;
  return uri.host == 'bgm.tv' || uri.host.endsWith('.bgm.tv') ||
      uri.host == 'bangumi.tv' || uri.host.endsWith('.bangumi.tv');
}

// Match IdentityResolutionEngine: latest live decision wins, split before
// merge. Walk backwards from sinks so each ancestor appears exactly once.
// The source row itself keeps its original association for undo.
const _projection = '''
WITH RECURSIVE
merges AS (
  SELECT from_id, to_id, sequence FROM identity_overrides AS m
  WHERE kind='merge' AND reverted_at IS NULL AND sequence=(
    SELECT max(sequence) FROM identity_overrides
    WHERE kind='merge' AND reverted_at IS NULL AND from_id=m.from_id
  )
),
redirects(from_id,root,sequence) AS (
  SELECT from_id,to_id,sequence FROM merges
  WHERE to_id NOT IN (SELECT from_id FROM merges)
  UNION ALL
  SELECT m.from_id,r.root,m.sequence FROM merges m JOIN redirects r ON m.to_id=r.from_id
),
associations AS (
  SELECT i.*, coalesce((
    SELECT to_id FROM identity_overrides
    WHERE kind='split' AND reverted_at IS NULL AND endpoint_id=i.endpoint_id
      AND provider_item_id=i.provider_item_id ORDER BY sequence DESC LIMIT 1
  ),i.series_id) AS base_id FROM source_items i
),
projected_sources AS (
  SELECT a.*, coalesce(r.root,a.base_id) AS resolved_id
  FROM associations a LEFT JOIN redirects r ON r.from_id=a.base_id
)
''';

const _requestedRoot = 'coalesce((SELECT root FROM redirects WHERE from_id=?),?)';

(String, List<Object?>) _pageQuery(LibrarySeriesQuery q) {
  final args = <Object?>[];
  final where = ['s.canonical_id NOT IN (SELECT from_id FROM redirects)'];
  final search = q.search.trim();
  if (search.isNotEmpty) {
    // Literal substring search, including % and _. A former title still
    // locates the surviving series, even when its source is now retired.
    where.add('''s.canonical_id IN (
      SELECT coalesce(r.root,b.canonical_id) FROM library_series b
      LEFT JOIN redirects r ON r.from_id=b.canonical_id
      LEFT JOIN display_overrides d ON d.scope=b.canonical_id
      WHERE instr(lower(b.display_title),lower(?)) OR instr(lower(b.original_title),lower(?))
         OR instr(lower(d.title),lower(?))
         OR EXISTS (SELECT 1 FROM json_each(b.external_ids) a
           WHERE a.key LIKE 'alias%' AND instr(lower(a.value),lower(?)))
      UNION ALL
      SELECT coalesce(r.root,ep.series_id) FROM display_overrides d
      JOIN library_episodes ep ON ep.episode_key=d.scope
      LEFT JOIN redirects r ON r.from_id=ep.series_id
      WHERE instr(lower(d.title),lower(?))
    )''');
    args.addAll([search, search, search, search, search]);
  }
  final filters = [
    if (q.endpointId != null) 'i.endpoint_id=?',
    if (q.protocol != null) 'e.protocol=?',
  ];
  if (filters.isNotEmpty) {
    where.add('''s.canonical_id IN (
      SELECT i.resolved_id FROM projected_sources i
      JOIN media_source_endpoints e ON e.endpoint_id=i.endpoint_id
      WHERE ${filters.join(' AND ')}
    )''');
    args.addAll([?q.endpointId, ?q.protocol?.name]);
  } else {
    // Keep raw rows and progress for a later split. Filter before LIMIT,
    // using the same resolved IDs as the endpoint and protocol filters.
    where.add(r'''(
      json_extract(s.external_ids, '$._vela_split_target_v1') IS NOT '1'
      OR s.canonical_id IN (SELECT resolved_id FROM projected_sources)
    )''');
  }
  final recency = q.order != LibrarySeriesOrder.lastWatched ? '' : '''
    LEFT JOIN (
      SELECT coalesce(r.root,ep.series_id) AS id, max(ep.last_watched_at) AS recent
      FROM library_episodes ep LEFT JOIN redirects r ON r.from_id=ep.series_id
      WHERE ep.last_watched_at IS NOT NULL GROUP BY id
    ) w ON w.id=s.canonical_id
  ''';
  final order = switch (q.order) {
    LibrarySeriesOrder.title => 's.display_title COLLATE NOCASE',
    LibrarySeriesOrder.lastWatched => 'w.recent DESC',
    LibrarySeriesOrder.recentlyAdded => 's.created_at DESC',
  };
  return ('''
    $_projection
    SELECT s.* FROM library_series s $recency
    WHERE ${where.join(' AND ')}
    ORDER BY $order, s.canonical_id LIMIT ? OFFSET ?
  ''', [...args, q.limit + 1, q.offset]);
}

// Fixed-width UTC fractions preserve lexical order at microsecond boundaries.
String? _stamp(DateTime? value) {
  if (value == null) return null;
  final iso = value.toUtc().toIso8601String();
  return value.microsecond == 0 ? iso.replaceFirst('Z', '000Z') : iso;
}

DateTime? _optionalTime(Object? value) => value == null ? null : _time(value);

LibraryEpisodeRecord _episode(SqlRow r) => LibraryEpisodeRecord(
  seriesCanonicalId: r['series_id'] as String,
  episodeKey: r['episode_key'] as String,
  title: r['title'] as String,
  episodeNumber: r['episode_number'] as int?,
  lastPositionMs: r['position_ms'] as int,
  durationMs: r['duration_ms'] as int,
  seasonNumber: r['season_number'] as int?,
  watchedMs: r['watched_ms'] as int?,
  lastWatchedAt: _optionalTime(r['last_watched_at']),
  revision: r['revision'] as int,
  completed: r['completed'] == 1,
  updatedAt: _time(r['updated_at']),
);

SeriesPreference _preference(SqlRow r) => SeriesPreference.fromJson({
  ..._json(r['payload']), 'slotRef': r['slot_ref'],
});

OfflineDanmakuIndexEntry _offlineIndexEntry(
  SqlRow r, {
  DanmakuBindingKey? key,
}) => OfflineDanmakuIndexEntry(
  episode: key ??
      DanmakuBindingKey(
        mediaCanonicalId: r['media_id'] as String,
        episodeKey: r['episode_key'] as String,
      ),
  sourceId: r['source_id'] as String,
  sha256: r['sha256'] as String,
  byteCount: r['byte_count'] as int,
  archivedAt: _time(r['archived_at']),
  bodyVersion: r['body_version'] as int,
  encoding: OfflineDanmakuBodyEncoding.values.byName(r['encoding'] as String),
  lastAccessedAt: _optionalTime(r['last_accessed_at']),
  validatedAt: _optionalTime(r['validated_at']),
  commentCount: r['comment_count'] as int,
  providerKey: r['provider_key'] as String,
  bindingFingerprint: r['binding_fingerprint'] as String,
);

SourceItemFacts _facts(SqlRow r) => SourceItemFacts(
  sourceKey: _key(r)!,
  availability: SourceItemAvailability.values.byName(r['availability'] as String),
  container: r['container'] as String?,
  videoWidth: r['video_width'] as int?,
  videoHeight: r['video_height'] as int?,
  bitrateBps: r['bitrate_bps'] as int?,
  resolutionHint: r['resolution_hint'] as String?,
  fileSizeBytes: r['file_size_bytes'] as int?,
  modifiedAt: _optionalTime(r['modified_at']),
  etag: r['etag'] as String?,
  directPlay: r['direct_play'] == null ? null : r['direct_play'] == 1,
  seasonNumber: r['season_number'] as int?,
  episodeNumber: r['episode_number'] as int?,
  subtitles: [
    for (final t in (jsonDecode(r['subtitles'] as String) as List).cast<SqlRow>())
      RemoteSubtitleTrack(
        trackId: t['id'] as String, format: t['format'] as String,
        language: t['language'] as String?, label: t['label'] as String?,
        isForced: t['forced'] as bool,
      ),
  ],
);

PendingPlaybackReport _report(SqlRow r) => PendingPlaybackReport(
  reportKey: r['report_key'] as String,
  endpointId: r['endpoint_id'] as String,
  providerItemId: r['provider_item_id'] as String,
  seriesCanonicalId: r['series_id'] as String,
  episodeKey: r['episode_key'] as String,
  event: PlaybackReportEvent.values.byName(r['event'] as String),
  positionMs: r['position_ms'] as int,
  durationMs: r['duration_ms'] as int,
  played: r['played'] == 1,
  paused: r['paused'] == 1,
  revision: r['revision'] as int,
  createdAt: _time(r['created_at']),
  updatedAt: _time(r['updated_at']),
);

// A local filesystem path can contain # or %. Only apply URI rules to
// explicit URLs, even if an adapter mislabels a remote item as local.
String? _publicLocator(SourceItemRef item) {
  final value = item.locator;
  if (value == null || !value.contains('://')) return value;
  final uri = Uri.tryParse(value);
  if (uri == null || uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
      (item.kind == MediaSourceKind.localFile && uri.scheme != 'file')) {
    throw const FormatException('Invalid source locator');
  }
  return value;
}

// Independent of SQLite user_version. Keep the marker and every data change
// in the same transaction so a crash always leaves a retryable catalog.
const _classifierVersion = 2;

extension on _View {
  Future<bool> _classified() async {
    if ((await _query("SELECT 1 FROM sqlite_schema WHERE type='table' "
        "AND name='library_meta'")).isEmpty) {
      return false;
    }
    return (await _query("SELECT 1 FROM library_meta WHERE key='local_classifier' "
        "AND value=?", ['$_classifierVersion'])).isNotEmpty;
  }
}

// Keep the CPU-heavy parser (and rare sibling directory probe) off the UI
// isolate. Only send plain rows and roots, never the database or transaction.
Future<String> _classificationPlan(List<SqlRow> rows, Map<String, String> roots) =>
    Isolate.run(() {
      final classifiers = {
        for (final entry in roots.entries)
          entry.key: LocalMediaClassifier.forRoot(entry.value),
      };
      final plan = <List<Object?>>[];
      for (final r in rows) {
        final endpoint = r['endpoint_id'] as String;
        final classifier = classifiers[endpoint];
        final locator = r['locator'] as String;
        if (classifier == null ||
            !isSameOrSubPathKey(localPathKey(locator), localPathKey(roots[endpoint]!))) {
          continue;
        }
        final item = classifier.classifyFile(locator);
        if (item.seriesCanonicalId == r['series_id'] && item.episodeKey == r['episode_key']) {
          continue;
        }
        plan.add([endpoint, r['provider_item_id'], item.seriesCanonicalId,
          item.episodeKey, item.seriesDisplayTitle, item.episodeTitle,
          item.seasonNumber, item.episodeNumber]);
      }
      return jsonEncode(plan);
    });

extension on _Transaction {
  Future<bool> _reclassify({required bool resetAll}) async {
    final roots = <String, String>{
      for (final ep in await endpoints())
        if (ep.protocol == null || ep.protocol == MediaSourceProtocol.localDirectory)
          ep.endpointId: ?endpointRootPath(ep),
    };
    final now = DateTime.now().toUtc();
    final rows = roots.isEmpty ? const <SqlRow>[] : await _query('''
      SELECT endpoint_id,provider_item_id,locator,series_id,episode_key FROM source_items i
      WHERE kind='localFile' AND locator IS NOT NULL AND locator<>''
        AND coalesce(i.series_id,'') NOT GLOB 'local_series_arc_*'
        AND NOT EXISTS (SELECT 1 FROM identity_evidence e WHERE e.origin='local_relink'
          AND i.endpoint_id=e.endpoint_id AND i.provider_item_id=e.provider_item_id)
        AND NOT EXISTS (SELECT 1 FROM identity_overrides o WHERE reverted_at IS NULL
          AND (i.series_id IN (o.from_id,o.to_id) OR
            (i.endpoint_id=o.endpoint_id AND i.provider_item_id=o.provider_item_id)))
      ORDER BY endpoint_id,locator,provider_item_id
    ''');
    if (rows.isNotEmpty) {
      final plan = await _classificationPlan(rows, roots);
      if (plan != '[]') await _movePlan(plan, now);
    }
    if (resetAll) await _resetMatches(now);
    await _query('CREATE TABLE IF NOT EXISTS library_meta('
        'key TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT');
    await _put('library_meta', {'key': 'local_classifier', 'value': '$_classifierVersion'});
    return rows.isNotEmpty || resetAll;
  }

  Future<void> _movePlan(String plan, DateTime now, {int? expected}) async {
      await _query('''
        CREATE TEMP TABLE local_move AS
        SELECT i.endpoint_id,i.provider_item_id,i.series_id AS old_id,i.episode_key AS old_key,
          j.value->>2 AS sid,j.value->>3 AS ek,j.value->>4 AS name,j.value->>5 AS title,
          j.value->>6 AS season,j.value->>7 AS number
        FROM json_each(?) j JOIN source_items i
          ON i.endpoint_id=(j.value->>0) AND i.provider_item_id=(j.value->>1)
        WHERE NOT EXISTS (SELECT 1 FROM identity_overrides o WHERE reverted_at IS NULL
          AND (j.value->>2) IN (o.from_id,o.to_id))
        ORDER BY (j.value->>3) GLOB 'sp_*', (j.value->>7) IS NULL, i.locator
      ''', [plan]);
      await _query('CREATE INDEX temp.move_old ON local_move(old_id,old_key)');
      await _query('CREATE INDEX temp.move_new ON local_move(sid,ek)');
      final links = await _query('SELECT DISTINCT sid,old_id FROM local_move ORDER BY sid,old_id');
      final ids = {for (final row in links) ...[row['sid'] as String, ?row['old_id'] as String?]};
      if (expected != null && (await _query('SELECT count(*) AS n FROM local_move')).single['n'] != expected) {
        throw StateError('Incomplete chapter mapping');
      }
      await _resetMatches(now, local: ids);
      await _rebuildSeries(now);
      await _rebuildEpisodes(now);
      for (final table in ['source_items', 'source_item_facts']) {
        final fields = table == 'source_items'
            ? 'series_id=m.sid,episode_key=m.ek'
            : 'season_number=m.season,episode_number=m.number';
        await _query('''
          UPDATE $table AS i SET $fields FROM local_move m
          WHERE i.endpoint_id=m.endpoint_id AND i.provider_item_id=m.provider_item_id
        ''');
      }
      await _moveLinkedRows();
      // Older databases may have a manual binding plus a stale automatic
      // subject on the series. The binding is authoritative even after a move.
      await _query(r'''
        UPDATE library_series AS s SET
          external_ids=json_set(s.external_ids,'$.bangumi',
            CAST(json_extract(b.payload,'$.bangumiSubjectId') AS TEXT)),
          cover_uri=coalesce(json_extract(b.payload,'$.bangumiCoverUrl'),
            CASE WHEN json_extract(s.external_ids,'$.bangumi') IS
              CAST(json_extract(b.payload,'$.bangumiSubjectId') AS TEXT) THEN s.cover_uri END)
        FROM manual_bangumi_bindings b
        WHERE s.canonical_id IN (SELECT sid FROM local_move)
          AND b.scope IN (s.canonical_id,'series:'||s.canonical_id)
      ''');
      await _query('''
        DELETE FROM library_episodes AS e
        WHERE (series_id,episode_key) IN (SELECT old_id,old_key FROM local_move)
          AND NOT EXISTS (SELECT 1 FROM source_items i WHERE i.series_id=e.series_id
            AND i.episode_key=e.episode_key)
      ''');
      await _query('''
        DELETE FROM library_series AS s WHERE canonical_id IN (SELECT old_id FROM local_move)
          AND NOT EXISTS (SELECT 1 FROM source_items WHERE series_id=s.canonical_id)
          AND NOT EXISTS (SELECT 1 FROM library_episodes WHERE series_id=s.canonical_id)
          AND NOT EXISTS (SELECT 1 FROM manual_bangumi_bindings
            WHERE scope IN (s.canonical_id,'series:'||s.canonical_id))
      ''');
      await _query('DROP TABLE temp.local_move');
  }

  Future<void> _rebuildSeries(DateTime now) async {
    final guard = await _matchGuard();
    final existing = {for (final row in await series()) row.canonicalId: row};
    final groups = <String, List<SqlRow>>{};
    for (final link in await _query('''
      SELECT sid,old_id,name,min(rowid) AS first_row FROM local_move
      GROUP BY sid,old_id ORDER BY first_row
    ''')) {
      (groups[link['sid'] as String] ??= []).add(link);
    }
    for (final entry in groups.entries) {
      final id = entry.key;
      final donors = <LibrarySeriesRecord>[
        ?existing[id],
        for (final row in entry.value)
          if (row['old_id'] != id) ?existing[row['old_id']],
      ];
      final manual = donors.where((s) => guard.manual.contains(s.canonicalId)).firstOrNull;
      final custom = donors.where((s) => guard.titles.contains(s.canonicalId)).firstOrNull;
      final keep = custom ?? manual;
      final ids = <String, String>{
        for (final row in donors.reversed) ...row.externalIds,
        ...?manual?.externalIds,
      };
      final artwork = donors.map((s) => s.coverUri).nonNulls.firstOrNull;
      await putSeries(LibrarySeriesRecord(
        canonicalId: id, displayTitle: keep?.displayTitle ?? entry.value.first['name'] as String,
        originalTitle: keep?.originalTitle ?? existing[id]?.originalTitle,
        coverUri: manual?.coverUri ?? artwork, externalIds: ids,
        createdAt: donors.fold(now, (t, row) => t.isBefore(row.createdAt) ? t : row.createdAt),
        updatedAt: existing[id]?.updatedAt ?? now,
      ));
    }
  }

  Future<void> _rebuildEpisodes(DateTime now) async {
    // Snapshot before upsert: a newly written destination can itself be an
    // old key. Independent maxima retain completion, seek and revision fences.
    await _query('''
      CREATE TEMP TABLE local_progress AS
      SELECT m.sid,m.ek,min(m.rowid) AS representative,
        max(e.position_ms) AS pos,max(e.duration_ms) AS duration,max(e.completed) AS done,
        max(e.watched_ms) AS watched,max(e.last_watched_at) AS last_watch,
        max(e.revision) AS rev,max(e.updated_at) AS touched
      FROM local_move m LEFT JOIN library_episodes e
        ON e.series_id=m.old_id AND e.episode_key=m.old_key
      GROUP BY m.sid,m.ek
    ''');
    await _query('''
      INSERT INTO library_episodes(series_id,episode_key,title,season_number,episode_number,
          position_ms,duration_ms,completed,watched_ms,last_watched_at,revision,updated_at)
      SELECT m.sid,m.ek,m.title,m.season,m.number,coalesce(pos,0),coalesce(duration,0),
          coalesce(done,0),watched,last_watch,coalesce(rev,0),coalesce(touched,?)
      FROM local_progress p JOIN local_move m ON m.rowid=p.representative WHERE true
      ON CONFLICT(series_id,episode_key) DO UPDATE SET
        title=excluded.title,season_number=excluded.season_number,episode_number=excluded.episode_number,
        position_ms=max(position_ms,excluded.position_ms),duration_ms=max(duration_ms,excluded.duration_ms),
        completed=max(completed,excluded.completed),revision=max(revision,excluded.revision),
        updated_at=max(updated_at,excluded.updated_at),
        watched_ms=coalesce(max(watched_ms,excluded.watched_ms),watched_ms,excluded.watched_ms),
        last_watched_at=coalesce(max(last_watched_at,excluded.last_watched_at),
          last_watched_at,excluded.last_watched_at)
    ''', [_stamp(now)]);
    await _query('DROP TABLE temp.local_progress');
  }

  Future<void> _moveLinkedRows() async {
    // Resolve legacy bare keys on both sides before checking target conflicts.
    for (final row in await _query('''
      SELECT series_key,payload FROM danmaku_series_bindings
      WHERE series_key IN (SELECT lower(old_id) FROM local_move UNION SELECT lower(sid) FROM local_move)
    ''')) {
      await _rekeyLegacySeriesBinding(row);
    }
    // On fan-out copy to all destinations. Keep the donor when a destination
    // already has a value, or when e.g. a remote source still uses it.
    for (final (table, column, jsonField) in [
      ('series_preferences', 'series_id', null),
      ('manual_bangumi_bindings', 'scope', 'seriesScopeKey'),
      ('display_overrides', 'scope', null),
      ('danmaku_series_bindings', 'series_key', 'seriesKey'),
      ('danmaku_episode_bindings', 'media_id', 'mediaCanonicalId'),
      ('offline_danmaku_index', 'media_id', null),
    ]) {
      final episode = column == 'media_id';
      final scope = column == 'scope';
      final seriesBinding = table == 'danmaku_series_bindings';
      final match = seriesBinding
          ? r"trim(json_extract(b.payload,'$.seriesKey'))=m.old_id COLLATE NOCASE"
          : scope ? "b.scope IN (m.old_id,'series:'||m.old_id)" : 'b.$column=m.old_id';
      final extra = episode ? 'AND b.episode_key=m.old_key' : '';
      final keep = episode ? 'AND i.episode_key=m.old_key' : '';
      final destination = episode ? 'm.ek' : 'NULL';
      final changed = episode ? 'OR m.old_key<>m.ek' : '';
      final links = await _query('''
        SELECT DISTINCT b.rowid AS rid,b.*,m.sid,$destination AS dest_key,
          EXISTS(SELECT 1 FROM source_items i WHERE i.series_id=m.old_id $keep) AS retain
        FROM $table b JOIN local_move m ON $match $extra
        WHERE m.old_id<>m.sid $changed
        ORDER BY rid,m.sid,dest_key
      ''');
      final remove = <int>{};
      final protected = <int>{};
      for (final link in links) {
        final fields = Map.of(link);
        final rid = fields.remove('rid') as int;
        final id = fields.remove('sid') as String;
        final key = fields.remove('dest_key');
        if (fields.remove('retain') == 1) protected.add(rid);
        if (scope && (await _query(
            "SELECT 1 FROM $table WHERE scope IN (?,'series:'||?)", [id, id])).isNotEmpty) {
          protected.add(rid);
          continue;
        }
        final prefix = scope && (fields[column] as String).startsWith('series:');
        fields[column] = prefix ? 'series:$id' : id;
        if (episode) fields['episode_key'] = key;
        if (seriesBinding) {
          final payload = {..._json(fields['payload']), 'seriesKey': id};
          final binding = DanmakuSeriesBinding.fromJson(payload)!;
          fields[column] = binding.storageKey;
          if (payload.containsKey('storageKey')) payload['storageKey'] = binding.storageKey;
          fields['payload'] = jsonEncode(payload);
        } else if (jsonField != null) {
          fields['payload'] = jsonEncode({
            ..._json(fields['payload']), jsonField: fields[column],
            if (episode) 'episodeKey': key,
          });
        }
        final columns = fields.keys.join(',');
        final params = List.filled(fields.length, '?').join(',');
        final result = await _query('''
          INSERT INTO $table ($columns) VALUES ($params)
          ON CONFLICT DO NOTHING RETURNING rowid
        ''', fields.values.toList());
        if (result.isEmpty && table == 'series_preferences') {
          final target = await preference(id);
          await setPreference(id, resolveMergedSeriesPreference(
              target: target, sources: [_preference(fields)]));
        }
        (result.isEmpty ? protected : remove).add(rid);
      }
      for (final rid in remove.difference(protected)) {
        await _delete(table, {'rowid': rid});
      }
    }

    // Legacy episode titles sometimes use a bare episode key. Only rekey
    // when both its owner and its destination are unambiguous.
    await _query('''
      UPDATE OR IGNORE display_overrides AS d SET scope=m.ek FROM local_move m
      WHERE d.scope=m.old_key AND m.old_key<>m.ek
        AND (SELECT count(*) FROM library_episodes WHERE episode_key=m.old_key)=1
        AND (SELECT count(*) FROM library_episodes WHERE episode_key=m.ek)=1
        AND NOT EXISTS (SELECT 1 FROM source_items WHERE episode_key=m.old_key)
        AND (SELECT count(DISTINCT ek) FROM local_move WHERE old_key=m.old_key)=1
    ''');

    for (final table in ['watch_history', 'pending_watch']) {
      // Legacy hash keys remain valid. Only replace a catalog episode key
      // when the stored value really was the pre-migration key.
      await _query('''
        UPDATE $table AS h SET series_id=m.sid,
          history=CASE WHEN json_extract(h.history,'\$.episodeKey')=m.old_key
            THEN json_set(h.history,'\$.episodeKey',m.ek) ELSE h.history END
        FROM local_move m WHERE h.series_id=m.old_id AND (
          (h.endpoint_id=m.endpoint_id AND h.provider_item_id=m.provider_item_id) OR
          (h.endpoint_id IS NULL AND
            (json_extract(h.history,'\$.episodeKey')=m.old_key OR
              (NOT EXISTS (SELECT 1 FROM local_move WHERE old_id=m.old_id
                 AND old_key=json_extract(h.history,'\$.episodeKey'))
               AND (SELECT count(DISTINCT sid) FROM local_move WHERE old_id=m.old_id)=1))))
      ''');
    }
  }
}
