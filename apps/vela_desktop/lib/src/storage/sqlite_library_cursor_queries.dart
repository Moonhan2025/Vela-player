import 'dart:convert';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:vela_core/vela_core.dart';

import 'stream_repository/models.dart';
import 'stream_repository/validation.dart';

typedef SqlRow = Map<String, Object?>;
typedef LibrarySqlQuery = Future<List<SqlRow>> Function(
  String, [
  List<Object?>,
]);
typedef _Page<T> = ({List<T> items, String? nextCursor, bool invalidated});
typedef FavoritesPage = _Page<StreamFavorite>;
typedef EpisodesPage = _Page<LibraryEpisodeRecord>;

typedef LibraryQueryObserver = void Function(String sql, List<Object?> args);

/// Test-only observer invoked from the repository's query assertion.
LibraryQueryObserver? debugLibraryQueryObserver;

typedef ManualBindings = Map<String, ManualBangumiSeriesBinding>;

const _keyBatchSize = 500;
String _placeholders(int count) => List.filled(count, '?').join(', ');

void _decodeBinding(ManualBindings bindings, SqlRow row) {
  bindings[row['scope'] as String] = ManualBangumiSeriesBinding.fromJson(
    jsonDecode(row['payload'] as String) as Map<String, Object?>,
  )!;
}

Future<ManualBindings> readManualBindings(
  LibrarySnapshot snapshot,
  LibrarySqlQuery? query, [
  Set<String>? keys,
]) async {
  final scopes = keys?.where((key) => key.isNotEmpty).toSet();
  if (scopes != null && scopes.isEmpty) return {};
  if (query == null) {
    final all = await snapshot.manualBangumiBindings();
    if (scopes == null) return all;
    return {for (final key in scopes) key: ?all[key]};
  }

  const select = 'SELECT * FROM manual_bangumi_bindings';
  final result = <String, ManualBangumiSeriesBinding>{};
  void decode(List<SqlRow> rows) {
    for (final row in rows) {
      _decodeBinding(result, row);
    }
  }

  if (scopes == null) {
    decode(await query(select));
  } else {
    for (final batch in scopes.slices(_keyBatchSize)) {
      final sql = '$select WHERE scope IN (${_placeholders(batch.length)})';
      decode(await query(sql, batch));
    }
  }
  return result;
}

const _legacyRange = "record_id >= 'local-r-' AND record_id < 'local-r.'";
const _legacyWatchIdsJsonSql =
    "SELECT json_group_array(record_id) FROM watch_history "
    "WHERE $_legacyRange AND ? IS NOT NULL";

Future<String?> readLegacyWatchIdsJson(LibrarySqlQuery? query) async => query == null
    ? null
    : (await query(_legacyWatchIdsJsonSql, const [''])).single.values.single as String;

const _watchRange = 'FROM watch_history AS w WHERE w.record_id >= ? AND w.record_id < ?';
const _historyRangeSql = 'SELECT w.* $_watchRange';

LibraryWatchRecord decodeHistoryWatch(SqlRow row, SourceItemKey? Function(SqlRow)? key) {
  final h = jsonDecode(row['history'] as String) as Map<String, Object?>;
  return LibraryWatchRecord(
    recordId: row['record_id'] as String,
    sourceKey: key?.call(row),
    seriesCanonicalId: row['series_id'] as String?,
    episodeKey: h['episodeKey'] as String?,
    locator: h['locator'] as String?,
    displayTitle: h['displayTitle'] as String,
    lastOpenedAt: DateTime.parse(h['lastOpenedAt'] as String),
    lastPositionMs: h['lastPositionMs'] as int,
    durationMs: h['durationMs'] as int,
    metadata: h,
  );
}

void _decodeWatches(Map<String, LibraryWatchRecord> result, Iterable<SqlRow> rows,
    LibraryWatchRecord Function(SqlRow) decode) {
  for (final row in rows) {
    result.putIfAbsent(row['record_id'] as String, () => decode(row));
  }
}

typedef ProgressRead = ({
  // Only valid before the first write in this transaction. Unknown is false.
  bool legacyAbsent,
  ManualBindings bindings,
  Map<String, LibraryWatchRecord> Function()? history,
  Future<Map<String, LibraryWatchRecord>> Function(Set<String> ids, Set<String> prefixes)? expanded,
});

// The live binding may change the legacy keys. Defer decoding the history
// until the caller knows whether this exact set of IDs is sufficient.
Future<ProgressRead> readProgressInputs(
  LibraryTransaction tx,
  LibrarySqlQuery? query,
  Set<String> scopes,
  Set<String> ids,
  Set<String> prefixes,
  LibraryWatchRecord Function(SqlRow) decode,
) async {
  final batch = query == null ? null : progressBatch(scopes, ids, prefixes);
  if (query == null || batch == null) {
    return (bindings: await readManualBindings(tx, query, scopes), history: null, expanded: null, legacyAbsent: false);
  }
  final rows = await query(batch.sql, batch.args);
  return decodeProgressBatch(tx, query, batch, rows, decode);
}

