import 'dart:io';

import 'package:flutter/foundation.dart';

/// Source that produced a [ResolvedProxy].
enum ProxyResolutionSource { override, environment, windowsRegistry, direct }

/// Sanitized proxy mode allowed in diagnostics summaries.
enum DiagnosticProxyMode { direct, system, custom }

/// Windows Internet Settings registry snapshot read for system proxy fallback.
@immutable
class WindowsRegistryProxySettings {
  const WindowsRegistryProxySettings({
    required this.proxyEnable,
    this.proxyServer = '',
    this.proxyOverride = '',
  });

  final bool proxyEnable;
  final String proxyServer;
  final String proxyOverride;
}

/// Injectable read-only Windows Registry proxy reader seam for unit tests.
typedef WindowsRegistryProxyReader = Future<WindowsRegistryProxySettings?>
    Function();

/// Immutable proxy resolution outcome for managed enhancement downloads.
@immutable
class ResolvedProxy {
  const ResolvedProxy({
    required this.source,
    this.proxyUri,
    this.bypassHosts = const <String>[],
    required this.displayLabel,
    required this.diagnosticMode,
    this.validationError,
  });

  static const ResolvedProxy direct = ResolvedProxy(
    source: ProxyResolutionSource.direct,
    displayLabel: '直连',
    diagnosticMode: DiagnosticProxyMode.direct,
  );

  final ProxyResolutionSource source;
  final Uri? proxyUri;
  final List<String> bypassHosts;
  final String displayLabel;
  final DiagnosticProxyMode diagnosticMode;
  final String? validationError;

  bool get hasError =>
      validationError != null && validationError!.trim().isNotEmpty;

  bool get isDirect =>
      source == ProxyResolutionSource.direct || proxyUri == null;

  /// Register credentials on the proxy endpoint only. Dart omits proxy
  /// authorization on direct connections and requests inside a TLS tunnel.
  void configureClient(HttpClient client) {
    client.findProxy = findProxyString;
    final uri = proxyUri;
    if (uri == null || uri.userInfo.isEmpty) return;
    final colon = uri.userInfo.indexOf(':');
    final user = colon >= 0
        ? Uri.decodeComponent(uri.userInfo.substring(0, colon))
        : Uri.decodeComponent(uri.userInfo);
    final pass = colon >= 0
        ? Uri.decodeComponent(uri.userInfo.substring(colon + 1))
        : '';
    final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
    client.addProxyCredentials(
      uri.host,
      port,
      '',
      HttpClientBasicCredentials(user, pass),
    );
  }

  /// Returns `DIRECT` or `PROXY host:port` compatible with `HttpClient.findProxy`.
  String findProxyString(Uri targetUri) {
    final uri = proxyUri;
    if (uri == null || hasError) {
      return 'DIRECT';
    }
    if (shouldBypass(targetUri)) {
      return 'DIRECT';
    }
    final host = uri.host;
    final port = uri.hasPort
        ? uri.port
        : (uri.scheme == 'https' ? 443 : 80);
    return 'PROXY $host:$port';
  }

  /// Checks [targetUri] against [bypassHosts] (supports `*` prefixes like
  /// `127.*`, `*.example.com`, `.example.com`, and `<local>`).
  bool shouldBypass(Uri targetUri) {
    final host = targetUri.host.trim().toLowerCase();
    if (host.isEmpty || bypassHosts.isEmpty) {
      return false;
    }
    for (final rawRule in bypassHosts) {
      final rule = rawRule.trim().toLowerCase();
      if (rule.isEmpty) continue;
      if (rule == '<local>') {
        if (!host.contains('.') || host == 'localhost' || host == '::1') {
          return true;
        }
        continue;
      }
      if (rule == '*') {
        return true;
      }
      if (rule.startsWith('*.')) {
        final suffix = rule.substring(1); // `.domain`
        final bare = rule.substring(2);
        if (host == bare || host.endsWith(suffix)) {
          return true;
        }
        continue;
      }
      if (rule.startsWith('.')) {
        final bare = rule.substring(1);
        if (host == bare || host.endsWith(rule)) {
          return true;
        }
        continue;
      }
      if (rule.contains('*')) {
        final regex = RegExp(
          '^${rule.split('*').map(RegExp.escape).join('.*')}\$',
        );
        if (regex.hasMatch(host)) {
          return true;
        }
        continue;
      }
      final colonIdx = rule.indexOf(':');
      final ruleHost = colonIdx > 0 && !rule.startsWith('[')
          ? rule.substring(0, colonIdx)
          : rule;
      if (host == ruleHost) {
        return true;
      }
    }
    return false;
  }
}

