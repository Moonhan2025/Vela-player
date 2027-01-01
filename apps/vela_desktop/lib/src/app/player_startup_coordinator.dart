import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import '../media/bangumi/index.dart';
import '../playback/gpu_compat.dart';
import '../playback/win32_plan_b_surface_host.dart';
import 'audio_coordinator.dart';
import 'enhancement_coordinator.dart';
import 'danmaku_session/index.dart' show DanmakuSessionCoordinator;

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
  Future<void>? _warmupLifecycle;
  Win32PlanBSurfaceHost? _probeHost;
  Future<List<GpuAdapterInfo>>? _startupAdapters;

  Future<List<GpuAdapterInfo>> _probeAdapters(Win32PlanBSurfaceHost host) {
    _probeHost = host;
    return _startupAdapters ??= host.queryGpuAdapters();
  }
  Future<void>? _startupOpen;
  bool Function()? _dismissEmptyStartup;
  String? _initError;
  bool _disposed = false;

  int? get nativeWid => _nativeWid;
  bool get initialized => _initialized;
  String? get initError => _initError;
  StreamSubscription<WindowStateSnapshot>? _windowEvents;
  bool _moving = false;
  bool _syncing = false;
  Timer? _quiet;
  _IdleAdmission? _backendIdle;
  _IdleAdmission? _webIdle;
  Future<void>? _webWarmup;

  final _cancelled = Completer<void>();
  bool get _stopping => _disposed || _cancelled.isCompleted || shuttingDown();
  bool get _busy => _moving || _quiet != null || _syncing;

  /// The actual attempt can outlive the cancellable UI wait.
  Future<void>? get warmupLifecycle => _warmupLifecycle;

  void cancelWarmup() {
    if (_cancelled.isCompleted) return;
    _cancelled.complete();
    _cancelIdle();
    _probeHost?.cancelGpuProbe();
  }

  void _cancelIdle() {
    _backendIdle?.release();
    _webIdle?.release();
    _quiet?.cancel();
    _quiet = null;
  }

  void _watchWindow() {
    if (_windowEvents != null || _stopping) return;
    final host = playerBackend.surfaceHost;
    _windowEvents = host.windowStateStream.listen(_windowChanged);
    _windowChanged(host.currentWindowState);
    if (host is Win32PlanBSurfaceHost) {
      _syncing = true;
      unawaited(host.syncWindowState().whenComplete(() {
        _syncing = false;
        _wakeIfQuiet();
      }));
    }
  }

  void _windowChanged(WindowStateSnapshot state) {
    if (_stopping) return _cancelIdle();
    if (_moving == state.isInSizeMove) return;
    _moving = state.isInSizeMove;
    _quiet?.cancel();
    _quiet = _moving ? null : Timer(const Duration(milliseconds: 250), () {
      _quiet = null;
      _wakeIfQuiet();
    });
  }

  void _wakeIfQuiet() {
    if (_busy) return;
    _backendIdle?.wake();
    _webIdle?.wake();
  }

  Future<void> prewarmWebView(Future<void> Function() run, Future<void>? cancelled) {
    if (_stopping) return Future<void>.value();
    _watchWindow();
    return _webWarmup ??= Future.any([
      _runWebWarmup(run, cancelled),
      _cancelled.future,
    ]);
  }

  Future<void> _runWebWarmup(Future<void> Function() run, Future<void>? cancelled) async {
    final idle = _webIdle = _IdleAdmission();
    var skip = false;
    unawaited(cancelled?.then((_) {
      skip = true;
      idle.release();
    }));
    try {
      while (!_stopping && _busy && !idle.released) {
        await idle.wait();
      }
      if (!skip && !_stopping) await run();
    } finally {
      idle.release();
      _webIdle = null;
    }
  }

  /// [dismissEmptyStartup] defers native initialization for an empty shell.
  /// It returns true if it removed a startup overlay that was still visible.
  Future<void> initialize({
    List<String> startupArgs = const <String>[],
    bool Function()? dismissEmptyStartup,
  }) {
    if (_stopping) return Future<void>.value();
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
        unawaited(_probeAdapters(host));
      }
      unawaited(audioCoordinator.load().catchError(_reportInitializationError));
      return _startupSetup ??= _prepareStartup();
    }
    return ensureBackendWarmedUp();
  }

  void dispatchForwardedLaunch(SingleInstanceLaunchPayload payload) {
    if (_stopping) return;
    // Yield on receipt, before the 250 ms batch and any folder expansion.
    // A launch can also arrive before the startup gate mounts the shell.
    MediaOpeningState? pending;
    if ((_backendWarmup == null || _backendIdle != null) && _startupOpen == null &&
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
        if (_dismissEmptyStartup != null || _backendIdle != null) {
          unawaited(ensureBackendWarmedUp());
        }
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
  Future<void> ensureBackendWarmedUp({bool idle = false}) {
    if (_stopping) {
      _cancelIdle();
      return Future<void>.value();
    }
    if (!idle) _backendIdle?.release();
    final active = _backendWarmup;
    if (active != null) return active;
    _watchWindow();
    if (idle) _backendIdle = _IdleAdmission();
    final ready = Completer<void>();
    _backendWarmup = ready.future;
    final attempt = _warmupLifecycle = _warmUpBackend().whenComplete(_finishAdmission);
    ready.complete(Future.any([attempt, _cancelled.future]));
    return ready.future;
  }

  void _finishAdmission() {
    _backendIdle?.release();
    _backendIdle = null;
  }

  bool get _waiting => !_stopping && _busy && _backendIdle?.released == false;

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

  /// The desktop composition root binds only the isolated backend. All
  /// transport state and command ownership remain with that backend.
  static final workers = Expando<({
    bool Function() unavailable,
    Future<bool> Function() wait,
    void Function() cancel,
    void Function(Duration, bool) confirm,
    void Function(bool) ended,
    void Function(Future<void> Function(bool)) bind,
  })>();
  // Bind once per graph; a sleep replacement owns a different player.
  late final worker = workers[playerBackend];
  int? _revealGeneration;
  Future<void> _workerSurface(bool restore) async {
    if (_disposed) return;
    final generation = events.readSession().generation;
    if (restore) {
      if (_revealGeneration == generation) await stage.reveal(generation);
      return;
    }
    if (stage.mediaVisible) _revealGeneration = generation;
    events.resetCompletion(resetOutput: true);
    stage.cancelReassert();
    stage.hide();
    notifyListeners();
    await stage.syncHome(generation);
  }
  void _subscribeForStartup() {
    worker?.bind(_workerSurface);
    events.confirmWorker = worker?.confirm;
    events.workerEnded = worker?.ended;
    _watchWindow();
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
      while (_waiting) {
        await _backendIdle!.wait();
      }
      if (_stopping) return;
      if (!_startupPrepared) await (_startupSetup ??= _prepareStartup());
      if (_stopping) return;

      await Future.wait([settings.load(), danmaku.danmakuBlockRuleStore.load()]);
      while (_waiting) {
        await _backendIdle!.wait();
      }
      if (_stopping) return;
      calibrate();
      await audioCoordinator.load();
      if (_stopping) return;
      preferences.value = settings.playbackPreferences;
      final libmpvPath = runtimeConfig.resolveLibmpvPath();
      if (host is Win32PlanBSurfaceHost) {
        final adapters = await _probeAdapters(host);
        if (_stopping) return;
        policy.configureAdapters(adapters);
      }
      final hwdec = policy.resolveHwdecPolicy().effectiveMpvHwdec;
      final backendConfig = PlayerBackendConfig.windowsPlanB(
        libmpvPath: libmpvPath,
        hwdec: hwdec,
        mpvTargetPeak: runtimeConfig.mpvTargetPeak,
        logLevel: runtimeConfig.mpvLogLevel,
      );

      while (_waiting) {
        await _backendIdle!.wait();
      }
      if (_stopping) return;
      _finishAdmission();
      await playerBackend.initialize(backendConfig);
      if (_stopping) return;
      policy.onBackendReady(hwdec);
      backendReady = true;
      await audioCoordinator.applyOnBackendReady();
      if (_stopping) return;
      final wid = await host.acquireNativeHandle();
      if (_stopping) return;
      _nativeWid = wid;
      stage.refreshWindowState();

      await enhancementCoordinator.initialize(
        runtimeConfig.toQualityRuntimeConfig(),
        policy.adapters,
      );
      if (_stopping) return;

      _initialized = true;
      await policy.applyHwdecPolicyIfAvailable();
      if (_stopping) return;
      setStatus('Plan B 就绪 · Vulkan wid=${_nativeWid ?? 0}');
      notifyListeners();
    } catch (error) {
      // Optional quality setup can fail after libmpv is ready to play at S0.
      _initialized = backendReady && !_stopping;
      if (!_stopping && (worker?.unavailable() ?? false)) {
        _backendWarmup = null;
        return;
      }
      _reportInitializationError(error);
    }
  }

  void _reportInitializationError(Object error) {
    if (_stopping) return;
    _initError = '$error';
    setStatus('初始化异常：$error');
    notifyListeners();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    cancelWarmup();
    unawaited(_windowEvents?.cancel());
    final startupService = _startupService;
    if (startupService is LocalStartupService) startupService.dispose();
    _dismissEmptyStartup = null;
  }
}

/// One deadline per eligible request, including time spent loading settings.
class _IdleAdmission {
  _IdleAdmission() {
    _deadline = Timer(const Duration(seconds: 5), () {
      debugPrint('Startup idle admission: deadline');
      release();
    });
  }

  late final Timer _deadline;
  bool released = false;
  Completer<void>? _pending;

  Future<void> wait() => (_pending ??= Completer<void>()).future;

  void wake() {
    _pending?.complete();
    _pending = null;
  }

  void release() {
    released = true;
    _deadline.cancel();
    wake();
  }
}
