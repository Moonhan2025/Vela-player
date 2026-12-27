import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../quality/network_settings.dart';
import '../quality/windows_proxy_resolver.dart';
import 'danmu_api_models.dart';
import 'danmu_api_transport.dart';

/// Resolves the sidecar `server.js` entry for both packaged layouts: the
/// vendored `danmu_api/server.js` folder and a flat `server.js` next to the
/// launcher. The launcher root stays the working directory so `config/` and
/// sibling resources resolve exactly like `start_danmu_api.ps1`.
Future<({String serverEntry, String workingDirectory})?> resolveSidecarServerEntry(String sidecarDir) async {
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

typedef SidecarProcessStarter = Future<Process?> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool includeParentEnvironment,
});

typedef SidecarPortOccupied = Future<bool> Function(InternetAddress, int);

enum SidecarFailureKind { none, portConflict, launch, processExit, timeout, rateLimited }

class SidecarProcessLifecycle implements SidecarLifecycle {
  SidecarProcessLifecycle({
    required this._primary,
    this._otherServers = const [],
    required this.launcherPath,
    required this._transport,
    required this._clock,
    required Timer Function(Duration, void Function()) idleTimer,
    required this._startProcess,
    required this._probePort,
    this._portOccupied,
    this._startupTimeout = const Duration(seconds: 15),
    required this._resetBreaker,
    required this._clearBreakers,
    required this._closeClient,
    DanmakuOutboundProxyConfig initialOutboundProxy = DanmakuOutboundProxyConfig.defaults,
    Future<DanmuResolvedOutboundProxy> Function()? resolveSystemProxy,
    SidecarProcessStarter? processStarter,
    Future<void> Function(String adminToken)? onManagedStarted,
    Map<String, String>? parentEnvironmentOverride,
    IOSink Function(String logPath)? logSinkFactory,
    String? sidecarLogPathOverride,
  }) : _createIdleTimer = idleTimer,
       _outboundProxy = initialOutboundProxy,
       _resolveSystemProxyOverride = resolveSystemProxy,
       _customProcessStarter = processStarter,
       _managedStartedCallback = onManagedStarted,
       _parentEnvOverride = parentEnvironmentOverride,
       _customLogSinkFactory = logSinkFactory,
       _sidecarLogPath = sidecarLogPathOverride ?? '';

  String _primary;
  final Iterable<DanmuServer> _otherServers;
  final String launcherPath;
  final DanmuApiTransport _transport;
  final void Function(String) _resetBreaker;
  final void Function() _clearBreakers;
  final void Function() _closeClient;
  final DateTime Function() _clock;
  final Timer Function(Duration, void Function()) _createIdleTimer;
  final Future<Process?> Function()? _startProcess;
  final Future<bool> Function()? _probePort;
  final SidecarPortOccupied? _portOccupied;
  final Duration _startupTimeout;
  final Future<DanmuResolvedOutboundProxy> Function()? _resolveSystemProxyOverride;
  final SidecarProcessStarter? _customProcessStarter;
  final Future<void> Function(String adminToken)? _managedStartedCallback;
  final Map<String, String>? _parentEnvOverride;
  final IOSink Function(String logPath)? _customLogSinkFactory;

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
  final Random _secureRandom = Random.secure();
  final Set<String> _redactedSensitiveStrings = <String>{};
  final Set<String> _redactedSensitiveTokens = <String>{};
  SidecarLifecycleState _state = SidecarLifecycleState.idle;
  int? _spawnExitCode;
  int? _activePort;
  bool _primaryReconfigured = false;
  List<String> missingCapabilities = const [];
  String? _effectiveProxy;
  static const _proxyCapability = '弹幕出站代理';
  DateTime? _retryAt;
  int _failureCount = 0;
  SidecarFailureKind _failureKind = SidecarFailureKind.none;

  int? get activePort => _activePort;
  bool get usingFallbackPort => _spawnedProcess != null && _activePort != null && _activePort != _sidecarPort;
  bool get unhardenedSidecarDetected => missingCapabilities.isNotEmpty;
  bool get inFailureBackoff => _retryAt?.isAfter(_clock()) ?? false;
  SidecarFailureKind get lastFailureKind => _failureKind;

  static bool _isLoopbackHost(String h) => h == 'localhost' || InternetAddress.tryParse(h)?.isLoopback == true;

  // Keep configured URLs stable in bindings. Resolve wire address only on dispatch.
  String endpointFor(String url) {
    final port = _activePort;
    final p = Uri.tryParse(_primary);
    if (p == null || !_isLoopbackHost(p.host) || port == null || _spawnedProcess == null || url.toLowerCase() != _primary.toLowerCase()) return url;
    return _managedEndpoint(port);
  }

  String _managedEndpoint(int port) =>
      Uri(scheme: 'http', host: '127.0.0.1', port: port, path: Uri.parse(_primary).path).toString();

  void clearFailureBackoff() {
    _retryAt = null;
    _failureCount = 0;
    _failureKind = SidecarFailureKind.none;
    _lastError = '';
  }

  void _recordFailure(SidecarFailureKind kind, String reason) {
    _failureKind = kind;
    _lastError = reason;
    _retryAt = _clock().add(Duration(seconds: 15 << min(_failureCount, 2)));
    _failureCount++;
    _setState(SidecarLifecycleState.stopped);
    _appendLog('[vela] $reason');
  }

  String _lastError = '';
  String _sidecarLogPath;
  DanmakuOutboundProxyConfig _outboundProxy;
  String? _adminToken;
  String? _lastProxyWarningCode;
  String? _lastProxyNotice;

