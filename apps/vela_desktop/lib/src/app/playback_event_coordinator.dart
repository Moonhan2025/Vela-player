import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_runtime_config.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../startup/startup_env_probe.dart';
import '../startup/session_events.dart';
import 'app_version.dart';
import 'audio_coordinator.dart';
import 'enhancement_coordinator.dart';
import 'danmaku_session_coordinator.dart';
import 'playback_queue_coordinator.dart';
import 'system_watch_aids_coordinator.dart';

import 'chapter_coordinator.dart';
import 'playback_stage_coordinator.dart';
import 'track_presentation_coordinator.dart';

/// An immutable capture for a single backend sample. Synchronous listeners
/// can start a new transaction before the sample has finished dispatching.
typedef BackendSessionSnapshot = ({
  int generation,
  int? openingGeneration,
  String? uri,
  bool open,
});

class PlaybackEventCoordinator {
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
  PlaybackTelemetry _telemetry = const PlaybackTelemetry();
  // Monotonic phase-locked clock for silky 120Hz+ danmaku interpolation.
  final Stopwatch _playbackStopwatch = Stopwatch()..start();
  final PlaybackClockPll _clockPll = PlaybackClockPll();

  bool _disposed = false;
  bool _attached = false;
  PlaybackState get playback => _playbackState;
  ValueListenable<PlaybackState> get position => _playbackPositionNotifier;
  ValueListenable<PlaybackTelemetry> get telemetryListenable => _telemetryNotifier;

  void resetCompletion() {
    _completionLatched = false;
  }

  void publish(PlaybackState state) {
    resetCompletion();
    _playbackState = state;
    _resetDropSampling();
    _playbackPositionNotifier.value = state;
  }

