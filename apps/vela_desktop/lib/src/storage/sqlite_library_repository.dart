import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../media/local_library/local_library_path_utils.dart';
import '../media/local_library/local_media_classifier.dart';
import 'legacy_library_migration.dart';
import 'library_recovery.dart';
import 'sqlite_database_isolate.dart';
import 'sqlite_library_cursor_queries.dart';
import 'stream_repository.dart' show StreamFavorite, StreamQueries;
import 'stream_repository/database.dart';
import 'vela_sqlite_schema.dart';

export 'stream_repository.dart' hide StreamQueries;

part 'sqlite_library_catalog.dart';

final class SqliteLibraryRepository implements LibraryM4Repository, LibraryDataRoot, LocalLibraryMaintenance, ChapterGroupMaintenance {
  SqliteLibraryRepository._(this.dataDir, this._db);

  @override
  final VelaDataDir dataDir;
  LibraryRecoveryReport? _recovery;
  LibraryRecoveryReport? get recovery => _recovery;
  int _schemaVersion = 0;
  List<String> _deferredUpgradeReasons = const <String>[];
  String? _preUpgradeSnapshotPath;
  int get schemaVersion => _schemaVersion;
  List<String> get deferredUpgradeReasons => List.unmodifiable(_deferredUpgradeReasons);
  bool get needsSchemaUpgrade => _schemaVersion < currentLibrarySchemaVersion;
  String? get preUpgradeSnapshotPath => _preUpgradeSnapshotPath;
  int? _initialMigrationMs;
  int? get initialMigrationMs => _initialMigrationMs;
  bool _migrated = false;
  bool get migratedLegacy => _migrated;
  final SqliteDatabaseIsolate _db;
  Future<void> _tail = Future.value();
  Future<void>? _closing;
  final _pages = LibraryPageCursor();
  Future<({List<StreamFavorite> items, String? nextCursor, bool invalidated})> queryFavoritesPage({String? cursor, int limit = 20}) =>
      _run(_View(_db), (v) => _pages.favorites(v._query, _time, cursor, limit));
  Future<EpisodesPage> queryUpdatedEpisodesPage({String? cursor, int limit = 20}) =>
      _run(_View(_db), (v) => _pages.episodes(v._query, _episode, cursor, limit));

  Future<List<ContinueEntry>> queryContinueWatchingIndexed({
    required MergeEpisodes projectMergedEpisodes, ResumeEpisodes? resumeProjection,
    Set<String>? resumeSeriesIds, int limit = 20,
  }) => _run(_View(_db), (v) => indexedContinue(
    v, v._query, _series, _episode, _source, projectMergedEpisodes, resumeProjection, resumeSeriesIds, limit,
  ));

  static Future<Map<String, LibraryWatchRecord>> watchHistoryByIds(LibraryTransaction tx, Set<String> ids, {Set<String> prefixes = const {}}) =>
      historyByIds(tx, ids, tx is _Transaction ? tx._query : null, _watch, prefixes: prefixes);
  static Future<String?> legacyWatchIdsJson(LibraryTransaction tx) => readLegacyWatchIdsJson(tx is _Transaction ? tx._query : null);
  static Future<ManualBindings> manualBindingsByKeys(LibraryTransaction tx, Set<String> keys) => readManualBindings(tx, tx is _Transaction ? tx._query : null, keys);
  static Future<ProgressRead> progressInputs(LibraryTransaction tx, Set<String> scopes, Set<String> ids, Set<String> prefixes) =>
      readProgressInputs(tx, tx is _Transaction ? tx._query : null, scopes, ids, prefixes, _watch);
  static Future<bool> saveHistory(LibraryRepository repo, Set<String>? scopes, Set<String> ids,
      Set<String> prefixes, Future<bool> Function(LibraryTransaction, ProgressRead?) write) {
    if (scopes == null) return repo.transaction((tx) => write(tx, null));
    final batch = repo is SqliteLibraryRepository ? progressBatch(scopes, ids, prefixes) : null;
    if (repo is! SqliteLibraryRepository || batch == null) {
      return repo.transaction((tx) async => write(tx, await progressInputs(tx, scopes, ids, prefixes)));
    }
    late final List<SqlRow> Function() rows;
    return repo._run<bool, _Transaction>(_Transaction(repo._db), (tx) {
      assert(() { debugLibraryQueryObserver?.call(batch.sql, batch.args); return true; }());
      return write(tx, decodeProgressBatch(tx, tx._query, batch, rows(), _watch));
    }, begin: () async { rows = await repo._db.beginProgress(batch); });
  }
  late final streamQueries = StreamQueries(StreamDatabase(
    read: <T>(action) => _run<T, _View>(_View(_db), (view) => action(view._streamSession)),
    write: <T>(action) => _run<T, _Transaction>(_Transaction(_db), (tx) => action(tx._streamSession)),
    stamp: _stamp,
    time: _time,
  ));

  static Future<SqliteLibraryRepository> open(
    VelaDataDir dataDir, {
    LibrarySchemaFaultPlan? faults,
  }) async {
    final path = p.normalize(dataDir.child(p.join('library', 'vela.db')));
    if (!p.isAbsolute(path)) throw ArgumentError('Absolute data root required');
    final lock = File(dataDir.child(p.join('library', '.migration.lock')));
    return withLibraryLock(lock, () async {
      // Even a read-only WAL probe can regenerate the shared memory index.
      final shm = File('$path-shm');
      List<int>? originalShm;
      var activeWriter = false;
      try {
        originalShm = await shm.readAsBytes();
      } on PathNotFoundException {
        // No previous WAL index.
      } on FileSystemException catch (error) {
        if (!Platform.isWindows || error.osError?.errorCode != 33) rethrow;
        // A live writer holds a byte-range lock. Defer to SQLite's busy
        // handling and never attempt to move a database in active use.
        activeWriter = true;
      }
      LibraryRecoveryReport? recovery;
      for (var attempt = 0; ; attempt++) {
        try {
          final worker = await SqliteDatabaseIsolate.open(path, faults: faults);
          final repo = SqliteLibraryRepository._(dataDir, worker)
            .._recovery = recovery
            .._schemaVersion = worker.schemaVersion
            .._deferredUpgradeReasons = worker.deferredUpgradeReasons
            .._preUpgradeSnapshotPath = worker.preUpgradeSnapshotPath;
          try {
            await repo._migrate();
            await repo._autoUpgradeAfterLegacyMigration();
            return repo;
          } catch (_) {
            await repo.close();
            rethrow;
          }
        } catch (error) {
          final kind = classifyLibraryFailure(error);
          if (kind == LibraryFailureKind.busyLocked && attempt < 2) {
            await Future<void>.delayed(Duration(milliseconds: 40 << attempt));
          } else if (kind == LibraryFailureKind.corruptDatabase &&
              !activeWriter && recovery == null) {
            recovery = await quarantineLibrary(path, error, originalShm);
          } else {
            rethrow;
          }
        }
      }
    }, waitLimit: const Duration(seconds: 3));
  }

