import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/scheduler.dart';
import 'package:vela_core/vela_core.dart';

import '../playback/libmpv_plan_b_player_backend.dart';
import '../playback/win32_plan_b_surface_host.dart';

class PlaybackStageCoordinator {
  PlaybackStageCoordinator({
    required this.playerBackend,
    required this.isDisposed,
    required this.isInitialized,
    required this.isCurrent,
    required this.readGeneration,
    required this.readPlayback,
    required this.preferences,
    required this.notifyListeners,
    required this.cancelHoldCompare,
    required this.saveBounds,
    required this.closeWindow,
  });

  final PlayerBackend playerBackend;
  final bool Function() isDisposed;
  final bool Function() isInitialized;
  final bool Function(int) isCurrent;
  final int Function() readGeneration;
  final PlaybackState Function() readPlayback;
  final ValueListenable<PlaybackPreferences> preferences;
  final VoidCallback notifyListeners;
  final VoidCallback cancelHoldCompare;
  final VoidCallback saveBounds;
  final Future<void> Function() closeWindow;

  int? _stageOpeningGeneration;
  Win32PlanBSurfaceHost? _startupSurfaceHost;
  WindowStateSnapshot _windowState = const WindowStateSnapshot();
  int _windowGeometryRevision = 0;
  bool _mediaVisible = false;
  final _aspectPreset = ValueNotifier(VideoAspectPreset.original);
  Future<void>? _aspectWrite;
  bool _pausingForMinimize = false;
  Timer? _stageReassert;
  int? _reassertedGeneration;
  int _stageSyncSeq = 0;
  Rect? _lastStageRect;
  double? _lastStageDpr;
  Rect? _lastSyncedRect;
  double? _lastSyncedDpr;
  bool? _lastSyncedVisible;

  WindowStateSnapshot get windowState => _windowState;
  int get windowGeometryRevision => _windowGeometryRevision;
  bool get mediaVisible => _mediaVisible;
  ValueListenable<VideoAspectPreset> get aspect => _aspectPreset;
  StreamSubscription<WindowStateSnapshot>? _windowEvents;

  void attach() {
    final host = playerBackend.surfaceHost;
    if (host is Win32PlanBSurfaceHost) {
      host.onGeometrySettled = () {
        if (isDisposed()) return;
        _windowGeometryRevision++;
        _scheduleWindowBoundsSave();
        notifyListeners();
      };
      host.onCloseRequested = closeWindow;
      _startupSurfaceHost = host;
    }

    _windowEvents =
      playerBackend.surfaceHost.windowStateStream.listen((ws) {
        if (isDisposed()) return;
        final wasMaximized = _windowState.isMaximized;
        _windowState = ws;
        if (ws.isMinimized) cancelHoldCompare();
        pauseIfMinimized();
        if (wasMaximized != ws.isMaximized) _scheduleWindowBoundsSave();
        notifyListeners();
      });
  }

  void refreshWindowState() {
    _windowState = playerBackend.surfaceHost.currentWindowState;
  }

  Future<void> setVideoAspectPreset(VideoAspectPreset preset) {
    final write = (_aspectWrite ?? Future<void>.value()).then((_) async {
      if (isDisposed() || !isInitialized()) return;
      final backend = playerBackend;
      if (backend is LibmpvPlanBPlayerBackend) {
        await backend.setVideoAspectPreset(preset);
      }
      if (!isDisposed()) _aspectPreset.value = preset;
    });
    _aspectWrite = write.then<void>((_) {}, onError: (Object _) {});
    return write;
  }

  void pauseIfMinimized() {
    if (!_windowState.isMinimized || !preferences.value.pauseOnMinimize ||
        !readPlayback().isPlaying || _pausingForMinimize) {
      return;
    }
    _pausingForMinimize = true;
    unawaited(playerBackend.pause().then<void>(
      (_) => _pausingForMinimize = false,
      onError: (Object _) { _pausingForMinimize = false; },
    ));
  }

