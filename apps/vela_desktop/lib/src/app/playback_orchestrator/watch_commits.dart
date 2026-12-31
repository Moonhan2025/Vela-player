import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:vela_core/vela_core.dart';

import '../../storage/index.dart' as storage;
import '../stream_play/index.dart';
import '../stream_play/management_index.dart'
    show StreamRuleImporter, StreamSourceItem, StreamSourceCollectionSnapshot, StreamSourceItemSafety;
import '../workspace_library_coordinator.dart';
import 'source_admission.dart';
import 'stream_local_projection.dart';

typedef WatchSample = ({
  LogicalEpisodeKey episode,
  SourceItemRef source,
  LibraryEpisodeRecord? episodeRecord,
  int positionMs,
  int durationMs,
  int watchedMs,
  bool paused,
  bool eof,
  StreamIdentity? streamIdentity,
});

/// Serializes the existing outbox and exact partition writes for one player.
final class WatchCommits {
  WatchCommits(
    this._workspaceLibrary,
    this._nowUtc,
    this.readStreamPartition,
    this.writeStreamPartition,
    this._isDisposed,
  );

  final WorkspaceLibraryCoordinator _workspaceLibrary;
  final DateTime Function() _nowUtc;
  final StreamPartitionReader? readStreamPartition;
  final StreamPartitionWriter? writeStreamPartition;
  final bool Function() _isDisposed;
  bool get _disposed => _isDisposed();
  int _lastCommittedRevision = 0;
  SourceItemRef? _lastReportedRemoteSource;
  Future<void>? _commitTail;

  int get lastCommittedRevision => _lastCommittedRevision;
  SourceItemRef? get lastReportedRemoteSource => _lastReportedRemoteSource;
  Future<void>? get pending => _commitTail;

  void resetSession() {
    _lastCommittedRevision = 0;
    _lastReportedRemoteSource = null;
  }

  Future<void> recordStreamOpen(LogicalEpisodeKey episode, SourceItemKey source, int positionMs, int durationMs, {
    ({AdmittedSource target, DateTime at, int watchedMs})? library,
  }) {
    final at = library?.at ?? _nowUtc();
    return _enqueueCommit(() async {
      if (_disposed) return;
      if (library != null) {
        final target = library.target;
        await writeExactPartition(
          identity: target.partitionIdentity, episode: episode, source: target.candidate,
          positionMs: positionMs, durationMs: durationMs, watchedMs: library.watchedMs,
          completed: target.inheritedCompleted, eof: false, recommendNext: target.inheritedRecommendNext,
          paused: false, at: at,
        );
      }
      try {
        await _workspaceLibrary.recordOpened(
          episode, at, positionMs: positionMs, durationMs: durationMs, source: source,
          revision: library?.target.plan.episode?.revision,
          sourceFacts: library?.target.plan.facts[source],
        );
      } catch (_) {
        // Read-only data directories must not interrupt playback.
      }
    });
  }

  Future<void> progressOnly(WatchSample sample, {bool recommendNext = false}) {
    final at = _nowUtc();
    return _enqueueCommit(() => _persistProgressOnly(sample, at, recommendNext));
  }

  Future<void> report(WatchSample sample, PlaybackReportEvent event,
      {bool dispatchRemote = true, bool recommendNext = false}) {
    final at = _nowUtc();
    return _enqueueCommit(() => _persistAndDispatch(sample, event, at, recommendNext, dispatchRemote: dispatchRemote));
  }

  Future<void> exactOnly(WatchSample sample) {
    final at = _nowUtc();
    return _enqueueCommit(() => _writeSample(sample, at, false));
  }

