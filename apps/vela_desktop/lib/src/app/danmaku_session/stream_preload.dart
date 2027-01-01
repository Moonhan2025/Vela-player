import 'dart:async';

import 'package:vela_core/vela_core.dart';

import '../../danmaku/danmu_api_sidecar_client.dart';
import '../../danmaku/danmu_match_service.dart';
import '../../danmaku/danmaku_binding_store.dart';
import '../../danmaku/vela_danmaku_pipeline.dart';

import 'binding_evidence.dart';
import 'danmaku_preferences.dart';
import 'session_lifecycle.dart';

enum PreloadStatus { success, noMatch, startupFailed, insufficientBudget, cancelled }

typedef StreamPool = ({
  PreloadStatus status,
  DanmakuEpisodeBinding? bound,
  ({DanmakuSeriesBinding binding, int target})? series,
  DanmuMatchFetchResult? result,
});

typedef PendingStream = ({
  DanmakuBindingKey key,
  bool Function() current,
  void Function(bool Function()) adopt,
  DanmuMatchRun run,
  Future<DanmakuBindingKey?> archive,
  Future<bool> ready,
  Future<StreamPool> work,
});

/// One speculative pool. Only the matching live request can take ownership.
final class StreamPreload {
  StreamPreload(this._session, this._evidence, this._preferences, this._readSeriesPreference);

  final SessionLifecycle _session;
  final BindingEvidence _evidence;
  final DanmakuPreferences _preferences;
  final Future<SeriesPreference?> Function(String)? _readSeriesPreference;

  // A route may be resolving while a different episode is still on screen.
  // Keep only one speculative fetch. It cannot publish, bind or write 1A.
  PendingStream? _preload;

  PendingStream? takeFor(MediaItem item, DanmakuBindingKey key, bool Function() current) {
    final pending = _preload;
    if (isOnline(item) && pending != null && pending.key == key && pending.current()) {
      _preload = null;
      _session.adoptMatch(pending.run);
      pending.adopt(() => current() && _session.ownsMatch(pending.run));
      return pending;
    }
    if (pending != null) discardStreamPreload();
    return null;
  }

  void retire(PendingStream pending) {
    pending.run.cancel();
    pending.adopt(() => false);
  }

  void discardStreamPreload() {
    final pending = _preload;
    if (pending != null) retire(pending);
    _preload = null;
  }

