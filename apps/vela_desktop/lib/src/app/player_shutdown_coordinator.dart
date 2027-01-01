import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../playback/win32_plan_b_surface_host.dart';
import '../update/index.dart';
import 'audio_coordinator.dart';
import 'enhancement_coordinator.dart';
import 'danmaku_session/index.dart' show DanmakuSessionCoordinator;
import 'playback_queue_coordinator.dart';
import 'system_watch_aids_coordinator.dart';

import 'chapter_coordinator.dart';
import 'playback_stage_coordinator.dart';
import 'player_startup_coordinator.dart';

class PlayerShutdownCoordinator {
  PlayerShutdownCoordinator({
    required this.playerBackend,
    required this.runtimeConfig,
    required this.settings,
    required this.audioCoordinator,
    required this.systemWatchAidsCoordinator,
    required this.danmakuSessionCoordinator,
    required this.playbackQueueCoordinator,
    required this.enhancement,
    required this.policy,
    required this.stage,
    required this.chapters,
    required this.startup,
    required this.readTransition,
    required this.advance,
    required this.finishOpening,
    required this.markClosed,
    required this.busy,
    required this.readDrain,
    this.onBeforeLibraryClose,
    this.closeLibrary,
  });

  final PlayerBackend playerBackend;
  final VelaRuntimeConfig runtimeConfig;
  final AppSettingsStore settings;
  final AudioCoordinator audioCoordinator;
  final SystemWatchAidsCoordinator systemWatchAidsCoordinator;
  final DanmakuSessionCoordinator danmakuSessionCoordinator;
  final PlaybackQueueCoordinator playbackQueueCoordinator;
  final EnhancementCoordinator enhancement;
  final EnhancementPlaybackPolicy policy;
  final PlaybackStageCoordinator stage;
  final ChapterCoordinator chapters;
  final PlayerStartupCoordinator startup;
  final Future<void>? Function() readTransition;
  final VoidCallback advance;
  final VoidCallback finishOpening;
  final VoidCallback markClosed;
  final bool Function() busy;
  final Future<void> Function()? Function() readDrain;

  final AsyncCallback? onBeforeLibraryClose;
  final AsyncCallback? closeLibrary;
  VelaSelfUpdateController? _selfUpdate;
  Future<void>? _updateShutdown;
  Future<void>? _sleepShutdown;
  Future<void>? _windowClose;
  Future<void>? _warmupDrain;
  bool _disposed = false;

  bool get updating => _updateShutdown != null || _sleepShutdown != null;
  bool get closing => _windowClose != null;
  DanmakuPipeline get danmakuPipeline => danmakuSessionCoordinator.danmakuPipeline;
  QualityProfileEngine get qualityEngine => enhancement.qualityEngine;

  VelaSelfUpdateController get selfUpdate => _selfUpdate ??= VelaSelfUpdateController(
    settings: settings,
    windows: WindowsUpdateHandoff(readProtectedPaths: _updateProtectedPaths),
    shutdownPlayback: shutdownPlaybackForUpdate,
  );
  Future<void> closeWindow() => _windowClose ??= _closeWindow();

  Future<void>? _cancelWarmup() {
    startup.cancelWarmup();
    startup.worker?.cancel();
    final attempt = startup.warmupLifecycle;
    if (attempt == null) return null;
    final backend = playerBackend;
    // Invalidate native work synchronously. A timeout only bounds the wait.
    if (backend is LibmpvPlanBPlayerBackend) backend.cancelInitialization();
    return _warmupDrain ??= attempt.timeout(const Duration(seconds: 2), onTimeout: () {});
  }

  Future<void> _closeWindow() async {
    final sleeping = _sleepShutdown;
    if (sleeping != null) {
      // The timer already owns the progress write and the entire drain.
      try {
        await sleeping;
      } catch (error) {
        debugPrint('Sleep drain failed before close: ${error.runtimeType}');
      }
      if (!_disposed) await playerBackend.surfaceHost.closeWindow();
      return;
    }
    final pendingProgress = systemWatchAidsCoordinator.pendingCompletion;
    final drain = _cancelWarmup();
    systemWatchAidsCoordinator.onUpdateShutdown();
    final coverShutdown = readDrain()?.call();
    policy.cancelHoldCompareForMediaEnd();
    advance();
    await policy.comparisonTransition;
    danmakuSessionCoordinator.cancelLoad();
    finishOpening();
    await systemWatchAidsCoordinator.saveWindowBounds();
    try {
      await enhancement.cancelManagedRuntimeDownload();
    } catch (_) {
      // Never block window close if installer cancellation throws.
    }
    try {
      await (pendingProgress ??
          playbackQueueCoordinator.persistCurrentWatchProgress(force: true));
    } catch (error) {
      debugPrint('Final progress write failed: ${error.runtimeType}');
    }
    try {
      await onBeforeLibraryClose?.call();
    } catch (error) {
      debugPrint('Library session drain failed: ${error.runtimeType}');
    } finally {
      markClosed();
      await closeLibrary?.call();
    }
    try {
      // The native host closes right after this; the sidecar must be reaped
      // (or its startup withdrawn) before the process can lose its Dart side.
      await danmakuPipeline.clear();
    } catch (_) {
      // Sidecar shutdown must never block window close.
    }
    await coverShutdown;
    await drain;
    final player = playerBackend;
    if (startup.worker != null && player is LibmpvPlanBPlayerBackend) {
      try {
        await player.disposeKeepingSurfaceHost();
      } catch (error) {
        debugPrint('Playback shutdown failed: ${error.runtimeType}');
      }
    }
    await playerBackend.surfaceHost.closeWindow();
  }

