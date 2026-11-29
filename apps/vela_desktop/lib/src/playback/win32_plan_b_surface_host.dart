import 'dart:async';

import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import 'gpu_compat.dart';

/// Windows Plan B [NativeVideoSurfaceHost] backed by `vela/plan_b_surface`.
///
/// Coordinates the independent `WS_POPUP` Win32 Vulkan video host window
/// (`VELA_PLAN_B_VIDEO_HOST`) directly behind the DWM-transparent Flutter window
/// and forwards native file drop (`WM_DROPFILES`) events.
class Win32PlanBSurfaceHost implements NativeVideoSurfaceHost {
  Win32PlanBSurfaceHost({
    this._channel = const MethodChannel('vela/plan_b_surface'),
  }) {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  final MethodChannel _channel;
  final StreamController<WindowStateSnapshot> _windowStateController =
      StreamController<WindowStateSnapshot>.broadcast();
  final StreamController<List<String>> _droppedFilesController =
      StreamController<List<String>>.broadcast();

  WindowStateSnapshot _windowState = const WindowStateSnapshot();
  SurfaceRect? _lastRect;
  double? _lastDpr;
  bool? _lastVisible;
  int? _cachedWid;
  bool _disposed = false;

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => _windowState;

  @override
  Stream<WindowStateSnapshot> get windowStateStream =>
      _windowStateController.stream;

  /// Emits file paths dropped onto the native Win32 window (`WM_DROPFILES`).
  Stream<List<String>> get droppedFilesStream => _droppedFilesController.stream;

  /// Invoked when the native window finished an interactive move/resize so
  /// the stage rect can be re-sent (channel messages can race the final move).
  void Function()? onGeometrySettled;

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (_disposed) return null;
    if (call.method == 'onWindowGeometrySettled') {
      onGeometrySettled?.call();
      return null;
    }
    if (call.method == 'onWindowStateChanged') {
      final raw = call.arguments;
      if (raw is Map<Object?, Object?>) {
        _updateWindowState(
          WindowStateSnapshot(
            isFullscreen: raw['isFullscreen'] == true,
            isMaximized: raw['isMaximized'] == true,
            isMinimized: raw['isMinimized'] == true,
            isStageVisible: raw['isStageVisible'] == true,
            isPip: raw['isPip'] == true,
          ),
        );
      }
    } else if (call.method == 'onFilesDropped') {
      final raw = call.arguments;
      if (raw is List<Object?>) {
        final paths = raw
            .whereType<String>()
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty)
            .toList(growable: false);
        if (paths.isNotEmpty && !_droppedFilesController.isClosed) {
          _droppedFilesController.add(paths);
        }
      }
    }
    return null;
  }

  void _updateWindowState(WindowStateSnapshot next) {
    if (next == _windowState || _disposed) return;
    _windowState = next;
    if (!_windowStateController.isClosed) {
      _windowStateController.add(next);
    }
  }

  @override
  Future<int?> acquireNativeHandle() async {
    if (_disposed) return null;
    if (_cachedWid != null && _cachedWid! > 0) {
      return _cachedWid;
    }
    try {
      final wid = await _channel.invokeMethod<int>('getWid');
      if (wid != null && wid > 0) {
        _cachedWid = wid;
      }
      final stateMap = await _channel.invokeMethod<Map<Object?, Object?>>(
        'getWindowState',
      );
      if (stateMap != null) {
        _updateWindowState(
          WindowStateSnapshot(
            isFullscreen: stateMap['isFullscreen'] == true,
            isMaximized: stateMap['isMaximized'] == true,
            isMinimized: stateMap['isMinimized'] == true,
            isStageVisible: stateMap['isStageVisible'] == true,
            isPip: stateMap['isPip'] == true,
          ),
        );
      }
      return wid;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {
    if (_disposed) return;
    if (_lastRect == logicalRect &&
        _lastDpr == devicePixelRatio &&
        _lastVisible == visible) {
      return;
    }
    _lastRect = logicalRect;
    _lastDpr = devicePixelRatio;
    _lastVisible = visible;

    final physical = logicalRect.toPhysical(devicePixelRatio);
    final effectiveVisible = visible && !physical.isEmpty;

    _updateWindowState(_windowState.copyWith(isStageVisible: effectiveVisible));

    try {
      await _channel.invokeMethod<void>('setStageRect', <String, Object>{
        'left': physical.left,
        'top': physical.top,
        'width': physical.width,
        'height': physical.height,
        'visible': effectiveVisible,
      });
    } on MissingPluginException {
      // Ignored in headless widget tests.
    }
  }

  /// Forces one native size change on the video host after a media open.
  ///
  /// Some drivers keep mpv's Vulkan swapchain at the extent it was born with
  /// (the startup 1x1 placeholder) and ignore earlier resizes until a real
  /// WM_SIZE arrives. Called once per open; invisible 1px nudge.
  Future<void> reassertStageRect() async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>('reassertStageRect');
    } on MissingPluginException {
      // Ignored in headless widget tests.
    }
  }

  /// Reads display adapters (name, vendor/device ids, driver version) from the
  /// native runner. Used for the legacy-driver hwdec guard and diagnostics.
  Future<List<GpuAdapterInfo>> queryGpuAdapters() async {
    if (_disposed) return const <GpuAdapterInfo>[];
    try {
      final raw =
          await _channel.invokeMethod<List<Object?>>('getGpuDiagnostics');
      if (raw == null) return const <GpuAdapterInfo>[];
      return raw
          .whereType<Map<Object?, Object?>>()
          .map(GpuAdapterInfo.fromMap)
          .toList(growable: false);
    } on MissingPluginException {
      return const <GpuAdapterInfo>[];
    } catch (_) {
      return const <GpuAdapterInfo>[];
    }
  }

  @override
  Future<bool> toggleFullscreen() async {
    if (_disposed) return _windowState.isFullscreen;
    try {
      final next = await _channel.invokeMethod<bool>('toggleFullscreen');
      if (next != null) {
        _updateWindowState(_windowState.copyWith(isFullscreen: next));
        return next;
      }
    } on MissingPluginException {
      // Ignored in headless widget tests.
    }
    return _windowState.isFullscreen;
  }

  @override
  Future<bool> togglePictureInPicture() async {
    if (_disposed) return _windowState.isPip;
    try {
      final next = await _channel.invokeMethod<bool>('togglePip');
      if (next != null) {
        _updateWindowState(
          _windowState.copyWith(
            isPip: next,
            isFullscreen: false,
            isMaximized: false,
          ),
        );
        return next;
      }
    } on MissingPluginException {
      // Ignored in headless widget tests.
    }
    return _windowState.isPip;
  }

  @override
  Future<void> beginWindowDrag() async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>('beginDrag');
    } on MissingPluginException {
      // Ignored in headless widget tests.
    }
  }

  @override
  Future<void> minimizeWindow() async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>('minimize');
      _updateWindowState(_windowState.copyWith(isMinimized: true));
    } on MissingPluginException {
      // Ignored in headless widget tests.
    }
  }

  @override
  Future<bool> toggleMaximizeWindow() async {
    if (_disposed) return _windowState.isMaximized;
    try {
      final next = await _channel.invokeMethod<bool>('maximize');
      if (next != null) {
        _updateWindowState(
          _windowState.copyWith(isMaximized: next, isFullscreen: false),
        );
        return next;
      }
    } on MissingPluginException {
      // Ignored in headless widget tests.
    }
    return _windowState.isMaximized;
  }

  @override
  Future<void> closeWindow() async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<void>('close');
    } on MissingPluginException {
      // Ignored in headless widget tests.
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _channel.setMethodCallHandler(null);
    await _windowStateController.close();
    await _droppedFilesController.close();
  }
}
