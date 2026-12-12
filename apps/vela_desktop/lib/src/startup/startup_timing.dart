import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Immutable snapshot of cold-start milestones in milliseconds since `main()`.
@immutable
final class StartupTimingSnapshot {
  const StartupTimingSnapshot({
    required this.mainStartMs,
    this.gateReadyMs,
    this.appFirstFrameMs,
    this.homePostersReadyMs,
    this.splashFinishedMs,
    this.forwardedMediaMs,
    this.fastPass = false,
    this.nativeProbeMs,
  });

  final int mainStartMs;
  final int? gateReadyMs;
  final int? appFirstFrameMs;
  final int? homePostersReadyMs;
  final int? splashFinishedMs;
  final int? forwardedMediaMs;
  final bool fastPass;
  final int? nativeProbeMs;

  bool get isComplete =>
      gateReadyMs != null &&
      appFirstFrameMs != null &&
      homePostersReadyMs != null &&
      splashFinishedMs != null;

  Map<String, Object?> toJson() => <String, Object?>{
        'event': 'vela_startup_timing',
        'mainStartMs': mainStartMs,
        'gateReadyMs': gateReadyMs,
        'appFirstFrameMs': appFirstFrameMs,
        'homePostersReadyMs': homePostersReadyMs,
        'splashFinishedMs': splashFinishedMs,
        if (forwardedMediaMs != null) 'forwardedMediaMs': forwardedMediaMs,
        'fastPass': fastPass,
        if (nativeProbeMs != null) 'nativeProbeMs': nativeProbeMs,
      };

  String toJsonLine() => jsonEncode(toJson());
}

/// Low-overhead cold-start milestone recorder.
///
/// Milestones are recorded once per boot session and never block the UI thread.
/// When `VELA_STARTUP_BENCH=1` or `VELA_STARTUP_BENCH_LOG` is set, a single
/// path-free JSON line is emitted once both `homePostersReadyMs` and
/// `splashFinishedMs` have been reached.
final class StartupTimingRecorder {
  StartupTimingRecorder({
    int Function()? elapsedMsProvider,
    void Function(String line)? benchEmitter,
  }) {
    _elapsedMsProvider = elapsedMsProvider;
    _benchEmitter = benchEmitter;
  }

  static final StartupTimingRecorder instance = StartupTimingRecorder();

  int Function()? _elapsedMsProvider;
  void Function(String line)? _benchEmitter;
  final Stopwatch _stopwatch = Stopwatch();

  int? _gateReadyMs;
  int? _appFirstFrameMs;
  int? _homePostersReadyMs;
  int? _splashFinishedMs;
  int? _forwardedMediaMs;

  void markForwardedMedia() {
    _forwardedMediaMs ??= elapsedMs;
  }
  bool _fastPass = false;
  int? _nativeProbeMs;
  bool _emitted = false;

  @visibleForTesting
  void resetForTest({
    int Function()? elapsedMsProvider,
    void Function(String line)? benchEmitter,
  }) {
    _elapsedMsProvider = elapsedMsProvider;
    _benchEmitter = benchEmitter;
    startMain();
  }

  int get elapsedMs {
    final provider = _elapsedMsProvider;
    if (provider != null) {
      return provider();
    }
    if (!_stopwatch.isRunning) {
      _stopwatch.start();
    }
    return _stopwatch.elapsedMilliseconds;
  }

  /// Starts or resets timing for a new launch session.
  void startMain() {
    _gateReadyMs = null;
    _appFirstFrameMs = null;
    _homePostersReadyMs = null;
    _splashFinishedMs = null;
    _forwardedMediaMs = null;
    _fastPass = false;
    _nativeProbeMs = null;
    _emitted = false;
    _stopwatch
      ..reset()
      ..start();
  }

  void markGateReady({
    required bool fastPass,
    int? nativeProbeMs,
  }) {
    if (_gateReadyMs != null) {
      return;
    }
    _gateReadyMs = elapsedMs;
    _fastPass = fastPass;
    _nativeProbeMs = nativeProbeMs;
    _maybeEmitBenchLine();
  }

  void markAppFirstFrame() {
    if (_appFirstFrameMs != null) {
      return;
    }
    _appFirstFrameMs = elapsedMs;
    _maybeEmitBenchLine();
  }

  void markHomePostersReady() {
    if (_homePostersReadyMs != null) {
      return;
    }
    _homePostersReadyMs = elapsedMs;
    _maybeEmitBenchLine();
  }

  void markSplashFinished() {
    if (_splashFinishedMs != null) {
      return;
    }
    _splashFinishedMs = elapsedMs;
    _maybeEmitBenchLine();
  }

  StartupTimingSnapshot snapshot() => StartupTimingSnapshot(
        mainStartMs: 0,
        gateReadyMs: _gateReadyMs,
        appFirstFrameMs: _appFirstFrameMs,
        homePostersReadyMs: _homePostersReadyMs,
        splashFinishedMs: _splashFinishedMs,
        forwardedMediaMs: _forwardedMediaMs,
        fastPass: _fastPass,
        nativeProbeMs: _nativeProbeMs,
      );

  void _maybeEmitBenchLine() {
    if (_emitted || _homePostersReadyMs == null || _splashFinishedMs == null) {
      return;
    }
    final customEmitter = _benchEmitter;
    if (customEmitter != null) {
      _emitted = true;
      customEmitter(snapshot().toJsonLine());
      return;
    }
    final benchFlag = Platform.environment['VELA_STARTUP_BENCH'];
    final logPath = Platform.environment['VELA_STARTUP_BENCH_LOG']?.trim();
    final hasLogPath = logPath != null && logPath.isNotEmpty;
    if (benchFlag != '1' && !hasLogPath) {
      return;
    }
    _emitted = true;
    final line = snapshot().toJsonLine();
    if (benchFlag == '1') {
      // ignore: avoid_print
      print(line);
    }
    if (hasLogPath) {
      try {
        final file = File(logPath);
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(
          '$line\n',
          mode: FileMode.append,
          flush: true,
        );
      } catch (_) {
        // Benchmark logging must never interfere with app startup.
      }
    }
  }
}
