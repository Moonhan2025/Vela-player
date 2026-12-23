import 'package:meta/meta.dart';

/// Optional, read-only display capability. Null means detection failed.
abstract interface class DisplayColorHost implements NativeVideoSurfaceHost {
  Future<bool?> queryHdrEnabled();
  Stream<void> get displayChanges;
}

/// Rendering integration mode between the Flutter UI overlay and video output.
enum VideoSurfaceMode {
  /// Windows Plan B: independent native Win32 Vulkan `wid` window positioned
  /// directly behind a per-pixel transparent Flutter overlay window.
  nativeWindowHost,

  /// Platform texture sharing mode for non-Windows targets where texture
  /// presentation does not conflict with TensorRT CUDA.
  texture,
}

/// Normal window placement in signed physical desktop coordinates.
@immutable
final class WindowRectBounds {
  const WindowRectBounds({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    this.maximized = false,
  });

  factory WindowRectBounds.fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('Invalid window bounds');
    final left = raw['left'];
    final top = raw['top'];
    final width = raw['width'];
    final height = raw['height'];
    final maximized = raw['maximized'];
    if (left is! int || top is! int || width is! int || height is! int ||
        maximized is! bool) {
      throw const FormatException('Invalid window bounds');
    }
    final bounds = WindowRectBounds(
      left: left, top: top, width: width, height: height, maximized: maximized,
    );
    if (!bounds._hasValidCoordinates) {
      throw const FormatException('Invalid window bounds');
    }
    return bounds;
  }

  final int left;
  final int top;
  final int width;
  final int height;
  final bool maximized;

  bool get _hasValidCoordinates {
    const min = -0x80000000;
    const max = 0x7fffffff;
    return left >= min && left <= max && top >= min && top <= max &&
        width > 0 && width <= max && height > 0 && height <= max &&
        left + width <= max && top + height <= max;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'left': left,
    'top': top,
    'width': width,
    'height': height,
    'maximized': maximized,
  };

  @override
  bool operator ==(Object other) =>
      other is WindowRectBounds && left == other.left && top == other.top &&
      width == other.width && height == other.height &&
      maximized == other.maximized;

  @override
  int get hashCode => Object.hash(left, top, width, height, maximized);
}

/// An active display's work area in physical desktop coordinates.
@immutable
final class MonitorWorkArea {
  const MonitorWorkArea({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
  });

  final int left;
  final int top;
  final int width;
  final int height;
}

/// Default minimum logical window width for normal desktop presentation.
const int kDefaultWindowMinLogicalWidth = 1280;

/// Default minimum logical window height for normal desktop presentation.
const int kDefaultWindowMinLogicalHeight = 720;

/// Minimum logical window width in Picture-in-Picture mode.
const int kPipWindowMinLogicalWidth = 640;

/// Minimum logical window height in Picture-in-Picture mode.
const int kPipWindowMinLogicalHeight = 360;

/// Computes the clamped minimum physical window size within [workArea] so the
/// minimum bounds never overflow past the display work area / taskbar.
({int width, int height}) computeClampedMinWindowSize({
  required int targetMinWidthPx,
  required int targetMinHeightPx,
  required MonitorWorkArea workArea,
}) {
  final maxW = workArea.width > 0 ? workArea.width : 1;
  final maxH = workArea.height > 0 ? workArea.height : 1;
  final minW = targetMinWidthPx > 0 ? targetMinWidthPx : 1;
  final minH = targetMinHeightPx > 0 ? targetMinHeightPx : 1;
  return (
    width: minW < maxW ? minW : maxW,
    height: minH < maxH ? minH : maxH,
  );
}

/// Requires a 96×32 px title-bar grip on a single active display.
/// Exclude 144 px of window controls, then fit the entire normal rectangle
/// inside the best matching work area. The host applies its DPI minimum.
WindowRectBounds? resolveRestorableWindowBounds({
  required WindowRectBounds? saved,
  required List<MonitorWorkArea> activeWorkAreas,
  int minWidth = kPipWindowMinLogicalWidth,
  int minHeight = kPipWindowMinLogicalHeight,
  int? liftMinWidth,
  int? liftMinHeight,
}) {
  if (saved == null || !saved._hasValidCoordinates ||
      saved.width < minWidth || saved.height < minHeight) {
    return null;
  }
  final right = saved.left + saved.width;
  final bottom = saved.top + saved.height;
  MonitorWorkArea? target;
  var largestOverlap = 0;
  for (final area in activeWorkAreas) {
    final areaRight = area.left + area.width;
    final areaBottom = area.top + area.height;
    final left = saved.left > area.left ? saved.left : area.left;
    final gripRight = right - 144 < areaRight ? right - 144 : areaRight;
    if (saved.top < area.top || saved.top + 32 > areaBottom ||
        gripRight - left < 96) {
      continue;
    }
    final width = (right < areaRight ? right : areaRight) - left;
    final height = (bottom < areaBottom ? bottom : areaBottom) - saved.top;
    if (width * height > largestOverlap) {
      largestOverlap = width * height;
      target = area;
    }
  }
  if (target == null) return null;
  final minimum = computeClampedMinWindowSize(
    targetMinWidthPx: liftMinWidth ?? minWidth,
    targetMinHeightPx: liftMinHeight ?? minHeight,
    workArea: target,
  );
  final width = saved.width.clamp(minimum.width, target.width);
  final height = saved.height.clamp(minimum.height, target.height);
  return WindowRectBounds(
    left: saved.left.clamp(target.left, target.left + target.width - width),
    top: saved.top.clamp(target.top, target.top + target.height - height),
    width: width,
    height: height,
    maximized: saved.maximized,
  );
}

