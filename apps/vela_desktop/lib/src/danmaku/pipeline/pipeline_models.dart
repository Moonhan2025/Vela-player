import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../danmaku_block_rule_store.dart';
import '../danmu_api_sidecar_client.dart';

/// Four-dimensional version fence guarding every async danmaku writeback.
@immutable
final class DanmakuVersionFence {
  const DanmakuVersionFence({
    required this.sessionGeneration,
    required this.bindingRevision,
    required this.sourceRevision,
    required this.archiveEpoch,
  });

  final int sessionGeneration;
  final int bindingRevision;
  final int sourceRevision;
  final int archiveEpoch;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DanmakuVersionFence &&
          sessionGeneration == other.sessionGeneration &&
          bindingRevision == other.bindingRevision &&
          sourceRevision == other.sourceRevision &&
          archiveEpoch == other.archiveEpoch;

  @override
  int get hashCode => Object.hash(sessionGeneration, bindingRevision, sourceRevision, archiveEpoch);
}

/// Optional fetcher hook for multi-source partial/SWR remote refresh.
typedef ExternalDanmakuSourceFetcher = Future<DanmuMatchFetchResult?> Function(
  String sourceId, {
  required String episodeKey,
  required String mediaCanonicalId,
  Duration? timeoutOverride,
});

class DanmakuSourceBucket {
  DanmakuSourceBucket({
    required this.info,
    required this.rawComments,
    this.platformId,
    this.canonicalTargetKey,
  });

  DanmakuSourceInfo info;
  final List<DanmakuComment> rawComments;
  int? manualOffsetMs;
  bool? manualEnabled;
  String? platformId;
  String? canonicalTargetKey;

  void setInfo({Duration? offset, bool? enabled, int? commentCount, String? label}) {
    info = DanmakuSourceInfo(
      sourceId: info.sourceId,
      providerName: info.providerName,
      label: label ?? info.label,
      commentCount: commentCount ?? info.commentCount,
      offset: offset ?? info.offset,
      enabled: enabled ?? info.enabled,
    );
  }
}

const pipelineSupplementalSourceId = 'danmu_api_supplement';

/// One session per pipeline. The four counters are advanced here, including
/// when a loader replaces an episode without an explicit clear.
abstract class PipelineSession implements DanmakuPipeline {
  PipelineSession({
    this._sidecarClient,
    this.blockRuleStore,
    this.offlineArchive,
    required this._clock,
    required this._lowMemoryMode,
  });

  final DanmakuBlockRuleStore? blockRuleStore;
  final OfflineDanmakuArchive? offlineArchive;
  final bool Function()? _lowMemoryMode;
  final DanmuApiSidecarClient? _sidecarClient;
  final DateTime Function() _clock;

  final StreamController<List<DanmakuSourceInfo>> _sourcesController =
      StreamController<List<DanmakuSourceInfo>>.broadcast();

  final Map<String, DanmakuSourceBucket> _sources = <String, DanmakuSourceBucket>{};

  final Map<String, bool> _sourceEnabledStates = <String, bool>{};

  bool _disposed = false;
  int _episodeRevision = 0;
  int _sessionGeneration = 0;
  int _bindingRevision = 0;
  int _sourceRevision = 0;
  int _archiveEpoch = 0;
  String? _activeEpisodeKey;
  String? _activeMediaCanonicalId;
  String? _pendingMediaCanonicalId;

  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream => _sourcesController.stream;

  List<DanmakuSourceInfo> get currentSources =>
      _sources.values.map((b) => b.info).toList(growable: false);

  bool get hasMatchedExternalSource => _sources.entries.any(
    (entry) =>
        entry.key != 'user_local' && entry.value.info.enabled && entry.value.rawComments.isNotEmpty,
  );

  /// Whether phase 1 local loading attached a non-user danmaku file (the
  /// adjacent `.xml` / `.json` sidecar). Drives the C2 coordinator's
  /// `hasExternalSidecar` flag so a local hit suppresses the manual-search
  /// prompt even if the remote phase times out.
  bool get hasLocalFileSidecar => _sources.entries.any(
    (entry) =>
        entry.key == 'local_sidecar' &&
        entry.value.info.enabled &&
        entry.value.rawComments.isNotEmpty,
  );

  bool get hasOfflineArchive => offlineArchive != null;

  DanmakuVersionFence get currentFence => DanmakuVersionFence(
    sessionGeneration: _sessionGeneration,
    bindingRevision: _bindingRevision,
    sourceRevision: _sourceRevision,
    archiveEpoch: _archiveEpoch,
  );