  Future<void> _migrate() async {
    // The table itself is the marker. DDL and data roll back together.
    Future<bool> migrated(LibrarySnapshot view) async =>
        (await (view as _View)._query(
          "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='legacy_migration'",
        )).isNotEmpty;
    if (await readSnapshot(migrated)) return;
    final timer = Stopwatch()..start();
    final legacy = recovery == null ? await readLegacyLibrary(dataDir) : null;
    _migrated = await transaction((tx) async {
      if (await migrated(tx)) return false;
      await (tx as _Transaction)._query(
        'CREATE TABLE legacy_migration(completed_us INTEGER PRIMARY KEY) STRICT',
      );
      if (legacy != null) await migrateLegacyLibrary(tx, legacy);
      await tx._query('INSERT INTO legacy_migration VALUES (?)',
          [DateTime.now().microsecondsSinceEpoch]);
      return legacy != null;
    });
    if (_migrated) _initialMigrationMs = timer.elapsedMilliseconds;
  }

  Future<void> ensureCurrentSchema() {
    if (_closing != null) return Future.error(StateError('Repository closed'));
    return _enqueue(() async {
      if (_schemaVersion >= currentLibrarySchemaVersion) return;
      await _upgradeSchemaWorker();
      if (_schemaVersion < currentLibrarySchemaVersion) {
        throw LibraryMigrationDeferred(
          List.unmodifiable(_deferredUpgradeReasons),
          version: _schemaVersion,
        );
      }
    });
  }

  Future<void> _autoUpgradeAfterLegacyMigration() async {
    if (_schemaVersion >= currentLibrarySchemaVersion) return;
    final remaining = _deferredUpgradeReasons
        .where((reason) => reason != legacyLibraryMigrationReason)
        .toList();
    if (remaining.isNotEmpty) return;
    await _upgradeSchemaWorker();
  }

  Future<void> _upgradeSchemaWorker() async {
    final result = await _db.upgradeSchema();
    if (result.version != _schemaVersion) _pages.committed();
    _schemaVersion = result.version;
    _deferredUpgradeReasons = List.unmodifiable(result.deferredReasons);
    _preUpgradeSnapshotPath = result.snapshotPath ?? _preUpgradeSnapshotPath;
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    if (_closing != null) return Future.error(StateError('Repository closed'));
    if (Zone.current[this] == true) return Future.error(StateError('Nested repository call'));
    final result = _tail.then((_) => runZoned(action, zoneValues: {this: true}));
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<T> _run<T, V extends _View>(V view, Future<T> Function(V) action, {Future<void> Function()? begin}) =>
      _enqueue(() async {
        await (begin?.call() ?? _db.query(view is _Transaction ? 'write' : 'read'));
        try {
          final result = await action(view);
          view._active = false;
          await _db.query('COMMIT');
          if (view is _Transaction) _pages.committed();
          return result;
        } catch (_) {
          view._active = false;
          await _db.query('rollback');
          rethrow;
        }
      });

  @override
  Future<T> readSnapshot<T>(Future<T> Function(LibrarySnapshot) read) => readM4Snapshot(read);
  @override
  Future<T> transaction<T>(Future<T> Function(LibraryTransaction) write) => m4Transaction(write);
  @override
  Future<T> readCatalogSnapshot<T>(Future<T> Function(LibraryCatalogSnapshot) read) => readM4Snapshot(read);
  @override
  Future<T> catalogTransaction<T>(Future<T> Function(LibraryCatalogTransaction) write) => m4Transaction(write);
  @override
  Future<T> readM3Snapshot<T>(Future<T> Function(LibraryM3Snapshot) read) => readM4Snapshot(read);
  @override
  Future<T> m3Transaction<T>(Future<T> Function(LibraryM3Transaction) write) => m4Transaction(write);
  @override
  Future<T> readM4Snapshot<T>(Future<T> Function(LibraryM4Snapshot) read) =>
      _run<T, _View>(_View(_db), read);

  @override
  Future<T> m4Transaction<T>(Future<T> Function(LibraryM4Transaction) write) =>
      _run<T, _Transaction>(_Transaction(_db), write);

  @override
  Future<bool> applyChapterGroup({
    required List<ChapterMove> moves, required int season, required String title,
    required String original, required String? poster, required int subject,
    required bool Function() valid,
  }) => m4Transaction((tx) async {
    final writer = tx as _Transaction;
    if (!valid() || moves.isEmpty || season < 1 || subject <= 0) return false;
    final donors = moves.map((m) => m.source.seriesCanonicalId).toSet();
    if (donors.length < 2 || donors.contains(null)) return false;
    final sources = (await writer.sourceItems()).where((s) =>
      donors.contains(s.seriesCanonicalId)).toList();
    final byKey = {for (final m in moves) m.source.key: m};
    if (sources.length != moves.length || byKey.length != moves.length) return false;
    final guard = await writer._matchGuard();
    if (donors.any((id) => guard.manual.contains(id) || guard.titles.contains(id))) return false;
    final ids = donors.cast<String>().toList()..sort();
    final sid = 'local_series_arc_${deriveThumbnailCacheKey(jsonEncode(ids))}';
    if ((await writer.series()).any((row) => row.canonicalId == sid ||
        (donors.contains(row.canonicalId) && row.externalIds.containsKey('bangumi')))) {
      return false;
    }
    final plan = <List<Object?>>[];
    final keys = <String>{};
    for (final s in sources) {
      final m = byKey[s.key];
      if (m == null || s.kind != MediaSourceKind.localFile ||
          m.source.seriesCanonicalId != s.seriesCanonicalId ||
          m.source.episodeKey != s.episodeKey || m.source.locator != s.locator ||
          s.episodeKey == null) { return false; }
      final key = m.sort == null ? s.episodeKey! :
          's${season.toString().padLeft(2, '0')}e${m.sort.toString().padLeft(2, '0')}';
      if (!keys.add(key)) return false;
      plan.add([s.endpointId, s.providerItemId, sid, key, title,
        m.sort == null ? p.basenameWithoutExtension(s.locator!) : '${m.chapter} · ${m.sort}',
        season, m.sort]);
    }
    final protected = await writer._query('''
      SELECT 1 FROM identity_overrides o JOIN source_items i ON
        i.series_id IN (o.from_id,o.to_id) OR
        (i.endpoint_id=o.endpoint_id AND i.provider_item_id=o.provider_item_id)
      WHERE o.reverted_at IS NULL AND i.series_id IN (SELECT value FROM json_each(?))
      LIMIT 1
    ''', [jsonEncode(ids)]);
    if (protected.isNotEmpty || !valid()) return false;
    final now = DateTime.now().toUtc();
    await writer._movePlan(jsonEncode(plan), now, expected: moves.length);
    if (!valid() || !await writer.patchAutoMatchedSeriesMetadata(
        seriesCanonicalId: sid, displayTitle: title, originalTitle: original,
        coverUri: poster, bangumiId: subject, updatedAt: now,
        aliases: moves.map((m) => m.chapter).toSet())) {
      throw StateError('Chapter evidence changed during migration');
    }
    return true;
  });

  @override
  Future<bool> reclassifyLocalLibrary({bool force = false, bool resetAll = false}) async {
    if (!force && !resetAll && await readSnapshot((v) => (v as _View)._classified())) {
      return false;
    }
    return m4Transaction((tx) async {
      final writer = tx as _Transaction;
      if (!force && !resetAll && await writer._classified()) return false;
      return writer._reclassify(resetAll: resetAll);
    });
  }

  @override
  Future<void> flush() => _enqueue(() async {
    await _db.query('flush');
  });

  @override
  Future<void> close() {
    if (Zone.current[this] == true) return Future.error(StateError('Nested close'));
    return _closing ??= _tail.then((_) => _db.close());
  }

  Future<bool> referencesBody(String hash) => readSnapshot((view) async =>
      (await (view as _View)._query(
        'SELECT 1 FROM offline_danmaku_index WHERE sha256=? LIMIT 1', [hash],
      )).isNotEmpty);

  /// Allowlist-only metadata patch for series cover & external Bangumi ID
  /// (M2-R03). Never overwrites `display_title`, watch progress, completion,
  /// manual bindings, display overrides, or per-series preferences.
  Future<bool> patchSeriesCoverAndIdentity({
    required String canonicalId,
    String? coverUri,
    String? bangumiId,
    bool overwriteCover = false,
    DateTime? updatedAt,
  }) {
    String? nonBlank(String? value) => value == null || value.trim().isEmpty ? null : value.trim();
    final nextCover = nonBlank(coverUri);
    final nextBangumi = nonBlank(bangumiId);
    if (nextCover == null && nextBangumi == null) return Future.value(false);
    return catalogTransaction((tx) async {
      final t = tx as _Transaction;
      final guard = await t._matchGuard(onlySeries: canonicalId);
      final root = guard.engine.resolveSeries(canonicalId);
      if (guard.manual.contains(root)) return false;
      final rows = await t._query(
        'SELECT cover_uri, external_ids FROM library_series WHERE canonical_id=?',
        [canonicalId],
      );
      final row = rows.singleOrNull;
      if (row == null) return false;
      final currentCover = (row['cover_uri'] as String?)?.trim();
      final effectiveCover =
          (overwriteCover || currentCover == null || currentCover.isEmpty)
              ? (nextCover ?? row['cover_uri'] as String?)
              : (row['cover_uri'] as String?);
      final currentIds = _json(row['external_ids']).cast<String, String>();
      final nextIds = Map<String, String>.of(currentIds);
      var idsChanged = false;
      if (nextBangumi != null &&
          (overwriteCover || (nextIds['bangumi']?.trim().isEmpty ?? true)) &&
          nextIds['bangumi'] != nextBangumi) {
        nextIds['bangumi'] = nextBangumi;
        idsChanged = true;
      }
      final coverChanged = effectiveCover != (row['cover_uri'] as String?);
      if (!coverChanged && !idsChanged) return false;
      await t._query(
        'UPDATE library_series SET cover_uri=?, external_ids=?, updated_at=? '
        'WHERE canonical_id=?',
        [
          effectiveCover,
          jsonEncode(nextIds),
          (updatedAt ?? DateTime.now()).toUtc().toIso8601String(),
          canonicalId,
        ],
      );
      return true;
    });
  }
}

Map<String, Object?> _json(Object? text) => jsonDecode(text as String) as Map<String, Object?>;
DateTime _time(Object? text) => DateTime.parse(text as String);
SourceItemKey? _key(SqlRow row) => row['endpoint_id'] == null ? null : (
  endpointId: row['endpoint_id'] as String,
  providerItemId: row['provider_item_id'] as String,
);
List<String> _episodeKey(DanmakuBindingKey key) =>
    [key.mediaCanonicalId.trim().toLowerCase(), key.episodeKey.trim()];

LibraryWatchRecord _watch(SqlRow row, {bool pending = false}) =>
    decodeHistoryWatch(row, pending ? null : _key);

class _View implements LibraryM4Snapshot, BindingEvidenceView {
  _View(this._db);
  final SqliteDatabaseIsolate _db;
  bool _active = true;

