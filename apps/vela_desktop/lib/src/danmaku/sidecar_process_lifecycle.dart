import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'danmu_api_transport.dart';

/// Resolves the sidecar `server.js` entry for both packaged layouts: the
/// vendored `danmu_api/server.js` folder and a flat `server.js` next to the
/// launcher. The launcher root stays the working directory so `config/` and
/// sibling resources resolve exactly like `start_danmu_api.ps1`.
Future<({String serverEntry, String workingDirectory})?>
    resolveSidecarServerEntry(String sidecarDir) async {
  final nested = p.join(sidecarDir, 'danmu_api', 'server.js');
  if (await File(nested).exists()) {
    return (serverEntry: nested, workingDirectory: sidecarDir);
  }
  final flat = p.join(sidecarDir, 'server.js');
  if (await File(flat).exists()) {
    return (serverEntry: flat, workingDirectory: sidecarDir);
  }
  return null;
}

class SidecarProcessLifecycle implements SidecarLifecycle {
  SidecarProcessLifecycle({
    required this._primary,
    required this.launcherPath,
    required this._transport,
    required this._clock,
    required Timer Function(Duration, void Function()) idleTimer,
    required this._startProcess,
    required this._probePort,
    required this._resetBreaker,
    required this._clearBreakers,
    required this._closeClient,
  }) : _createIdleTimer = idleTimer;

  final String _primary;
  final String launcherPath;
  final DanmuApiTransport _transport;
  final void Function(String) _resetBreaker;
  final void Function() _clearBreakers;
  final void Function() _closeClient;
  final DateTime Function() _clock;
  final Timer Function(Duration, void Function()) _createIdleTimer;
  final Future<Process?> Function()? _startProcess;
  final Future<bool> Function()? _probePort;

  Process? _spawnedProcess;
  Future<bool>? _ensureFuture;
  Future<void>? _stopFuture;
  Future<void>? _disposeFuture;
  IOSink? _logSink;
  Timer? _idleTimer;
  DateTime? _lastActivity;
  int _activeRequests = 0;
  int _generation = 0;
  bool _lowMemoryMode = false;
  bool _disposed = false;
  final _stateChanges = StreamController<SidecarLifecycleState>.broadcast();
  SidecarLifecycleState _state = SidecarLifecycleState.idle;
  int? _spawnExitCode;
  String _lastError = '';
  String _sidecarLogPath = '';

  int get generation => _generation;

  void beginRequest() {
    _activeRequests++;
    _recordActivity();
  }

  void endRequest() {
    _activeRequests--;
    _recordActivity();
  }

  @override
  SidecarLifecycleState get state => _state;

  Stream<SidecarLifecycleState> get stateChanges => _stateChanges.stream;

  void _setState(SidecarLifecycleState value) {
    if (_state == value) return;
    _state = value;
    _stateChanges.add(value);
  }

  void setLowMemoryMode(bool enabled) {
    if (_lowMemoryMode == enabled || _disposed) return;
    _lowMemoryMode = enabled;
    _scheduleIdleStop();
  }

  void _recordActivity() {
    _lastActivity = _clock();
    _scheduleIdleStop();
  }

  void _scheduleIdleStop() {
    _idleTimer?.cancel();
    final lastActivity = _lastActivity;
    if (state != SidecarLifecycleState.running ||
        _activeRequests > 0 || lastActivity == null) {
      return;
    }
    final window = _lowMemoryMode
        ? const Duration(minutes: 1)
        : const Duration(minutes: 5);
    final remaining = window - _clock().difference(lastActivity);
    _idleTimer = _createIdleTimer(
      remaining.isNegative ? Duration.zero : remaining,
      () {
        if (_clock().difference(lastActivity) < window) {
          _scheduleIdleStop();
        } else {
          unawaited(stop());
        }
      },
    );
  }

  /// Human-readable reason the sidecar could not be started, empty if none.
  @override
  String get lastError => _lastError;

  /// Where the direct node stdout/stderr mirror is written.
  @override
  String get sidecarLogPath => _sidecarLogPath;

