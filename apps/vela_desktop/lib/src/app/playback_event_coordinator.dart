import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';
import '../config/index.dart';
import 'danmaku_session/index.dart' show DanmakuSessionCoordinator;
import '../playback/libmpv_plan_b_player_backend.dart';
import 'audio_coordinator.dart';
import 'enhancement_coordinator.dart';
import 'playback_queue_coordinator.dart';
import 'system_watch_aids_coordinator.dart';
import 'chapter_coordinator.dart';
import 'playback_stage_coordinator.dart';
import 'track_presentation_coordinator.dart';
import 'danmaku_session/search_index.dart' show VelaToastKind;
import 'playback_orchestrator/playback_evidence.dart';
import 'playback_orchestrator/seek_echo_window.dart';

/// An immutable capture for a single backend sample. Synchronous listeners
/// can start a new transaction before the sample has finished dispatching.
typedef BackendSessionSnapshot = ({
  int generation,
  int? openingGeneration,
  String? uri,
  bool open,
});
enum _ReplayPhase { awaitingStart, started }

class PlaybackEventCoordinator {
  void Function(Duration, bool)? confirmWorker;
  void Function(bool)? workerEnded;
  PlaybackEventCoordinator({
    required this.playerBackend,
    required this.runtimeConfig,
    required this.audioCoordinator,
    required this.systemWatchAidsCoordinator,
    required this.enhancementCoordinator,
    required this.policy,
    required this.readDanmaku,
    required this.playbackQueueCoordinator,
    required this.chapters,
    required this.tracks,
    required this.stage,
    required this.droppedFiles,
    required this.handleDroppedPaths,
    required this.notifyListeners,
    required this.maybeRunSleepTimer,
    required this.readSession,
    required this.onOpeningSample,
    this.onPlaybackStateSample,
    this.onStreamPrefetch,
  });

  final PlayerBackend playerBackend;
  final VelaRuntimeConfig runtimeConfig;
  final AudioCoordinator audioCoordinator;
  final SystemWatchAidsCoordinator systemWatchAidsCoordinator;
  final EnhancementCoordinator enhancementCoordinator;
  final EnhancementPlaybackPolicy policy;
  // The danmaku constructor reads the initial playback snapshot immediately.
  final DanmakuSessionCoordinator Function() readDanmaku;
  DanmakuSessionCoordinator get danmakuSessionCoordinator => readDanmaku();
  final PlaybackQueueCoordinator playbackQueueCoordinator;
  final ChapterCoordinator chapters;
  final TrackPresentationCoordinator tracks;
  final PlaybackStageCoordinator stage;
  final Stream<List<String>>? droppedFiles;
  final Future<void> Function(List<String>) handleDroppedPaths;
  final VoidCallback notifyListeners;
  final VoidCallback maybeRunSleepTimer;
  final BackendSessionSnapshot Function() readSession;
  final void Function(int, PlaybackState) onOpeningSample;
  final void Function(int, PlaybackState)? onPlaybackStateSample;

  final void Function({bool refresh})? onStreamPrefetch;

  static bool reachedPrefetchPoint(PlaybackState state) =>
      state.isPlaying && state.duration > Duration.zero &&
      state.position.inMicroseconds * 5 >= state.duration.inMicroseconds * 4;

  final Stopwatch _uptime = Stopwatch()..start();
  final List<BackendLogEntry> _logs = <BackendLogEntry>[];
  final _logsRevision = ValueNotifier<int>(0);
  final List<StreamSubscription<dynamic>> _subs =
      <StreamSubscription<dynamic>>[];

  final ValueNotifier<PlaybackState> _playbackPositionNotifier =
      ValueNotifier<PlaybackState>(const PlaybackState());
  final ValueNotifier<PlaybackTelemetry> _telemetryNotifier =
      ValueNotifier<PlaybackTelemetry>(const PlaybackTelemetry());

  PlaybackState _playbackState = const PlaybackState();
  bool _completionLatched = false;
  _ReplayPhase? _replayPhase;
  final _evidence = PlaybackEvidence();
  (int, String)? _terminalStream;
  String? _lastRejectionNoticeKey;
  PlaybackTelemetry _telemetry = const PlaybackTelemetry();
  // Monotonic phase-locked clock for silky 120Hz+ danmaku interpolation.
  final Stopwatch _playbackStopwatch = Stopwatch()..start();
  final PlaybackClockPll _clockPll = PlaybackClockPll();

