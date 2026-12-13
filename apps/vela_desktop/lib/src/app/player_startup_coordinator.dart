import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_runtime_config.dart';
import '../media/local_file_media_source_provider.dart';
import '../playback/gpu_compat.dart';
import '../playback/win32_plan_b_surface_host.dart';
import '../startup/local_startup_service.dart';
import '../startup/startup_timing.dart';
import 'app_settings_store.dart';
import 'audio_coordinator.dart';
import 'enhancement_coordinator.dart';
import 'danmaku_session_coordinator.dart';

import 'playback_event_coordinator.dart';
import 'playback_stage_coordinator.dart';

@immutable
class MediaOpeningState {
  const MediaOpeningState({
    this.isOpening = false,
    this.displayTitle = '',
    this.phaseLabel = '',
  });

  final bool isOpening;
  final String displayTitle;
  final String phaseLabel;
}

class PlayerStartupCoordinator {
  PlayerStartupCoordinator({
    required this.playerBackend,
    required this.runtimeConfig,
    required this.audioCoordinator,
    required this.enhancementCoordinator,
    required this.policy,
    required this.stage,
    required this.danmaku,
    required this.events,
    required this.settings,
    required this.preferences,
    required this.opening,
    required this.publishOpening,
    required this.loadHistory,
    required Future<void> Function(List<String>) enqueue,
    required this.shuttingDown,
    required this.notifyListeners,
    required this.calibrate,
    required this.setStatus,
    SingleInstanceStartupService? startupService,
    StartupBatchScheduler? scheduleStartupBatch,
  }) : _startupService = startupService ?? LocalStartupService(
         enqueue,
         scheduleBatch: scheduleStartupBatch,
       );

  final PlayerBackend playerBackend;
  final VelaRuntimeConfig runtimeConfig;
  final AudioCoordinator audioCoordinator;
  final EnhancementCoordinator enhancementCoordinator;
  final EnhancementPlaybackPolicy policy;
  final PlaybackStageCoordinator stage;
  final DanmakuSessionCoordinator danmaku;
  final PlaybackEventCoordinator events;
  final AppSettingsStore settings;
  final ValueNotifier<PlaybackPreferences> preferences;
  final ValueListenable<MediaOpeningState> opening;
  final void Function(MediaOpeningState) publishOpening;
  final Future<void> Function() loadHistory;
  final SingleInstanceStartupService _startupService;
  final bool Function() shuttingDown;
  final VoidCallback notifyListeners;
  final VoidCallback calibrate;
  final void Function(String) setStatus;

  int? _nativeWid;
  bool _initialized = false;
  bool _startupPrepared = false;
  Future<void>? _initialHistoryLoadFuture;
  Future<void>? _startupSetup;
  Future<void>? _backendWarmup;
  Future<List<GpuAdapterInfo>>? _startupAdapters;
  Future<void>? _startupOpen;
  bool Function()? _dismissEmptyStartup;
  String? _initError;
  bool _disposed = false;

  int? get nativeWid => _nativeWid;
  bool get initialized => _initialized;
  String? get initError => _initError;
  Future<void>? get warmup => _backendWarmup;

  /// [dismissEmptyStartup] defers native initialization for an empty shell.
  /// It returns true if it removed a startup overlay that was still visible.
  Future<void> initialize({
    List<String> startupArgs = const <String>[],
    bool Function()? dismissEmptyStartup,
  }) {
    if (_disposed) return Future<void>.value();
    final service = _startupService;
    if (service is LocalStartupService) service.startAccepting();
    if (startupArgs.isNotEmpty) {
      // Register the close handler and start history in parallel with IPC
      // batching. PlaybackSession gates the actual open on the shared load.
      _startupSetup ??= _prepareStartup();
      return _startupOpen ??=
          _openStartupPaths(SingleInstanceLaunchPayload(startupArgs));
    }
    if (dismissEmptyStartup != null && _backendWarmup == null) {
      _dismissEmptyStartup = dismissEmptyStartup;
      // Overlap asynchronous backend prerequisites with the brand animation.
      // Native initialization still waits for the first unmasked home frame.
      final host = playerBackend.surfaceHost;
      if (host is Win32PlanBSurfaceHost) {
        _startupAdapters ??= host.queryGpuAdapters();
      }
      unawaited(audioCoordinator.load().catchError(_reportInitializationError));
      return _startupSetup ??= _prepareStartup();
    }
    return ensureBackendWarmedUp();
  }

