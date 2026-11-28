import 'package:meta/meta.dart';

/// Rendering integration mode between the Flutter UI overlay and video output.
enum VideoSurfaceMode {
  /// Windows Plan B: independent native Win32 Vulkan `wid` window positioned
  /// directly behind a per-pixel transparent Flutter overlay window.
  nativeWindowHost,

  /// Platform texture sharing mode for non-Windows targets where texture
  /// presentation does not conflict with TensorRT CUDA.
  texture,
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
  });

  final bool isFullscreen;
  final bool isMaximized;
  final bool isMinimized;
  final bool isStageVisible;
  final bool isPip;

  WindowStateSnapshot copyWith({
    bool? isFullscreen,
    bool? isMaximized,
    bool? isMinimized,
    bool? isStageVisible,
    bool? isPip,
  }) {
    return WindowStateSnapshot(
      isFullscreen: isFullscreen ?? this.isFullscreen,
      isMaximized: isMaximized ?? this.isMaximized,
      isMinimized: isMinimized ?? this.isMinimized,
      isStageVisible: isStageVisible ?? this.isStageVisible,
      isPip: isPip ?? this.isPip,
    );
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is WindowStateSnapshot &&
            other.isFullscreen == isFullscreen &&
            other.isMaximized == isMaximized &&
            other.isMinimized == isMinimized &&
            other.isStageVisible == isStageVisible;
  }

  @override
  int get hashCode =>
      Object.hash(isFullscreen, isMaximized, isMinimized, isStageVisible);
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
