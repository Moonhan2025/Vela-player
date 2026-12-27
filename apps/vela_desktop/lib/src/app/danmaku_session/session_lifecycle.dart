import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../danmaku/danmu_api_sidecar_client.dart';
import '../../danmaku/danmaku_binding_store.dart';
import '../../danmaku/danmaku_block_rule_store.dart';
import '../../danmaku/vela_danmaku_pipeline.dart';

/// Severity passed to the existing notification callbacks.
enum VelaToastKind { success, info, warning, error }

typedef ReadMediaSession =
    ({int generation, MediaItem? item, MediaEpisodeIdentity? identity, PlaybackState playback, bool visible})
    Function();
typedef PublishToast = void Function(String, {String? subtitle, VelaToastKind kind});
typedef PublishActionToast = void Function(
  String, {
  String? subtitle,
  VelaToastKind kind,
  required String actionLabel,
  required VoidCallback onAction,
});

/// Owns the playback subscription, measurement and automatic work for one
/// coordinator. Media identity and generation always come from playback.
final class SessionLifecycle {
  SessionLifecycle({
    required this.pipeline,
    required this.bindings,
    required this.blockRules,
    required this.autoLoad,
    required this._readSession,
    required this.displayInfo,
    required this.readPosition,
    required this._seekTo,
    required this.clock,
    required this.publishToast,
    required this.publishActionToast,
    required this.onChanged,
    required this._beginTrace,
    required this.milestone,
    required this._loadEpisode,
    required this._cancelManualQueries,
    required this._discardStreamPreload,
    required this._retireSupplement,
    required this._checkDuration,
    required this._isVisible,
    required this._isOnline,
    required this._syncOffsets,
    required this._clearWrittenOffsets,
    required this._forgetSupplementOffset,
  }) {
    final active = pipeline;
    if (active is VelaDanmakuPipeline) {
      _refreshBurstPeaks();
      active.timelineChanges.addListener(_refreshBurstPeaks);
    }
  }

  final DanmakuPipeline pipeline;
  final DanmakuBindingCacheStore bindings;
  final DanmakuBlockRuleStore blockRules;
  final DanmakuAutoLoadCoordinator autoLoad;
  final ReadMediaSession _readSession;
  final MediaDisplayInfo? Function(MediaItem, MediaEpisodeIdentity?) displayInfo;
  final Duration Function() readPosition;
  final Future<void> Function(Duration) _seekTo;
  final DateTime Function() clock;
  final PublishToast publishToast;
  final PublishActionToast? publishActionToast;
  final VoidCallback onChanged;
  final VoidCallback _beginTrace;
  final void Function(String, {int? count, int? fetchMs}) milestone;
  final Future<void> Function(MediaItem, int) _loadEpisode;
  final VoidCallback _cancelManualQueries;
  final VoidCallback _discardStreamPreload;
  final VoidCallback _retireSupplement;
  final void Function(Duration) _checkDuration;
  final bool Function() _isVisible;
  final bool Function(MediaItem) _isOnline;
  final VoidCallback _syncOffsets;
  final VoidCallback _clearWrittenOffsets;
  final VoidCallback _forgetSupplementOffset;

  int get generation => _readSession().generation;
  MediaItem? get item => _readSession().item;
  MediaEpisodeIdentity? get identity => _readSession().identity;
  PlaybackState get playback => _readSession().playback;
  bool get mediaVisible => _readSession().visible;

  bool isCurrent(int generation) => !_disposed && generation == this.generation;

  final _burstPeaks = ValueNotifier<List<DanmakuBurstPeak>>(const []);
  int? _closingBurstGeneration;

  List<DanmakuSourceInfo> _danmakuSources = const <DanmakuSourceInfo>[];
  List<DanmakuDensityBucket> _densityBuckets = const <DanmakuDensityBucket>[];

  final _danmakuSettingsChanges = ValueNotifier<int>(0);
  bool _localDanmakuHintShown = false;
  bool _danmakuLoadStartedForCurrentItem = false;
  int? _rateLimitedGeneration;
  Future<void>? _pendingDanmakuLoad;
  Completer<void>? _loadCancelled;
  StreamSubscription<List<DanmakuSourceInfo>>? _sourcesSubscription;
  bool _disposed = false;

  bool get disposed => _disposed;
  void markLoadStarted() => _danmakuLoadStartedForCurrentItem = true;
  bool get loadStarted => _danmakuLoadStartedForCurrentItem;
  Future<void>? get pendingLoad => _pendingDanmakuLoad;
  Completer<int> get firstMeasured => _firstMeasured;
  int get measuredSeconds => _measuredSeconds;
  bool get retriedFeature => _retriedFeature;
  void markFeatureRetried() => _retriedFeature = true;
  bool get hintShown => _localDanmakuHintShown;
  void markHintShown() => _localDanmakuHintShown = true;
  int? get rateLimitedGeneration => _rateLimitedGeneration;
  void markRateLimited(int load) => _rateLimitedGeneration = load;

