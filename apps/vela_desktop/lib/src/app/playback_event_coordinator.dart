import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_runtime_config.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import 'audio_coordinator.dart';
import 'enhancement_coordinator.dart';
import 'danmaku_session_coordinator.dart';
import 'playback_queue_coordinator.dart';
import 'system_watch_aids_coordinator.dart';

import 'chapter_coordinator.dart';
import 'playback_stage_coordinator.dart';
import 'track_presentation_coordinator.dart';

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
    required this.finishOpening,
    required this.openingError,
    required this.readGeneration,
    required this.openingGeneration,
    required this.openingUri,
    required this.startPosition,
    required this.isOpen,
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
  final VoidCallback finishOpening;
  final void Function(String) openingError;
  final int Function() readGeneration;
  final int? Function() openingGeneration;
  final String? Function() openingUri;
  final Duration Function() startPosition;
  final bool Function() isOpen;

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

  void observeTelemetry(bool observed) {
    final backend = playerBackend;
    if (!_disposed && backend is PlaybackTelemetryControl) {
      backend.setTelemetryObserved(observed);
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
    _subs.add(
      playerBackend.stateStream.listen((state) {
        if (_disposed) return;
        if ((state.status == PlaybackStatus.completed ||
                state.status == PlaybackStatus.error) &&
            (openingGeneration() != readGeneration() ||
                state.currentUri != openingUri() ||
                (state.status == PlaybackStatus.completed && !isOpen()))) {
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
        systemWatchAidsCoordinator.onPlaybackActiveChanged(
          effectiveState.isPlaying &&
              openingGeneration() == readGeneration() &&
              effectiveState.currentUri == openingUri(),
        );
        maybeRunSleepTimer();
        if (effectiveState.isPlaying && !prev.isPlaying) stage.pauseIfMinimized();
        _playbackPositionNotifier.value = effectiveState;
        if (openingGeneration() == readGeneration() &&
            state.currentUri == openingUri()) {
          if (state.status == PlaybackStatus.error) {
            openingError(state.errorMessage ?? '播放引擎无法打开媒体');
            finishOpening();
          } else if (state.isPlaying && state.position > startPosition()) {
            finishOpening();
          }
        }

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
        if (isOpen() &&
            openingGeneration() == readGeneration()) {
          if (state.status == PlaybackStatus.idle ||
              state.status == PlaybackStatus.error) {
            policy.cancelHoldCompare();
            chapters.reset();
          } else if (state.currentUri == openingUri() && clockChanged) {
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
          if (isOpen() && !_tracksEqual(effectiveState.tracks, prev.tracks)) {
            unawaited(tracks.restoreSeriesTracks(readGeneration()));
          }
          notifyListeners();
        }
      }),
    );

    _subs.add(
      playerBackend.telemetryStream.listen((t) {
        if (_disposed) return;
        _telemetry = t;
        _telemetryNotifier.value = t;
        policy.maybeWarnSpeedDrops(t);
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
      ..writeln('=== Vela Stage 1 M3 · Plan B Vulkan wid + Flutter ===')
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
      ..writeln('libmpv: ${runtimeConfig.resolveLibmpvPath() ?? 'NOT FOUND'}')
      ..writeln(
        'gpuAdapters: ${adapters.isEmpty ? 'n/a' : adapters.map((a) => a.label).join(' | ')}',
      )
      ..writeln(
        'effectiveHwdec: ${effectiveHwdec.isEmpty ? runtimeConfig.defaultHwdec : effectiveHwdec}',
      )
      ..writeln('planBLog: ${p.join(dataDirDisplay, 'vela_planb.log')}')
      ..writeln('mpvLogLevel: ${runtimeConfig.mpvLogLevel.name}')
      ..writeln(
        'animejanai.conf: ${enhancementCoordinator.redactDiagnostics(runtimeConfig.animejanaiConfPath)} '
        '(exists=${runtimeConfig.confExists})',
      )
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
      ..writeln(
        'danmakuRenderer = ${danmakuSessionCoordinator.usesMpvDanmaku ? "mpv (uosc_danmaku OSD)" : "flutter overlay"}',
      )
      ..writeln('mpvDanmakuScriptReady = ${danmakuSessionCoordinator.mpvDanmakuScriptReady}')
      ..writeln('mpvDanmakuCount = ${danmakuSessionCoordinator.mpvDanmakuCount}')
      ..writeln(
        'danmakuStyle = ${danmakuSessionCoordinator.danmakuScaleWithScreen ? "screen-scaled" : "fixed"} · font=${(danmakuSessionCoordinator.danmakuFontScale * 100).round()}% · speed=${danmakuSessionCoordinator.danmakuScrollSpeed.toStringAsFixed(2)}x · avoidSubs=${danmakuSessionCoordinator.danmakuAvoidSubtitles} · colored=${danmakuSessionCoordinator.danmakuFilterConfig.showColored}',
      )
      ..writeln(
        'danmuServers = ${runtimeConfig.danmuServers.map((s) => s.url).join(', ')}',
      )
      ..writeln(
        'danmuLastServer = ${danmakuPipeline is VelaDanmakuPipeline ? danmakuPipeline.lastMatchedServerUrl : "n/a"}',
      )
      ..writeln(
        'danmuLastLabel = ${danmakuPipeline is VelaDanmakuPipeline ? danmakuPipeline.lastMatchedLabel : "n/a"}',
      )
      ..writeln(
        'danmuSidecarLog = ${danmakuPipeline is VelaDanmakuPipeline ? danmakuPipeline.sidecarLogPath : "n/a"}',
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
    return buf.toString();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final sub in _subs) {
      unawaited(sub.cancel());
    }
    _subs.clear();
    _logsRevision.dispose();
    _playbackPositionNotifier.dispose();
    _telemetryNotifier.dispose();
  }
}