  /// Syncs the Flutter stage hole rectangle to the Plan B Win32 video host.
  Future<void> syncStageBounds(Rect logicalRect, double devicePixelRatio) async {
    if (isDisposed()) return;
    if (!logicalRect.left.isFinite ||
        !logicalRect.top.isFinite ||
        !logicalRect.width.isFinite ||
        !logicalRect.height.isFinite ||
        !devicePixelRatio.isFinite ||
        devicePixelRatio <= 0) {
      return;
    }
    final visible = _mediaVisible ||
        _stageOpeningGeneration == readGeneration();
    // Ignore transient zero/negative stage rects during fullscreen or work-area
    // transitions while video is visible so the native host does not flash.
    if (visible &&
        (logicalRect.width <= 0 || logicalRect.height <= 0) &&
        _lastStageRect != null &&
        !_lastStageRect!.isEmpty) {
      return;
    }
    _lastStageRect = logicalRect;
    _lastStageDpr = devicePixelRatio;
    if (_lastSyncedRect == logicalRect &&
        _lastSyncedDpr == devicePixelRatio &&
        _lastSyncedVisible == visible) {
      return;
    }
    final seq = ++_stageSyncSeq;
    await playerBackend.surfaceHost.syncStageRect(
      SurfaceRect(
        left: logicalRect.left,
        top: logicalRect.top,
        width: logicalRect.width,
        height: logicalRect.height,
      ),
      devicePixelRatio,
      visible: visible,
    );
    if (!isDisposed() && seq == _stageSyncSeq) {
      _lastSyncedRect = logicalRect;
      _lastSyncedDpr = devicePixelRatio;
      _lastSyncedVisible = visible;
    }
  }

  Future<void> reveal(int generation) async {
    if (_mediaVisible) return;
    final host = playerBackend.surfaceHost;
    if (host is Win32PlanBSurfaceHost &&
        (_lastStageRect == null || _lastStageRect!.isEmpty)) {
      await SchedulerBinding.instance.endOfFrame;
      if (!isCurrent(generation)) return;
      if (_lastStageRect == null || _lastStageRect!.isEmpty) {
        throw StateError('播放舞台尚未就绪');
      }
    }
    final rect = _lastStageRect;
    final dpr = _lastStageDpr;
    _stageOpeningGeneration = generation;
    try {
      if (rect != null && dpr != null) await syncStageBounds(rect, dpr);
      if (!isCurrent(generation)) return;
      // The existing opaque home stays in place until the native host is ready.
      _mediaVisible = true;
      notifyListeners();
      if (host is Win32PlanBSurfaceHost) {
        await SchedulerBinding.instance.endOfFrame;
      }
    } finally {
      _stageOpeningGeneration = null;
    }
  }

  Future<void> reassert(Win32PlanBSurfaceHost host, int generation) async {
    if (!isCurrent(generation) || _reassertedGeneration == generation) return;
    _reassertedGeneration = generation;
    await host.reassertStageRect();
    if (!isCurrent(generation)) return;
    cancelReassert();
    _stageReassert = Timer(const Duration(milliseconds: 350), () {
      _stageReassert = null;
      if (isCurrent(generation)) {
        unawaited(host.reassertStageRect());
      }
    });
  }

  void hide() {
    _mediaVisible = false;
    _reassertedGeneration = null;
  }

  Future<void> leavePip(int generation) async {
    final host = playerBackend.surfaceHost;
    if (_windowState.isPip || host.currentWindowState.isPip) {
      try {
        final stillPip = await host.togglePictureInPicture();
        if (!isDisposed()) {
          final updated = host.currentWindowState;
          _windowState = !stillPip && updated.isPip
              ? updated.copyWith(isPip: false)
              : updated;
        }
      } catch (_) {
        // Returning home must proceed even if PiP exit fails.
      }
      if (!isCurrent(generation)) return;
    }
    _mediaVisible = false;
    _reassertedGeneration = null;
  }

  Future<void> syncHome(int generation) async {
    if (playerBackend.surfaceHost is Win32PlanBSurfaceHost) {
      await SchedulerBinding.instance.endOfFrame;
    }
    if (isCurrent(generation) &&
        _lastStageRect != null && _lastStageDpr != null) {
      await syncStageBounds(_lastStageRect!, _lastStageDpr!);
    }
  }

  void cancelReassert() {
    _stageReassert?.cancel();
    _stageReassert = null;
  }

  Future<void> toggleFullscreen() =>
      playerBackend.surfaceHost.toggleFullscreen();

  Future<void> togglePictureInPicture() async {
    final host = playerBackend.surfaceHost;
    await host.togglePictureInPicture();
    _windowState = host.currentWindowState;
    notifyListeners();
  }

  Future<void> beginWindowDrag() =>
      playerBackend.surfaceHost.beginWindowDrag();

  Future<void> minimizeWindow() =>
      playerBackend.surfaceHost.minimizeWindow();

  Future<void> toggleMaximizeWindow() =>
      playerBackend.surfaceHost.toggleMaximizeWindow();

  void _scheduleWindowBoundsSave() {
    saveBounds();
  }

  void dispose() {
    cancelReassert();
    _aspectPreset.dispose();
    unawaited(_windowEvents?.cancel());
    _startupSurfaceHost?.onGeometrySettled = null;
    _startupSurfaceHost?.onCloseRequested = null;
  }
}