  StreamSqlSession get _streamSession => (query: _query, matchGuard: _matchGuard);

  Future<List<SqlRow>> _query(String sql, [List<Object?> args = const []]) async {
    if (!_active) throw StateError('Expired library snapshot');
    assert(() { debugLibraryQueryObserver?.call(sql, args); return true; }());
    return _db.query(sql, args);
  }

  Future<List<T>> _list<T>(String sql, T Function(SqlRow) decode,
      [List<Object?> args = const []]) async =>
      (await _query(sql, args)).map(decode).toList();

  @override
  Future<LibrarySeriesPage> querySeries(LibrarySeriesQuery query) async {
    final (sql, args) = _pageQuery(query);
    final rows = await _list(sql, _series, args);
    return LibrarySeriesPage(
      items: rows.take(query.limit),
      nextOffset: rows.length > query.limit ? query.offset + query.limit : null,
    );
  }

  @override
  Future<List<SourceItemRef>> sourcesForEpisode(String seriesCanonicalId, String episodeKey) =>
      _list('''
        $_projection
        SELECT * FROM projected_sources
        WHERE episode_key=? AND resolved_id=$_requestedRoot
        ORDER BY endpoint_id, provider_item_id
      ''', _source, [episodeKey, seriesCanonicalId, seriesCanonicalId]);

  @override
  Future<Map<SourceItemKey, SourceItemFacts>> factsForKeys(Iterable<SourceItemKey> keys) async {
    final result = <SourceItemKey, SourceItemFacts>{};
    final unique = keys.toSet().toList();
    for (var i = 0; i < unique.length; i += 400) {
      final chunk = unique.getRange(i, (i + 400).clamp(0, unique.length));
      final tuples = List.filled(chunk.length, '(?,?)').join(',');
      final rows = await _query('SELECT * FROM source_item_facts '
          'WHERE (endpoint_id,provider_item_id) IN (VALUES $tuples)', [
        for (final key in chunk) ...[key.endpointId, key.providerItemId],
      ]);
      for (final row in rows) {
        final facts = _facts(row);
        result[facts.sourceKey] = facts;
      }
    }
    return result;
  }

  @override
  Future<List<PendingPlaybackReport>> pendingPlaybackReports({String? endpointId}) {
    final filter = endpointId == null ? '' : 'WHERE endpoint_id=? ';
    return _list('SELECT * FROM pending_playback_reports ${filter}ORDER BY created_at, report_key',
        _report, [?endpointId]);
  }

  @override
  Future<SeriesPreference?> resolvedPreference(String seriesCanonicalId) async {
    final rows = await _query('''
      $_projection
      SELECT p.*, m.sequence FROM series_preferences p
      LEFT JOIN redirects m ON m.from_id=p.series_id
      WHERE coalesce(m.root,p.series_id)=$_requestedRoot
      ORDER BY m.sequence IS NULL DESC, m.sequence DESC
    ''', [seriesCanonicalId, seriesCanonicalId]);
    if (rows.isEmpty) return null;
    final hasTarget = rows.first['sequence'] == null;
    return resolveMergedSeriesPreference(
      target: hasTarget ? _preference(rows.first) : null,
      sources: rows.skip(hasTarget ? 1 : 0).map(_preference),
    );
  }

  @override
  Future<List<LibrarySeriesRecord>> series() => _list(
    'SELECT * FROM library_series', _series,
  );

  @override
  Future<List<LibraryEpisodeRecord>> episodes(String seriesCanonicalId) =>
      _list('SELECT * FROM library_episodes WHERE series_id=?', _episode, [seriesCanonicalId]);

  @override
  Future<List<LibraryEpisodeRecord>> allEpisodes() =>
      _list('SELECT * FROM library_episodes', _episode);