/// Resolves the download proxy in strict 3-tier order:
/// 1. Explicit `proxyOverride` (strictly validated `http://` or `https://`);
/// 2. Environment variables (`HTTPS_PROXY`, `HTTP_PROXY`, `ALL_PROXY`, `NO_PROXY`);
/// 3. Windows Registry `HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings`;
/// 4. Direct.
class WindowsProxyResolver {
  WindowsProxyResolver({
    this.environment,
    this.registryReader,
    this.isWindowsOverride,
  });

  final Map<String, String>? environment;
  final WindowsRegistryProxyReader? registryReader;
  final bool? isWindowsOverride;

  static const String internetSettingsRegistryKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings';

  /// Maps a [ProxyResolutionSource] to its redacted [DiagnosticProxyMode].
  static DiagnosticProxyMode diagnosticModeFor(ProxyResolutionSource source) {
    return switch (source) {
      ProxyResolutionSource.override => DiagnosticProxyMode.custom,
      ProxyResolutionSource.environment ||
      ProxyResolutionSource.windowsRegistry => DiagnosticProxyMode.system,
      ProxyResolutionSource.direct => DiagnosticProxyMode.direct,
    };
  }

  Future<ResolvedProxy> resolve({String proxyOverride = ''}) async {
    final trimmedOverride = proxyOverride.trim();
    if (trimmedOverride.isNotEmpty) {
      return _resolveOverride(trimmedOverride);
    }

    final env = environment ?? Platform.environment;
    final fromEnv = _resolveEnvironment(env);
    if (fromEnv != null) {
      return fromEnv;
    }

    final fromRegistry = await _resolveWindowsRegistry();
    if (fromRegistry != null) {
      return fromRegistry;
    }

    return ResolvedProxy.direct;
  }

  ResolvedProxy _resolveOverride(String rawOverride) {
    final parsed = _parseValidatedHttpProxyUri(rawOverride);
    if (parsed == null) {
      return const ResolvedProxy(
        source: ProxyResolutionSource.override,
        displayLabel: '自定义代理（格式无效）',
        diagnosticMode: DiagnosticProxyMode.custom,
        validationError: '代理地址格式无效，仅支持 http://host:port 或 https://host:port',
      );
    }
    return ResolvedProxy(
      source: ProxyResolutionSource.override,
      proxyUri: parsed,
      displayLabel: '自定义代理 (${_sanitizedEndpoint(parsed)})',
      diagnosticMode: DiagnosticProxyMode.custom,
    );
  }

  ResolvedProxy? _resolveEnvironment(Map<String, String> env) {
    final rawProxy = _firstNonEmptyEnv(env, const <String>[
      'HTTPS_PROXY',
      'HTTP_PROXY',
      'ALL_PROXY',
    ]);
    if (rawProxy == null) {
      return null;
    }
    final parsed = _parseFlexibleHttpProxyUri(rawProxy);
    if (parsed == null) {
      return null;
    }
    final rawNoProxy = _firstNonEmptyEnv(env, const <String>['NO_PROXY']);
    final bypassHosts = _parseBypassList(rawNoProxy ?? '', delimiters: const <String>[',', ';']);
    return ResolvedProxy(
      source: ProxyResolutionSource.environment,
      proxyUri: parsed,
      bypassHosts: bypassHosts,
      displayLabel: '系统代理 (环境变量 · ${_sanitizedEndpoint(parsed)})',
      diagnosticMode: DiagnosticProxyMode.system,
    );
  }

  Future<ResolvedProxy?> _resolveWindowsRegistry() async {
    final isWindows = isWindowsOverride ?? Platform.isWindows;
    if (!isWindows) {
      return null;
    }
    final reader = registryReader ?? _queryWindowsRegistry;
    WindowsRegistryProxySettings? settings;
    try {
      settings = await reader();
    } catch (_) {
      return null;
    }
    if (settings == null || !settings.proxyEnable) {
      return null;
    }
    final parsed = parseWindowsProxyServer(settings.proxyServer);
    if (parsed == null) {
      return null;
    }
    final bypassHosts = _parseBypassList(
      settings.proxyOverride,
      delimiters: const <String>[';', ','],
    );
    return ResolvedProxy(
      source: ProxyResolutionSource.windowsRegistry,
      proxyUri: parsed,
      bypassHosts: bypassHosts,
      displayLabel: '系统代理 (Windows · ${_sanitizedEndpoint(parsed)})',
      diagnosticMode: DiagnosticProxyMode.system,
    );
  }

