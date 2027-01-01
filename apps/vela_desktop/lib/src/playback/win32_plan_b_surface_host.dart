import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import 'gpu_compat.dart';

@immutable
final class FileDragHoverState {
  const FileDragHoverState({required this.isDragging, this.logicalPosition});

  static const FileDragHoverState idle = FileDragHoverState(isDragging: false);

  final bool isDragging;
  final Offset? logicalPosition;

  @override
  bool operator ==(Object other) =>
      other is FileDragHoverState &&
      isDragging == other.isDragging &&
      logicalPosition == other.logicalPosition;

  @override
  int get hashCode => Object.hash(isDragging, logicalPosition);
}

/// Windows Plan B [NativeVideoSurfaceHost] backed by `vela/plan_b_surface`.
///
/// Coordinates the independent `WS_POPUP` Win32 Vulkan video host window
/// (`VELA_PLAN_B_VIDEO_HOST`) directly behind the DWM-transparent Flutter window
/// and forwards native file drag and drop events.
class Win32PlanBSurfaceHost
    implements DisplayColorHost, NativeWindowGeometry {
  Win32PlanBSurfaceHost({
    this._channel = const MethodChannel('vela/plan_b_surface'),
  }) {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  final MethodChannel _channel;
  final _displayChanges = StreamController<void>.broadcast();

  @override
  Stream<void> get displayChanges => _displayChanges.stream;

  @override
  Future<bool?> queryHdrEnabled() async {
    if (_disposed) return null;
    try {
      final snapshot = await _channel.invokeMapMethod<String, Object?>(
        'getDisplayColor',
      );
      // DXGI_COLOR_SPACE_TYPE. G22 P709 includes Advanced Color SDR.
      return switch (snapshot?['colorSpace']) {
        0 => false, // RGB_FULL_G22_NONE_P709
        12 => true, // RGB_FULL_G2084_NONE_P2020
        _ => null,
      };
    } catch (_) {
      return null;
    }
  }
  final StreamController<WindowStateSnapshot> _windowStateController =
      StreamController<WindowStateSnapshot>.broadcast();
  final StreamController<List<String>> _droppedFilesController =
      StreamController<List<String>>.broadcast();

  final _fileDragHover = ValueNotifier<FileDragHoverState>(
    FileDragHoverState.idle,
  );

  WindowStateSnapshot _windowState = const WindowStateSnapshot();
  PhysicalSurfaceRect? _pendingStageRect;
  Future<void>? _stageSync;
  int? _cachedWid;
  bool _disposed = false;

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => _windowState;

  @override
  Stream<WindowStateSnapshot> get windowStateStream =>
      _windowStateController.stream;

  ValueListenable<FileDragHoverState> get fileDragHoverListenable =>
      _fileDragHover;

  /// Emits file paths dropped onto the native Win32 window.
  Stream<List<String>> get droppedFilesStream => _droppedFilesController.stream;

  /// Invoked when the native window finished an interactive move/resize so
  /// the stage rect can be re-sent (channel messages can race the final move).
  void Function()? onGeometrySettled;
  Future<void> Function()? onCloseRequested;

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (_disposed) return null;
    if (call.method == 'onDisplayChanged' || call.method == 'onWindowGeometrySettled') {
      _displayChanges.add(null);
    }
    if (call.method == 'onFileDragStateChanged') {
      final raw = call.arguments;
      if (raw is Map<Object?, Object?> && raw['isDragging'] == true) {
        final x = raw['x'];
        final y = raw['y'];
        final position =
            x is num && y is num && x.isFinite && y.isFinite && x >= 0 && y >= 0
            ? Offset(x.toDouble(), y.toDouble())
            : null;
        _fileDragHover.value = FileDragHoverState(
          isDragging: true,
          logicalPosition: position,
        );
      } else {
        _fileDragHover.value = FileDragHoverState.idle;
      }
      return null;
    }
    if (call.method == 'onWindowCloseRequested') {
      await (onCloseRequested ?? closeWindow)();
      return null;
    }
    if (call.method == 'onWindowGeometrySettled') {
      onGeometrySettled?.call();
      return null;
    }
    if (call.method == 'onWindowStateChanged') {
      final raw = call.arguments;
      if (raw is Map<Object?, Object?>) {
        ++_stateRevision;
        _decodeWindowState(raw);
      }
    } else if (call.method == 'onFilesDropped') {
      _fileDragHover.value = FileDragHoverState.idle;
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

  int _stateRevision = 0;

  void _decodeWindowState(Map<Object?, Object?> raw) {
    _updateWindowState(WindowStateSnapshot(
      isFullscreen: raw['isFullscreen'] == true,
      isMaximized: raw['isMaximized'] == true,
      isMinimized: raw['isMinimized'] == true,
      isStageVisible: raw['isStageVisible'] == true,
      isPip: raw['isPip'] == true,
      isInSizeMove: raw['isInSizeMove'] == true,
    ));
  }

  Future<void> syncWindowState() async {
    if (_disposed) return;
    final revision = ++_stateRevision;
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(
        'getWindowState',
      ).timeout(const Duration(milliseconds: 250));
      if (!_disposed && revision == _stateRevision && raw != null) {
        _decodeWindowState(raw);
      }
    } catch (_) {
      // Older runners may only push state changes.
    }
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
      await syncWindowState();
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
    final physical = logicalRect.toPhysical(devicePixelRatio);
    final effectiveVisible = visible && !physical.isEmpty;
    final target = effectiveVisible
        ? physical
        : const PhysicalSurfaceRect(left: 0, top: 0, width: 0, height: 0);
    if (target == _pendingStageRect) {
      await _stageSync;
      return;
    }
    _pendingStageRect = target;
    final sync = _sendStageRect(target);
    _stageSync = sync;
    try {
      await sync;
    } catch (_) {
      if (identical(_stageSync, sync)) _pendingStageRect = null;
      rethrow;
    }
  }

  Future<void> _sendStageRect(PhysicalSurfaceRect physical) async {
    final effectiveVisible = !physical.isEmpty;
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

  @override
  Future<WindowRectBounds?> getWindowBounds() async {
    if (_disposed) return null;
    try {
      final map = await _channel.invokeMethod<Object?>('getWindowBounds');
      return map == null ? null : WindowRectBounds.fromJson(map);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } on FormatException {
      return null;
    }
  }

  @override
  Future<List<MonitorWorkArea>> getMonitorWorkAreas() async {
    if (_disposed) return const <MonitorWorkArea>[];
    try {
      final maps = await _channel.invokeListMethod<Object?>('getMonitorWorkAreas');
      return [
        for (final map in maps ?? const <Object?>[])
          if (map case {
            'left': final int left,
            'top': final int top,
            'width': final int width,
            'height': final int height,
          } when width > 0 && height > 0)
            MonitorWorkArea(left: left, top: top, width: width, height: height),
      ];
    } on MissingPluginException {
      return const <MonitorWorkArea>[];
    } on PlatformException {
      return const <MonitorWorkArea>[];
    }
  }

  @override
  Future<bool> setWindowBounds(WindowRectBounds bounds) async {
    if (_disposed ||
        resolveRestorableWindowBounds(
          saved: bounds,
          activeWorkAreas: await getMonitorWorkAreas(),
        ) == null) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>('setWindowBounds', bounds.toJson()) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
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

  Completer<List<GpuAdapterInfo>>? _gpuRequest;
  Timer? _gpuDeadline;

  void cancelGpuProbe() {
    _gpuDeadline?.cancel();
    _gpuDeadline = null;
    _gpuRequest?.complete(const <GpuAdapterInfo>[]);
    _gpuRequest = null;
  }

  /// Reads display adapters (name, vendor/device ids, driver version) from the
  /// native runner. Used for the legacy-driver hwdec guard and diagnostics.
  Future<List<GpuAdapterInfo>> queryGpuAdapters() {
    if (_disposed) return Future.value(const <GpuAdapterInfo>[]);
    final active = _gpuRequest;
    if (active != null) return active.future;
    final request = _gpuRequest = Completer<List<GpuAdapterInfo>>();
    _gpuDeadline = Timer(const Duration(seconds: 5), cancelGpuProbe);
    unawaited(_readAdapters().then((adapters) {
      if (!identical(_gpuRequest, request)) return;
      _gpuDeadline?.cancel();
      _gpuDeadline = null;
      _gpuRequest = null;
      request.complete(adapters);
    }));
    return request.future;
  }

  Future<List<GpuAdapterInfo>> _readAdapters() async {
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
    cancelGpuProbe();
    _channel.setMethodCallHandler(null);
    _fileDragHover.dispose();
    await _displayChanges.close();
    await _windowStateController.close();
    await _droppedFilesController.close();
  }
}