  // Scope keys come from both the library and the local watch-history store.
  // Project them through the same live merge journal as the cards. A manual
  // decision on a hidden member protects the entire resolved series.
  Future<({IdentityResolutionEngine engine, Set<String> manual, Set<String> titles})>
      _matchGuard({String? onlySeries}) async {
    final engine = IdentityResolutionEngine(await overrides());
    final manual = <String>{};
    final titles = <String>{};
    final scopes = await _query('''
      SELECT scope, 1 AS binding FROM manual_bangumi_bindings
      UNION ALL SELECT scope, 0 FROM display_overrides
    ''');
    final manualScopes = <String>{};
    final titleScopes = <String>{};
    void protect(String scope, String root) {
      if (manualScopes.contains(scope)) manual.add(root);
      if (titleScopes.contains(scope)) titles.add(root);
    }
    for (final row in scopes) {
      final scope = row['scope'] as String;
      final binding = row['binding'] == 1;
      (binding ? manualScopes : titleScopes).add(scope);
      final target = binding ? manual : titles;
      target.add(engine.resolveSeries(scope));
      if (scope.startsWith('series:')) {
        target.add(engine.resolveSeries(scope.substring(7)));
      }
    }
    final keys = {...manualScopes, ...titleScopes};
    if (keys.any((key) => key.startsWith('title:'))) {
      for (final row in await _query('SELECT canonical_id, display_title FROM library_series')) {
        final scope = ManualBangumiSeriesBinding.buildScopeKey(
          normalizedSeriesTitle: row['display_title'] as String,
        );
        protect(scope, engine.resolveSeries(row['canonical_id'] as String));
      }
    }
    if (titles.isNotEmpty) {
      // Legacy title scopes can be persisted watch keys. Do not join a bare
      // s01e01 to every series in the library.
      for (final row in await _query('''
        SELECT DISTINCT w.series_id FROM watch_history w
        JOIN display_overrides d ON d.scope=json_extract(w.history, '\$.episodeKey')
        WHERE w.series_id IS NOT NULL
        UNION
        SELECT min(e.series_id) FROM library_episodes e
        JOIN display_overrides d ON d.scope=e.episode_key
        GROUP BY e.episode_key HAVING count(*)=1
      ''')) {
        titles.add(engine.resolveSeries(row['series_id'] as String));
      }
    }
    final useFolders = keys.any((key) => key.startsWith('folder:'));
    final useItems = keys.any((key) => key.startsWith('item:'));
    if (useFolders || useItems || keys.any((key) => key.contains('/'))) {
      // For a single patch hash only that series' paths, not the entire
      // catalog. Use the SQL projection to respect source-level splits.
      final filter = onlySeries == null ? '' : 'AND resolved_id=?';
      final folders = <String, String>{};
      for (final row in await _query('''
        $_projection
        SELECT locator, resolved_id FROM projected_sources
        WHERE kind=? AND locator IS NOT NULL AND resolved_id IS NOT NULL $filter
      ''', [MediaSourceKind.localFile.name,
        if (onlySeries != null) engine.resolveSeries(onlySeries)])) {
        final root = row['resolved_id'] as String;
        final path = (row['locator'] as String).trim().replaceAll('\\', '/').toLowerCase();
        protect(path, root);
        if (useFolders) {
          final folder = p.posix.dirname(path);
          final scope = folders.putIfAbsent(folder, () =>
              ManualBangumiSeriesBinding.buildScopeKey(seriesFolderKey: folder));
          protect(scope, root);
        }
        if (useItems) {
          protect(ManualBangumiSeriesBinding.buildScopeKey(fallbackLocatorKey: path), root);
        }
      }
    }
    return (engine: engine, manual: manual, titles: titles);
  }

  @override
  Future<Map<String, List<String>>> findSharedAutoBangumiIds({
    int minSeriesCount = 3,
  }) async {
    final guard = await _matchGuard();
    final groups = <String, Set<String>>{};
    for (final row in await _query('SELECT canonical_id, external_ids FROM library_series')) {
      final root = guard.engine.resolveSeries(row['canonical_id'] as String);
      if (guard.manual.contains(root)) continue;
      final id = _json(row['external_ids'])['bangumi']?.toString().trim();
      if (id == null || id.isEmpty) continue;
      (groups[id] ??= <String>{}).add(root);
    }
    return {
      for (final group in groups.entries)
        if (group.value.length >= minSeriesCount)
          group.key: group.value.toList()..sort(),
    };
  }

  @override
  Future<List<MediaSourceEndpoint>> endpoints() => _list(
    'SELECT * FROM media_source_endpoints', (r) => MediaSourceEndpoint(
      endpointId: r['endpoint_id'] as String,
      kind: MediaSourceKind.values.byName(r['kind'] as String),
      displayName: r['display_name'] as String,
      baseUri: Uri.parse(r['base_uri'] as String),
      readOnly: r['read_only'] == 1,
      supportsSearch: r['supports_search'] == 1,
      supportsBrowse: r['supports_browse'] == 1,
      protocol: r['protocol'] == null ? null :
          MediaSourceProtocol.values.byName(r['protocol'] as String),
      enabled: r['enabled'] == 1,
      lastScannedAt: _optionalTime(r['last_scanned_at']),
      credentialRef: r['credential_ref'] as String?,
    ),
  );

  @override
  Future<List<SourceItemRef>> sourceItems({String? seriesCanonicalId}) => _list(
    seriesCanonicalId == null ? 'SELECT * FROM source_items' :
        'SELECT * FROM source_items WHERE series_id=?', _source, [?seriesCanonicalId],
  );

  @override
  Future<List<IdentityEvidence>> evidence(SourceItemKey key) => _list(
    'SELECT * FROM identity_evidence WHERE endpoint_id=? AND provider_item_id=? ORDER BY rowid',
    (r) => IdentityEvidence(
      evidenceId: r['evidence_id'] as String,
      sourceKey: key,
      origin: r['origin'] as String,
      observedAt: _time(r['observed_at']),
      directoryHint: r['directory_hint'] as String?,
      seasonNumber: r['season_number'] as int?,
      isSpecial: r['is_special'] == 1,
      episode: _decodeEpisode(_json(r['episode'])),
    ), [key.endpointId, key.providerItemId],
  );

  @override
  Future<List<IdentityOverride>> overrides() => _list(
    'SELECT * FROM identity_overrides ORDER BY sequence', (r) => IdentityOverride(
      overrideId: r['override_id'] as String,
      sequence: r['sequence'] as int,
      kind: IdentityOverrideKind.values.byName(r['kind'] as String),
      fromSeriesId: r['from_id'] as String,
      toSeriesId: r['to_id'] as String,
      createdAt: _time(r['created_at']),
      sourceKey: _key(r),
      revertedAt: r['reverted_at'] == null ? null : _time(r['reverted_at']),
    ),
  );

  @override
  Future<List<LibraryWatchRecord>> watchHistory() =>
      _list('SELECT * FROM watch_history ORDER BY opened_us DESC, rowid DESC', _watch);

  @override
  Future<List<PendingWatchRecord>> pendingWatch() => _list(
    'SELECT * FROM pending_watch', (r) => PendingWatchRecord(
      watch: _watch(r, pending: true),
      status: PendingWatchStatus.values.byName(r['status'] as String),
      claimedBy: _key(r),
    ),
  );

  @override
  Future<List<DanmakuEpisodeBinding>> episodeBindings() => _list(
    'SELECT payload FROM danmaku_episode_bindings',
    (r) => DanmakuEpisodeBinding.fromJson(_json(r['payload']))!,
  );