  bool _disposed = false;
  bool _attached = false;
  PlaybackState get playback => _playbackState;
  ValueListenable<PlaybackState> get position => _playbackPositionNotifier;
  ValueListenable<PlaybackTelemetry> get telemetryListenable => _telemetryNotifier;

  int _seekId = 0;
  final _seekEcho = SeekEchoWindow();
  bool? Function()? libraryOutput;
  VoidCallback? Function(int generation, Duration target)? prepareUserSeek;
  bool get _seeking => _seekEcho.active(readSession().generation, _uptime.elapsedMilliseconds);
  Duration get seekBase => _seeking ? _seekEcho.base(playback.position) : playback.position;

  Future<void> seek(
    Duration position, {
    required bool exact,
    VoidCallback? onPausedRollback,
  }) async {
    final target = _clampClockPosition(position);
    final session = readSession();
    final generation = session.generation;
    final bindAutoSkip = chapters.takeAutoSkipBinding();
    final automatic = bindAutoSkip != null;
    final release = automatic ? null :
        prepareUserSeek?.call(generation, target) ?? playbackQueueCoordinator.prepareLocalSeek(generation);
    _seekEcho.begin(generation, _uptime.elapsedMilliseconds, playback.position, target, release);
    final id = ++_seekId;
    bindAutoSkip?.call(() => !_disposed && id == _seekId);
    syncClock(target);
    try {
      await playerBackend.seek(target, exact: exact);
    } catch (_) {
      if (!_disposed && id == _seekId && _seeking) {
        final before = interpolatedPosition;
        _seekEcho.clear(rejected: true);
        syncClock(playback.position, rate: playback.rate);
        if (playback.status == PlaybackStatus.paused && before != interpolatedPosition) {
          onPausedRollback?.call();
        }
      }
      rethrow;
    }
    if (_disposed || id != _seekId || generation != readSession().generation) return;
    if (!automatic) playbackQueueCoordinator.confirmUserSeek(generation);
    if (!_seeking) return;
    final current = readSession();
    if (_seekEcho.hasHeld && (!current.open || current.openingGeneration != generation ||
        current.uri != session.uri || playback.currentUri != current.uri ||
        _terminalStream == (generation, current.uri) || playback.status == PlaybackStatus.completed ||
        playback.status == PlaybackStatus.error || playback.status == PlaybackStatus.idle)) {
      _seekEcho.clear();
      return;
    }
    final held = _seekEcho.succeed();
    if (held != null) _onPlaybackState(playback.copyWith(position: held), confirmed: true);
  }

  void resetCompletion({bool resetOutput = false}) {
    if (resetOutput) _telemetryNotifier.value = _telemetry = const PlaybackTelemetry();
    _seekEcho.clear();
    _replayPhase = null;
    _completionLatched = false;
    _evidence.reset();
    _terminalStream = null;
    _lastRejectionNoticeKey = null;
  }
  bool beginReplay() {
    if (_replayPhase == _ReplayPhase.awaitingStart) return false;
    final completed = _playbackState.status == PlaybackStatus.completed;
    resetCompletion();
    if (!completed) return false;
    // Exact seek can echo the previous completed state at both EOF and zero.
    // Do not feed either sample to the new tracker or online EOF admission.
    workerEnded?.call(false);
    _replayPhase = _ReplayPhase.awaitingStart;
    _playbackState = _playbackState.copyWith(
      position: Duration.zero,
      status: PlaybackStatus.paused,
    );
    _playbackPositionNotifier.value = _playbackState;
    return true;
  }

  void publish(PlaybackState state) {
    resetCompletion();
    _playbackState = state;
    _resetDropSampling();
    _playbackPositionNotifier.value = state;
  }

  void syncClock(Duration position, {double? rate, bool reset = false}) {
    if (!reset && rate == null) {
      _evidence.seek(position);
    }
    _clockPll.hardSync(
      position: reset ? Duration.zero : _clampClockPosition(position),
      monotonicElapsedUs: _playbackStopwatch.elapsedMicroseconds,
      rate: rate ?? _playbackState.rate,
      isPlaying: !reset && _playbackState.isPlaying,
      duration: reset ? Duration.zero : _playbackState.duration,
    );
  }

