import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import 'single_instance_ipc.dart';

typedef StartupBatchScheduler = Timer Function(Duration, void Function());

/// Coalesces concurrent Explorer launches before handing them to the controller.
class LocalStartupService implements SingleInstanceStartupService {
  LocalStartupService(this._openPaths, {this._scheduleBatch});

  static const launchBatchWindow = Duration(milliseconds: 250);
  static const multiInstanceMarker = 'vela_multi_instance.flag';

  final Future<void> Function(List<String>) _openPaths;
  final StartupBatchScheduler? _scheduleBatch;
  final _arguments = <String>[];
  Completer<void>? _batch;
  Timer? _timer;
  bool _accepting = false;
  bool _disposed = false;
  static Future<void> _markerWrites = Future<void>.value();

  @override
  Future<void> dispatch(SingleInstanceLaunchPayload payload) {
    if (_disposed || payload.arguments.isEmpty) return Future<void>.value();
    if (_scheduleBatch == null) return _openPaths(payload.arguments);
    _arguments.addAll(payload.arguments);
    final batch = _batch ??= Completer<void>();
    _scheduleIfReady();
    return batch.future;
  }

  /// The boot gate may accept forwarded launches before the shell is ready.
  /// Wait for the shell's initial arguments before starting the first window.
  void startAccepting() {
    _accepting = true;
    _scheduleIfReady();
  }

  void _scheduleIfReady() {
    final schedule = _scheduleBatch;
    if (schedule == null || !_accepting || _batch == null || _timer != null) {
      return;
    }
    _timer = schedule(launchBatchWindow, () {
      final batch = _batch!;
      final paths = List<String>.of(_arguments);
      _arguments.clear();
      _batch = null;
      _timer = null;
      batch.complete(Future<void>.sync(() => _openPaths(paths)));
    });
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _arguments.clear();
    _batch?.complete();
    _batch = null;
  }

  /// Mirrors the persisted setting for the pre-Flutter Windows entry point.
  /// Call after the setting is saved. Startup retries any failed mirror write.
  static Future<void> syncAllowMultiInstanceMarker(
    bool enabled, {
    Directory? directory,
  }) => _markerWrites = _markerWrites.then((_) async {
    final root = directory?.path ?? VelaDataDir.current().rootPath;
    final marker = File(p.join(root, multiInstanceMarker));
    try {
      if (enabled) {
        await publishStartupFile(marker, '');
      } else {
        await marker.delete();
      }
    } on FileSystemException {
      // Missing markers and unavailable data roots must allow startup.
    }
  });
}