  Future<void> _writeSample(WatchSample snapshot, DateTime at, bool recommendNext) =>
      writeExactPartition(
        identity: snapshot.streamIdentity,
        episode: snapshot.episode,
        source: snapshot.source,
        positionMs: snapshot.positionMs,
        durationMs: snapshot.durationMs,
        watchedMs: snapshot.watchedMs,
        completed: EffectiveWatchPolicy.completed(
          positionMs: snapshot.positionMs,
          durationMs: snapshot.durationMs,
          eof: snapshot.eof,
        ),
        eof: snapshot.eof,
        recommendNext: recommendNext,
        paused: snapshot.paused,
        at: at,
      );

  Future<({bool available, StreamPartitionProgress? progress})> readExactPartition(
    StreamIdentity? identity, bool Function() current,
  ) async {
    final reader = readStreamPartition;
    if (identity == null || reader == null) return (available: true, progress: null);
    for (var attempt = 0; attempt < 2 && !_disposed && current(); attempt++) {
      try {
        return (available: true, progress: await reader(identity));
      } catch (_) {
        // Retry the same identity once. A failed read cannot authorize a zero start.
      }
    }
    return (available: false, progress: null);
  }

  Future<void> writeExactPartition({
    required StreamIdentity? identity,
    required LogicalEpisodeKey episode,
    required SourceItemRef source,
    required int positionMs,
    required int durationMs,
    required int watchedMs,
    required bool completed,
    required bool eof,
    required bool recommendNext,
    required bool paused,
    required DateTime at,
  }) async {
    final writer = writeStreamPartition;
    if (_disposed || identity == null || writer == null) return;
    if (positionMs <= 0 && watchedMs <= 0 && !completed && !eof && !recommendNext) {
      return;
    }
    try {
      await writer(
        identity,
        StreamPartitionWrite(
          episode: episode,
          source: source,
          positionMs: math.max(0, positionMs),
          durationMs: math.max(0, durationMs),
          watchedMs: math.max(0, watchedMs),
          completed: completed,
          eof: eof,
          recommendNext: recommendNext,
          paused: paused,
          at: at,
        ),
      );
    } catch (_) {
      // Exact partition persistence must never interrupt legacy persistence.
    }
  }

  Future<void> _enqueueCommit(Future<void> Function() action) {
    final prev = _commitTail;
    final next = prev == null ? action() : prev.then((_) => action());
    final tail = next.then<void>((_) {}, onError: (Object _) {});
    _commitTail = tail;
    tail.whenComplete(() {
      if (identical(_commitTail, tail)) _commitTail = null;
    });
    return next;
  }

  Future<void> _persistProgressOnly(WatchSample snapshot, DateTime at, bool recommendNext) async {
    if (_disposed) return;
    if (!EffectiveWatchPolicy.eligible(watchedMs: snapshot.watchedMs, durationMs: snapshot.durationMs)) {
      return;
    }
    final repo = await _workspaceLibrary.ensureRepository();
    if (!_disposed && repo != null) {
      try {
        _lastCommittedRevision = await repo.catalogTransaction((tx) => _writeProgressInTx(tx, snapshot, at));
      } catch (_) {
        // The global library projection is optional for external streams.
      }
    }
    if (_disposed) return;
    await _writeSample(snapshot, at, recommendNext);
    if (!_disposed) _workspaceLibrary.progressCommitted(snapshot.episode);
  }