  @override
  Future<List<HistoryRow>> bindingEvidence() => _list(
    r"SELECT json_extract(payload, '$.identity') AS evidence "
    r"FROM danmaku_episode_bindings WHERE json_type(payload, '$.identity')='object'",
    (r) => _json(r['evidence']),
  );

  @override
  Future<List<DanmakuSeriesBinding>> seriesBindings() => _list(
    'SELECT payload FROM danmaku_series_bindings',
    (r) => DanmakuSeriesBinding.fromJson(_json(r['payload']))!,
  );

  @override
  Future<Map<String, String>> displayOverrides() async => {
    for (final r in await _query('SELECT * FROM display_overrides'))
      r['scope'] as String: r['title'] as String,
  };

  @override
  Future<ManualBindings> manualBangumiBindings() => readManualBindings(this, _query);

  @override
  Future<SeriesPreference?> preference(String seriesCanonicalId) async {
    final r = (await _query('SELECT * FROM series_preferences WHERE series_id=?',
        [seriesCanonicalId])).singleOrNull;
    return r == null ? null : _preference(r);
  }

  @override
  Future<Map<String, SeriesPreference>> allPreferences() async => {
    for (final r in await _query('SELECT * FROM series_preferences'))
      r['series_id'] as String: _preference(r),
  };

  @override
  Future<List<OfflineDanmakuIndexEntry>> offlineIndex(DanmakuBindingKey key) => _list(
    'SELECT * FROM offline_danmaku_index WHERE media_id=? AND episode_key=?',
    (r) => _offlineIndexEntry(r, key: key),
    _episodeKey(key),
  );

  @override
  Future<List<OfflineDanmakuIndexEntry>> allOfflineIndexEntries() => _list(
    'SELECT * FROM offline_danmaku_index '
    'ORDER BY coalesce(last_accessed_at, archived_at) ASC, archived_at ASC, '
    'media_id ASC, episode_key ASC, source_id ASC',
    _offlineIndexEntry,
  );

  @override
  Future<LibraryProfileImport?> pendingImport() async {
    final r = (await _query('SELECT * FROM profile_import_journal')).singleOrNull;
    if (r == null) return null;
    final validated = VelaProfileBackup.decodeAndValidate(r['payload'] as String);
    return (
      operationId: r['operation_id'] as String,
      profile: validated.profile ?? (throw const FormatException('Invalid import journal')),
      phase: LibraryImportPhase.values.byName(r['phase'] as String),
    );
  }

  @override
  Future<String?> pendingImportRollbackSnapshot(String operationId) async {
    final r = (await _query(
      'SELECT rollback_snapshot FROM profile_import_journal WHERE operation_id=?',
      [operationId],
    )).singleOrNull;
    return r?['rollback_snapshot'] as String?;
  }
}

final class _Transaction extends _View implements LibraryM4Transaction, BindingEvidenceWriter {
  _Transaction(super.db);

  @override
  Future<bool> patchAutoMatchedSeriesMetadata({
    required String seriesCanonicalId,
    required String displayTitle,
    String? originalTitle,
    String? coverUri,
    int? bangumiId,
    Iterable<String> aliases = const [],
    required DateTime updatedAt,
  }) async {
    final title = displayTitle.trim();
    if (title.isEmpty || (bangumiId != null && bangumiId <= 0)) return false;
    final guard = await _matchGuard(onlySeries: seriesCanonicalId);
    final root = guard.engine.resolveSeries(seriesCanonicalId);
    if (guard.manual.contains(root) || guard.titles.contains(root)) return false;
    final rows = await _list(
      'SELECT * FROM library_series WHERE canonical_id=?', _series, [root],
    );
    final row = rows.singleOrNull;
    if (row == null) return false;
    final original = originalTitle?.trim();
    final cover = coverUri?.trim();
    final ids = Map.of(row.externalIds);
    // Retain the first pre-match values through retries and title corrections.
    // The v3 external_ids column must remain a string-to-string map.
    ids.putIfAbsent(_autoKey, () => jsonEncode({
      'title': row.displayTitle,
      'original': row.originalTitle,
      'cover': _legacyBangumiCover(row) ? null : row.coverUri,
      'bangumi': _serverSeries(row) ? ids['bangumi'] : null,
    }));
    if (bangumiId != null) ids['bangumi'] = '$bangumiId';
    if (aliases.isNotEmpty) {
      ids.removeWhere((key, _) => key.startsWith('alias_auto_'));
      for (final (index, alias) in aliases.toSet().indexed) {
        ids['alias_auto_$index'] = alias;
      }
    }
    return _writeMatch(row, title,
        original == null || original.isEmpty ? row.originalTitle : original,
        cover == null || cover.isEmpty ? row.coverUri : cover, ids, updatedAt);
  }

  Future<bool> _writeMatch(LibrarySeriesRecord row, String title, String? original,
      String? cover, Map<String, String> ids, DateTime updatedAt) async {
    if (row.displayTitle == title && row.originalTitle == original &&
        row.coverUri == cover && jsonEncode(row.externalIds) == jsonEncode(ids)) {
      return false;
    }
    await _query('''
      UPDATE library_series SET display_title=?, original_title=?, cover_uri=?,
        external_ids=?, updated_at=? WHERE canonical_id=?
    ''', [title, original, cover, jsonEncode(ids), _stamp(updatedAt), row.canonicalId]);
    return true;
  }

  @override
  Future<int> resetAutoMatchedBangumiMetadata({required DateTime updatedAt}) async {
    return _resetMatches(updatedAt);
  }

  Future<int> _resetMatches(DateTime updatedAt, {Set<String>? local}) async {
    final guard = await _matchGuard();
    var count = 0;
    for (final row in await series()) {
      if (local != null && !local.contains(row.canonicalId)) continue;
      final root = guard.engine.resolveSeries(row.canonicalId);
      if (guard.manual.contains(root) || guard.titles.contains(root)) continue;
      final ids = Map.of(row.externalIds);
      final saved = ids.remove(_autoKey);
      ids.removeWhere((key, _) => key.startsWith('alias_auto_'));
      var title = row.displayTitle;
      var original = row.originalTitle;
      var cover = row.coverUri;
      if (saved != null) {
        final before = _json(saved);
        title = before['title'] as String;
        original = before['original'] as String?;
        cover = before['cover'] as String?;
        ids.remove('bangumi');
        if (before['bangumi'] case final String id) ids['bangumi'] = id;
      } else {
        // Before M4 only the ID and poster were backfilled. Preserve native
        // media-server provider IDs, local artwork and unrelated metadata.
        if (!_serverSeries(row)) ids.remove('bangumi');
        if (_legacyBangumiCover(row)) cover = null;
      }
      if (await _writeMatch(row, title, original, cover, ids, updatedAt)) count++;
    }
    return count;
  }

  // Identifiers are internal constants. All domain values are bound.
  Future<void> _put(String table, Map<String, Object?> fields,
      {bool append = false}) async {
    final update = fields.keys.map((k) => '$k=excluded.$k').join(',');
    final placeholders = List.filled(fields.length, '?').join(',');
    final conflict = append ? '' : ' ON CONFLICT DO UPDATE SET $update';
    await _query('INSERT INTO $table (${fields.keys.join(',')}) '
        'VALUES ($placeholders)$conflict', fields.values.toList());
  }

  Future<void> _delete(String table, Map<String, Object?> keys) async {
    final where = keys.keys.map((k) => '$k=?').join(' AND ');
    await _query('DELETE FROM $table WHERE $where', keys.values.toList());
  }

