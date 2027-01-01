import 'dart:math' as math;

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart';
import '../danmaku_session/index.dart' show DanmakuSessionCoordinator, VelaDanmakuPipeline;
import '../playback_event_coordinator.dart' show BackendSessionSnapshot;

/// One evidence window per generation and URI. No subscriptions or UI side effects.
final class PlaybackEvidence {
  bool _outputConfirmed = false;
  bool _hasObservedPosition = false;
  Duration _lastObservedPosition = Duration.zero;
  Duration _knownDuration = Duration.zero;
  bool _seekDiscontinuity = false;
  Duration? _tailAnchor;
  bool _trustedTailProgress = false;
  int? _admissionGeneration;
  String? _admissionUri;
  bool _measuredVideo = false;
  int _probeAttempts = 0, _nextProbeMs = 0;

  void reset() {
    _outputConfirmed = false;
    _hasObservedPosition = false;
    _lastObservedPosition = Duration.zero;
    _knownDuration = Duration.zero;
    _seekDiscontinuity = false;
    _tailAnchor = null;
    _trustedTailProgress = false;
    _admissionGeneration = null;
    _admissionUri = null;
    _measuredVideo = false;
    _probeAttempts = _nextProbeMs = 0;
  }

  void seek(Duration position) {
    _seekDiscontinuity = true;
    _tailAnchor = null;
    _trustedTailProgress = false;
    if (_hasObservedPosition) {
      _lastObservedPosition = position;
    }
  }

  void observeTelemetry(PlaybackTelemetry t, PlaybackState state) {
    if (t.outputWidth > 0 &&
        t.outputHeight > 0 &&
        _admissionGeneration != null &&
        (state.isPlaying || state.status == PlaybackStatus.paused)) {
      _outputConfirmed = true;
    }
  }

  void ensureAdmissionKey(int generation, String uri) {
    if (_admissionGeneration == generation && _admissionUri == uri) return;
    reset();
    _admissionGeneration = generation;
    _admissionUri = uri;
  }

  bool hasVideoOutput(int generation, PlaybackState state) =>
      state.tracks.any((t) => t.type == TrackType.video && t.isSelected) ||
      generation == _admissionGeneration && state.currentUri == _admissionUri && _measuredVideo;

  // Automatic selection can leave every listed track unselected. Probe only
  // on advancing samples, with a final delayed attempt for a slow startup.
  Future<PlaybackTelemetry?>? probeVideo(PlayerBackend backend, PlaybackState state, int nowMs) {
    if (backend is! PlaybackTelemetryControl || !state.isPlaying || state.position <= _lastObservedPosition ||
        _probeAttempts >= 4 || nowMs < _nextProbeMs || state.tracks.every((t) => t.type != TrackType.video)) {
      return null;
    }
    _nextProbeMs = nowMs + (++_probeAttempts < 3 ? 250 : 8000);
    return Future.sync(backend.pollTelemetry).timeout(const Duration(seconds: 1));
  }

  bool confirmVideo(BackendSessionSnapshot session, PlaybackTelemetry? output) {
    if (session.generation != _admissionGeneration || session.uri != _admissionUri ||
        output == null || output.outputWidth <= 0 || output.outputHeight <= 0) {
      return false;
    }
    _measuredVideo = true;
    return true;
  }

  Duration _tailWindow(Duration duration) {
    final rawMs = (duration.inMilliseconds * 0.02).round();
    final boundedMs = rawMs < 2000 ? 2000 : (rawMs > 30000 ? 30000 : rawMs);
    return Duration(milliseconds: boundedMs);
  }

  Duration _maxTrustedJump(Duration duration) {
    final rawMs = (duration.inMilliseconds * 0.05).round();
    final boundedMs = rawMs < 5000 ? 5000 : (rawMs > 60000 ? 60000 : rawMs);
    return Duration(milliseconds: boundedMs);
  }

  bool _durationCompatible(Duration duration, Duration known) {
    if (known <= Duration.zero) return true;
    final difference = (duration - known).abs();
    final toleranceMs = math.max(2000, (known.inMilliseconds * 0.02).round());
    return difference.inMilliseconds <= toleranceMs;
  }

  Duration _tailEofTolerance(Duration duration) {
    final onePercentMs = (duration.inMilliseconds / 100).ceil();
    // Allow a delayed final position sample only after continuous tail
    // output. A lone seek, short clip or truncated stream gets no extra slack.
    final boundedMs = math.min(_trustedTailProgress ? 2000 : 1000, math.max(500, onePercentMs));
    return Duration(milliseconds: boundedMs);
  }