  void syncClock(Duration position, {double? rate, bool reset = false}) {
    _clockPll.hardSync(
      position: reset ? Duration.zero : _clampClockPosition(position),
      monotonicElapsedUs: _playbackStopwatch.elapsedMicroseconds,
      rate: rate ?? _playbackState.rate,
      isPlaying: !reset && _playbackState.isPlaying,
      duration: reset ? Duration.zero : _playbackState.duration,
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

  void attach() {
    if (_attached || _disposed) return;
    _attached = true;
    enhancementCoordinator.activeSlotNotifier.addListener(_resetDropSampling);
    enhancementCoordinator.downloadStateNotifier.addListener(_recordDownload);
    enhancementCoordinator.filterFailedNotifier.addListener(_recordFilter);
    _subs.add(
      playerBackend.stateStream.listen((state) {
        if (_disposed) return;
        final session = readSession();
        final current = session.openingGeneration == session.generation;
        final matches = current && state.currentUri == session.uri;
        if ((state.currentUri != null && session.generation != 0 && !matches) ||
            (state.status == PlaybackStatus.error && !matches) ||
            (state.status == PlaybackStatus.completed && (!matches || !session.open))) {
          return;
        }
        // media_kit emits completed=true, then buffering=false; the backend
        // maps that trailing event to paused and would erase the end state.
        // Latch completed until a new open/play/idle/error transition.
        if (state.status == PlaybackStatus.completed) {
          _completionLatched = true;
        } else if (state.status == PlaybackStatus.opening ||
            state.status == PlaybackStatus.idle ||
            state.status == PlaybackStatus.playing ||
            state.status == PlaybackStatus.error) {
          _completionLatched = false;
        }
        final prev = _playbackState;
        final effectiveState =
            _completionLatched && state.status != PlaybackStatus.completed
                ? state.copyWith(status: PlaybackStatus.completed)
                : state;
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
        if (matches) onOpeningSample(session.generation, state);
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
          if (state.status == PlaybackStatus.idle ||
              state.status == PlaybackStatus.error) {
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
        final bucketsChanged = danmakuSessionCoordinator.onPlaybackSample(effectiveState);
        playbackQueueCoordinator.maybePersistProgress();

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
      }),
    );

    _subs.add(
      playerBackend.telemetryStream.listen((t) {
        if (_disposed) return;
        _telemetry = t;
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
    final activeSlot = enhancementCoordinator.activeSlot;
    final activeSlotSpec = enhancementCoordinator.activeSlotSpec;
    final lastSwitchMs = enhancementCoordinator.lastSwitchMs;
    final qualityEngine = enhancementCoordinator.qualityEngine;
    final danmakuPipeline = danmakuSessionCoordinator.danmakuPipeline;
    final adapters = policy.adapters;
    final effectiveHwdec = policy.effectiveHwdec;
    final buf = StringBuffer()
      ..writeln('=== Vela $kAppVersion · Plan B Vulkan wid + Flutter ===')
      ..writeln('time: ${DateTime.now().toIso8601String()}')
      ..writeln('uptime: ${_uptime.elapsed.inSeconds}s')
      ..writeln('数据目录: $dataDirDisplay')
      ..writeln('wid: ${nativeWid ?? 'null'}')
      ..writeln('uiTickerFps: ${uiFps.toStringAsFixed(1)}')
      ..writeln('activeSlot: $activeSlot (${activeSlotSpec.name})')
      ..writeln('lastSwitchMs: ${lastSwitchMs ?? 'n/a'}')
      ..write(enhancementCoordinator.formatDiagnostics())
      ..writeln('filterAttached: ${qualityEngine.isFilterAttached}')
      ..writeln('filterFailed: ${qualityEngine.isFilterFailed}')
      ..writeln('libmpv: ${runtimeConfig.resolveLibmpvPath() == null ? 'NOT FOUND' : 'present'}')
      ..writeln(
        'gpuAdapters: ${adapters.isEmpty ? 'n/a' : adapters.map((a) => a.label).join(' | ')}',
      )
      ..writeln(
        'effectiveHwdec: ${effectiveHwdec.isEmpty ? runtimeConfig.defaultHwdec : effectiveHwdec}',
      )
      ..writeln('planBLog: ${p.join(dataDirDisplay, 'vela_planb.log')}')
      ..writeln('mpvLogLevel: ${runtimeConfig.mpvLogLevel.name}')
      ..writeln('animejanai.conf: exists=${runtimeConfig.confExists}')
      ..writeln('display = $displayDiagnostics')
      ..writeln('thumbnail = ${thumbnailDiagnostics ?? 'inactive'}')
      ..writeln('downloadSource = $downloadSource')
      ..writeln('--- telemetry ---')
      ..writeln('vo = ${_telemetry.vo}')
      ..writeln('current-vo = ${_telemetry.currentVo}')
      ..writeln('gpu-api = ${_telemetry.gpuApi}')
      ..writeln('hwdec = ${_telemetry.hwdec}')
      ..writeln('hwdec-current = ${_telemetry.hwdecCurrent}')
      ..writeln('video-sync = ${_telemetry.videoSync}')
      ..writeln('interpolation = ${_telemetry.interpolation}')
      ..writeln(
        'estimated-vf-fps = ${_telemetry.estimatedVfFps?.toStringAsFixed(3) ?? 'n/a'}',
      )
      ..writeln('frame-drop-count = ${_telemetry.frameDropCount}')
      ..writeln('decoder-frame-drop-count = ${_telemetry.decoderFrameDropCount}')
      ..writeln(
        'output = ${_telemetry.outputWidth}x${_telemetry.outputHeight}',
      )
      ..writeln(
        'subtitleGuard = ${playerBackend is LibmpvPlanBPlayerBackend ? (playerBackend as LibmpvPlanBPlayerBackend).appliedSubtitleGuardOptions : "n/a"}',
      )
      ..writeln('danmakuRenderer = flutter overlay')
      ..writeln(
        'danmakuStyle = ${danmakuSessionCoordinator.danmakuScaleWithScreen ? "screen-scaled" : "fixed"} · font=${(danmakuSessionCoordinator.danmakuFontScale * 100).round()}% · speed=${danmakuSessionCoordinator.danmakuScrollSpeed.toStringAsFixed(2)}x · avoidSubs=${danmakuSessionCoordinator.danmakuAvoidSubtitles} · colored=${danmakuSessionCoordinator.danmakuFilterConfig.showColored}',
      )
      ..writeln('danmuServerCount = ${runtimeConfig.danmuServers.length}')
      ..writeln(
        'danmuMatched = ${danmakuPipeline is VelaDanmakuPipeline ? danmakuPipeline.lastMatchedServerUrl.isNotEmpty : "n/a"}',
      )
      ..writeln('danmuSidecarError = ${danmakuSessionCoordinator.danmakuSidecarError}')
      ..writeln('vf = ${enhancementCoordinator.redactDiagnostics(_telemetry.vf)}')
      ..writeln('--- logs (${_logs.length}) ---');
    for (final entry in _logs) {
      buf.writeln(
        enhancementCoordinator.redactDiagnostics(
          '[${entry.level.name}] ${entry.prefix}: ${entry.message}',
        ),
      );
    }
    return StartupDiagnosticsSummary.redact(buf.toString());
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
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