  /// Ensures the sidecar is listening, starting it directly from the bundled
  /// node runtime when needed.
  @override
  Future<bool> ensureSidecarAvailable() {
    if (_primary.isEmpty || _disposed) return Future<bool>.value(false);
    final stopping = _stopFuture;
    if (stopping != null) {
      final generation = _generation;
      return stopping.then((_) {
        if (!isCurrent(generation)) return false;
        return ensureSidecarAvailable();
      });
    }
    if (state == SidecarLifecycleState.running) {
      _recordActivity();
      return Future<bool>.value(true);
    }
    final inFlight = _ensureFuture;
    if (inFlight != null) return inFlight;
    _setState(SidecarLifecycleState.starting);
    return _ensureFuture = _ensureSidecarAvailableImpl(_generation);
  }

  bool isCurrent(int generation) => !_disposed && _generation == generation;

  Future<bool> _ensureSidecarAvailableImpl(int generation) async {
    try {
      _lastError = '';
      final reachable = await _transport.probeHealth(_primary) ||
          (isCurrent(generation) && await _probeTcp());
      if (!isCurrent(generation)) return false;
      if (reachable) {
        _resetBreaker(_primary);
        _setState(SidecarLifecycleState.external);
        return true;
      }
      final started = await _launchAndWait(generation);
      if (!isCurrent(generation)) return false;
      if (!started || _spawnedProcess == null) {
        await _stopOwnedProcess();
        if (isCurrent(generation)) _setState(SidecarLifecycleState.stopped);
        return false;
      }
      _resetBreaker(_primary);
      _setState(SidecarLifecycleState.running);
      _recordActivity();
      return true;
    } finally {
      _ensureFuture = null;
    }
  }

