import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../quality/windows_proxy_resolver.dart';
import 'danmu_api_models.dart';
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

typedef SidecarProcessStarter = Future<Process?> Function(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool includeParentEnvironment,
});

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
    DanmakuOutboundProxyConfig initialOutboundProxy =
        DanmakuOutboundProxyConfig.defaults,
    Future<DanmuResolvedOutboundProxy> Function()? resolveSystemProxy,
    SidecarProcessStarter? processStarter,
    Future<void> Function(String adminToken)? onManagedStarted,
    Map<String, String>? parentEnvironmentOverride,
    IOSink Function(String logPath)? logSinkFactory,
    String? sidecarLogPathOverride,
  })  : _createIdleTimer = idleTimer,
        _outboundProxy = initialOutboundProxy,
        _resolveSystemProxyOverride = resolveSystemProxy,
        _customProcessStarter = processStarter,
        _managedStartedCallback = onManagedStarted,
        _parentEnvOverride = parentEnvironmentOverride,
        _customLogSinkFactory = logSinkFactory,
        _sidecarLogPath = sidecarLogPathOverride ?? '';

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
  final Future<DanmuResolvedOutboundProxy> Function()?
      _resolveSystemProxyOverride;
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
  String _lastError = '';
  String _sidecarLogPath;
  DanmakuOutboundProxyConfig _outboundProxy;
  String? _adminToken;
  String? _lastProxyWarningCode;
  String? _lastProxyNotice;

  static const Set<String> _inheritedProxyEnvKeys = <String>{
    'HTTP_PROXY',
    'HTTPS_PROXY',
    'ALL_PROXY',
    'NO_PROXY',
    'PROXY_URL',
    'VELA_OUTBOUND_PROXY_URL',
    'VELA_ADMIN_TOKEN',
    'DANMU_API_ENABLE_PROXY',
  };

  int get generation => _generation;
  bool get isDisposed => _disposed;
  bool get isManagedRunning =>
      !_disposed &&
      _state == SidecarLifecycleState.running &&
      _spawnedProcess != null;
  bool get isRunningOrExternal =>
      !_disposed &&
      (_state == SidecarLifecycleState.running ||
          _state == SidecarLifecycleState.external);
  String? get adminToken =>
      (!_disposed &&
              _adminToken != null &&
              (_state == SidecarLifecycleState.running ||
                  _state == SidecarLifecycleState.starting))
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
        _adminToken = null;
        _resetBreaker(_primary);
        _setState(SidecarLifecycleState.external);
        return true;
      }
      final launchToken = _generateAdminToken();
      _adminToken = launchToken;
      _registerSecret(launchToken, caseSensitive: true);
      final started = await _launchAndWait(generation);
      if (!isCurrent(generation)) return false;
      if (!started || _spawnedProcess == null) {
        _adminToken = null;
        await _stopOwnedProcess();
        if (isCurrent(generation)) _setState(SidecarLifecycleState.stopped);
        return false;
      }
      _resetBreaker(_primary);
      final onManagedStarted = _managedStartedCallback;
      if (onManagedStarted != null) {
        try {
          await onManagedStarted(launchToken);
        } catch (_) {
          // Best-effort post-launch sync; startup remains healthy.
        }
        if (!isCurrent(generation)) return false;
      }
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
    final childEnv = await _buildChildEnvironment();
    if (!isCurrent(generation)) return null;
    for (final candidate in candidates) {
      if (p.isAbsolute(candidate) && !await File(candidate).exists()) {
        continue;
      }
      if (!isCurrent(generation)) return null;
      try {
        final starter = _customProcessStarter;
        const args = <String>[
          '--input-type=commonjs',
          '--eval',
          _nodeBootstrap,
        ];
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
      if (_sidecarLogPath.isEmpty) {
        _sidecarLogPath =
            p.join(Directory.systemTemp.path, 'vela_danmu_api.log');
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
          _adminToken = null;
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
      sink.writeln(redactSensitiveText(line));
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
    final targetSet =
        caseSensitive ? _redactedSensitiveTokens : _redactedSensitiveStrings;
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
      final isLoopback = hostLower == '127.0.0.1' ||
          hostLower == 'localhost' ||
          hostLower == '::1';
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
      final sorted = _redactedSensitiveTokens.toList(growable: false)
        ..sort((a, b) => b.length.compareTo(a.length));
      for (final secret in sorted) {
        if (secret.isEmpty) continue;
        out = out.replaceAll(secret, '<redacted>');
      }
    }

    if (_redactedSensitiveStrings.isNotEmpty) {
      final sorted = _redactedSensitiveStrings.toList(growable: false)
        ..sort((a, b) => b.length.compareTo(a.length));
      for (final secret in sorted) {
        if (secret.isEmpty) continue;
        out = out.replaceAll(
          RegExp(RegExp.escape(secret), caseSensitive: false),
          '<redacted>',
        );
      }
    }

    out = out.replaceAll(
      RegExp(r'\bBasic\s+[A-Za-z0-9+/=_-]{6,}', caseSensitive: false),
      'Basic <redacted>',
    );
    out = out.replaceAllMapped(
      RegExp(
        r'\b((?:https?|socks5h?|socks4):(?:\\?\/){2})[^/\s"' "'" r'<>@\\]+:[^@\s"' "'" r'<>\\]+@([^\s"' "'" r'<>]+)',
        caseSensitive: false,
      ),
      (m) => '${m.group(1)}<redacted>@<redacted-proxy>',
    );
    out = out.replaceAll(
      RegExp(r'(?<=\burl=)[^&\s"' "'" r'<>]+', caseSensitive: false),
      '[redacted-url]',
    );
    out = out.replaceAll(
      RegExp(r'\bVELA_ADMIN_TOKEN=[^\s,;]+', caseSensitive: false),
      'VELA_ADMIN_TOKEN=<redacted>',
    );
    out = out.replaceAll(
      RegExp(r'\bVELA_OUTBOUND_PROXY_URL=[^\s,;]+', caseSensitive: false),
      'VELA_OUTBOUND_PROXY_URL=<redacted>',
    );
    return out;
  }

  /// Resolves the active [DanmakuOutboundProxyConfig] into a validated child env value
  /// without ever throwing raw credentials or proxy URLs.
  Future<DanmuResolvedOutboundProxy> resolveEffectiveOutboundProxy([
    DanmakuOutboundProxyConfig? configOverride,
  ]) async {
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
          final isAuth = uri?.userInfo.isNotEmpty == true ||
              validation.errorCode == 'proxy_credentials_forbidden' ||
              validation.errorCode == 'embedded_credentials_forbidden';
          return DanmuResolvedOutboundProxy(
            warningCode: isAuth
                ? 'proxy_credentials_forbidden'
                : (validation.errorCode ?? 'invalid_proxy'),
            notice: isAuth
                ? '自定义代理不允许内嵌用户名或密码，已拒绝应用。'
                : (validation.errorMessage ?? '自定义代理地址无效，已拒绝应用。'),
          );
        }
        return DanmuResolvedOutboundProxy(proxyUrl: validation.normalizedUrl!);
      case DanmakuOutboundProxyMode.system:
        final override = _resolveSystemProxyOverride;
        final resolved = override != null
            ? await override()
            : await _defaultResolveSystemProxy();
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
    final env = _parentEnvOverride ?? Platform.environment;
    for (final key in const <String>[
      'HTTPS_PROXY',
      'https_proxy',
      'HTTP_PROXY',
      'http_proxy',
      'ALL_PROXY',
      'all_proxy',
    ]) {
      final raw = _lookupCaseInsensitiveEnv(env, key);
      if (raw == null || raw.trim().isEmpty) continue;
      _registerProxySecrets(raw);
      final normalized = _normalizeFlexibleProxyUrl(raw);
      if (normalized == null) {
        return const DanmuResolvedOutboundProxy(
          warningCode: 'invalid_system_proxy',
          notice: '系统代理环境变量格式不受支持，已安全回退为直连。',
        );
      }
      if (normalized.userInfo.isNotEmpty) {
        return const DanmuResolvedOutboundProxy(
          warningCode: 'proxy_auth_unsupported',
          notice: '系统代理包含认证凭据（当前不支持代理认证），已安全回退为直连。',
        );
      }
      return DanmuResolvedOutboundProxy(proxyUrl: normalized.toString());
    }

    if (!Platform.isWindows) {
      return const DanmuResolvedOutboundProxy();
    }

    try {
      final result = await Process.run(
        'reg',
        const <String>[
          'query',
          WindowsProxyResolver.internetSettingsRegistryKey,
        ],
        runInShell: false,
      );
      if (result.exitCode != 0) {
        return const DanmuResolvedOutboundProxy();
      }
      final stdoutText = '${result.stdout}';
      return parseWindowsRegistrySystemProxyOutput(stdoutText);
    } catch (_) {
      return const DanmuResolvedOutboundProxy();
    }
  }

  /// Parses `reg query HKCU\...\Internet Settings` stdout, detecting PAC scripts,
  /// Windows manual HTTP/HTTPS/SOCKS proxy strings, and unsupported credentials.
  DanmuResolvedOutboundProxy parseWindowsRegistrySystemProxyOutput(
    String stdoutText,
  ) {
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
    var parsed = WindowsProxyResolver.parseWindowsProxyServer(
      settings.proxyServer,
    );
    parsed ??= _parseWindowsSocksProxyServer(settings.proxyServer);
    if (parsed == null) {
      return const DanmuResolvedOutboundProxy(
        warningCode: 'invalid_system_proxy',
        notice: '系统代理配置格式无效，已安全回退为直连。',
      );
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

  static String? _lookupCaseInsensitiveEnv(
    Map<String, String> env,
    String targetKey,
  ) {
    if (env.containsKey(targetKey)) return env[targetKey];
    final upper = targetKey.toUpperCase();
    for (final entry in env.entries) {
      if (entry.key.toUpperCase() == upper) {
        return entry.value;
      }
    }
    return null;
  }

  Future<Map<String, String>> _buildChildEnvironment() async {
    final env = <String, String>{};
    final parent = _parentEnvOverride ?? Platform.environment;
    for (final existingKey in parent.keys) {
      if (_inheritedProxyEnvKeys.contains(existingKey.toUpperCase())) {
        env[existingKey] = '';
      }
    }
    for (final key in const <String>[
      'HTTP_PROXY',
      'http_proxy',
      'HTTPS_PROXY',
      'https_proxy',
      'ALL_PROXY',
      'all_proxy',
      'PROXY_URL',
      'proxy_url',
    ]) {
      env[key] = '';
    }
    env['NO_PROXY'] = '127.0.0.1,localhost,::1';
    env['no_proxy'] = '127.0.0.1,localhost,::1';
    env['DANMU_API_ENABLE_PROXY'] = '0';
    env['VELA_ADMIN_TOKEN'] = _adminToken ?? '';

    final resolved = await resolveEffectiveOutboundProxy();
    _lastProxyWarningCode = resolved.warningCode;
    _lastProxyNotice = resolved.notice;
    env['VELA_OUTBOUND_PROXY_URL'] = resolved.proxyUrl ?? '';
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

    if (next.effectiveFingerprint == _outboundProxy.effectiveFingerprint) {
      return DanmuProxyApplyResult(
        applied: false,
        restarted: false,
        externalUntouched: _state == SidecarLifecycleState.external,
        warningCode: _lastProxyWarningCode,
        notice: _lastProxyNotice,
        effectiveProxyRedacted: _outboundProxy.redactedDisplay(),
      );
    }

    final resolved = await resolveEffectiveOutboundProxy(next);
    if (_disposed) {
      return DanmuProxyApplyResult(
        applied: false,
        restarted: false,
        externalUntouched: false,
        warningCode: 'disposed',
        effectiveProxyRedacted: _outboundProxy.redactedDisplay(),
      );
    }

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
        (_state == SidecarLifecycleState.starting && _spawnedProcess != null);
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
    if (!isManagedRunning && _spawnedProcess == null) {
      return false;
    }
    await stop();
    if (_disposed) return false;
    return ensureSidecarAvailable();
  }

  Future<void> _stopOwnedProcess() async {
    _adminToken = null;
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