  @override
  Future<void> applyScanBatch(LibraryScanBatch batch) async {
    for (final (:item, :facts, :metadata) in batch.items) {
      // Fill missing associations but never persist a manual projection over
      // a known source. Do not attach an episode from a conflicting series.
      final rows = await _query('''
        INSERT INTO source_items(endpoint_id,provider_item_id,kind,locator,
          series_id,episode_key,last_seen_scan_id) VALUES (?,?,?,?,?,?,?)
        ON CONFLICT(endpoint_id,provider_item_id) DO UPDATE SET
          kind=excluded.kind, locator=excluded.locator,
          last_seen_scan_id=excluded.last_seen_scan_id,
          series_id=coalesce(series_id,excluded.series_id),
          episode_key=CASE WHEN series_id IS NULL OR series_id=excluded.series_id
            THEN coalesce(episode_key,excluded.episode_key) ELSE episode_key END
        RETURNING series_id,episode_key
      ''', [item.endpointId, item.providerItemId, item.kind.name, _publicLocator(item),
        item.seriesCanonicalId, item.episodeKey, batch.scanSessionId]);
      await _put('source_item_facts', {
        'endpoint_id': item.endpointId,
        'provider_item_id': item.providerItemId,
        'availability': facts.availability.name,
        'container': facts.container,
        'video_width': facts.videoWidth,
        'video_height': facts.videoHeight,
        'bitrate_bps': facts.bitrateBps,
        'resolution_hint': facts.resolutionHint,
        'file_size_bytes': facts.fileSizeBytes,
        'modified_at': _stamp(facts.modifiedAt),
        'etag': facts.etag,
        'direct_play': facts.directPlay,
        'season_number': facts.seasonNumber,
        'episode_number': facts.episodeNumber,
        'subtitles': jsonEncode([
          for (final track in facts.subtitles) {
            'id': track.trackId, 'format': track.format, 'language': track.language,
            'label': track.label, 'forced': track.isForced,
          },
        ]),
      });
      if (metadata != null && rows.single['series_id'] == metadata.seriesCanonicalId &&
          rows.single['episode_key'] == metadata.episodeKey) {
        await patchEpisodeMetadata(metadata);
      }
    }
  }

  @override
  Future<void> finishScan(LibraryScanCompletion completion) async {
    await _query('UPDATE media_source_endpoints SET last_scanned_at=? WHERE endpoint_id=?',
        [_stamp(completion.finishedAt), completion.endpointId]);
    if (!completion.mayMarkMissing) return;
    // Migrated sources may have neither a scan marker nor a facts row.
    await _query('''
      INSERT INTO source_item_facts(endpoint_id,provider_item_id,availability)
      SELECT endpoint_id,provider_item_id,'missing' FROM source_items
      WHERE endpoint_id=? AND last_seen_scan_id IS NOT ?
      ON CONFLICT(endpoint_id,provider_item_id) DO UPDATE SET availability=excluded.availability
    ''', [completion.endpointId, completion.scanSessionId]);
  }

  @override
  Future<void> patchEpisodeMetadata(EpisodeMetadataPatch patch) async {
    await _query('''
      INSERT INTO library_episodes(series_id,episode_key,title,season_number,episode_number,
        duration_ms,updated_at,position_ms,completed)
      VALUES (?,?,coalesce(?,''),?,?,coalesce(?,0),?,0,0)
      ON CONFLICT(series_id,episode_key) DO UPDATE SET
        title=coalesce(?,title), season_number=coalesce(excluded.season_number,season_number),
        episode_number=coalesce(excluded.episode_number,episode_number),
        duration_ms=coalesce(?,duration_ms), updated_at=excluded.updated_at
    ''', [patch.seriesCanonicalId, patch.episodeKey, patch.title, patch.seasonNumber,
      patch.episodeNumber, patch.durationMs, _stamp(DateTime.now()), patch.title, patch.durationMs]);
  }

  @override
  Future<void> commitProgress(ProgressCommit commit) async {
    final stamp = _stamp(commit.updatedAt);
    await _query('''
      INSERT INTO library_episodes(series_id,episode_key,title,position_ms,duration_ms,
        completed,watched_ms,last_watched_at,revision,updated_at)
      VALUES (?,?,'',?,?,?,?,?,?,?)
      ON CONFLICT(series_id,episode_key) DO UPDATE SET
        position_ms=excluded.position_ms, duration_ms=excluded.duration_ms,
        completed=excluded.completed, watched_ms=excluded.watched_ms,
        last_watched_at=excluded.last_watched_at, revision=excluded.revision,
        updated_at=excluded.updated_at
      WHERE excluded.revision > library_episodes.revision
    ''', [commit.episode.resolvedSeriesId, commit.episode.episodeKey, commit.positionMs,
      commit.durationMs, commit.completed, commit.watchedMs, stamp, commit.revision, stamp]);
  }

  @override
  Future<void> putPendingPlaybackReport(PendingPlaybackReport report) async {
    await _query('''
      INSERT INTO pending_playback_reports(report_key,endpoint_id,provider_item_id,
        series_id,episode_key,event,position_ms,duration_ms,played,paused,revision,
        created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)
      ON CONFLICT(report_key) DO UPDATE SET
        endpoint_id=excluded.endpoint_id, provider_item_id=excluded.provider_item_id,
        series_id=excluded.series_id, episode_key=excluded.episode_key, event=excluded.event,
        position_ms=excluded.position_ms, duration_ms=excluded.duration_ms,
        played=excluded.played, paused=excluded.paused, revision=excluded.revision,
        created_at=excluded.created_at, updated_at=excluded.updated_at
      WHERE excluded.revision > pending_playback_reports.revision
    ''', [report.reportKey, report.endpointId, report.providerItemId, report.seriesCanonicalId,
      report.episodeKey, report.event.name, report.positionMs, report.durationMs,
      report.played, report.paused, report.revision, _stamp(report.createdAt), _stamp(report.updatedAt)]);
  }

  @override
  Future<void> ackPendingPlaybackReport(String reportKey, int ackedRevision) async {
    await _query('DELETE FROM pending_playback_reports WHERE report_key=? AND revision<=?',
        [reportKey, ackedRevision]);
  }

  @override
  Future<void> putSeries(LibrarySeriesRecord series) => _put('library_series', {
    'canonical_id': series.canonicalId,
    'display_title': series.displayTitle,
    'original_title': series.originalTitle,
    'cover_uri': series.coverUri,
    'external_ids': jsonEncode(series.externalIds),
    'created_at': series.createdAt.toIso8601String(),
    'updated_at': series.updatedAt.toIso8601String(),
  });

  @override
  Future<void> putEpisode(LibraryEpisodeRecord episode) => _put('library_episodes', {
    'series_id': episode.seriesCanonicalId,
    'episode_key': episode.episodeKey,
    'episode_number': episode.episodeNumber,
    'title': episode.title,
    'position_ms': episode.lastPositionMs,
    'duration_ms': episode.durationMs,
    'completed': episode.completed,
    'season_number': episode.seasonNumber,
    'watched_ms': episode.watchedMs,
    'last_watched_at': _stamp(episode.lastWatchedAt),
    'revision': episode.revision,
    'updated_at': episode.updatedAt.toIso8601String(),
  });