  Future<bool> _launchAndWait(int generation) async {
    _spawnExitCode = null;
    final start = _startProcess;
    final process = await (start == null ? _spawnSidecar(generation) : start());
    if (process == null) return false;
    _spawnedProcess = process;
    _attachProcess(process, mirrorLogs: start == null);
    if (!isCurrent(generation)) {
      await _stopOwnedProcess();
      return false;
    }
    final startup = Stopwatch()..start();
    while (startup.elapsed < const Duration(seconds: 15)) {
      if (!isCurrent(generation)) return false;
      if (!identical(_spawnedProcess, process)) break;
      if (await _probeTcp()) return true;
      if (!isCurrent(generation)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    final exitSuffix =
        _spawnExitCode == null ? '' : '（进程已退出，code=$_spawnExitCode）';
    _lastError = 'danmu_api 未能在启动窗口内监听$exitSuffix';
    _appendLog('[vela] $_lastError');
    return false;
  }

  // Windows Process.kill terminates Node without running its signal handlers.
  // EOF on the owned child's stdin invokes the server's normal cleanup path,
  // even if the player exits before its Dart shutdown futures can finish.
  static const _nodeBootstrap = '''
const { pathToFileURL } = require('node:url');
const ready = import(pathToFileURL(process.argv[1]).href);
process.stdin.once('end', async () => {
  setTimeout(() => process.exit(1), 2500).unref();
  await ready;
  if (!process.emit('SIGTERM')) process.exit(0);
});
process.stdin.resume();
ready.catch((error) => {
  console.error(error);
  process.exit(1);
});
''';

  Future<Process?> _spawnSidecar(int generation) async {
    final launcher = launcherPath.trim();
    if (launcher.isEmpty || !await File(launcher).exists()) {
      _lastError = '未找到侧车启动器';
      return null;
    }
    final sidecarDir = p.dirname(p.absolute(launcher));
    final server = await resolveSidecarServerEntry(sidecarDir);
    if (server == null) {
      // Detached launchers cannot return an owned Node handle. A detached
      // instance already listening is discovered by the probe above.
      _lastError = '未找到 danmu_api/server.js';
      return null;
    }
    final envNode = (Platform.environment['VELA_NODE_BIN'] ?? '').trim();
    final candidates = <String>[
      p.join(sidecarDir, 'node.exe'),
      if (envNode.isNotEmpty) envNode,
      'node.exe',
    ];
    var failedToStart = false;
    for (final candidate in candidates) {
      if (p.isAbsolute(candidate) && !await File(candidate).exists()) {
        continue;
      }
      if (!isCurrent(generation)) return null;
      try {
        return await Process.start(
          candidate,
          <String>[
            '--input-type=commonjs',
            '--eval',
            _nodeBootstrap,
            '--',
            server.serverEntry,
          ],
          workingDirectory: server.workingDirectory,
          runInShell: false,
        );
      } on ProcessException {
        failedToStart = true;
      }
    }
    _lastError = failedToStart
        ? 'Node 启动失败'
        : '未找到 Node 运行时（可设置 VELA_NODE_BIN 或随包放置 node.exe）';
    _appendLog('[vela] $_lastError');
    return null;
  }

  void _attachProcess(Process process, {required bool mirrorLogs}) {
    if (mirrorLogs) {
      _sidecarLogPath = p.join(Directory.systemTemp.path, 'vela_danmu_api.log');
      try {
        _logSink ??= File(_sidecarLogPath).openWrite(mode: FileMode.append);
        unawaited(_logSink!.done.then<void>((_) {}, onError: (Object _) {}));
        _appendLog('[vela] sidecar started at ${_clock().toIso8601String()}');
      } catch (_) {
        _logSink = null;
      }
    }
    process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) => _appendLog('[out] $line'));
    process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) => _appendLog('[err] $line'));
    unawaited(
      process.exitCode.then((code) {
        if (identical(_spawnedProcess, process)) {
          _spawnedProcess = null;
          _spawnExitCode = code;
          if (state == SidecarLifecycleState.running) {
            _idleTimer?.cancel();
            _setState(SidecarLifecycleState.stopped);
          }
        }
        _appendLog('[vela] sidecar exited code=$code');
      }),
    );
  }

  void _appendLog(String line) {
    final sink = _logSink;
    if (sink == null) return;
    try {
      sink.writeln(line);
      unawaited(sink.flush().then<void>((_) {}, onError: (Object _) {}));
    } catch (_) {
      // Log mirroring is best-effort.
    }
  }

  Future<bool> _probeTcp() async {
    final probe = _probePort;
    if (probe != null) return probe();
    try {
      final socket = await Socket.connect(
        _probeHost,
        _sidecarPort,
        timeout: const Duration(milliseconds: 600),
      );
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  String get _probeHost {
    final uri = Uri.tryParse(_primary);
    return (uri != null && uri.host.isNotEmpty) ? uri.host : '127.0.0.1';
  }

  int get _sidecarPort {
    final uri = Uri.tryParse(_primary);
    return uri?.port ?? 9321;
  }

  Future<void> _stopOwnedProcess() async {
    final process = _spawnedProcess;
    if (process == null) return;
    _spawnedProcess = null;
    unawaited(process.stdin.close().then<void>((_) {}, onError: (Object _) {}));
    try {
      await process.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode.timeout(
        const Duration(seconds: 2),
        onTimeout: () => -1,
      );
    }
  }

  /// Withdraw the current startup or reap this client's child. A listening
  /// endpoint discovered without an owned handle stays available to its owner.
  Future<void> stop() {
    _generation++;
    _clearBreakers();
    _idleTimer?.cancel();
    final stopping = _stopFuture;
    if (stopping != null) return stopping;
    final starting = _ensureFuture;
    if (starting == null && _spawnedProcess == null) {
      return Future<void>.value();
    }
    _setState(SidecarLifecycleState.stopped);
    return _stopFuture = Future.wait<void>([
      _stopOwnedProcess(),
      if (starting != null) starting.then<void>((_) {}),
    ]).then<void>((_) {}).whenComplete(() => _stopFuture = null);
  }

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _closeClient();
    final stopping = stop();
    _setState(SidecarLifecycleState.stopped);
    await stopping;
    final sink = _logSink;
    _logSink = null;
    try {
      await sink?.close();
    } catch (_) {
      // Log mirroring is best-effort.
    }
    unawaited(_stateChanges.close());
  }
}