  void _notifyOnlineRejectionOnce(
    int generation,
    String uri,
    String message,
  ) {
    final key = '$generation|$uri';
    if (_lastRejectionNoticeKey == key) return;
    _lastRejectionNoticeKey = key;
    policy.pushToast(
      '在线播放未正常结束',
      subtitle: message,
      kind: VelaToastKind.warning,
      duration: const Duration(seconds: 5),
    );
  }

  bool _statsVisible = false;
  bool _sampling = false;

  void observeTelemetry(bool observed) {
    _statsVisible = observed;
    _syncTelemetryDemand();
  }

  void _resetDropSampling() {
    SessionEvents.active(enhancementCoordinator.activeSlot, enhancementCoordinator.activeSlotSpec);
    _lastDrops = null;
    policy.resetDropWindow();
    _syncTelemetryDemand();
  }

  (int, int)? _lastDrops;
  final _sinceSample = Stopwatch();

  void _recordDownload() =>
      SessionEvents.download(enhancementCoordinator.downloadStateNotifier.value);

  void _recordFilter() =>
      SessionEvents.filter(enhancementCoordinator.filterFailedNotifier.value);

  void _syncTelemetryDemand() {
    if (_disposed) return;
    final backend = playerBackend;
    final needed = _statsVisible ||
        (_playbackState.isPlaying && policy.needsDropSamples);
    if (_sampling != needed && backend is PlaybackTelemetryControl) {
      _sampling = needed;
      backend.setTelemetryObserved(needed);
    }
  }

  PlaybackTelemetry get telemetry => _telemetry;
  bool hasVideoOutput(int generation, PlaybackState state) => _evidence.hasVideoOutput(generation, state);

  Future<void> _confirmOutput(BackendSessionSnapshot session, Future<PlaybackTelemetry?> probe) async {
    PlaybackTelemetry? output;
    try {
      output = await probe;
    } catch (error) {
      debugPrint('Video output probe failed: ${error.runtimeType}');
    }
    if (!_disposed && readSession() == session && playback.currentUri == session.uri &&
        playback.isPlaying && _evidence.confirmVideo(session, output)) {
      playbackQueueCoordinator.admitDirectSample(playback, video: true, interrupted: false);
      onOpeningSample(session.generation, playback);
    }
  }

  ValueListenable<int> get logsRevisionListenable => _logsRevision;
  List<BackendLogEntry> get recentLogs => List<BackendLogEntry>.unmodifiable(_logs);
  /// Computes smooth current playback position at display refresh rate.
  Duration get interpolatedPosition =>
      _clockPll.positionAt(_playbackStopwatch.elapsedMicroseconds);