final class ProgressBatch {
  const ProgressBatch._(this.sql, this.args, this.offset, this.prefix);
  final String sql;
  final List<String> args;
  final int offset;
  final String prefix;
}

ProgressBatch? progressBatch(Set<String> scopes, Set<String> ids, Set<String> prefixes) {
  if (scopes.isEmpty || scopes.contains('') || ids.isEmpty ||
      prefixes.length != 1 || prefixes.single.isEmpty || scopes.length + ids.length > _keyBatchSize) {
    return null;
  }
  const columns = 'record_id, endpoint_id, provider_item_id, series_id, opened_us, history';
  final prefix = prefixes.single;
  final offset = scopes.length;
  final args = [...scopes, ...ids, '$prefix~', '$prefix~~'];
  final sql =
    'SELECT scope, payload, NULL AS record_id, NULL AS endpoint_id, NULL AS provider_item_id, '
    'NULL AS series_id, NULL AS opened_us, NULL AS history '
    'FROM manual_bangumi_bindings WHERE scope IN (${_placeholders(scopes.length)}) '
    'UNION ALL SELECT NULL, NULL, $columns FROM watch_history WHERE record_id IN (${_placeholders(ids.length)}) '
    'UNION ALL SELECT NULL, NULL, $columns $_watchRange '
    // A single all-null marker proves that a legacy key exists anywhere,
    // including keys outside the requested history range.
    'UNION ALL SELECT NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL FROM watch_history '
    'WHERE record_id = (SELECT record_id FROM watch_history WHERE $_legacyRange LIMIT 1)';
  return ProgressBatch._(sql, args, offset, prefix);
}

ProgressRead decodeProgressBatch(
  LibraryTransaction tx, LibrarySqlQuery query, ProgressBatch batch,
  List<SqlRow> rows, LibraryWatchRecord Function(SqlRow) decode,
) {
  final ProgressBatch(:args, :offset, :prefix) = batch;
  final bindings = <String, ManualBangumiSeriesBinding>{};
  var legacyAbsent = true;
  for (final row in rows) {
    if (row['scope'] != null) {
      _decodeBinding(bindings, row);
    } else if (row['record_id'] == null) {
      legacyAbsent = false;
    }
  }
  Map<String, LibraryWatchRecord> merge(Map<String, LibraryWatchRecord> result) {
    _decodeWatches(result, rows.where((row) => row['record_id'] != null), decode);
    return result;
  }

  // Only before the transaction's first write. The caller grows ids in
  // place, so check against the exact keys sent in the initial statement.
  Future<Map<String, LibraryWatchRecord>> expanded(Set<String> keys, Set<String> ranges) async {
    if (ranges.length != 1 || ranges.single != prefix || keys.length > _keyBatchSize ||
        !keys.containsAll(args.getRange(offset, args.length - 2))) {
      return historyByIds(tx, keys, query, decode, prefixes: ranges);
    }
    // Match the single-batch UNION order: all exact hits precede the
    // range. The original exact hits are already present and decode once.
    final exact = await historyByIds(tx, keys, query, decode);
    return merge(exact);
  }
  return (bindings: bindings, history: () => merge({}), expanded: expanded, legacyAbsent: legacyAbsent);
}

Future<Map<String, LibraryWatchRecord>> historyByIds(
  LibraryTransaction tx,
  Set<String> ids,
  LibrarySqlQuery? query,
  LibraryWatchRecord Function(SqlRow) decode, {
  Set<String> prefixes = const {},
}) async {
  final cleanPrefixes = [for (final p in prefixes) if (p.isNotEmpty) p];
  if (ids.isEmpty && cleanPrefixes.isEmpty) return {};
  if (query == null) {
    final ranges = [for (final p in cleanPrefixes) ('$p~', '$p~~')];
    bool matches(String id) {
      if (ids.contains(id)) return true;
      for (final (lower, upper) in ranges) {
        if (id.compareTo(lower) >= 0 && id.compareTo(upper) < 0) return true;
      }
      return false;
    }

    return {
      for (final row in await tx.watchHistory())
        if (matches(row.recordId)) row.recordId: row,
    };
  }
  // Pair batches so each range runs once, within SQLite's compound SELECT limit.
  final idBatches = ids.slices(_keyBatchSize).toList();
  final prefixBatches = cleanPrefixes.slices(64).toList();
  final result = <String, LibraryWatchRecord>{};
  for (var i = 0; i < max(idBatches.length, prefixBatches.length); i++) {
    final batch = idBatches.elementAtOrNull(i) ?? const <String>[];
    final ranges = prefixBatches.elementAtOrNull(i) ?? const <String>[];
    final sql = [
      if (batch.isNotEmpty)
        'SELECT * FROM watch_history WHERE record_id IN (${_placeholders(batch.length)})',
      ...List.filled(ranges.length, _historyRangeSql),
    ].join(' UNION ALL ');
    final rows = await query(sql, [
      ...batch,
      for (final p in ranges) ...['$p~', '$p~~'],
    ]);
    _decodeWatches(result, rows, decode);
  }
  return result;
}