  /// Parses `ProxyServer` registry strings in both `host:port` and
  /// `https=host:port;http=host:port` forms.
  static Uri? parseWindowsProxyServer(String rawServer) {
    final trimmed = rawServer.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    if (!trimmed.contains('=')) {
      return _parseFlexibleHttpProxyUri(trimmed);
    }

    final mapped = <String, String>{};
    for (final segment in trimmed.split(';')) {
      final part = segment.trim();
      if (part.isEmpty) continue;
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final key = part.substring(0, eq).trim().toLowerCase();
      final value = part.substring(eq + 1).trim();
      if (value.isNotEmpty) {
        mapped[key] = value;
      }
    }

    for (final scheme in const <String>['https', 'http']) {
      final candidate = mapped[scheme];
      if (candidate != null) {
        final parsed = _parseFlexibleHttpProxyUri(candidate);
        if (parsed != null) {
          return parsed;
        }
      }
    }
    return null;
  }

  /// Parses `reg.exe query` stdout for `Internet Settings`.
  static WindowsRegistryProxySettings? parseRegQueryOutput(String stdoutText) {
    var proxyEnable = false;
    var proxyServer = '';
    var proxyOverride = '';
    var sawAnyValue = false;

    final linePattern = RegExp(
      r'^\s*(ProxyEnable|ProxyServer|ProxyOverride)\s+REG_[A-Z_]+\s*(.*)$',
      caseSensitive: false,
    );

    for (final rawLine in stdoutText.split(RegExp(r'\r?\n'))) {
      final match = linePattern.firstMatch(rawLine);
      if (match == null) continue;
      sawAnyValue = true;
      final name = match.group(1)!.toLowerCase();
      final value = match.group(2)!.trim();
      switch (name) {
        case 'proxyenable':
          final parsed = _parseRegDword(value);
          proxyEnable = parsed == 1;
          break;
        case 'proxyserver':
          proxyServer = value;
          break;
        case 'proxyoverride':
          proxyOverride = value;
          break;
      }
    }

    if (!sawAnyValue) {
      return null;
    }
    return WindowsRegistryProxySettings(
      proxyEnable: proxyEnable,
      proxyServer: proxyServer,
      proxyOverride: proxyOverride,
    );
  }

  static Future<WindowsRegistryProxySettings?> _queryWindowsRegistry() async {
    final result = await Process.run(
      'reg',
      const <String>['query', internetSettingsRegistryKey],
      runInShell: false,
    );
    if (result.exitCode != 0) {
      return null;
    }
    return parseRegQueryOutput('${result.stdout}');
  }

  static int? _parseRegDword(String raw) {
    final normalized = raw.trim().toLowerCase();
    if (normalized.startsWith('0x')) {
      return int.tryParse(normalized.substring(2), radix: 16);
    }
    return int.tryParse(normalized);
  }

  static Uri? _parseValidatedHttpProxyUri(String raw) {
    if (raw.contains(RegExp(r'\s'))) {
      return null;
    }
    final uri = Uri.tryParse(raw);
    if (uri == null) {
      return null;
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return null;
    }
    if (!uri.hasAuthority || uri.host.trim().isEmpty) {
      return null;
    }
    if (uri.hasPort && (uri.port <= 0 || uri.port > 65535)) {
      return null;
    }
    return uri.replace(scheme: scheme);
  }

  static Uri? _parseFlexibleHttpProxyUri(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.contains(RegExp(r'\s'))) {
      return null;
    }
    if (trimmed.contains('://')) {
      return _parseValidatedHttpProxyUri(trimmed);
    }
    return _parseValidatedHttpProxyUri('http://$trimmed');
  }

  static String? _firstNonEmptyEnv(
    Map<String, String> env,
    List<String> names,
  ) {
    for (final name in names) {
      final direct = env[name]?.trim();
      if (direct != null && direct.isNotEmpty) {
        return direct;
      }
      final lower = name.toLowerCase();
      for (final entry in env.entries) {
        if (entry.key.toLowerCase() == lower && entry.value.trim().isNotEmpty) {
          return entry.value.trim();
        }
      }
    }
    return null;
  }

  static List<String> _parseBypassList(
    String raw, {
    required List<String> delimiters,
  }) {
    if (raw.trim().isEmpty) {
      return const <String>[];
    }
    final pattern = RegExp(delimiters.map(RegExp.escape).join('|'));
    return List<String>.unmodifiable(
      raw
          .split(pattern)
          .map((item) => item.trim())
          .where((item) => item.isNotEmpty),
    );
  }

  static String _sanitizedEndpoint(Uri uri) {
    final host = uri.host;
    return uri.hasPort ? '$host:${uri.port}' : host;
  }
}