  Future<void> _persistAndDispatch(
    WatchSample snapshot,
    PlaybackReportEvent event,
    DateTime at,
    bool recommendNext, {
    bool dispatchRemote = true,
  }) async {
    if (_disposed) return;
    if (!EffectiveWatchPolicy.eligible(watchedMs: snapshot.watchedMs, durationMs: snapshot.durationMs)) {
      return;
    }
    final repo = await _workspaceLibrary.ensureRepository();
    var shouldQueueRemote = false;
    if (!_disposed && repo != null) {
      try {
        shouldQueueRemote =
            snapshot.source.kind != MediaSourceKind.localFile &&
            (await _workspaceLibrary.reporterForEndpointId(snapshot.source.endpointId)) != null;
        _lastCommittedRevision = await repo.catalogTransaction((tx) async {
          final nextRev = await _writeProgressInTx(tx, snapshot, at);
          if (shouldQueueRemote) {
            final played = EffectiveWatchPolicy.completed(
              positionMs: snapshot.positionMs,
              durationMs: snapshot.durationMs,
              eof: snapshot.eof,
            );
            final report = PendingPlaybackReport(
              reportKey: _reportKeyFor(snapshot.source),
              endpointId: snapshot.source.endpointId,
              providerItemId: snapshot.source.providerItemId,
              seriesCanonicalId: snapshot.episode.resolvedSeriesId,
              episodeKey: snapshot.episode.episodeKey,
              event: event,
              positionMs: snapshot.positionMs,
              durationMs: snapshot.durationMs,
              played: played,
              paused: snapshot.paused,
              revision: nextRev,
              updatedAt: at,
            );
            await tx.putPendingPlaybackReport(report);
          }
          return nextRev;
        });
        if (shouldQueueRemote) _lastReportedRemoteSource = snapshot.source;
      } catch (_) {
        // The global library/outbox projection is optional for external streams.
      }
    }
    if (_disposed) return;

    // EOF may admit Playing and Stopped together. Keep both reports, but
    // only Stopped owns the exact partition for that terminal sample.
    if (!snapshot.eof || event == PlaybackReportEvent.stopped) {
      await _writeSample(snapshot, at, recommendNext);
    }

    if (!_disposed) _workspaceLibrary.progressCommitted(snapshot.episode);
    if (dispatchRemote && shouldQueueRemote && !_disposed) {
      unawaited(
        _workspaceLibrary.flushPendingReports(endpointId: snapshot.source.endpointId).catchError((Object _) => null),
      );
    }
  }

  Future<int> _writeProgressInTx(LibraryCatalogTransaction tx, WatchSample snapshot, DateTime at) async {
    final existingEpisodes = await tx.episodes(snapshot.episode.resolvedSeriesId);
    final existingEp = existingEpisodes.where((e) => e.episodeKey == snapshot.episode.episodeKey).firstOrNull;
    // The projection chooses the highest revision across all merge members.
    // Read the live journal here, since another write can follow open().
    var latestRevision = existingEp?.revision ?? 0;
    final journal = await tx.overrides();
    final identity = IdentityResolutionEngine(journal);
    final root = snapshot.episode.resolvedSeriesId;
    final members = {
      for (final decision in journal)
        if (decision.kind == IdentityOverrideKind.merge &&
            decision.revertedAt == null &&
            identity.resolveSeries(decision.fromSeriesId) == root)
          decision.fromSeriesId,
    };
    for (final member in members) {
      for (final row in await tx.episodes(member)) {
        if (row.episodeKey == snapshot.episode.episodeKey) {
          latestRevision = math.max(latestRevision, row.revision);
        }
      }
    }
    final reportKey = _reportKeyFor(snapshot.source);
    final existingReports = await tx.pendingPlaybackReports(endpointId: snapshot.source.endpointId);
    final existingRep = existingReports.where((r) => r.reportKey == reportKey).firstOrNull;
    final nextRev = math.max(_lastCommittedRevision, math.max(latestRevision, existingRep?.revision ?? 0)) + 1;

    final record = snapshot.episodeRecord;
    if (existingEp == null && record != null) {
      await tx.patchEpisodeMetadata(
        EpisodeMetadataPatch(
          seriesCanonicalId: snapshot.episode.resolvedSeriesId,
          episodeKey: snapshot.episode.episodeKey,
          title: record.title.trim().isEmpty ? null : record.title,
          seasonNumber: record.seasonNumber,
          episodeNumber: record.episodeNumber,
          durationMs: snapshot.durationMs > 0
              ? snapshot.durationMs
              : (record.durationMs > 0 ? record.durationMs : null),
        ),
      );
    }
    await tx.commitProgress(
      ProgressCommit(
        episode: snapshot.episode,
        positionMs: snapshot.positionMs,
        durationMs: snapshot.durationMs,
        watchedMs: snapshot.watchedMs,
        revision: nextRev,
        updatedAt: at,
        eof: snapshot.eof,
      ),
    );
    return nextRev;
  }

