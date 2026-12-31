import 'package:vela_core/vela_core.dart';

/// Cooperative cancellation & pause token shared by the downloader and 7z
/// extractor so active sockets and child processes stop immediately.
class DownloadCancelToken {
  DownloadSourcePreferences? routePreferences;
  void Function(DownloadRouteNotice notice)? onRoute;

  bool _cancelled = false;
  bool _paused = false;
  final List<void Function()> _listeners = <void Function()>[];

  bool get isCancelled => _cancelled;
  bool get isPaused => _paused;
  bool get isInterrupted => _cancelled || _paused;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _notify();
  }

  void pause() {
    if (_cancelled || _paused) return;
    _paused = true;
    _notify();
  }

  void addListener(void Function() listener) {
    if (isInterrupted) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void _notify() {
    final snapshot = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final listener in snapshot) {
      try {
        listener();
      } catch (_) {
        // Listener errors must never block cancellation cleanup.
      }
    }
  }
}

/// Structured failure emitted by the managed download/extraction pipeline.
class EnhancementInstallerException implements Exception {
  const EnhancementInstallerException(
    this.errorCode,
    this.message, {
    this.isPause = false,
  });

  final EnhancementDownloadErrorCode errorCode;
  final String message;
  final bool isPause;

  @override
  String toString() => 'EnhancementInstallerException(${errorCode.name}): $message';
}