  bool matchesFence(DanmakuVersionFence fence) =>
      !_disposed &&
      fence.sessionGeneration == _sessionGeneration &&
      fence.bindingRevision == _bindingRevision &&
      fence.sourceRevision == _sourceRevision &&
      fence.archiveEpoch == _archiveEpoch;

  int advanceBindingRevision() => ++_bindingRevision;

  int advanceSourceRevision() => ++_sourceRevision;

  bool isSourceEnabled(String sourceId) => _sourceEnabledStates[sourceId] ?? true;
}

/// Only pipeline libraries import these operations. The public entry exports
/// the fence and fetcher types, never the mutable session or its extensions.
extension PipelineAccess on PipelineSession {
  bool get disposed => _disposed;
  void markDisposed() => _disposed = true;
  DanmuApiSidecarClient? get sidecarClient => _sidecarClient;
  DateTime Function() get clock => _clock;
  bool get hasRuntimeSettings => _lowMemoryMode != null;
  bool? get lowMemoryMode => _lowMemoryMode?.call();
  int get sessionGeneration => _sessionGeneration;
  int get episodeRevision => _episodeRevision;
  int invalidateArchive() => ++_archiveEpoch;

  String? get activeEpisodeKey => _activeEpisodeKey;
  String? get activeMediaCanonicalId => _activeMediaCanonicalId;
  String? get pendingMediaCanonicalId => _pendingMediaCanonicalId;
  set pendingMediaCanonicalId(String? id) => _pendingMediaCanonicalId = id;

  void selectEpisode(String? key, String? mediaId) {
    _activeEpisodeKey = key;
    _activeMediaCanonicalId = mediaId;
  }

  int nextGeneration() {
    _episodeRevision++;
    return ++_sessionGeneration;
  }

  DanmakuVersionFence beginLoad() {
    final generation = nextGeneration();
    return DanmakuVersionFence(
      sessionGeneration: generation,
      bindingRevision: _bindingRevision,
      sourceRevision: _sourceRevision,
      archiveEpoch: _archiveEpoch,
    );
  }

  bool isCurrentEpisode(int revision) => !_disposed && revision == _episodeRevision;

  bool isCurrentLoad(int revision, DanmakuVersionFence fence) =>
      isCurrentEpisode(revision) && matchesFence(fence);

  bool get hasSources => _sources.isNotEmpty;
  bool hasSource(String id) => _sources.containsKey(id);
  DanmakuSourceBucket? source(String id) => _sources[id];
  Iterable<MapEntry<String, DanmakuSourceBucket>> get sourceEntries => _sources.entries;
  Iterable<DanmakuSourceBucket> get sourceBuckets => _sources.values;
  void installSource(DanmakuSourceBucket bucket) => _sources[bucket.info.sourceId] = bucket;
  void removeSource(String id) => _sources.remove(id);
  void clearSources() => _sources.clear();
  bool hasSourceState(String id) => _sourceEnabledStates.containsKey(id);
  void setSourceState(String id, bool enabled) => _sourceEnabledStates[id] = enabled;

  bool applyEnabledStates(List<DanmakuSourceStateEntry> entries, bool replace) {
    var changed = false;
    if (replace) {
      final retained = entries.map((e) => e.sourceKey.trim()).toSet();
      for (final key in _sourceEnabledStates.keys.toList()) {
        if (key == pipelineSupplementalSourceId || retained.contains(key)) continue;
        _sourceEnabledStates.remove(key);
        _sources[key]?.setInfo(enabled: true);
        changed = true;
      }
    }
    for (final entry in entries) {
      final key = entry.sourceKey.trim();
      if (key.isEmpty || key == pipelineSupplementalSourceId) continue;
      if (_sourceEnabledStates[key] != entry.enabled) {
        _sourceEnabledStates[key] = entry.enabled;
        changed = true;
      }
      final bucket = _sources[key];
      if (bucket != null && bucket.info.enabled != entry.enabled) {
        bucket.setInfo(enabled: entry.enabled);
        changed = true;
      }
    }
    return changed;
  }

  void emitSources() {
    if (!_sourcesController.isClosed) {
      _sourcesController.add(currentSources);
    }
  }

  Future<void> closeSources() => _sourcesController.close();
}

String normalizeCanonicalId(String? mediaCanonicalId, String episodeKey) {
  final trimmed = mediaCanonicalId?.trim() ?? '';
  if (trimmed.isNotEmpty) return trimmed;
  final ep = episodeKey.trim();
  return ep.isNotEmpty ? ep : 'default-media';
}

DanmakuLoadResult discardedLoad(String episodeKey) => DanmakuLoadResult(
  episodeKey: episodeKey,
  sources: const [],
  totalMergedCount: 0,
  densityBuckets: const [],
);
