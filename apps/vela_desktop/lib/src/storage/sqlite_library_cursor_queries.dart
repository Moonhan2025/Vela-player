import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:vela_core/vela_core.dart';

import 'sqlite_database_isolate.dart';
import 'stream_repository/models.dart';
import 'stream_repository/validation.dart';

typedef LibrarySqlQuery = Future<List<SqlRow>> Function(
  String, [
  List<Object?>,
]);
typedef _Page<T> = ({List<T> items, String? nextCursor, bool invalidated});
typedef FavoritesPage = _Page<StreamFavorite>;
typedef EpisodesPage = _Page<LibraryEpisodeRecord>;

Future<Map<String, LibraryWatchRecord>> historyByIds(
  LibraryTransaction tx,
  Set<String> ids,
  LibrarySqlQuery? query,
  LibraryWatchRecord Function(SqlRow) decode,
) async {
  if (ids.isEmpty) return {};
  if (query == null) {
    return {
      for (final row in await tx.watchHistory())
        if (ids.contains(row.recordId)) row.recordId: row,
    };
  }
  final rows = await query(
    'SELECT * FROM watch_history WHERE record_id IN (SELECT value FROM json_each(?))',
    [jsonEncode(ids.toList())],
  );
  return {for (final row in rows) row['record_id'] as String: decode(row)};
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