const updatedBoundarySql = '''
  SELECT * FROM library_episodes
  WHERE (updated_at, series_id, episode_key) > (?, ?, ?)
  ORDER BY updated_at, series_id, episode_key LIMIT ?
''';

/// A fresh secret for every repository open also fences profile switches.
/// PRAGMA data_version covers other writers, generation covers this writer.
final class LibraryPageCursor {
  final _random = Random.secure();
  late final _mac = Hmac(
    sha256,
    List.generate(32, (_) => _random.nextInt(256)),
  );
  int _generation = 0;

  void committed() => _generation++;

  String _encode(String scope, int external, List<String> tuple) {
    final data = utf8.encode(
      jsonEncode([scope, _generation, external, ...tuple]),
    );
    return '${base64Url.encode(data)}.${base64Url.encode(_mac.convert(data).bytes)}';
  }

  List<String>? _decode(String token, String scope, int external, int width) {
    try {
      final value = jsonDecode(
        utf8.decode(base64Url.decode(token.split('.').first)),
      );
      if (value is! List || value.length != width + 3) return null;
      final tuple = value.skip(3).whereType<String>().toList();
      return tuple.length == width && token == _encode(scope, external, tuple)
          ? tuple
          : null;
    } on FormatException {
      return null;
    }
  }

  Future<_Page<T>> _page<T>(
    LibrarySqlQuery query,
    String? cursor,
    int limit,
    String scope,
    List<String> columns,
    String first,
    String next,
    T Function(SqlRow) decode,
  ) async {
    if (limit <= 0) throw ArgumentError.value(limit, 'limit');
    final external =
        (await query('PRAGMA data_version')).single.values.single as int;
    final key = cursor == null
        ? null
        : _decode(cursor, scope, external, columns.length);
    if (cursor != null && key == null) {
      return (items: List<T>.empty(), nextCursor: null, invalidated: true);
    }
    final rows = await query(key == null ? first : next, [...?key, limit + 1]);
    return (
      items: List<T>.unmodifiable(rows.take(limit).map(decode)),
      nextCursor: rows.length <= limit
          ? null
          : _encode(scope, external, [
              for (final column in columns) rows[limit - 1][column] as String,
            ]),
      invalidated: false,
    );
  }

  Future<FavoritesPage> favorites(
    LibrarySqlQuery query,
    DateTime Function(Object?) time,
    String? cursor,
    int limit,
  ) {
    const select = "SELECT * FROM stream_favorites WHERE chapter_key = ''";
    const order = 'ORDER BY updated_at DESC, favorite_id ASC LIMIT ?';
    return _page(
      query,
      cursor,
      limit,
      '$select $order',
      ['updated_at', 'favorite_id'],
      '$select $order',
      '$select AND (updated_at < ?1 OR (updated_at = ?1 AND favorite_id > ?2)) $order',
      (row) => StreamFavorite(
        favoriteId: row['favorite_id'] as String,
        workId: row['work_id'] as String,
        chapterKey: row['chapter_key'] as String,
        label: row['label'] as String,
        payload: streamJsonMap(jsonDecode(row['payload_json'] as String)),
        createdAt: time(row['created_at']),
        updatedAt: time(row['updated_at']),
      ),
    );
  }

  Future<EpisodesPage> episodes(
    LibrarySqlQuery query,
    LibraryEpisodeRecord Function(SqlRow) episode,
    String? cursor,
    int limit,
  ) => _page(
    query,
    cursor,
    limit,
    updatedBoundarySql,
    ['updated_at', 'series_id', 'episode_key'],
    'SELECT * FROM library_episodes ORDER BY updated_at, series_id, episode_key LIMIT ?',
    updatedBoundarySql,
    episode,
  );
}

typedef MergeEpisodes = List<LibraryEpisodeRecord> Function(
  String,
  Iterable<LibraryEpisodeRecord>,
);
typedef ResumeEpisodes = List<LibraryEpisodeRecord> Function(
  List<LibraryEpisodeRecord>,
);
typedef ContinueEntry = ({
  String seriesCanonicalId,
  SeriesPlaybackAction action,
  DateTime watchedAt,
});