  // Direct WebDAV EOF may mean an exhausted range retry, not the end of the file.
  bool interruptedWebdavEnd(PlaybackState state) {
    if (state.errorMessage?.trim().isNotEmpty ?? false) return true;
    final duration = _knownDuration > state.duration ? _knownDuration : state.duration;
    return duration > Duration.zero && state.position < duration - _tailEofTolerance(duration);
  }

  bool _hasVideoOutputEvidence(PlaybackState state, PlaybackTelemetry telemetry) =>
      state.tracks.any((track) => track.type == TrackType.video) ||
      (telemetry.outputWidth > 0 && telemetry.outputHeight > 0);

  void observe(
    BackendSessionSnapshot session,
    PlaybackState state, {
    required bool matches,
    required PlaybackTelemetry telemetry,
  }) {
    if (!matches || state.currentUri == null) return;
    ensureAdmissionKey(session.generation, state.currentUri!);
    if (state.duration > Duration.zero) {
      _knownDuration = state.duration;
    }
    final duration = state.duration > Duration.zero ? state.duration : _knownDuration;
    final previous = _lastObservedPosition;
    final hadPrevious = _hasObservedPosition;
    if (state.isPlaying) {
      if (hadPrevious) {
        final delta = state.position - previous;
        if (delta < -const Duration(milliseconds: 500) || delta > _maxTrustedJump(duration)) {
          _seekDiscontinuity = true;
          _tailAnchor = null;
          _trustedTailProgress = false;
        }
      }
      if (duration > Duration.zero && state.position >= Duration.zero && state.position < duration) {
        final tailStart = duration - _tailWindow(duration);
        if (state.position >= tailStart) {
          final anchor = _tailAnchor;
          if (anchor == null) {
            _tailAnchor = state.position;
          } else if (state.position > anchor) {
            _trustedTailProgress = true;
            _tailAnchor = state.position;
          } else if (state.position < anchor) {
            _tailAnchor = state.position;
          }
        } else {
          _tailAnchor = null;
          _trustedTailProgress = false;
        }
      }
      if (_hasVideoOutputEvidence(state, telemetry) && state.position > previous) {
        _outputConfirmed = true;
      }
    }
    _lastObservedPosition = state.position;
    _hasObservedPosition = true;
  }

  // Same URI and backend generation across replay. A queued EOF may arrive
  // just after playing at the head. Explicit seeks update the anchor in seek().
  bool isStaleReplayEnd(PlaybackState state) {
    if (!_hasObservedPosition ||
        _knownDuration <= Duration.zero ||
        (state.errorMessage?.trim().isNotEmpty ?? false)) {
      return false;
    }
    final jump = _maxTrustedJump(_knownDuration);
    return _knownDuration > jump * 2 &&
        _lastObservedPosition <= jump &&
        state.position - _lastObservedPosition > jump &&
        (state.position - _knownDuration).abs() <= _tailEofTolerance(_knownDuration);
  }

  ({bool admitted, String message}) admitOnlineCompletion(
    BackendSessionSnapshot session,
    PlaybackState state, {
    required bool current,
    required bool matches,
    required String? stateUri,
  }) {
    if (!current ||
        !matches ||
        !session.open ||
        session.generation == 0 ||
        stateUri == null ||
        stateUri != session.uri) {
      return (admitted: false, message: '当前播放会话已失效，已忽略过期的结束信号');
    }
    final rawError = state.errorMessage?.trim();
    if (rawError != null && rawError.isNotEmpty) {
      return (admitted: false, message: '播放被中断或读取不完整，已保留当前进度');
    }
    if (state.duration <= Duration.zero) {
      return (admitted: false, message: '无法确认视频完整时长，已保留当前进度');
    }
    if (_knownDuration > Duration.zero && !_durationCompatible(state.duration, _knownDuration)) {
      return (admitted: false, message: '视频时长信息异常，已保留当前进度');
    }
    if (!_outputConfirmed) {
      return (admitted: false, message: '尚未确认在线视频有效输出，已保留当前进度');
    }
    if (state.position < state.duration - _tailEofTolerance(state.duration)) {
      return (admitted: false, message: '尚未播放到可信尾段，已保留当前进度');
    }
    if (_seekDiscontinuity && !_trustedTailProgress) {
      return (admitted: false, message: '跳转后尚未确认可靠尾段进展，已保留当前进度');
    }
    return (admitted: true, message: '');
  }
}