  void preloadStream(MediaItem item, bool Function() ownsAttempt) {
    discardStreamPreload();
    final pipeline = _session.pipeline;
    final identity = item.episodeIdentity;
    if (_session.disposed || pipeline is! VelaDanmakuPipeline || identity == null) {
      return;
    }
    final key = bindingKeyFor(item, identity);
    var owner = ownsAttempt;
    final epoch = pipeline.currentFence.archiveEpoch;
    final bindingRevision = pipeline.currentFence.bindingRevision;
    final client = pipeline.sidecarLifecycle;
    Object? issuingSession;
    bool current() =>
        !_session.disposed &&
        owner() &&
        (issuingSession == null ||
            client is DanmuApiSidecarClient && identical(issuingSession, client.sidecarSessionId)) &&
        pipeline.currentFence.bindingRevision == bindingRevision &&
        pipeline.currentFence.archiveEpoch == epoch;

    bool allowed() =>
        current() && pipeline.runtimeSettings?.lowMemoryMode != true && pipeline.isSourceEnabled('danmu_api');
    final run = DanmuMatchRun(isCurrent: allowed);
    final archive = findStreamArchive(pipeline, item, identity, key, current);
    final ready = Completer<bool>();
    Future<StreamPool> fetch() async {
      DanmakuEpisodeBinding? bound;
      ({DanmakuSeriesBinding binding, int target})? series;
      StreamPool miss(PreloadStatus status) => (status: status, bound: bound, series: series, result: null);
      try {
        if (await archive != null || !current()) {
          return miss(PreloadStatus.cancelled);
        }
        if (client is! DanmuApiSidecarClient || !pipeline.hasSidecarClient) {
          return miss(PreloadStatus.cancelled);
        }
        final pref = await _readSeriesPreference?.call(key.mediaCanonicalId);
        if (!current() || !(pref?.danmakuEnabled ?? _preferences.globalDanmakuVisible)) {
          return miss(PreloadStatus.cancelled);
        }
        final store = _session.bindings;
        if (store is DiskDanmakuBindingStore) await store.load();
        if (!allowed()) return miss(PreloadStatus.cancelled);
        final entry = store is DiskDanmakuBindingStore ? store.confirmed(key) : store.get(key);
        bound = entry != null && !entry.isExpired(_session.clock()) ? entry : null;
        final budget = _session.autoLoad.budgets.totalRemoteBudget;
        if (!await client.ensureSidecarAvailable().timeout(
          _session.autoLoad.budgets.sidecarReadyBudget,
          onTimeout: () => false,
        )) {
          return miss(PreloadStatus.startupFailed);
        }
        if (!allowed()) return miss(PreloadStatus.cancelled);
        issuingSession = client.sidecarSessionId;
        ready.complete(true);
        if (budget <= Duration.zero) {
          return miss(PreloadStatus.insufficientBudget);
        }
        final context = searchTitlesFor(item, identity, null);
        final seriesKey = key.mediaCanonicalId.toLowerCase();
        final Future<DanmuMatchFetchResult?> request;
        if (bound != null) {
          if (!bound.isManual) {
            DanmuMatchService.guardAutomaticLookup(run, context, identity.episodeNumber);
          }
          request = client.fetchBinding(bound, execution: run, budget: budget);
        } else {
          series = _evidence.mappedSeries(seriesKey, context, identity.episodeNumber);
          request = _evidence.runSeriesOrTitleDanmakuMatch(
            execution: run,
            pipeline: pipeline,
            seriesKey: seriesKey,
            fileName: matchName(item, identity),
            fileHash16Mb: null,
            fileSizeBytes: 0,
            mediaTitle: identity.series.title,
            episodeNumber: identity.episodeNumber,
            context: context,
            budget: budget,
            preloadClient: client,
            preloadItem: item,
            current: allowed,
          );
        }
        final result = await Future.any([request, run.cancelled.then<DanmuMatchFetchResult?>((_) => null)])
            .timeout(budget);
        if (!run.active) return miss(PreloadStatus.cancelled);
        if (result == null || result.comments.isEmpty) return miss(PreloadStatus.noMatch);
        return (status: PreloadStatus.success, bound: bound, series: series, result: result);
      } on TimeoutException {
        run.cancel();
        return miss(PreloadStatus.insufficientBudget);
      } catch (_) {
        return miss(PreloadStatus.startupFailed);
      } finally {
        if (!ready.isCompleted) ready.complete(false);
      }
    }

    _preload = (
      key: key,
      current: current,
      adopt: (next) => owner = next,
      run: run,
      archive: archive,
      ready: ready.future,
      work: fetch(),
    );
  }

  // 1A predates the catalog chapter keys. Check the same subject's earlier
  // spellings in place, without copying bodies or changing watch history.
  Future<DanmakuBindingKey?> findStreamArchive(
    VelaDanmakuPipeline pipeline,
    MediaItem item,
    MediaEpisodeIdentity identity,
    DanmakuBindingKey key,
    bool Function() current,
  ) async {
    final archive = pipeline.offlineArchive;
    if (archive == null) return null;
    final subject = subjectIdFor(identity.series);
    final local = int.tryParse(item.metadata['seasonEpisodeNumber'] ?? '');
    final raw = identity.episodeKey;
    // Never reinterpret an absolute E26 as season-local E26.
    final episodes = {
      key.episodeKey,
      if (local == null || !RegExp(r'^s\d+e\d+$', caseSensitive: false).hasMatch(raw)) raw,
    };
    final store = _session.bindings;
    if (store is DiskDanmakuBindingStore) await store.load();
    final projection = store is DiskDanmakuBindingStore && subject != null
        ? store.archiveKeyForSubject(subject, key.episodeKey)
        : null;
    final ids = <String>{
      key.mediaCanonicalId,
      ?projection?.mediaCanonicalId,
      if (subject != null) ...['bangumi:$subject', '$subject'],
    };
    try {
      for (final id in ids) {
        for (final episode in episodes) {
          if (!current()) return null;
          final candidate = DanmakuBindingKey(mediaCanonicalId: id, episodeKey: episode);
          if (store is DiskDanmakuBindingStore &&
              store.conflictsWithSubject(candidate, subject) &&
              store.confirmed(candidate)?.isManual != true) {
            continue;
          }
          final entries = await archive.list(candidate);
          for (final entry in entries) {
            if (!current()) return null;
            if (!pipeline.isSourceEnabled(entry.sourceId) ||
                entry.sourceId == VelaDanmakuPipeline.supplementalSourceId) {
              continue;
            }
            if (await pipeline.prepareArchiveBody(entry, current)) {
              return candidate;
            }
          }
        }
      }
    } catch (_) {
      // The normal fenced restore still handles corruption and eviction.
    }
    return null;
  }
}