  static String _reportKeyFor(SourceItemRef source) {
    final candidate = '${source.endpointId}:${source.providerItemId}';
    if (RemoteScanBatchBuilder.isSafeMetadataText(candidate)) {
      return candidate;
    }
    return 'report:${RemoteScanBatchBuilder.safeHashId(candidate)}';
  }
}

typedef StreamProgress = storage.StreamProgress;
typedef StreamProgressPartition = storage.StreamProgressPartition;
typedef StreamProgressTimelineKind = storage.StreamProgressTimelineKind;

/// Bind each resume query to the repository resolved for that operation.
/// Neither the SQLite connection nor its write API crosses into the view.
final class WorkspaceResumeReader {
  WorkspaceResumeReader._(this._repository);
  final storage.SqliteLibraryRepository _repository;

  static WorkspaceResumeReader? from(LibraryCatalogRepository? repository) =>
      repository is storage.SqliteLibraryRepository ? WorkspaceResumeReader._(repository) : null;

  Future<List<StreamProgress>> listStreamProgressForWorks(Set<String> ids) =>
      _repository.listStreamProgressForWorks(ids);

  Future<List<StreamProgress>> listRecentStreamProgress({
    required int limit,
    required int offset,
    required bool continuableOnly,
  }) => _repository.listRecentStreamProgress(limit: limit, offset: offset, continuableOnly: continuableOnly);

  Future<T> readCatalogSnapshot<T>(Future<T> Function(LibraryCatalogSnapshot) read) =>
      _repository.readCatalogSnapshot(read);
}

typedef _Stored = Map<String, Object?>;

extension _VerifiedPlayback on StreamSourceSnapshotCodec {
  static _Stored _store(PlaybackRule rule) {
    final doc = rule.compiled.document.toJson();
    return {
      'enabled': rule.enabled,
      'document': {...doc, 'rule': _stripWebviewForStorage(doc['rule'])},
    };
  }