/// Logical rectangle in Flutter logical pixels describing the video stage box.
@immutable
class SurfaceRect {
  const SurfaceRect({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
  });

  static const SurfaceRect zero = SurfaceRect(
    left: 0,
    top: 0,
    width: 0,
    height: 0,
  );

  final double left;
  final double top;
  final double width;
  final double height;

  bool get isEmpty => width <= 0 || height <= 0;

  /// Converts logical coordinates into rounded physical device pixels using [dpr].
  PhysicalSurfaceRect toPhysical(double dpr) {
    final safeDpr = dpr > 0 ? dpr : 1.0;
    return PhysicalSurfaceRect(
      left: (left * safeDpr).round(),
      top: (top * safeDpr).round(),
      width: (width * safeDpr).round().clamp(0, 1 << 20),
      height: (height * safeDpr).round().clamp(0, 1 << 20),
    );
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is SurfaceRect &&
            other.left == left &&
            other.top == top &&
            other.width == width &&
            other.height == height;
  }

  @override
  int get hashCode => Object.hash(left, top, width, height);
}

/// Physical pixel bounds forwarded to the native host window.
@immutable
class PhysicalSurfaceRect {
  const PhysicalSurfaceRect({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
  });

  final int left;
  final int top;
  final int width;
  final int height;

  bool get isEmpty => width <= 0 || height <= 0;

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is PhysicalSurfaceRect &&
            other.left == left &&
            other.top == top &&
            other.width == width &&
            other.height == height;
  }

  @override
  int get hashCode => Object.hash(left, top, width, height);
}

/// Current window presentation state emitted by [NativeVideoSurfaceHost].
@immutable
class WindowStateSnapshot {
  const WindowStateSnapshot({
    this.isFullscreen = false,
    this.isMaximized = false,
    this.isMinimized = false,
    this.isStageVisible = false,
    this.isPip = false,
    this.isInSizeMove = false,
  });

  final bool isFullscreen;
  final bool isMaximized;
  final bool isMinimized;
  final bool isStageVisible;
  final bool isPip;

  /// Whether the host is in an interactive move or resize loop.
  final bool isInSizeMove;

  WindowStateSnapshot copyWith({
    bool? isFullscreen,
    bool? isMaximized,
    bool? isMinimized,
    bool? isStageVisible,
    bool? isPip,
    bool? isInSizeMove,
  }) {
    return WindowStateSnapshot(
      isFullscreen: isFullscreen ?? this.isFullscreen,
      isMaximized: isMaximized ?? this.isMaximized,
      isMinimized: isMinimized ?? this.isMinimized,
      isStageVisible: isStageVisible ?? this.isStageVisible,
      isPip: isPip ?? this.isPip,
      isInSizeMove: isInSizeMove ?? this.isInSizeMove,
    );
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is WindowStateSnapshot &&
            other.isFullscreen == isFullscreen &&
            other.isMaximized == isMaximized &&
            other.isMinimized == isMinimized &&
            other.isStageVisible == isStageVisible &&
            other.isPip == isPip &&
            other.isInSizeMove == isInSizeMove;
  }

  @override
  int get hashCode => Object.hash(
        isFullscreen,
        isMaximized,
        isMinimized,
        isStageVisible,
        isPip,
        isInSizeMove,
      );
}

/// Abstraction over the native video surface host and frameless window chrome.
///
/// On Windows, implementations back [VideoSurfaceMode.nativeWindowHost] with an
/// independent `WS_POPUP` host HWND (`wid`) synchronized directly behind a
/// DWM-transparent Flutter overlay window.
abstract interface class NativeVideoSurfaceHost {
  VideoSurfaceMode get mode;

  WindowStateSnapshot get currentWindowState;

  Stream<WindowStateSnapshot> get windowStateStream;

  /// Acquires the platform native window handle (`wid`) or texture identifier.
  ///
  /// Returns `null` when running in headless or texture-unbound mode.
  Future<int?> acquireNativeHandle();

  /// Synchronizes the stage rectangle and host visibility.
  ///
  /// When [visible] is `false` (for example in the empty idle state before any
  /// media is opened), the backing host window MUST remain hidden while the UI
  /// draws an opaque mask to prevent desktop bleed-through.
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  });

  Future<bool> toggleFullscreen();

  /// Toggles a small always-on-top picture-in-picture window (desktop hosts).
  Future<bool> togglePictureInPicture();

  Future<void> beginWindowDrag();

  Future<void> minimizeWindow();

  Future<bool> toggleMaximizeWindow();

  Future<void> closeWindow();

  Future<void> dispose();
}

/// Optional desktop window placement capability.
abstract interface class NativeWindowGeometry {
  Future<WindowRectBounds?> getWindowBounds();
  Future<List<MonitorWorkArea>> getMonitorWorkAreas();
  Future<bool> setWindowBounds(WindowRectBounds bounds);
}

/// Safe defaults for hosts that have no desktop window placement capability.
extension NativeVideoSurfaceHostGeometry on NativeVideoSurfaceHost {
  NativeWindowGeometry? get _geometry {
    final host = this;
    return host is NativeWindowGeometry ? host as NativeWindowGeometry : null;
  }

  Future<WindowRectBounds?> getWindowBounds() =>
      _geometry?.getWindowBounds() ?? Future<WindowRectBounds?>.value();

  Future<List<MonitorWorkArea>> getMonitorWorkAreas() =>
      _geometry?.getMonitorWorkAreas() ??
      Future<List<MonitorWorkArea>>.value(const <MonitorWorkArea>[]);

  Future<bool> setWindowBounds(WindowRectBounds bounds) =>
      _geometry?.setWindowBounds(bounds) ?? Future<bool>.value(false);
}