  void dispatchForwardedLaunch(SingleInstanceLaunchPayload payload) {
    if (_disposed) return;
    // Yield on receipt, before the 250 ms batch and any folder expansion.
    // A launch can also arrive before the startup gate mounts the shell.
    MediaOpeningState? pending;
    if (_backendWarmup == null && _startupOpen == null &&
        !opening.value.isOpening && !stage.mediaVisible) {
      for (final path in payload.arguments) {
        if (!LocalFileMediaSourceProvider.isSupportedVideoPath(path.trim())) continue;
        StartupTimingRecorder.instance.markForwardedMedia();
        pending = MediaOpeningState(
          isOpening: true,
          displayTitle: p.basename(path.trim()),
          phaseLabel: '正在打开',
        );
        publishOpening(pending);
        if (_dismissEmptyStartup != null) unawaited(ensureBackendWarmedUp());
        break;
      }
    }
    unawaited(_openStartupPaths(payload).whenComplete(() {
      // A real open replaces the provisional state. Never clear a later open.
      if (!_disposed && pending != null &&
          identical(opening.value, pending)) {
        publishOpening(const MediaOpeningState());
      }
    }));
  }

  /// Shares backend and initial filter setup between idle warm-up and opens.
  Future<void> ensureBackendWarmedUp() {
    if (_disposed || shuttingDown()) return Future<void>.value();
    return _backendWarmup ??= _warmUpBackend();
  }

  Future<void> _openStartupPaths(SingleInstanceLaunchPayload payload) async {
    try {
      await _startupService.dispatch(payload);
    } catch (error) {
      _reportInitializationError(error);
    }
  }

  /// Coalesces concurrent startup history loads into a single disk read.
  Future<void> ensureHistoryLoaded() =>
      _initialHistoryLoadFuture ??= loadHistory();

  Future<void> _prepareStartup() async {
    try {
      _subscribeForStartup();
      await ensureHistoryLoaded();
      if (!_disposed) notifyListeners();
    } catch (error) {
      _reportInitializationError(error);
    } finally {
      _startupPrepared = true;
    }
  }

  void _subscribeForStartup() {
    danmaku.attach();
    stage.attach();
    events.attach();
  }

  Future<void> _warmUpBackend() async {
    final dismissEmptyStartup = _dismissEmptyStartup;
    _dismissEmptyStartup = null;
    final host = playerBackend.surfaceHost;
    try {
      if (dismissEmptyStartup?.call() == true && host is Win32PlanBSurfaceHost) {
        // An early open interrupted the animation. Present that change before
        // the native backend can begin synchronous work on the UI isolate.
        await SchedulerBinding.instance.endOfFrame;
      }
    } catch (error) {
      _reportInitializationError(error);
    }

    var backendReady = false;
    try {
      if (!_startupPrepared) await (_startupSetup ??= _prepareStartup());
      if (_disposed) return;

      final blockRulesFuture = danmaku.danmakuBlockRuleStore.load();
      await settings.load();
      if (_disposed) return;
      calibrate();
      await Future.wait([audioCoordinator.load(), blockRulesFuture]);
      if (_disposed) return;
      preferences.value = settings.playbackPreferences;
      final libmpvPath = runtimeConfig.resolveLibmpvPath();
      if (host is Win32PlanBSurfaceHost) {
        final adapters = await (_startupAdapters ?? host.queryGpuAdapters());
        if (_disposed) return;
        policy.configureAdapters(adapters);
      }
      final hwdec = policy.resolveHwdecPolicy().effectiveMpvHwdec;
      final backendConfig = PlayerBackendConfig.windowsPlanB(
        libmpvPath: libmpvPath,
        hwdec: hwdec,
        mpvTargetPeak: runtimeConfig.mpvTargetPeak,
        logLevel: runtimeConfig.mpvLogLevel,
      );

      await playerBackend.initialize(backendConfig);
      if (_disposed) return;
      policy.onBackendReady(hwdec);
      backendReady = true;
      await audioCoordinator.applyOnBackendReady();
      if (_disposed) return;
      _nativeWid = await host.acquireNativeHandle();
      if (_disposed) return;
      stage.refreshWindowState();

      await enhancementCoordinator.initialize(
        runtimeConfig.toQualityRuntimeConfig(),
        policy.adapters,
      );
      if (_disposed) return;

      _initialized = true;
      await policy.applyHwdecPolicyIfAvailable();
      if (_disposed) return;
      setStatus('Plan B 就绪 · Vulkan wid=${_nativeWid ?? 0}');
      notifyListeners();
    } catch (error) {
      // Optional quality setup can fail after libmpv is ready to play at S0.
      _initialized = backendReady && !_disposed;
      _reportInitializationError(error);
    }
  }

  void _reportInitializationError(Object error) {
    if (_disposed) return;
    _initError = '$error';
    setStatus('初始化异常：$error');
    notifyListeners();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final startupService = _startupService;
    if (startupService is LocalStartupService) startupService.dispose();
    _dismissEmptyStartup = null;
  }
}