String formatPlaybackDiagnostics({
  required double uiFps,
  required int uptimeSeconds,
  required String slot,
  required int? lastSwitchMs,
  required String Function() formatEnhancement,
  required QualityProfileEngine qualityEngine,
  required VelaRuntimeConfig runtimeConfig,
  required List<String> adapters,
  required String effectiveHwdec,
  required String displayDiagnostics,
  required PlaybackTelemetry telemetry,
  required Object? subtitleGuard,
  required DanmakuSessionCoordinator danmakuSessionCoordinator,
  required String Function(String) redact,
  required List<BackendLogEntry> logs,
  required String dataDirDisplay,
  required int? nativeWid,
  required Map<String, Object> downloadSource,
  required String? thumbnailDiagnostics,
}) {
  final danmakuPipeline = danmakuSessionCoordinator.danmakuPipeline;
  final buf = StringBuffer()
    ..writeln('=== Vela $kAppVersion · Plan B Vulkan wid + Flutter ===')
    ..writeln('time: ${DateTime.now().toIso8601String()}')
    ..writeln('uptime: ${uptimeSeconds}s')
    ..writeln('数据目录: $dataDirDisplay')
    ..writeln('wid: ${nativeWid ?? 'null'}')
    ..writeln('uiTickerFps: ${uiFps.toStringAsFixed(1)}')
    ..writeln('activeSlot: $slot')
    ..writeln('lastSwitchMs: ${lastSwitchMs ?? 'n/a'}')
    ..write(formatEnhancement())
    ..writeln('filterAttached: ${qualityEngine.isFilterAttached}')
    ..writeln('filterFailed: ${qualityEngine.isFilterFailed}')
    ..writeln('libmpv: ${runtimeConfig.resolveLibmpvPath() == null ? 'NOT FOUND' : 'present'}')
    ..writeln('gpuAdapters: ${adapters.isEmpty ? 'n/a' : adapters.join(' | ')}')
    ..writeln('effectiveHwdec: ${effectiveHwdec.isEmpty ? runtimeConfig.defaultHwdec : effectiveHwdec}')
    ..writeln('planBLog: ${p.join(dataDirDisplay, 'vela_planb.log')}')
    ..writeln('mpvLogLevel: ${runtimeConfig.mpvLogLevel.name}')
    ..writeln('animejanai.conf: exists=${runtimeConfig.confExists}')
    ..writeln('display = $displayDiagnostics')
    ..writeln('thumbnail = ${thumbnailDiagnostics ?? 'inactive'}')
    ..writeln('downloadSource = $downloadSource')
    ..writeln('--- telemetry ---')
    ..writeln('vo = ${telemetry.vo}')
    ..writeln('current-vo = ${telemetry.currentVo}')
    ..writeln('gpu-api = ${telemetry.gpuApi}')
    ..writeln('hwdec = ${telemetry.hwdec}')
    ..writeln('hwdec-current = ${telemetry.hwdecCurrent}')
    ..writeln('video-sync = ${telemetry.videoSync}')
    ..writeln('interpolation = ${telemetry.interpolation}')
    ..writeln('estimated-vf-fps = ${telemetry.estimatedVfFps?.toStringAsFixed(3) ?? 'n/a'}')
    ..writeln('frame-drop-count = ${telemetry.frameDropCount}')
    ..writeln('decoder-frame-drop-count = ${telemetry.decoderFrameDropCount}')
    ..writeln('output = ${telemetry.outputWidth}x${telemetry.outputHeight}')
    ..writeln('subtitleGuard = $subtitleGuard')
    ..writeln('danmakuRenderer = flutter overlay')
    ..writeln(
      'danmakuStyle = ${danmakuSessionCoordinator.danmakuScaleWithScreen ? "screen-scaled" : "fixed"} · font=${(danmakuSessionCoordinator.danmakuFontScale * 100).round()}% · speed=${danmakuSessionCoordinator.danmakuScrollSpeed.toStringAsFixed(2)}x · avoidSubs=${danmakuSessionCoordinator.danmakuAvoidSubtitles} · colored=${danmakuSessionCoordinator.danmakuFilterConfig.showColored}',
    )
    ..writeln('danmuServerCount = ${runtimeConfig.danmuServers.length}')
    ..writeln(
      'danmuMatched = ${danmakuPipeline is VelaDanmakuPipeline ? danmakuPipeline.lastMatchedServerUrl.isNotEmpty : "n/a"}',
    )
    ..writeln('danmuSidecarError = ${danmakuSessionCoordinator.danmakuSidecarError}')
    ..writeln('vf = ${redact(telemetry.vf)}')
    ..writeln('--- logs (${logs.length}) ---');
  for (final entry in logs) {
    buf.writeln(redact('[${entry.level.name}] ${entry.prefix}: ${entry.message}'));
  }
  return StartupDiagnosticsSummary.redact(buf.toString());
}