  void adoptMatch(DanmuMatchRun run) => _automaticRun = run;
  bool ownsMatch(DanmuMatchRun run) => identical(_automaticRun, run);

  void cancelHint() {
    _loadingHint?.cancel();
    _loadingHint = null;
  }

  void scheduleHint(Timer timer) => _loadingHint = timer;
  void settingsChanged() => _danmakuSettingsChanges.value++;
  void replaceSources(List<DanmakuSourceInfo> sources, [List<DanmakuDensityBucket>? buckets]) {
    _danmakuSources = sources;
    if (buckets != null) _densityBuckets = buckets;
  }

  void attach() {
    final bindingCache = bindings;
    if (bindingCache is DiskDanmakuBindingStore) bindingCache.warmUp();
    _sourcesSubscription ??= pipeline.sourcesStream.listen((sources) {
      if (_disposed) return;
      _danmakuSources = sources;
      final pipeline = this.pipeline;
      if (pipeline is VelaDanmakuPipeline) {
        _densityBuckets = pipeline.currentDensityBuckets;
      }
      _syncOffsets();
      _danmakuSettingsChanges.value++;
      onChanged();
    });
  }

  Completer<int> _firstMeasured = Completer<int>();
  bool _retriedFeature = false;

  int? _measurementGeneration;
  int _measuredSeconds = 0;

  void _resetMeasurement(int generation) {
    _measurementGeneration = generation;
    _measuredSeconds = 0;
    if (!_firstMeasured.isCompleted) _firstMeasured.complete(0);
    _firstMeasured = Completer<int>();
    _retriedFeature = false;
    final pipeline = this.pipeline;
    if (pipeline is VelaDanmakuPipeline) pipeline.recordSessionDuration(Duration.zero);
  }

  void onMediaOpening([int? generation]) {
    _resetMeasurement(generation ?? this.generation);
    _beginTrace();
    final pipeline = this.pipeline;
    if (pipeline is VelaDanmakuPipeline) {
      unawaited(pipeline.updatePlaybackActivity(mediaActive: true, danmakuEnabled: _isVisible()));
    }
  }

  void recordMeasurement(PlaybackState state, int generation) {
    if (generation != _measurementGeneration ||
        !isCurrent(generation) ||
        _firstMeasured.isCompleted ||
        state.duration.inSeconds <= 0 ||
        state.status == PlaybackStatus.idle ||
        state.status == PlaybackStatus.error) {
      return;
    }
    final pipeline = this.pipeline;
    if (pipeline is VelaDanmakuPipeline) pipeline.recordSessionDuration(state.duration);
    _measuredSeconds = state.duration.inSeconds;
    _firstMeasured.complete(_measuredSeconds);
  }

  bool onPlaybackSample(PlaybackState state, {int? generation}) {
    final current = generation ?? this.generation;
    if (!isCurrent(current) || (generation == null && state.currentUri != null && state.currentUri != item?.locator)) {
      return false;
    }
    recordMeasurement(state, current);
    final previousBuckets = _densityBuckets;
    final pipeline = this.pipeline;
    if (pipeline is VelaDanmakuPipeline) {
      pipeline.setPlaybackRate(state.rate);
      pipeline.updateMediaDuration(state.duration);
      _densityBuckets = pipeline.currentDensityBuckets;
      _checkDuration(state.duration);
    }
    return !identical(previousBuckets, _densityBuckets);
  }

  void clearPreview() {
    final store = bindings;
    if (store is DiskDanmakuBindingStore) store.showPreview(null);
  }

  // A match can still own a sparse-pool lookup after handle.completed.
  // Keep that lifetime separate from the next route's speculative request.
  DanmuMatchRun? _automaticRun;
  Timer? _loadingHint;
  Timer? _quotaTimer;
  DanmuMatchRun? _quotaRecovery;

  void cancelQuotaRecovery() {
    _quotaTimer?.cancel();
    _quotaTimer = null;
    _quotaRecovery?.cancel();
    _quotaRecovery = null;
  }

  bool recoverAfterQuota(
    DateTime retryAt,
    bool Function() current,
    Future<void> Function(DanmuMatchRun) recover,
  ) {
    if (!_isVisible() || !current() || _quotaRecovery != null) return false;
    final run = _quotaRecovery = DanmuMatchRun(isCurrent: () => _isVisible() && current());
    _quotaTimer = Timer(retryAt.difference(clock()), () async {
      if (!run.active) return;
      try {
        await recover(run);
      } catch (_) {
        // A one-shot background refresh never replaces playback or re-arms.
        if (run.active) publishToast('弹幕自动重试失败，请稍后重新获取', kind: VelaToastKind.warning);
      }
    });
    return true;
  }

  void _retireRemoteWork() {
    cancelQuotaRecovery();
    cancelHint();
    _automaticRun?.cancel();
    _automaticRun = null;
    final pipeline = this.pipeline;
    if (pipeline is VelaDanmakuPipeline) {
      final client = pipeline.sidecarLifecycle;
      if (client is DanmuApiSidecarClient) {
        client.cancelDirectRequests();
        client.cancelBoundSupplement();
      }
    }
    _retireSupplement();
  }