  @override
  Future<void> putEndpoint(MediaSourceEndpoint endpoint) => _put('media_source_endpoints', {
    'endpoint_id': endpoint.endpointId,
    'kind': endpoint.kind.name,
    'display_name': endpoint.displayName,
    'base_uri': endpoint.baseUri.toString(),
    'read_only': endpoint.readOnly,
    'supports_search': endpoint.supportsSearch,
    'supports_browse': endpoint.supportsBrowse,
    'credential_ref': endpoint.credentialRef,
    'protocol': endpoint.protocol?.name,
    'enabled': endpoint.enabled,
    'last_scanned_at': _stamp(endpoint.lastScannedAt),
  });

  @override
  Future<void> putSourceItem(SourceItemRef item) => _put('source_items', {
    'endpoint_id': item.endpointId,
    'provider_item_id': item.providerItemId,
    'kind': item.kind.name,
    'locator': _publicLocator(item),
    'series_id': item.seriesCanonicalId,
    'episode_key': item.episodeKey,
  });

  @override
  Future<void> removeEndpoint(String endpointId) =>
      _delete('media_source_endpoints', {'endpoint_id': endpointId});

  @override
  Future<void> removeSourceItem(SourceItemKey key) => _delete('source_items', {
    'endpoint_id': key.endpointId, 'provider_item_id': key.providerItemId,
  });

  @override
  Future<void> appendEvidence(IdentityEvidence evidence) => _put('identity_evidence', {
    'evidence_id': evidence.evidenceId,
    'endpoint_id': evidence.sourceKey.endpointId,
    'provider_item_id': evidence.sourceKey.providerItemId,
    'origin': evidence.origin,
    'observed_at': evidence.observedAt.toIso8601String(),
    'episode': _encodeEpisode(evidence.episode),
    'directory_hint': evidence.directoryHint,
    'season_number': evidence.seasonNumber,
    'is_special': evidence.isSpecial,
  }, append: true);

  @override
  Future<void> appendOverride(IdentityOverride decision) => _put('identity_overrides', {
    'override_id': decision.overrideId,
    'sequence': decision.sequence,
    'kind': decision.kind.name,
    'from_id': decision.fromSeriesId,
    'to_id': decision.toSeriesId,
    'created_at': decision.createdAt.toIso8601String(),
    'endpoint_id': decision.sourceKey?.endpointId,
    'provider_item_id': decision.sourceKey?.providerItemId,
    'reverted_at': decision.revertedAt?.toIso8601String(),
  }, append: true);

  @override
  Future<void> revertOverride(String overrideId, DateTime at) async {
    final row = (await _query(
      'SELECT created_at, reverted_at FROM identity_overrides WHERE override_id=?',
      [overrideId],
    )).single;
    if (row['reverted_at'] != null) return;
    if (at.isBefore(_time(row['created_at']))) throw ArgumentError('Early reversion');
    await _query('UPDATE identity_overrides SET reverted_at=? '
        'WHERE override_id=? AND reverted_at IS NULL', [at.toIso8601String(), overrideId]);
  }

  @override
  Future<void> putWatch(LibraryWatchRecord watch) => _query(
    'INSERT INTO watch_history (record_id,endpoint_id,provider_item_id,series_id,opened_us,history) '
    'VALUES (?,?,?,?,?,?) ON CONFLICT(record_id) DO UPDATE SET '
    'endpoint_id=excluded.endpoint_id,provider_item_id=excluded.provider_item_id,'
    'series_id=excluded.series_id,opened_us=excluded.opened_us,history=excluded.history',
    [watch.recordId, watch.sourceKey?.endpointId, watch.sourceKey?.providerItemId,
      watch.seriesCanonicalId, watch.lastOpenedAt.microsecondsSinceEpoch, jsonEncode(watch.toHistoryRow())],
  ).then<void>((_) {});

  @override
  Future<void> removeWatch(String recordId) => _delete('watch_history', {'record_id': recordId});

  @override
  Future<void> putPendingWatch(PendingWatchRecord record) => _put('pending_watch', {
    'record_id': record.watch.recordId,
    'series_id': record.watch.seriesCanonicalId,
    'history': jsonEncode(record.watch.toHistoryRow()),
    'status': record.status.name,
    'endpoint_id': record.claimedBy?.endpointId,
    'provider_item_id': record.claimedBy?.providerItemId,
  });

  Map<String, String> _bindingKey(DanmakuBindingKey key) {
    final parts = _episodeKey(key);
    return {'media_id': parts.first, 'episode_key': parts.last};
  }

  @override
  Future<void> setEpisodeBinding(DanmakuBindingKey key, DanmakuEpisodeBinding? value) {
    if (value == null) return _delete('danmaku_episode_bindings', _bindingKey(key));
    return _upsertBinding(key, value);
  }

  Future<void> _upsertBinding(DanmakuBindingKey key, DanmakuEpisodeBinding value) async {
    // Portable binding updates don't carry local identity evidence.
    await _query(r'''
      INSERT INTO danmaku_episode_bindings(media_id, episode_key, payload)
      VALUES (?, ?, ?)
      ON CONFLICT DO UPDATE SET payload=json_patch(payload, excluded.payload)
    ''', [..._episodeKey(key), jsonEncode(value.toJson())]);
  }

  @override
  Future<void> setBindingEvidence(DanmakuBindingKey key, HistoryRow? evidence) async {
    await _query(
      r"UPDATE danmaku_episode_bindings SET payload=json_set(payload, '$.identity', json(?)) "
      "WHERE media_id=? AND episode_key=?", [jsonEncode(evidence), ..._episodeKey(key)],
    );
  }

  // A pre-scope database can store S2 under the bare key. Free that key
  // before an unscoped write or delete, without replacing a canonical row.
  Future<void> _rekeyLegacySeriesBinding(SqlRow row) async {
    final binding = DanmakuSeriesBinding.fromJson(_json(row['payload']))!;
    if (binding.storageKey == row['series_key']) return;
    await _query('UPDATE danmaku_series_bindings SET series_key=? WHERE series_key=?',
        [binding.storageKey, row['series_key']]);
  }

  @override
  Future<void> setSeriesBinding(String seriesKey, DanmakuSeriesBinding? value) async {
    final key = value?.storageKey ?? seriesKey.trim().toLowerCase();
    final suffix = key.lastIndexOf('::season=');
    final base = suffix > 0 ? key.substring(0, suffix) : key;
    final rows = await _query(
      'SELECT series_key,payload FROM danmaku_series_bindings WHERE series_key=?', [base],
    );
    if (rows.isNotEmpty) await _rekeyLegacySeriesBinding(rows.single);
    if (value == null) {
      await _delete('danmaku_series_bindings', {'series_key': key});
    } else {
      await _put('danmaku_series_bindings', {
        'series_key': key, 'payload': jsonEncode(value.toJson()),
      });
    }
  }

  @override
  Future<void> setDisplayOverride(String key, String? title) =>
      title == null ? _delete('display_overrides', {'scope': key}) :
          _put('display_overrides', {'scope': key, 'title': title});

  @override
  Future<void> setManualBangumiBinding(String key, ManualBangumiSeriesBinding? value) =>
      value == null ? _delete('manual_bangumi_bindings', {'scope': key}) :
          _put('manual_bangumi_bindings', {'scope': key, 'payload': jsonEncode(value.toJson())});