  // Rebuild from the current collection, never trust a cached projected row:
  // permissions or a revocation may have changed while resolving the source.
  _Stored? _withPlayback(String id, String version, DateTime at) {
    final nativeRows = <_Stored>[];
    final nativeRecent = <String, Map<String, DateTime>>{};
    final old = StreamSourceSnapshotCodec.decodeRecent(native['recentPlayback']);
    final nativeVersions = <String, String>{};
    for (final row in StreamRuleBindingSnapshot.entries(native)) {
      final doc = row.rule.compiled.document;
      nativeVersions[doc.id] = doc.version;
      final versions = {doc.version};
      final history = <_Stored>[];
      if (row.history case final List<Object?> rows) {
        for (final raw in rows) {
          final prior = StreamRuleBindingSnapshot.version(raw);
          if (prior == null) continue;
          final previous = prior.compiled.document;
          if (previous.id == doc.id && versions.add(previous.version)) history.add(_store(prior));
        }
      }
      nativeRows.add({..._store(row.rule), 'history': history});
      final recent = old[doc.id];
      if (recent != null) {
        recent.removeWhere((key, _) => !versions.contains(key));
        if (recent.isNotEmpty) nativeRecent[doc.id] = recent;
      }
    }
    final projected = <_Stored>[];
    final projectedVersions = <String, String?>{};
    void add(StreamSourceItem item, String namespace, String? repo, bool enabled) {
      final key = 'srcp_${_sha256Hex(namespace).substring(0, 24)}';
      final blocked =
          item.safety != StreamSourceItemSafety.active ||
          collection.blockForIdentity(repositoryId: repo, upstreamId: item.upstreamId, itemId: item.itemId) != null;
      final raw = StreamSourceSnapshotCodec.embeddedMap(jsonDecode(item.ruleJson));
      if (raw == null) throw const FormatException('Invalid stored rule');
      const importer = StreamRuleImporter();
      final saved = importer.importPersisted(raw).entries.single;
      if (saved.compiled == null || saved.rule == null) throw const FormatException('Invalid stored rule');
      final payload = Map<String, Object?>.of(saved.rule!.payload);
      payload['id'] = key;
      if (payload.containsKey('ruleId')) payload['ruleId'] = key;
      payload['useNativePlayer'] = item.useNativePlayer;
      payload['antiCrawlerEnabled'] = item.antiCrawlerEnabled;
      if (item.permissions.useWebview) {
        payload['useWebview'] = true;
      } else {
        payload.remove('useWebview');
      }
      if (StreamRuleSafety.containsUnsafeContent(payload)) throw const FormatException('Unsafe rule');
      final compiled = importer.importPayload(payload).entries.single;
      final document = compiled.rule;
      if (!compiled.persisted || document == null || compiled.compiled == null) {
        throw const FormatException('Invalid projection');
      }
      projected.add({
        'enabled': item.enabled && enabled && !blocked,
        'document': document.toJson(),
        'history': const [],
      });
      projectedVersions[key] = blocked ? null : document.version;
    }

    for (final repo in collection.repositories) {
      for (final group in repo.collections) {
        for (final item in group.orderedItems) {
          add(
            item,
            'repo|${repo.repositoryId}|${group.collectionId}|${item.itemId}',
            repo.repositoryId,
            repo.enabled && !group.paused,
          );
        }
      }
    }
    for (final item in collection.directItems) {
      add(item, 'direct|${item.itemId}', null, true);
    }
    final nativeRule = nativeVersions.containsKey(id);
    if ((nativeRule ? nativeVersions[id] : projectedVersions[id]) != version) return null;
    final projectedTimes = {for (final e in projectedRecent.entries) e.key: Map.of(e.value)};
    final times = nativeRule ? nativeRecent : projectedTimes;
    final existing = times[id]?[version];
    if (existing != null && !at.isAfter(existing)) return null;
    (times[id] ??= {})[version] = at;
    final merged = {for (final e in nativeRecent.entries) e.key: Map.of(e.value)};
    for (final entry in projectedTimes.entries) {
      final target = merged[entry.key] ??= {};
      for (final time in entry.value.entries) {
        final previous = target[time.key];
        if (previous == null || time.value.isAfter(previous)) target[time.key] = time.value;
      }
    }
    final nativeBinding = {
      'schema': ruleSnapshotSchema,
      'autoSelectSource': StreamRuleBindingSnapshot.parseMap(native).autoSelectSource,
      'rules': nativeRows,
      'recentPlayback': _encodeRecent(nativeRecent),
    };
    return {
      ...nativeBinding,
      'rules': [...nativeRows, ...projected],
      'recentPlayback': _encodeRecent(merged),
      'sourceSnapshot': {
        'schema': 'vela.stream_source_snapshot.v1',
        'nativeRuleBinding': nativeBinding,
        'sourceCollection': collection.toJson(),
        'workPreferences': workPreferences,
        'projectedRecentPlayback': _encodeRecent(projectedTimes),
      },
    };
  }
}

/// Only verified recent playback may append a stamp. Keep the existing CAS
/// fence, conflict retry limit, revocation check and monotonic IDs.
final class StreamSourceSnapshotBinding {
  StreamSourceSnapshotBinding({required this.repositoryResolver, required this.clock});
  final Future<storage.SqliteLibraryRepository?> Function() repositoryResolver;
  final DateTime Function() clock;
  int _sequence = 0;