const resumeSql = '''
  SELECT series_id FROM library_episodes INDEXED BY idx_library_episodes_resume
  WHERE completed = 0 AND position_ms > 0 AND last_watched_at IS NOT NULL
  UNION ALL
  SELECT DISTINCT series_id FROM library_episodes
  WHERE completed = 1 OR (last_watched_at IS NULL AND position_ms > 0)
     OR (position_ms = 0 AND last_watched_at IS NOT NULL)
''';

/// Resolve whole works before applying the limit. A completed episode can
/// select the next one, and a newer revision can supersede a resume hit.
Future<List<ContinueEntry>> indexedContinue(
  LibraryM4Snapshot view,
  LibrarySqlQuery query,
  LibrarySeriesRecord Function(SqlRow) seriesRecord,
  LibraryEpisodeRecord Function(SqlRow) episode,
  SourceItemRef Function(SqlRow) source,
  MergeEpisodes merge,
  ResumeEpisodes? resume,
  Set<String>? resumeIds,
  int limit,
) async {
  if (limit <= 0) throw ArgumentError.value(limit, 'limit');
  final journal = await view.overrides();
  final engine = IdentityResolutionEngine(journal);
  // A projection can mark pristine episodes watched. Supply all in-memory
  // bookmark series IDs to restrict the expansion to those and persisted hits.
  final candidates = <String>{
    for (final row in await query(resumeSql))
      engine.resolveSeries(row['series_id'] as String),
    if (resume != null)
      for (final id
          in resumeIds ??
              (await query('SELECT canonical_id FROM library_series'))
                  .map((row) => row['canonical_id'] as String)
                  .toSet())
        engine.resolveSeries(id),
  };
  if (candidates.isEmpty) return const [];
  final roots = <String, LibrarySeriesRecord>{};
  final members = <String>{
    ...candidates,
    for (final o in journal)
      if (candidates.contains(engine.resolveSeries(o.fromSeriesId)))
        o.fromSeriesId,
  }.toList();
  final seriesRows = await query(
    '''
    SELECT * FROM library_series
    WHERE canonical_id IN (SELECT value FROM json_each(?)) ORDER BY rowid
  ''',
    [jsonEncode(members)],
  );
  for (final row in seriesRows.map(seriesRecord)) {
    final root = engine.resolveSeries(row.canonicalId);
    if (root == row.canonicalId || !roots.containsKey(root)) roots[root] = row;
  }
  final rows = await query(
    '''
    SELECT * FROM library_episodes
    WHERE series_id IN (SELECT value FROM json_each(?)) ORDER BY rowid
  ''',
    [jsonEncode(members)],
  );
  final groups = <String, List<LibraryEpisodeRecord>>{};
  for (final row in rows) {
    final ep = episode(row);
    (groups[engine.resolveSeries(ep.seriesCanonicalId)] ??= []).add(ep);
  }
  final refs = await query(
    '''
    SELECT * FROM source_items
    WHERE series_id IN (SELECT value FROM json_each(?))
       OR (endpoint_id,provider_item_id) IN (
         SELECT endpoint_id,provider_item_id FROM identity_overrides
         WHERE kind='split' AND reverted_at IS NULL
       )
    ORDER BY rowid
  ''',
    [jsonEncode(members)],
  );
  final sources = <String, List<SourceItemRef>>{};
  for (final item in refs.map(source)) {
    final root = engine.resolve(item);
    if (root != null && roots.containsKey(root)) {
      (sources[root] ??= []).add(item);
    }
  }
  final selection = SourceSelectionPolicy(
    identity: engine,
    facts: await view.factsForKeys(
      sources.values.expand((list) => list).map((s) => s.key),
    ),
    disabledEndpoints: {
      for (final e in await view.endpoints())
        if (!e.enabled) e.endpointId,
    },
  );
  final entries = <ContinueEntry>[];
  for (final root in roots.keys) {
    final merged = merge(root, groups[root] ?? const []);
    final episodes = resume?.call(merged) ?? merged;
    final series = roots[root]!;
    final action = SeriesPlaybackActionResolver.resolve(
      resolvedSeriesId: root,
      episodes: episodes,
      selection: selection,
      sources: sources[root] ?? const [],
      isMovie: SeriesPlaybackActionResolver.inferIsMovie(
        episodes: episodes,
        seriesTitle: series.displayTitle,
      ),
    );
    if (!action.showInContinueWatching) continue;
    DateTime? latest;
    for (final ep in episodes) {
      final at = ep.lastWatchedAt;
      if (at != null && (latest == null || at.isAfter(latest))) latest = at;
    }
    entries.add((
      seriesCanonicalId: root,
      action: action,
      watchedAt: latest ?? series.updatedAt,
    ));
  }
  entries.sort((a, b) => b.watchedAt.compareTo(a.watchedAt));
  return List.unmodifiable(entries.take(limit));
}