  static const Set<String> _inheritedProxyEnvKeys = <String>{
    'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'NO_PROXY', 'PROXY_URL',
    'VELA_OUTBOUND_PROXY_URL', 'VELA_ADMIN_TOKEN', 'DANMU_API_ENABLE_PROXY',
    'VELA_BANGUMI_BASE_URL',
  };

  int get generation => _generation;
  bool get isDisposed => _disposed;
  bool get isManagedRunning => !_disposed && _state == SidecarLifecycleState.running && _spawnedProcess != null;
  bool get isRunningOrExternal =>
      !_disposed && (_state == SidecarLifecycleState.running || _state == SidecarLifecycleState.external);
  String? get adminToken =>
      (!_disposed &&
          _adminToken != null &&
          (_state == SidecarLifecycleState.running || _state == SidecarLifecycleState.starting))
      ? _adminToken
      : null;
  DanmakuOutboundProxyConfig get outboundProxy => _outboundProxy;
  String? get lastProxyWarningCode => _lastProxyWarningCode;
  String? get lastProxyNotice => _lastProxyNotice;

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
    if (state != SidecarLifecycleState.running || _activeRequests > 0 || lastActivity == null) {
      return;
    }
    final window = _lowMemoryMode ? const Duration(minutes: 1) : const Duration(minutes: 5);
    final remaining = window - _clock().difference(lastActivity);
    _idleTimer = _createIdleTimer(remaining.isNegative ? Duration.zero : remaining, () {
      if (_clock().difference(lastActivity) < window) {
        _scheduleIdleStop();
      } else {
        unawaited(stop());
      }
    });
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
    if (inFailureBackoff) return Future<bool>.value(false);
    final wasExternal = state == SidecarLifecycleState.external;
    _setState(SidecarLifecycleState.starting);
    return _ensureFuture = _ensureSidecarAvailableImpl(_generation, wasExternal);
  }

  bool isCurrent(int generation) => !_disposed && _generation == generation;

  Future<bool> _ensureSidecarAvailableImpl(int generation, bool wasExternal) async {
    try {
      _lastError = '';
      _failureKind = SidecarFailureKind.none;
      _activePort = null;
      final primary = Uri.parse(_primary);
      final local = _isLoopbackHost(primary.host);
      // Legacy managed-sidecar tests inject fake starters with synthetic hosts.
      final injectedManaged = !_primaryReconfigured &&
          (_startProcess != null || (_customProcessStarter != null && _probePort != null));
      final remoteOnly = (!local && !injectedManaged) || (launcherPath.isEmpty && _startProcess == null);
      // A refused connection on Windows can consume the entire HTTP timeout.
      // Only skip probing a known-free local port before a real managed launch.
      final checkLocalPort = Platform.isWindows && primary.host == '127.0.0.1' &&
          launcherPath.isNotEmpty && _startProcess == null && _customProcessStarter == null &&
          _portOccupied == null && _probePort == null && primary.port > 0 && primary.port != 5321;
      final knownFree = checkLocalPort && !await _isOccupied(primary.port);
      if (!isCurrent(generation)) return false;
      String? healthyEndpoint;
      var limited = false;
      if (!knownFree && await _transport.probeHealth(_primary,
          requireApi: !remoteOnly, onRateLimited: () => limited = true)) {
        healthyEndpoint = _primary;
      } else if (isCurrent(generation) && remoteOnly && _otherServers.isNotEmpty) {
        // A remote-only installation has no child to start. One unreachable
        // provider must not suppress the other configured search providers.
        final replies = await Future.wait(
          _otherServers.map((server) async {
            final uri = Uri.parse(server.url);
            if (uri.host == 'localhost' || InternetAddress.tryParse(uri.host)?.isLoopback == true) {
              return null;
            }
            return await _transport.probeHealth(server.url,
                requireApi: false, onRateLimited: () => limited = true) ? server.url : null;
          }),
        );
        healthyEndpoint = replies.nonNulls.firstOrNull;
      }
      if (!isCurrent(generation)) return false;
      if (healthyEndpoint != null) {
        clearFailureBackoff();
        _activePort = Uri.parse(healthyEndpoint).port;
        // Re-probing a live external process must not erase its cooldown.
        if (!wasExternal) _resetBreaker(healthyEndpoint);
        missingCapabilities = const []; // External ownership cannot be inferred from launcher files.
        _setState(SidecarLifecycleState.external);
        return true;
      }
      if (limited) {
        _recordFailure(SidecarFailureKind.rateLimited, '弹幕服务请求过于频繁，请稍后重试');
        return false;
      }
      if (remoteOnly) {
        _recordFailure(SidecarFailureKind.timeout, '弹幕服务未通过健康检查');
        return false;
      }

      // A port can be claimed after bind/close but before Node listens.
      // Never revisit a failed candidate or run an unbounded spawn loop.
      final excluded = <int>{5321};
      final preferred = _sidecarPort;
      final busy =
          preferred <= 0 ||
          preferred > 65535 ||
          excluded.contains(preferred) ||
          (!knownFree && await _isOccupied(preferred));
      if (!isCurrent(generation)) return false;
      excluded.add(preferred);
      for (var attempt = 0; attempt < 3; attempt++) {
        final port = attempt == 0 && !busy ? preferred : await _findFallback(generation, excluded);
        if (!isCurrent(generation)) return false;
        if (port == null) break;
        excluded.add(port);
        final launchToken = _generateAdminToken();
        _adminToken = launchToken;
        _registerSecret(launchToken, caseSensitive: true);
        final result = await _launchAndWait(generation, port);
        if (!isCurrent(generation)) return false;
        if (result == SidecarFailureKind.none && _spawnedProcess != null) {
          _activePort = port;
          _resetBreaker(endpointFor(_primary));
          try {
            await _managedStartedCallback?.call(launchToken);
          } catch (_) {
            // Best-effort source preferences are independent of readiness.
          }
          if (!isCurrent(generation)) return false;
          if (_spawnedProcess != null) {
            clearFailureBackoff();
            _setState(SidecarLifecycleState.running);
            _recordActivity();
            return true;
          }
        }
        await _stopOwnedProcess();
        if (!isCurrent(generation)) return false;
        if (result == SidecarFailureKind.portConflict) continue;
        if (result == SidecarFailureKind.launch) {
          _recordFailure(result, _lastError.isEmpty ? '无法启动弹幕服务进程' : _lastError);
        } else if (result == SidecarFailureKind.timeout) {
          _recordFailure(result, '启动超时，弹幕服务未通过健康检查');
        } else {
          _recordFailure(SidecarFailureKind.processExit, '弹幕服务进程异常退出（退出码 $_spawnExitCode）');
        }
        return false;
      }
      _recordFailure(SidecarFailureKind.portConflict, '端口冲突，未能在可用回环端口启动服务');
      return false;
    } on Exception {
      await _stopOwnedProcess();
      if (isCurrent(generation)) {
        _recordFailure(SidecarFailureKind.launch, '无法启动弹幕服务，请检查侧车配置');
      }
      return false;
    } finally {
      _ensureFuture = null;
    }
  }

  Future<SidecarFailureKind> _launchAndWait(int generation, int port) async {
    _spawnExitCode = null;
    final start = _startProcess;
    final Process? process;
    try {
      process = await (start == null ? _spawnSidecar(generation, port) : start());
    } on ProcessException catch (e) {
      if (_addressInUse(e)) return SidecarFailureKind.portConflict;
      rethrow;
    }
    if (process == null) return SidecarFailureKind.launch;
    _spawnedProcess = process;
    var conflict = false;
    final drained = _attachProcess(process, mirrorLogs: start == null, onConflict: () => conflict = true);
    if (!isCurrent(generation)) {
      await _stopOwnedProcess();
      return SidecarFailureKind.launch;
    }
    final startup = Stopwatch()..start();
    while (startup.elapsed < _startupTimeout &&
        isCurrent(generation) &&
        !conflict &&
        identical(_spawnedProcess, process)) {
      final probe = _probePort;
      final remaining = _startupTimeout - startup.elapsed;
      if (remaining <= Duration.zero) break;
      final ready = await (probe != null ? probe() : _probeManaged(port)).timeout(remaining, onTimeout: () => false);
      if (conflict || !identical(_spawnedProcess, process)) break;
      if (ready) return SidecarFailureKind.none;
      final pause = _startupTimeout - startup.elapsed;
      if (pause > Duration.zero && isCurrent(generation)) {
        await Future<void>.delayed(Duration(milliseconds: min(200, pause.inMilliseconds)));
      }
    }
    if (_spawnExitCode != null && !conflict) {
      // Windows may publish exitCode before the final stderr chunk.
      await drained.timeout(const Duration(milliseconds: 250), onTimeout: () {});
    }
    if (conflict || _spawnExitCode == 10048) return SidecarFailureKind.portConflict;
    return _spawnExitCode == null ? SidecarFailureKind.timeout : SidecarFailureKind.processExit;
  }

  static bool _addressInUse(ProcessException e) => e.message.contains('EADDRINUSE') || e.errorCode == 10048;

  // Windows Process.kill terminates Node without running its signal handlers.
  // EOF on the owned child's stdin invokes the server's normal cleanup path,
  // even if the player exits before its Dart shutdown futures can finish.
  static const _nodeBootstrap = '''
const { pathToFileURL } = require('node:url');
// Legacy builds may load dotenv with override:true or unconditionally
// listen on 5321. Refuse that listener even if the script ignores our env.
const { Server } = require('node:net');
const listen = Server.prototype.listen;
Server.prototype.listen = function (options, ...args) {
  const port = typeof options === 'object' ? options?.port : options;
  if (Number(port) === 5321) {
    // Satisfy legacy startup without a socket. Ordinary close() on this
    // unbound server still emits close, including on parent stdin EOF.
    const callback = args.at(-1);
    if (typeof callback === 'function') this.once('listening', callback);
    process.nextTick(() => this.emit('listening'));
    return this;
  }
  return listen.call(this, options, ...args);
};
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

  Future<Process?> _spawnSidecar(int generation, int port) async {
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
    // Check the exact tree Node will load. The old proxy switch alone also
    // exists in builds without per-source deadlines or outbound proxy support.
    final root = p.dirname(server.serverEntry);
    Future<bool> supports(String path, String marker) async {
      try {
        final source = await File(p.join(root, path)).readAsString();
        return source.contains(marker) && !source.contains('proxyConfigRaw.length > 0 ||');
      } on FileSystemException {
        return false;
      } on FormatException {
        return false;
      }
    }
    final checks = await Future.wait([
      supports('server.js', 'process.env.DANMU_API_ENABLE_PROXY'),
      supports('apis/dandan-api.js', 'pipeline-deadline-v2'),
      supports('utils/http-util.js', 'process.env.VELA_OUTBOUND_PROXY_URL'),
      supports('utils/server-listen-util.js', "process.env.DANMU_API_HOST || '127.0.0.1'"),
      supports('worker.js', '/_vela/admin/sources'),
    ]);
    if (!isCurrent(generation)) return null;
    const capabilities = [
      '代理开关', '来源超时保护（新版）', _proxyCapability, '本地监听限制', '来源管理接口',
    ];
    missingCapabilities = List.unmodifiable([
      for (final i in [1, 0, 2, 3, 4]) if (!checks[i]) capabilities[i],
    ]);
    final envNode = (Platform.environment['VELA_NODE_BIN'] ?? '').trim();
    final candidates = <String>[p.join(sidecarDir, 'node.exe'), if (envNode.isNotEmpty) envNode, 'node.exe'];
    var failedToStart = false;
    final childEnv = await _buildChildEnvironment(port);
    if (!isCurrent(generation)) return null;
    for (final candidate in candidates) {
      if (p.isAbsolute(candidate) && !await File(candidate).exists()) {
        continue;
      }
      if (!isCurrent(generation)) return null;
      try {
        final starter = _customProcessStarter;
        const args = <String>['--input-type=commonjs', '--eval', _nodeBootstrap];
        final processArgs = <String>[...args, '--', server.serverEntry];
        if (starter != null) {
          final started = await starter(
            candidate,
            processArgs,
            workingDirectory: server.workingDirectory,
            environment: childEnv,
            includeParentEnvironment: true,
          );
          if (started != null) return started;
          continue;
        }
        return await Process.start(
          candidate,
          processArgs,
          workingDirectory: server.workingDirectory,
          environment: childEnv,
          includeParentEnvironment: true,
          runInShell: false,
        );
      } on ProcessException catch (e) {
        if (_addressInUse(e)) rethrow;
        failedToStart = true;
      }
    }
    _lastError = failedToStart ? 'Node 启动失败' : '未找到 Node 运行时（可设置 VELA_NODE_BIN 或随包放置 node.exe）';
    _appendLog('[vela] $_lastError');
    return null;
  }

  Future<void> _attachProcess(Process process, {required bool mirrorLogs, required void Function() onConflict}) {
    if (mirrorLogs) {
      if (_sidecarLogPath.isEmpty) {
        _sidecarLogPath = p.join(Directory.systemTemp.path, 'vela_danmu_api.log');
      }
      try {
        final factory = _customLogSinkFactory;
        _logSink ??= factory != null
            ? factory(_sidecarLogPath)
            : File(_sidecarLogPath).openWrite(mode: FileMode.append);
        unawaited(_logSink!.done.then<void>((_) {}, onError: (Object _) {}));
        _appendLog('[vela] sidecar started at ${_clock().toIso8601String()}');
      } catch (_) {
        _logSink = null;
      }
    }
    Future<void> mirror(Stream<List<int>> stream, String name) async {
      try {
        await for (final line
            in stream.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter())) {
          if (line.contains('EADDRINUSE')) onConflict();
          _appendLog('[$name] $line');
        }
      } on IOException {
        // A closing pipe must not disrupt cleanup.
      }
    }

    final streams = [mirror(process.stdout, 'out'), mirror(process.stderr, 'err')];
    unawaited(
      process.exitCode.then((code) {
        if (identical(_spawnedProcess, process)) {
          _spawnedProcess = null;
          _adminToken = null;
          _activePort = null;
          _spawnExitCode = code;
          if (state == SidecarLifecycleState.running) {
            _generation++;
            _clearBreakers();
            _idleTimer?.cancel();
            _recordFailure(SidecarFailureKind.processExit, '弹幕服务进程异常退出（退出码 $code）');
          }
        }
        _appendLog('[vela] sidecar exited code=$code');
      }),
    );
    return Future.wait(streams).then<void>((_) {});
  }

  void _appendLog(String line) {
    final sink = _logSink;
    if (sink == null) return;
    try {
      sink.writeln(redactSensitiveText(line));
      unawaited(sink.flush().then<void>((_) {}, onError: (Object _) {}));
    } catch (_) {
      // Log mirroring is best-effort.
    }
  }

  Future<bool> _probeManaged(int port) async {
    // Avoid leaving a long HTTP request pending before Node starts listening.
    // TCP alone must never mark an unrelated listener as a healthy sidecar.
    if (Platform.isWindows && _startProcess == null && _customProcessStarter == null) {
      try {
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
          timeout: const Duration(milliseconds: 100),
        );
        socket.destroy();
      } on SocketException {
        return false;
      }
    }
    return _transport.probeHealth(_managedEndpoint(port));
  }

  Future<bool> _isOccupied(int port) async {
    final check = _portOccupied;
    // Older injected launchers model a single listener via probePort.
    if (check == null && _probePort != null) return _probePort();
    final probe = check ?? _bindOccupied;
    final busy = await Future.wait([
      probe(InternetAddress.loopbackIPv4, port),
      probe(InternetAddress.loopbackIPv6, port),
    ]);
    return busy.any((value) => value);
  }

  static Future<bool> _bindOccupied(InternetAddress host, int port) async {
    try {
      final socket = await ServerSocket.bind(host, port, v6Only: host.type == InternetAddressType.IPv6);
      await socket.close();
      return false;
    } on SocketException catch (e) {
      // An unavailable IPv6 stack cannot own a listener. Fail closed on
      // permission errors, reserved ranges and other bind failures.
      return host.type != InternetAddressType.IPv6 ||
          !const {97, 99, 47, 49, 10047, 10049}.contains(e.osError?.errorCode);
    }
  }

  Future<int?> _findFallback(int generation, Set<int> excluded) async {
    for (var port = 9322; port <= 9340 && isCurrent(generation); port++) {
      if (!excluded.contains(port) && !await _isOccupied(port)) return port;
    }
    for (var i = 0; i < 4 && isCurrent(generation); i++) {
      try {
        final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final port = socket.port;
        await socket.close();
        if (!excluded.contains(port) && !await _isOccupied(port)) return port;
      } on SocketException {
        return null;
      }
    }
    return null;
  }

  int get _sidecarPort {
    final uri = Uri.tryParse(_primary);
    return uri?.port ?? 9321;
  }

  String _generateAdminToken() {
    final bytes = List<int>.generate(32, (_) => _secureRandom.nextInt(256));
    final buffer = StringBuffer();
    for (final b in bytes) {
      buffer.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  /// Registers a proxy URL, credential, admin token, or direct URL so all
  /// log lines are scrubbed of plaintext, URL-encoded, Base64, and JSON-escaped forms.
  void registerRedactedDirectUrl(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return;
    _registerSecret(trimmed, caseSensitive: false);
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.host.isNotEmpty) {
      final pathAndQuery = '${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}';
      if (pathAndQuery.isNotEmpty && pathAndQuery != '/') {
        _registerSecret('${uri.host}$pathAndQuery', caseSensitive: false);
      }
    }
  }

  void _registerSecret(String raw, {required bool caseSensitive}) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return;
    final targetSet = caseSensitive ? _redactedSensitiveTokens : _redactedSensitiveStrings;
    targetSet.add(trimmed);
    targetSet.add(Uri.encodeComponent(trimmed));
    targetSet.add(Uri.encodeQueryComponent(trimmed));
    final slashEscaped = trimmed.replaceAll('/', r'\/');
    if (slashEscaped != trimmed) {
      targetSet.add(slashEscaped);
      targetSet.add(Uri.encodeComponent(slashEscaped));
    }
    final jsonEncoded = jsonEncode(trimmed);
    if (jsonEncoded.length >= 2) {
      final inner = jsonEncoded.substring(1, jsonEncoded.length - 1);
      if (inner.isNotEmpty) {
        targetSet.add(inner);
      }
    }
  }

  void _registerProxySecrets(String rawProxy) {
    final trimmed = rawProxy.trim();
    if (trimmed.isEmpty) return;
    _registerSecret(trimmed, caseSensitive: false);
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return;
    if (uri.userInfo.isNotEmpty) {
      _registerSecret(uri.userInfo, caseSensitive: true);
      final colon = uri.userInfo.indexOf(':');
      final user = colon >= 0 ? uri.userInfo.substring(0, colon) : uri.userInfo;
      final pass = colon >= 0 ? uri.userInfo.substring(colon + 1) : '';
      final decodedUser = _safeDecodeComponent(user);
      final decodedPass = _safeDecodeComponent(pass);
      if (user.isNotEmpty) _registerSecret(user, caseSensitive: true);
      if (decodedUser.isNotEmpty) {
        _registerSecret(decodedUser, caseSensitive: true);
      }
      if (pass.isNotEmpty) _registerSecret(pass, caseSensitive: true);
      if (decodedPass.isNotEmpty) {
        _registerSecret(decodedPass, caseSensitive: true);
      }
      final authPair = '$decodedUser:$decodedPass';
      _registerSecret(authPair, caseSensitive: true);
      final bytes = utf8.encode(authPair);
      _redactedSensitiveTokens.add(base64Encode(bytes));
      _redactedSensitiveTokens.add(base64Url.encode(bytes));
    }
    if (uri.host.isNotEmpty) {
      final portPart = uri.hasPort ? ':${uri.port}' : '';
      final hostLower = uri.host.toLowerCase();
      final isLoopback = hostLower == '127.0.0.1' || hostLower == 'localhost' || hostLower == '::1';
      if (!isLoopback) {
        _registerSecret('${uri.host}$portPart', caseSensitive: false);
        _registerSecret(uri.host, caseSensitive: false);
      } else if (portPart.isNotEmpty) {
        _registerSecret('${uri.host}$portPart', caseSensitive: false);
      }
    }
  }

  static String _safeDecodeComponent(String raw) {
    try {
      return Uri.decodeComponent(raw);
    } catch (_) {
      return raw;
    }
  }

  /// Scrubs credentials, proxy addresses, admin tokens, and raw direct URLs.
  String redactSensitiveText(String input) {
    if (input.isEmpty) return input;
    var out = input;

    final admin = _adminToken;
    if (admin != null && admin.isNotEmpty) {
      out = out.replaceAll(admin, '<redacted>');
    }

    if (_redactedSensitiveTokens.isNotEmpty) {
      final sorted = _redactedSensitiveTokens.toList(growable: false)..sort((a, b) => b.length.compareTo(a.length));
      for (final secret in sorted) {
        if (secret.isEmpty) continue;
        out = out.replaceAll(secret, '<redacted>');
      }
    }

    if (_redactedSensitiveStrings.isNotEmpty) {
      final sorted = _redactedSensitiveStrings.toList(growable: false)..sort((a, b) => b.length.compareTo(a.length));
      for (final secret in sorted) {
        if (secret.isEmpty) continue;
        out = out.replaceAll(RegExp(RegExp.escape(secret), caseSensitive: false), '<redacted>');
      }
    }

    out = out.replaceAll(RegExp(r'\bBasic\s+[A-Za-z0-9+/=_-]{6,}', caseSensitive: false), 'Basic <redacted>');
    out = out.replaceAllMapped(
      RegExp(
        r'\b((?:https?|socks5h?|socks4):(?:\\?\/){2})[^/\s"'
        "'"
        r'<>@\\]+:[^@\s"'
        "'"
        r'<>\\]+@([^\s"'
        "'"
        r'<>]+)',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}<redacted>@<redacted-proxy>',
    );
    out = out.replaceAll(
      RegExp(
        r'(?<=\burl=)[^&\s"'
        "'"
        r'<>]+',
        caseSensitive: false,
      ),
      '[redacted-url]',
    );
    out = out.replaceAll(RegExp(r'\bVELA_ADMIN_TOKEN=[^\s,;]+', caseSensitive: false), 'VELA_ADMIN_TOKEN=<redacted>');
    out = out.replaceAll(
      RegExp(r'\bVELA_OUTBOUND_PROXY_URL=[^\s,;]+', caseSensitive: false),
      'VELA_OUTBOUND_PROXY_URL=<redacted>',
    );
    return out;
  }

  /// Resolves the active [DanmakuOutboundProxyConfig] into a validated child env value
  /// without ever throwing raw credentials or proxy URLs.
  Future<DanmuResolvedOutboundProxy> resolveEffectiveOutboundProxy([DanmakuOutboundProxyConfig? configOverride]) async {
    final config = configOverride ?? _outboundProxy;
    switch (config.mode) {
      case DanmakuOutboundProxyMode.off:
        return const DanmuResolvedOutboundProxy();
      case DanmakuOutboundProxyMode.custom:
        _registerProxySecrets(config.customProxyUrl ?? '');
        final validation = config.validate();
        final uri = validation.normalizedUrl != null
            ? Uri.tryParse(validation.normalizedUrl!)
            : Uri.tryParse((config.customProxyUrl ?? '').trim());
        if (!validation.isValid || uri == null || uri.userInfo.isNotEmpty) {
          final isAuth =
              uri?.userInfo.isNotEmpty == true ||
              validation.errorCode == 'proxy_credentials_forbidden' ||
              validation.errorCode == 'embedded_credentials_forbidden';
          return DanmuResolvedOutboundProxy(
            warningCode: isAuth ? 'proxy_credentials_forbidden' : (validation.errorCode ?? 'invalid_proxy'),
            notice: isAuth ? '自定义代理不允许内嵌用户名或密码，已拒绝应用。' : (validation.errorMessage ?? '自定义代理地址无效，已拒绝应用。'),
          );
        }
        return DanmuResolvedOutboundProxy(proxyUrl: validation.normalizedUrl!);
      case DanmakuOutboundProxyMode.system:
        final override = _resolveSystemProxyOverride;
        final resolved = override != null ? await override() : await _defaultResolveSystemProxy();
        if (resolved.hasProxy) {
          _registerProxySecrets(resolved.proxyUrl!);
          final parsed = Uri.tryParse(resolved.proxyUrl!);
          if (parsed == null || parsed.userInfo.isNotEmpty) {
            return const DanmuResolvedOutboundProxy(
              warningCode: 'proxy_auth_unsupported',
              notice: '系统代理包含认证凭据（当前不支持代理认证），已安全回退为直连。',
            );
          }
        }
        return resolved;
    }
  }

  Future<DanmuResolvedOutboundProxy> _defaultResolveSystemProxy() async {
    final globalSettings = VelaNetworkSettingsStore.instance.value;
    if (globalSettings.proxyMode == VelaProxyMode.direct) {
      return const DanmuResolvedOutboundProxy();
    }
    final resolver = WindowsProxyResolver(environment: _parentEnvOverride);
    final resolved = await resolver.resolveFromSettings(globalSettings);
    if (resolved.hasError) {
      return DanmuResolvedOutboundProxy(
        warningCode: 'invalid_system_proxy',
        notice: resolved.validationError ?? '全局代理配置格式无效，已安全回退为直连。',
      );
    }
    final uri = resolved.proxyUri;
    if (resolved.isDirect || uri == null) {
      return const DanmuResolvedOutboundProxy();
    }
    _registerProxySecrets(uri.toString());
    if (uri.userInfo.isNotEmpty) {
      return const DanmuResolvedOutboundProxy(
        warningCode: 'proxy_auth_unsupported',
        notice: '系统代理包含认证凭据（当前不支持代理认证），已安全回退为直连。',
      );
    }
    return DanmuResolvedOutboundProxy(proxyUrl: uri.toString());
  }

  /// Parses `reg query HKCU\...\Internet Settings` stdout, detecting PAC scripts,
  /// Windows manual HTTP/HTTPS/SOCKS proxy strings, and unsupported credentials.
  DanmuResolvedOutboundProxy parseWindowsRegistrySystemProxyOutput(String stdoutText) {
    final autoConfigMatch = RegExp(
      r'^\s*AutoConfigURL\s+REG_[A-Z_]+\s*(.*)$',
      caseSensitive: false,
      multiLine: true,
    ).firstMatch(stdoutText);
    final autoConfigUrl = autoConfigMatch?.group(1)?.trim() ?? '';
    final settings = WindowsProxyResolver.parseRegQueryOutput(stdoutText);
    if (settings == null || !settings.proxyEnable || settings.proxyServer.trim().isEmpty) {
      if (autoConfigUrl.isNotEmpty) {
        _registerProxySecrets(autoConfigUrl);
        return const DanmuResolvedOutboundProxy(
          warningCode: 'pac_unsupported',
          notice: '暂不支持系统 PAC 自动配置代理脚本，已安全回退为直连。',
        );
      }
      return const DanmuResolvedOutboundProxy();
    }

    _registerProxySecrets(settings.proxyServer);
    var parsed = WindowsProxyResolver.parseWindowsProxyServer(settings.proxyServer);
    parsed ??= _parseWindowsSocksProxyServer(settings.proxyServer);
    if (parsed == null) {
      return const DanmuResolvedOutboundProxy(warningCode: 'invalid_system_proxy', notice: '系统代理配置格式无效，已安全回退为直连。');
    }
    if (parsed.userInfo.isNotEmpty) {
      return const DanmuResolvedOutboundProxy(
        warningCode: 'proxy_auth_unsupported',
        notice: '系统代理包含认证凭据（当前不支持代理认证），已安全回退为直连。',
      );
    }
    return DanmuResolvedOutboundProxy(proxyUrl: parsed.toString());
  }

  static Uri? _parseWindowsSocksProxyServer(String rawServer) {
    final trimmed = rawServer.trim();
    if (trimmed.isEmpty) return null;
    if (!trimmed.contains('=')) {
      return _normalizeFlexibleProxyUrl(trimmed);
    }
    for (final segment in trimmed.split(';')) {
      final eq = segment.indexOf('=');
      if (eq <= 0) continue;
      final key = segment.substring(0, eq).trim().toLowerCase();
      final value = segment.substring(eq + 1).trim();
      if ((key == 'socks' || key == 'socks5' || key == 'socks5h') &&
          value.isNotEmpty) {
        final candidate =
            value.contains('://') ? value : 'socks5h://$value';
        final parsed = _normalizeFlexibleProxyUrl(candidate);
        if (parsed != null) return parsed;
      }
    }
    return null;
  }

  static Uri? _normalizeFlexibleProxyUrl(String raw) {
    var candidate = raw.trim();
    if (candidate.isEmpty) return null;
    if (!candidate.contains('://')) {
      candidate = 'http://$candidate';
    }
    final parsed = Uri.tryParse(candidate);
    if (parsed == null || parsed.host.trim().isEmpty) return null;
    final scheme = parsed.scheme.toLowerCase();
    if (scheme != 'http' &&
        scheme != 'https' &&
        scheme != 'socks5' &&
        scheme != 'socks5h') {
      return null;
    }
    if (parsed.port <= 0 || parsed.port > 65535) return null;
    return parsed.replace(scheme: scheme, host: parsed.host.toLowerCase());
  }

  /// Share the same override check for child startup and candidate ranking.
  /// An unreadable configuration is never permission to override it.
  Future<bool> hasConfiguredSourceOrder() => _hasConfigured('SOURCE_ORDER');
  Future<bool> _hasConfigured(String key) async {
    final parent = _parentEnvOverride ?? Platform.environment;
    if (parent.keys.any((name) => name.toUpperCase() == key)) return true;
    final root = p.dirname(launcherPath.trim());
    final assignment = RegExp(r'^\s*(?:export\s+)?' + key + r'\s*=', multiLine: true,
        caseSensitive: false);
    try {
      for (final path in [p.join(root, 'config', '.env'), p.join(root, '.env')]) {
        final type = await FileSystemEntity.type(path, followLinks: false);
        if (type == FileSystemEntityType.notFound) continue;
        if (type != FileSystemEntityType.file || assignment.hasMatch(await File(path).readAsString())) return true;
      }
      return false;
    } on FileSystemException {
      return true;
    } on FormatException {
      return true;
    }
  }

  Future<Map<String, String>> _buildChildEnvironment(int port) async {
    final env = <String, String>{};
    final parent = _parentEnvOverride ?? Platform.environment;
    for (final existingKey in parent.keys) {
      if (_inheritedProxyEnvKeys.contains(existingKey.toUpperCase())) env[existingKey] = '';
    }
    for (final key in const <String>['HTTP_PROXY', 'http_proxy', 'HTTPS_PROXY', 'https_proxy', 'ALL_PROXY', 'all_proxy', 'proxy_url']) {
      env[key] = '';
    }
    env['NO_PROXY'] = '127.0.0.1,localhost,::1';
    env['no_proxy'] = '127.0.0.1,localhost,::1';
    env['DANMU_API_ENABLE_PROXY'] = '0';
    env['PROXY_URL'] = '';
    env['DANMU_API_HOST'] = '127.0.0.1';
    env['DANMU_API_PORT'] = '$port';
    final customBangumi = VelaNetworkSettingsStore.instance.value.bangumiBaseUrl.trim();
    if (customBangumi.isNotEmpty) {
      final validBangumi = VelaNetworkSettings.validateBangumiBaseUrl(customBangumi);
      if (validBangumi.isValid && (validBangumi.normalizedUrl ?? '').isNotEmpty) env['VELA_BANGUMI_BASE_URL'] = validBangumi.normalizedUrl!;
    }
    // The bundled API caches the whole aggregate, including partial searches.
    // It has no per-result TTL switch. Use its shortest supported interval.
    env['SEARCH_CACHE_MINUTES'] = '1';
    const limit = 'RATE_LIMIT_MAX_REQUESTS';
    if (!await _hasConfigured(limit)) env[limit] = '12';
    if (!await hasConfiguredSourceOrder()) {
      env['SOURCE_ORDER'] = 'dandan,bilibili,bahamut,tencent,youku,iqiyi,imgo,'
          'animeko,renren,360,douban,hanjutv';
    }
    env['VELA_ADMIN_TOKEN'] = _adminToken ?? '';

    final resolved = await resolveEffectiveOutboundProxy();
    _lastProxyWarningCode = resolved.warningCode;
    _lastProxyNotice = resolved.notice;
    // Node's dotenv restore gives process variables precedence. Windows
    // treats mixed-case inherited keys as aliases of the canonical name.
    final url = resolved.proxyUrl?.trim() ?? '';
    for (final key in env.keys.where((k) => k.toUpperCase() == 'VELA_OUTBOUND_PROXY_URL')) {
      env[key] = url;
    }
    env['VELA_OUTBOUND_PROXY_URL'] = url;
    _effectiveProxy = url;
    if (missingCapabilities.contains(_proxyCapability) && url.isNotEmpty) {
      _lastProxyWarningCode = 'unsupported_outbound_proxy';
      _lastProxyNotice = '当前弹幕服务可能不支持弹幕代理，请更新内置服务';
    }
    return env;
  }

  /// Applies [next] outbound proxy config only when its effective fingerprint changes.
  ///
  /// - Never wakes an `idle` or `stopped` sidecar.
  /// - Never kills or restarts an `external` sidecar.
  /// - When a managed instance is `running`, increments lifecycle generation,
  ///   stops the old process, and restarts it cleanly with the new env.
  Future<DanmuProxyApplyResult> applyOutboundProxy(
    DanmakuOutboundProxyConfig next,
  ) async {
    if (_disposed) {
      return DanmuProxyApplyResult(
        applied: false,
        restarted: false,
        externalUntouched: false,
        warningCode: 'disposed',
        effectiveProxyRedacted: _outboundProxy.redactedDisplay(),
      );
    }

    if (next.mode == DanmakuOutboundProxyMode.custom) {
      _registerProxySecrets(next.customProxyUrl ?? '');
      final validation = next.validate();
      final uri = validation.normalizedUrl != null
          ? Uri.tryParse(validation.normalizedUrl!)
          : Uri.tryParse((next.customProxyUrl ?? '').trim());
      if (!validation.isValid || uri == null || uri.userInfo.isNotEmpty) {
        final isAuth = uri?.userInfo.isNotEmpty == true ||
            validation.errorCode == 'proxy_credentials_forbidden' ||
            validation.errorCode == 'embedded_credentials_forbidden';
        final code = isAuth
            ? 'proxy_credentials_forbidden'
            : (validation.errorCode ?? 'invalid_proxy');
        final notice = isAuth
            ? '自定义代理不允许内嵌用户名或密码，已拒绝应用。'
            : (validation.errorMessage ?? '自定义代理地址无效，已拒绝应用。');
        _lastProxyWarningCode = code;
        _lastProxyNotice = notice;
        return DanmuProxyApplyResult(
          applied: false,
          restarted: false,
          externalUntouched: _state == SidecarLifecycleState.external,
          warningCode: code,
          notice: notice,
          effectiveProxyRedacted: _outboundProxy.redactedDisplay(),
        );
      }
    }

    final resolved = await resolveEffectiveOutboundProxy(next);
    final effective = resolved.proxyUrl?.trim() ?? '';
    if (next.effectiveFingerprint == _outboundProxy.effectiveFingerprint &&
        (next.mode != DanmakuOutboundProxyMode.system ||
            effective == _effectiveProxy)) {
      return DanmuProxyApplyResult(
        applied: false,
        restarted: false,
        externalUntouched: _state == SidecarLifecycleState.external,
        warningCode: _lastProxyWarningCode,
        notice: _lastProxyNotice,
        effectiveProxyRedacted: _outboundProxy.redactedDisplay(),
      );
    }

    if (_disposed) {
      return DanmuProxyApplyResult(
        applied: false,
        restarted: false,
        externalUntouched: false,
        warningCode: 'disposed',
        effectiveProxyRedacted: _outboundProxy.redactedDisplay(),
      );
    }

    clearFailureBackoff();
    _effectiveProxy = effective;
    _outboundProxy = next;
    _lastProxyWarningCode = resolved.warningCode;
    _lastProxyNotice = resolved.notice;

    if (_state == SidecarLifecycleState.external) {
      return DanmuProxyApplyResult(
        applied: true,
        restarted: false,
        externalUntouched: true,
        warningCode: resolved.warningCode,
        notice: resolved.notice,
        effectiveProxyRedacted: next.redactedDisplay(),
      );
    }

    final shouldRestartManaged = isManagedRunning ||
        (_state == SidecarLifecycleState.starting && _adminToken != null);
    if (!shouldRestartManaged) {
      return DanmuProxyApplyResult(
        applied: true,
        restarted: false,
        externalUntouched: false,
        warningCode: resolved.warningCode,
        notice: resolved.notice,
        effectiveProxyRedacted: next.redactedDisplay(),
      );
    }

    final restarted = await restartManagedProcess();
    return DanmuProxyApplyResult(
      applied: true,
      restarted: restarted,
      externalUntouched: false,
      warningCode: _lastProxyWarningCode,
      notice: _lastProxyNotice,
      effectiveProxyRedacted: _outboundProxy.redactedDisplay(),
    );
  }

  /// Restarts the currently managed child process (never stops/restarts an external one).
  Future<bool> restartManagedProcess() async {
    if (_disposed || _state == SidecarLifecycleState.external) {
      return false;
    }
    if (!isManagedRunning && _state != SidecarLifecycleState.starting) {
      return false;
    }
    final stopping = stop();
    final generation = _generation;
    await stopping;
    if (!isCurrent(generation)) return false;
    return ensureSidecarAvailable();
  }

  Future<void> _stopOwnedProcess() async {
    _adminToken = null;
    _activePort = null;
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
    _adminToken = null;
    if (_disposed || _state != SidecarLifecycleState.external) _activePort = null;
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

  Future<void> reconfigurePrimary(String nextPrimary) async {
    final clean = nextPrimary.trim().replaceAll(RegExp(r'/+$'), '');
    if (clean.isEmpty || clean.toLowerCase() == _primary.toLowerCase()) return;
    _primary = clean;
    _primaryReconfigured = true;
    _activePort = null;
    clearFailureBackoff();
    await stop();
    if (!_disposed && _state == SidecarLifecycleState.external) _setState(SidecarLifecycleState.idle);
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