  static bool _tracksEqual(List<TrackInfo> a, List<TrackInfo> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x.id != y.id ||
          x.type != y.type ||
          x.title != y.title ||
          x.language != y.language ||
          x.codec != y.codec ||
          x.isDefault != y.isDefault ||
          x.isSelected != y.isSelected ||
          x.isExternal != y.isExternal) {
        return false;
      }
    }
    return true;
  }

  Duration _clampClockPosition(Duration position) {
    if (position < Duration.zero) return Duration.zero;
    final duration = _playbackState.duration;
    if (duration > Duration.zero && position > duration) return duration;
    return position;
  }

  void _onPlaybackState(PlaybackState state, {bool confirmed = false}) {
    if (_disposed) return;
    final session = readSession();
    final current = session.openingGeneration == session.generation;
    final matches = current && state.currentUri == session.uri;
    if ((state.currentUri != null && session.generation != 0 && !matches) ||
        (state.status == PlaybackStatus.error && !matches) ||
        (state.status == PlaybackStatus.completed && (!matches || !session.open))) {
      return;
    }
    if (state.status == PlaybackStatus.completed &&
        tracks.readItem()?.kind == MediaSourceKind.localFile) {
      // Queued EOF after reopen can contradict the backend's newer state.
      final live = playerBackend.currentState;
      if (live.currentUri == state.currentUri && live.status != PlaybackStatus.completed) return;
    }
    if (matches && !confirmed && _seeking) {
      state = _seekEcho.filter(state, playback, _uptime.elapsedMilliseconds);
    }
    if (_replayPhase != null && matches) {
      if (state.status == PlaybackStatus.completed) {
        if (_replayPhase == _ReplayPhase.awaitingStart) return;
        // A standalone file without a queue has no watch partition or
        // successor. Keep its normal end screen even with sparse samples.
        if (playbackQueueCoordinator.queueListenable.value.hasCurrent &&
            _evidence.isStaleReplayEnd(state)) {
          return;
        }
        _replayPhase = null;
      } else if (state.isPlaying) {
        _replayPhase = _ReplayPhase.started;
      } else if (state.status == PlaybackStatus.error) {
        _replayPhase = null;
      }
    }
    final stateUri = state.currentUri ?? session.uri;
    final item = playbackQueueCoordinator.queueListenable.value.current?.item;
    final online = matches && item?.kind == MediaSourceKind.communityExtension;
    final webdav = matches && item?.kind == MediaSourceKind.privateCloud &&
        item?.metadata['sourceProtocol'] == MediaSourceProtocol.webdav.name;
    final library = matches && !online ? libraryOutput?.call() : null;
    final streamKey = stateUri == null ? null : (session.generation, stateUri);
    if ((online || webdav || library != null) && streamKey != null && _terminalStream == streamKey) return;
    if (matches && state.currentUri != null) {
      _evidence.ensureAdmissionKey(session.generation, state.currentUri!);
      if (session.open && !hasVideoOutput(session.generation, state)) {
        final probe = _evidence.probeVideo(playerBackend, state, _uptime.elapsedMilliseconds);
        if (probe != null) unawaited(_confirmOutput(session, probe));
      }
      if (state.status != PlaybackStatus.completed &&
          state.status != PlaybackStatus.error &&
          state.status != PlaybackStatus.idle) {
        _evidence.observe(session, state, matches: matches, telemetry: _telemetry);
      }
    }
    final video = hasVideoOutput(session.generation, state);
    if (matches && !playbackQueueCoordinator.admitDirectSample(state, video: video,
        interrupted: state.status == PlaybackStatus.completed && _evidence.interruptedWebdavEnd(state))) {
      if (state.status != PlaybackStatus.completed) return;
      state = state.copyWith(status: PlaybackStatus.error, errorMessage: '未确认视频正常播放结束，已保留原进度');
    }
    if (matches && video && state.position > Duration.zero &&
        state.duration > state.position && (state.isPlaying || state.status == PlaybackStatus.paused)) {
      confirmWorker?.call(state.position, state.isPlaying);
    }
    if ((online || webdav || library != null) && state.status == PlaybackStatus.error) {
      _terminalStream = streamKey;
    }

    // Latch completion across trailing pause/buffering events. Online
    // completion still requires unified natural-EOF admission first.
    PlaybackState effectiveState;
    if (state.status == PlaybackStatus.completed) {
      if (library == false || (webdav || library != null) && _evidence.interruptedWebdavEnd(state)) {
        // Fail over before either the end card or watch tracker sees EOF.
        _terminalStream = streamKey;
        _completionLatched = false;
        effectiveState = state.copyWith(
          status: PlaybackStatus.error,
          errorMessage: webdav ? 'WebDAV 读取中断，未正常播放到片尾' : '未确认视频正常播放结束，已保留原进度',
        );
      } else if (online) {
        final fresh = readSession();
        final stillCurrent =
            fresh.generation == session.generation &&
            fresh.openingGeneration == fresh.generation &&
            fresh.open;
        final admission = _evidence.admitOnlineCompletion(
          session,
          state,
          current: current && stillCurrent,
          matches: matches,
          stateUri: stateUri,
        );
        if (!admission.admitted) {
          _terminalStream = streamKey;
          _completionLatched = false;
          effectiveState = state.copyWith(
            status: PlaybackStatus.error,
            errorMessage: admission.message,
          );
          _notifyOnlineRejectionOnce(
            session.generation,
            stateUri ?? '',
            admission.message,
          );
        } else {
          _terminalStream = streamKey;
          _completionLatched = true;
          effectiveState = state;
        }
      } else {
        _completionLatched = true;
        effectiveState = state;
      }
    } else {
      if (state.status == PlaybackStatus.opening ||
          state.status == PlaybackStatus.idle ||
          state.status == PlaybackStatus.playing ||
          state.status == PlaybackStatus.error) {
        _completionLatched = false;
      }
      effectiveState = _completionLatched ? _playbackState : state;
    }
    if (matches && _completionLatched) workerEnded?.call(true);
    final prev = _playbackState;
    _playbackState = effectiveState;
    if (prev.status != effectiveState.status ||
        prev.currentUri != effectiveState.currentUri ||
        prev.rate != effectiveState.rate) {
      _resetDropSampling();
    }
    systemWatchAidsCoordinator.onPlaybackActiveChanged(
      effectiveState.isPlaying && matches,
    );
    maybeRunSleepTimer();
    if (effectiveState.isPlaying && !prev.isPlaying) stage.pauseIfMinimized();
    _playbackPositionNotifier.value = effectiveState;
    if (_disposed || readSession().generation != session.generation) return;
    if (online && session.open && onStreamPrefetch != null && reachedPrefetchPoint(effectiveState)) {
      final duration = effectiveState.duration;
      final position = effectiveState.position;
      onStreamPrefetch!(refresh: position.inMicroseconds * 100 >= duration.inMicroseconds * 92 ||
          duration - position <= const Duration(seconds: 90));
    }
    if (matches) onOpeningSample(session.generation, effectiveState);
    if (_disposed || readSession().generation != session.generation) return;
    if (matches ||
        (current &&
            state.status == PlaybackStatus.completed &&
            session.open)) {
      onPlaybackStateSample?.call(session.generation, effectiveState);
    }
    if (_disposed || readSession().generation != session.generation) return;

    final clockChanged = effectiveState.position != prev.position ||
        effectiveState.status != prev.status ||
        effectiveState.rate != prev.rate ||
        effectiveState.duration != prev.duration;
    if (clockChanged) {
      _clockPll.updateSample(
        samplePosition: effectiveState.position,
        monotonicElapsedUs: _playbackStopwatch.elapsedMicroseconds,
        rate: effectiveState.rate,
        isPlaying: effectiveState.isPlaying,
        duration: effectiveState.duration,
      );
    }
    if (session.open && current) {
      if (effectiveState.status == PlaybackStatus.idle ||
          effectiveState.status == PlaybackStatus.error) {
        policy.cancelHoldCompare();
        chapters.reset();
      } else if (matches && clockChanged) {
        chapters.onClockChanged(effectiveState);
      }
    }
    // Defensive read-back gate: external rate changes (mpv IPC / scripts)
    // bypass [setRate], so converge silently through the same lock gate
    // whenever a locked read-back reports >1.0x. Once the backend reports
    // 1.0x again the guard no longer fires — no setRate/stateStream loop.
    if (effectiveState.rate != prev.rate) {
      audioCoordinator.onPlaybackRateChanged(effectiveState.rate);
    }
    if (policy.speedLocked && effectiveState.rate > 1.0) {
      policy.enforceSpeedLock();
    }
    final bucketsChanged = matches && danmakuSessionCoordinator.onPlaybackSample(
        effectiveState, generation: session.generation);
    // Sleep/quit has already claimed its own final save above.
    if (matches && (effectiveState.status != PlaybackStatus.completed ||
        prev.status != PlaybackStatus.completed && !systemWatchAidsCoordinator.sleepTimerRunning)) {
      playbackQueueCoordinator.maybePersistProgress();
    }

    final structuralChanged = effectiveState.status != prev.status ||
        effectiveState.currentUri != prev.currentUri ||
        effectiveState.duration != prev.duration ||
        effectiveState.rate != prev.rate ||
        effectiveState.errorMessage != prev.errorMessage ||
        !_tracksEqual(effectiveState.tracks, prev.tracks) ||
        bucketsChanged;
    if (structuralChanged) {
      if (session.open && !_tracksEqual(effectiveState.tracks, prev.tracks)) {
        unawaited(tracks.restoreSeriesTracks(session.generation));
      }
      notifyListeners();
    }
  }

  void attach() {
    if (_attached || _disposed) return;
    _attached = true;
    enhancementCoordinator.activeSlotNotifier.addListener(_resetDropSampling);
    enhancementCoordinator.downloadStateNotifier.addListener(_recordDownload);
    enhancementCoordinator.filterFailedNotifier.addListener(_recordFilter);
    _subs.add(playerBackend.stateStream.listen(_onPlaybackState));

    _subs.add(
      playerBackend.telemetryStream.listen((t) {
        if (_disposed) return;
        _telemetry = t;
        _evidence.observeTelemetry(t, _playbackState);
        final drops = (t.frameDropCount, t.decoderFrameDropCount);
        if (_lastDrops == null || (_lastDrops != drops && _sinceSample.elapsedMilliseconds >= 2000)) {
          SessionEvents.sample(t);
          _lastDrops = drops;
          _sinceSample..reset()..start();
        }
        _telemetryNotifier.value = t;
        policy.maybeWarnSpeedDrops(t);
        _syncTelemetryDemand();
      }),
    );

    enhancementCoordinator.attach();
    _subs.add(
      playerBackend.logStream.listen((entry) {
        if (_disposed) return;
        enhancementCoordinator.handleBackendLog(entry);
        if (!systemWatchAidsCoordinator.handleBackendLog(entry)) {
          audioCoordinator.handleBackendLog(entry);
        }
        if (entry.level.index >= runtimeConfig.mpvLogLevel.index) {
          _logs.add(entry);
          if (_logs.length > 300) {
            _logs.removeRange(0, _logs.length - 300);
          }
          _logsRevision.value++;
        }
      }),
    );

    if (droppedFiles case final droppedFiles?) {
      _subs.add(
        droppedFiles.listen((paths) {
          unawaited(handleDroppedPaths(paths));
        }),
      );
    }
  }

  String get displayDiagnostics {
    final backend = playerBackend;
    return backend is LibmpvPlanBPlayerBackend
        ? backend.displayDiagnostics
        : 'unavailable';
  }

  String formatDiagnosticsReport(
    double uiFps, {
    required String dataDirDisplay,
    required int? nativeWid,
    required Map<String, Object> downloadSource,
    required String? thumbnailDiagnostics,
  }) {
    final backend = playerBackend;
    return formatPlaybackDiagnostics(
      uiFps: uiFps,
      dataDirDisplay: dataDirDisplay,
      nativeWid: nativeWid,
      downloadSource: downloadSource,
      thumbnailDiagnostics: thumbnailDiagnostics,
      uptimeSeconds: _uptime.elapsed.inSeconds,
      slot: '${enhancementCoordinator.activeSlot} (${enhancementCoordinator.activeSlotSpec.name})',
      lastSwitchMs: enhancementCoordinator.lastSwitchMs,
      formatEnhancement: enhancementCoordinator.formatDiagnostics,
      qualityEngine: enhancementCoordinator.qualityEngine,
      runtimeConfig: runtimeConfig,
      adapters: policy.adapters.map((a) => a.label).toList(growable: false),
      effectiveHwdec: policy.effectiveHwdec,
      displayDiagnostics: displayDiagnostics,
      telemetry: _telemetry,
      subtitleGuard: backend is LibmpvPlanBPlayerBackend ? backend.appliedSubtitleGuardOptions : 'n/a',
      danmakuSessionCoordinator: danmakuSessionCoordinator,
      redact: enhancementCoordinator.redactDiagnostics,
      logs: _logs,
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _seekEcho.clear();
    enhancementCoordinator.activeSlotNotifier.removeListener(_resetDropSampling);
    enhancementCoordinator.downloadStateNotifier.removeListener(_recordDownload);
    enhancementCoordinator.filterFailedNotifier.removeListener(_recordFilter);
    final backend = playerBackend;
    if (_sampling && backend is PlaybackTelemetryControl) {
      backend.setTelemetryObserved(false);
    }
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    _logsRevision.dispose();
    _playbackPositionNotifier.dispose();
    _telemetryNotifier.dispose();
  }
}

/// Immutable toast notification payload emitted by [VelaPlayerController].
@immutable
class VelaToastMessage {
  const VelaToastMessage({
    required this.id,
    required this.title,
    this.subtitle,
    this.kind = VelaToastKind.info,
    this.duration = const Duration(milliseconds: 2800),
    this.actionLabel,
    this.onAction,
    this.actions = const [],
  });

  final int id;
  final String title;
  final String? subtitle;
  final VelaToastKind kind;
  final Duration duration;
  final String? actionLabel;
  final VoidCallback? onAction;
  final List<({String label, VoidCallback onPressed})> actions;
}