  @override
  Future<void> setPreference(String seriesCanonicalId, SeriesPreference? value) =>
      value == null ? _delete('series_preferences', {'series_id': seriesCanonicalId}) :
          _put('series_preferences', {
            'series_id': seriesCanonicalId,
            'slot_ref': value.slotRef,
            'payload': jsonEncode(value.toJson()..remove('slotRef')),
          });

  @override
  Future<void> putOfflineIndex(OfflineDanmakuIndexEntry entry) => _put('offline_danmaku_index', {
    ..._bindingKey(entry.episode),
    'source_id': entry.sourceId,
    'sha256': entry.sha256,
    'byte_count': entry.byteCount,
    'archived_at': _stamp(entry.archivedAt),
    'body_version': entry.bodyVersion,
    'encoding': entry.encoding.name,
    'last_accessed_at': _stamp(entry.lastAccessedAt),
    'validated_at': _stamp(entry.validatedAt),
    'comment_count': entry.commentCount,
    'provider_key': entry.providerKey,
    'binding_fingerprint': entry.bindingFingerprint,
  });

  @override
  Future<void> removeOfflineIndex(DanmakuBindingKey key, String sourceId) =>
      _delete('offline_danmaku_index', {..._bindingKey(key), 'source_id': sourceId});

  @override
  Future<void> touchOfflineIndex(
    Iterable<({DanmakuBindingKey episode, String sourceId})> targets,
    DateTime accessedAt,
  ) async {
    final unique = {
      for (final target in targets)
        (
          mediaId: target.episode.mediaCanonicalId.trim().toLowerCase(),
          episodeKey: target.episode.episodeKey.trim(),
          sourceId: target.sourceId,
        ),
    }.toList();
    if (unique.isEmpty) return;
    final stamp = _stamp(accessedAt);
    for (var i = 0; i < unique.length; i += 300) {
      final chunk = unique.getRange(i, (i + 300).clamp(0, unique.length));
      final tuples = List.filled(chunk.length, '(?,?,?)').join(',');
      await _query(
        'UPDATE offline_danmaku_index SET last_accessed_at=? '
        'WHERE (media_id, episode_key, source_id) IN (VALUES $tuples)',
        [
          stamp,
          for (final t in chunk) ...[t.mediaId, t.episodeKey, t.sourceId],
        ],
      );
    }
  }

  @override
  Future<int> clearOfflineIndex({
    Set<String> protectedSha256 = const <String>{},
  }) async {
    final protected = {
      for (final hash in protectedSha256) hash.trim().toLowerCase(),
    }..removeWhere((hash) => hash.isEmpty);
    if (protected.isEmpty) {
      final rows = await _query('DELETE FROM offline_danmaku_index RETURNING 1');
      return rows.length;
    }
    final rows = await _query(
      'DELETE FROM offline_danmaku_index '
      'WHERE sha256 NOT IN (SELECT value FROM json_each(?)) '
      'RETURNING 1',
      [jsonEncode(protected.toList())],
    );
    return rows.length;
  }

  @override
  Future<void> prepareImport(String operationId, VelaProfileBackup profile) async {
    if (operationId.trim().isEmpty) throw ArgumentError('Missing operation ID');
    final payload = jsonEncode(profile.toJson());
    // Compare and claim in a single statement, including concurrent calls
    // from the same callback. A retry must never reset applied to prepared.
    final rows = await _query('''
      INSERT INTO profile_import_journal(singleton, operation_id, payload, phase)
      VALUES (1, ?, ?, 'prepared')
      ON CONFLICT(singleton) DO UPDATE SET operation_id=excluded.operation_id
        WHERE operation_id=excluded.operation_id AND payload=excluded.payload
      RETURNING singleton
    ''', [operationId, payload]);
    if (rows.isEmpty) throw StateError('Conflicting import');
  }

  @override
  Future<void> markImportApplied(String operationId) async {
    final rows = await _query("UPDATE profile_import_journal SET phase='applied' "
        'WHERE operation_id=? RETURNING singleton', [operationId]);
    if (rows.isEmpty) throw StateError('Missing import');
  }

  @override
  Future<void> updateImportPhase(
    String operationId,
    LibraryImportPhase phase, {
    String? rollbackSnapshotJson,
  }) async {
    final rows = await _query(
      'UPDATE profile_import_journal '
      'SET phase=?, rollback_snapshot=coalesce(?, rollback_snapshot) '
      'WHERE operation_id=? RETURNING singleton',
      [phase.name, rollbackSnapshotJson, operationId],
    );
    if (rows.isEmpty) throw StateError('Missing import');
  }

  @override
  Future<void> finishImport(String operationId) async {
    final rows = await _query('DELETE FROM profile_import_journal '
        'WHERE operation_id=? RETURNING singleton', [operationId]);
    if (rows.isEmpty) throw StateError('Missing import');
  }
}

String _encodeEpisode(MediaEpisodeIdentity episode) {
  final series = episode.series;
  return jsonEncode({
    'episodeKey': episode.episodeKey,
    'episodeIndex': episode.episodeIndex,
    'episodeNumber': episode.episodeNumber,
    'episodeTitle': episode.episodeTitle,
    'dandanEpisodeId': episode.dandanEpisodeId,
    'partialFileHash16Mb': episode.partialFileHash16Mb,
    'canonicalId': series.canonicalId,
    'title': series.title,
    'bangumiId': series.bangumiId,
    'seriesKey': series.seriesKey,
    'tmdbId': series.tmdbId,
    'dandanAnimeId': series.dandanAnimeId,
    'coverUri': series.coverUri,
    'librarySeriesId': series.librarySeriesId,
    'externalIds': series.externalIds,
  });
}

MediaEpisodeIdentity _decodeEpisode(SqlRow row) => MediaEpisodeIdentity(
  episodeKey: row['episodeKey'] as String,
  episodeIndex: row['episodeIndex'] as int,
  episodeNumber: row['episodeNumber'] as int?,
  episodeTitle: row['episodeTitle'] as String?,
  dandanEpisodeId: row['dandanEpisodeId'] as int?,
  partialFileHash16Mb: row['partialFileHash16Mb'] as String?,
  series: MediaIdentity(
    canonicalId: row['canonicalId'] as String,
    title: row['title'] as String,
    bangumiId: row['bangumiId'] as int?,
    seriesKey: row['seriesKey'] as String?,
    tmdbId: row['tmdbId'] as int?,
    dandanAnimeId: row['dandanAnimeId'] as int?,
    coverUri: row['coverUri'] as String?,
    librarySeriesId: row['librarySeriesId'] as String?,
    externalIds: (row['externalIds'] as Map<String, Object?>).cast<String, String>(),
  ),
);

LibrarySeriesRecord _series(SqlRow r) => LibrarySeriesRecord(
      canonicalId: r['canonical_id'] as String,
      displayTitle: r['display_title'] as String,
      originalTitle: r['original_title'] as String?,
      coverUri: r['cover_uri'] as String?,
      externalIds: _json(r['external_ids']).cast<String, String>(),
      createdAt: _time(r['created_at']),
      updatedAt: _time(r['updated_at']),
    );

SourceItemRef _source(SqlRow r) => SourceItemRef(
      endpointId: r['endpoint_id'] as String,
      providerItemId: r['provider_item_id'] as String,
      kind: MediaSourceKind.values.byName(r['kind'] as String),
      locator: r['locator'] as String?,
      seriesCanonicalId: r['series_id'] as String?,
      episodeKey: r['episode_key'] as String?,
    );