  DanmuMatchRun startMatch(bool Function()? current) {
    _automaticRun?.cancel();
    return _automaticRun = DanmuMatchRun(isCurrent: current);
  }

  void cancelAutomaticWork() {
    clearPreview();
    autoLoad.cancelActive();
    _retireRemoteWork();
    _loadCancelled?.complete();
    _loadCancelled = null;
    _pendingDanmakuLoad = null;
    _danmakuLoadStartedForCurrentItem = false;
  }

  int? _playingGeneration;
  void cancelLoad() {
    // Logical navigation also calls this before it knows whether it can
    // open the next episode. Only a committed media change retires the pool.
    if (_playingGeneration == generation && item != null && _isOnline(item!)) {
      return;
    }
    _cancelManualQueries();
    _forgetSupplementOffset();
    cancelAutomaticWork();
    final pipeline = this.pipeline;
    if (pipeline is VelaDanmakuPipeline) {
      pipeline.advanceSessionGeneration();
    }
    _localDanmakuHintShown = false;
    _clearWrittenOffsets();
  }

  void onMediaClosing(int generation) {
    _measurementGeneration = null;
    if (!_firstMeasured.isCompleted) _firstMeasured.complete(0);
    _playingGeneration = null;
    _closingBurstGeneration = generation;
    _burstPeaks.value = const [];
    cancelLoad();
  }

  void clearSources() {
    _danmakuSources = const [];
    _densityBuckets = const [];
    _clearWrittenOffsets();
  }

  void loadForCurrent(MediaItem item, int generation, {String? confirmedUri}) {
    if (!isCurrent(generation)) return;
    if (_measurementGeneration != generation) _resetMeasurement(generation);
    final snapshot = playback;
    if (snapshot.currentUri == (confirmedUri ?? item.locator)) {
      recordMeasurement(snapshot, generation);
    }
    _retireRemoteWork();
    _playingGeneration = generation;
    clearPreview();
    _localDanmakuHintShown = false;
    final cancelled = _loadCancelled = Completer<void>();
    final pending = Future.any([_loadEpisode(item, generation), cancelled.future]);
    _pendingDanmakuLoad = pending;
    unawaited(
      pending.whenComplete(() {
        if (!identical(_pendingDanmakuLoad, pending)) return;
        _pendingDanmakuLoad = null;
        _loadCancelled = null;
      }),
    );
  }

  Future<void> attachLocalFiles(List<String> danmakuPaths, int generation) async {
    if (danmakuPaths.isNotEmpty) {
      await _pendingDanmakuLoad;
      if (!isCurrent(generation)) return;
      final pipeline = this.pipeline;
      if (pipeline is VelaDanmakuPipeline) {
        for (final dmPath in danmakuPaths) {
          if (!isCurrent(generation)) return;
          await pipeline.attachLocalDanmakuFile(dmPath);
        }
        if (!isCurrent(generation)) return;
        publishToast(
          '已挂载本地弹幕（${danmakuPaths.length} 个文件）',
          subtitle: p.basename(danmakuPaths.first),
          kind: VelaToastKind.success,
        );
      }
    }
  }

  ValueListenable<List<DanmakuBurstPeak>> get burstPeaksNotifier => _burstPeaks;

  void _refreshBurstPeaks() {
    // A rule edit can rebuild the old timeline while the backend is stopping.
    if (_closingBurstGeneration == generation) return;
    final pipeline = this.pipeline;
    if (pipeline is VelaDanmakuPipeline) {
      _burstPeaks.value = pipeline.currentBurstPeaks;
    }
  }

  Future<void> jumpToNextDanmakuBurst() async {
    if (_disposed || !mediaVisible) return;
    final target = DanmakuBurstPeakExtractor.findNextPeakTimestamp(
      peaks: _burstPeaks.value,
      currentPosition: playback.position,
    );
    if (target == null) {
      publishToast('后方暂无更高能波峰');
      return;
    }
    final generation = this.generation;
    await _seekTo(target);
    if (isCurrent(generation)) publishToast('已跳至下一高能波峰');
  }

  Listenable get danmakuSettingsChanges => _danmakuSettingsChanges;
  List<DanmakuSourceInfo> get danmakuSources => _danmakuSources;
  List<DanmakuDensityBucket> get densityBuckets {
    final pipeline = this.pipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline.currentDensityBuckets : _densityBuckets;
  }

  void dispose() {
    _cancelManualQueries();
    clearPreview();
    if (_disposed) return;
    _disposed = true;
    _retireRemoteWork();
    _discardStreamPreload();
    _loadCancelled?.complete();
    _loadCancelled = null;
    _pendingDanmakuLoad = null;
    unawaited(_sourcesSubscription?.cancel());
    autoLoad.dispose();
    final pipeline = this.pipeline;
    if (pipeline is VelaDanmakuPipeline) {
      pipeline.timelineChanges.removeListener(_refreshBurstPeaks);
    }
    _burstPeaks.dispose();
    blockRules.dispose();
    _danmakuSettingsChanges.dispose();
  }
}