  Future<bool> recordVerifiedPlayback({
    required String ruleId,
    required String ruleVersion,
    required DateTime playedAt,
  }) async {
    final id = ruleId.trim();
    final version = ruleVersion.trim();
    if (id.isEmpty || version.isEmpty) return false;
    for (var attempt = 0; attempt < 4; attempt++) {
      try {
        final repo = await repositoryResolver();
        final base = await repo?.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
        if (base == null) return false;
        final original = StreamSourceSnapshotCodec.decodeMap(base.rules);
        final encoded = original._withPlayback(id, version, playedAt);
        if (encoded == null) return false;
        final writer = await repositoryResolver();
        if (writer == null) return false;
        final digest = _sha256Hex(_canonicalJson(encoded));
        final latest = await writer.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
        if (latest != null) {
          final current = StreamSourceSnapshotCodec.decodeMap(latest.rules);
          if (_crossesRevocation(current.collection, original.collection)) continue;
        }
        var stamp = clock().toUtc();
        if (latest != null && !stamp.isAfter(latest.createdAt)) {
          stamp = latest.createdAt.add(const Duration(microseconds: 1));
        }
        final seed = '$digest|${base.snapshotId}|${stamp.microsecondsSinceEpoch}|${++_sequence}';
        final result = await writer.compareAndSaveStreamRuleSnapshot(
          storage.StreamRuleSnapshot(
            snapshotId: 'srcsnap_${_sha256Hex(seed).substring(0, 32)}',
            scopeKey: kStreamSourceSnapshotScopeKey,
            ruleVersion: 'srcv_${_sha256Hex('v|$seed').substring(0, 24)}',
            digest: digest,
            rules: encoded,
            sourceLabel: 'stream_source_snapshot',
            observedAt: stamp,
            createdAt: stamp,
          ),
          expectedSnapshotId: base.snapshotId,
        );
        if (result.outcome == storage.StreamRuleSnapshotSaveOutcome.added) return true;
        if (result.outcome != storage.StreamRuleSnapshotSaveOutcome.conflict) return false;
      } catch (_) {
        return false;
      }
    }
    return false;
  }
}

bool _crossesRevocation(StreamSourceCollectionSnapshot latest, StreamSourceCollectionSnapshot candidate) {
  for (final block in latest.blockRecords) {
    final next = candidate.blockForIdentity(
      repositoryId: block.repositoryId,
      upstreamId: block.upstreamId,
      itemId: block.itemId,
    );
    if (next == null || next.safety == StreamSourceItemSafety.active) {
      return true;
    }
  }
  return false;
}

Object? _stripWebviewForStorage(Object? value) {
  if (value is Map) {
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) {
        throw const FormatException('Invalid map key');
      }
      final lower = key.toLowerCase();
      if (lower == 'usewebview' || lower == 'webview') {
        if (entry.value == true) {
          result[key] = true;
        }
        continue;
      }
      result[key] = _stripWebviewForStorage(entry.value);
    }
    return result;
  }
  if (value is List) {
    return <Object?>[for (final item in value) _stripWebviewForStorage(item)];
  }
  return value;
}

Map<String, Object?> _encodeRecent(Map<String, Map<String, DateTime>> recent) => <String, Object?>{
  for (final entry in recent.entries)
    if (entry.value.isNotEmpty)
      entry.key: <String, Object?>{
        for (final version in entry.value.entries) version.key: version.value.toUtc().toIso8601String(),
      },
};

String _canonicalJson(Object? value) {
  Object? normalize(Object? current) {
    if (current is Map) {
      final keys = current.keys.map((key) => key.toString()).toList()..sort();
      return <String, Object?>{for (final key in keys) key: normalize(current[key])};
    }
    if (current is List) {
      return current.map(normalize).toList(growable: false);
    }
    return current;
  }

  return jsonEncode(normalize(value));
}

String _sha256Hex(String text) => sha256.convert(utf8.encode(text)).toString();