  Future<List<String>> _updateProtectedPaths() async {
    final enhancement = this.enhancement.enhancementService;
    await enhancement?.load();
    return [
      runtimeConfig.ajiRuntimeRoot,
      runtimeConfig.animejanaiConfPath,
      runtimeConfig.defaultMediaDir,
      runtimeConfig.mpvLogFile,
      if (enhancement != null) enhancement.preferences.byorRoot,
      if (enhancement?.managedStore case final store?) store.rootDir,
    ];
  }

  Future<void> shutdownPlaybackForUpdate() {
    final pending = _updateShutdown;
    if (pending != null) return pending;
    if (_disposed || closing || _sleepShutdown != null || busy()) {
      throw const FormatException('播放器正在切换媒体或画质，请稍后重试');
    }
    return _updateShutdown = _releasePlaybackForUpdate();
  }

  Future<void> releaseForSleep() {
    if (_disposed || closing || _updateShutdown != null) {
      throw StateError('Player shutdown already started');
    }
    return _sleepShutdown ??= Future.microtask(_drainForSleep);
  }

  Future<void> _drainForSleep() async {
    markClosed();
    await _releasePlaybackForUpdate(keepWindow: true);
  }

  Future<void> _releasePlaybackForUpdate({bool keepWindow = false}) async {
    systemWatchAidsCoordinator.onUpdateShutdown();
    final coverShutdown = readDrain()?.call();
    danmakuSessionCoordinator.cancelLoad();
    policy.cancelHoldCompareForMediaEnd();
    stage.cancelReassert();
    chapters.reset();
    await _cancelWarmup();
    await readTransition();
    advance();
    final backend = playerBackend;
    final disposeBackend = keepWindow && backend is LibmpvPlanBPlayerBackend &&
        backend.surfaceHost is Win32PlanBSurfaceHost
        ? backend.disposeKeepingSurfaceHost
        : backend.dispose;
    Object? failure;
    StackTrace? failureStack;
    for (final release in <Future<void> Function()>[
      if (keepWindow) () async {
        final generation = stage.readGeneration();
        await stage.leavePip(generation);
        if (_disposed) return;
        stage.hide();
        stage.notifyListeners();
        await stage.syncHome(generation);
      },
      () async { await policy.comparisonTransition; },
      () async { await coverShutdown; },
      enhancement.cancelManagedRuntimeDownload,
      () async {
        try {
          if (!keepWindow) {
            await playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
          }
          await onBeforeLibraryClose?.call();
        } finally {
          markClosed();
        }
      },
      ?closeLibrary,
      audioCoordinator.dispose,
      backend.stop,
      danmakuPipeline.dispose,
      qualityEngine.dispose,
      disposeBackend,
    ]) {
      try {
        await release();
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final drain = _cancelWarmup();
    unawaited(readDrain()?.call());
    systemWatchAidsCoordinator.dispose();
    startup.dispose();
    _selfUpdate?.dispose();
    danmakuSessionCoordinator.dispose();
    chapters.dispose();
    stage.dispose();
    policy.dispose();
    final audioShutdown = updating ? null : audioCoordinator.dispose();
    if (!closing && !updating) {
      final progress = playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
      final flushed = onBeforeLibraryClose == null
          ? progress
          : progress.whenComplete(() => onBeforeLibraryClose!());
      unawaited(closeLibrary == null ? flushed : flushed.whenComplete(closeLibrary!));
    }
    playbackQueueCoordinator.dispose();
    enhancement.dispose();
    if (_sleepShutdown != null) {
      // The sleep path retained the native host for exit requests. Its
      // handler must be detached synchronously before root replacement.
      final host = playerBackend.surfaceHost;
      if (host is Win32PlanBSurfaceHost) unawaited(host.dispose());
      return;
    }
    if (_updateShutdown != null) {
      final host = playerBackend.surfaceHost;
      if (host is Win32PlanBSurfaceHost) {
        unawaited(_updateShutdown!.then(
          (_) => host.dispose(),
          onError: (Object _) => host.dispose(),
        ));
      }
      return;
    }
    unawaited(danmakuPipeline.dispose());
    void disposeBackend() {
      unawaited(qualityEngine.dispose());
      unawaited(audioShutdown!.then((_) => playerBackend.dispose()));
    }
    if (drain == null || startup.initialized) {
      disposeBackend();
    } else {
      unawaited(drain.whenComplete(disposeBackend));
    }
  }
}
