import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'network_settings.dart';

typedef _GetProcessHeapNative = Pointer<Void> Function();
typedef _GetProcessHeapDart = Pointer<Void> Function();

typedef _HeapAllocNative = Pointer<Void> Function(
  Pointer<Void> hHeap,
  Uint32 dwFlags,
  IntPtr dwBytes,
);
typedef _HeapAllocDart = Pointer<Void> Function(
  Pointer<Void> hHeap,
  int dwFlags,
  int dwBytes,
);

typedef _HeapFreeNative = Int32 Function(
  Pointer<Void> hHeap,
  Uint32 dwFlags,
  Pointer<Void> lpMem,
);
typedef _HeapFreeDart = int Function(
  Pointer<Void> hHeap,
  int dwFlags,
  Pointer<Void> lpMem,
);

typedef _RegOpenKeyExWNative = Int32 Function(
  IntPtr hKey,
  Pointer<Uint16> lpSubKey,
  Uint32 ulOptions,
  Uint32 samDesired,
  Pointer<IntPtr> phkResult,
);
typedef _RegOpenKeyExWDart = int Function(
  int hKey,
  Pointer<Uint16> lpSubKey,
  int ulOptions,
  int samDesired,
  Pointer<IntPtr> phkResult,
);

typedef _RegQueryValueExWNative = Int32 Function(
  IntPtr hKey,
  Pointer<Uint16> lpValueName,
  Pointer<Uint32> lpReserved,
  Pointer<Uint32> lpType,
  Pointer<Uint8> lpData,
  Pointer<Uint32> lpcbData,
);
typedef _RegQueryValueExWDart = int Function(
  int hKey,
  Pointer<Uint16> lpValueName,
  Pointer<Uint32> lpReserved,
  Pointer<Uint32> lpType,
  Pointer<Uint8> lpData,
  Pointer<Uint32> lpcbData,
);

typedef _RegCloseKeyNative = Int32 Function(IntPtr hKey);
typedef _RegCloseKeyDart = int Function(int hKey);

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
    this.autoConfigUrl = '',
  });

  final bool proxyEnable;
  final String proxyServer;
  final String proxyOverride;
  final String autoConfigUrl;
}

/// Injectable read-only Windows Registry proxy reader seam for unit tests.
typedef WindowsRegistryProxyReader =
    Future<WindowsRegistryProxySettings?> Function();

// Structural equality without exposing endpoint credentials in diagnostics.
final class _ProxyRouteKey {
  const _ProxyRouteKey(this._identity);
  final Record _identity;

  @override
  bool operator ==(Object other) =>
      other is _ProxyRouteKey && other._identity == _identity;

  @override
  int get hashCode => _identity.hashCode;
}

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
    this.pacUrl,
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
  final Uri? pacUrl;
  Object get routeKey =>
      _ProxyRouteKey((source, diagnosticMode, proxyUri, jsonEncode(bypassHosts), pacUrl, hasError));

  Object routeKeyFor(Uri target) =>
      !hasError && shouldBypass(target) ? direct.routeKey : routeKey;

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
    final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
    return 'PROXY $host:$port';
  }

  /// Checks [targetUri] against [bypassHosts] (supports `*` prefixes like
  /// `127.*`, `*.example.com`, `.example.com`, and `<local>`).
  bool shouldBypass(Uri targetUri) {
    final host = targetUri.host.trim().toLowerCase();
    if (host == 'localhost' ||
        host == 'localhost.' ||
        host.endsWith('.localhost') ||
        (InternetAddress.tryParse(host)?.isLoopback ?? false)) {
      return true;
    }
    if (host.isEmpty || bypassHosts.isEmpty) {
      return false;
    }
    for (final rawRule in bypassHosts) {
      var rule = rawRule.trim().toLowerCase();
      final port = RegExp(r'^(\[[^\]]+\]|[^:]+):(\d+)$').firstMatch(rule);
      if (port != null) {
        if (int.tryParse(port[2]!) != targetUri.port) continue;
        rule = port[1]!;
      }
      if (rule.startsWith('[') && rule.endsWith(']')) {
        rule = rule.substring(1, rule.length - 1);
      }
      if (rule.isEmpty) continue;
      if (rule == '<local>') {
        if ((!host.contains('.') && !host.contains(':')) ||
            host == 'localhost' ||
            host == '::1') {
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
      if (host == rule) {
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
  static const String _internetSettingsSubKey =
      r'Software\Microsoft\Windows\CurrentVersion\Internet Settings';

  static const int _hkeyCurrentUser = -2147483647; // (HKEY)(LONG)0x80000001
  static const int _keyQueryValue = 0x0001;
  static const int _errorSuccess = 0;
  static const int _regSz = 1;
  static const int _regExpandSz = 2;
  static const int _regDword = 4;
  static const int _heapZeroMemory = 0x00000008;
  static const int _maxRegistryStringBytes = 65536;

  static Future<WindowsRegistryProxySettings?>? _defaultRegistryInFlight;
  Future<WindowsRegistryProxySettings?>? _instanceRegistryInFlight;

  static final DynamicLibrary? _kernel32 = _openLibrary('kernel32.dll');
  static final DynamicLibrary? _advapi32 = _openLibrary('advapi32.dll');
  static final _GetProcessHeapDart? _getProcessHeap = _lookupOptional(
    _kernel32,
    (lib) => lib.lookupFunction<_GetProcessHeapNative, _GetProcessHeapDart>(
      'GetProcessHeap',
    ),
  );
  static final _HeapAllocDart? _heapAlloc = _lookupOptional(
    _kernel32,
    (lib) => lib.lookupFunction<_HeapAllocNative, _HeapAllocDart>('HeapAlloc'),
  );
  static final _HeapFreeDart? _heapFree = _lookupOptional(
    _kernel32,
    (lib) => lib.lookupFunction<_HeapFreeNative, _HeapFreeDart>('HeapFree'),
  );
  static final _RegOpenKeyExWDart? _regOpenKeyExW = _lookupOptional(
    _advapi32,
    (lib) => lib.lookupFunction<_RegOpenKeyExWNative, _RegOpenKeyExWDart>(
      'RegOpenKeyExW',
    ),
  );
  static final _RegQueryValueExWDart? _regQueryValueExW = _lookupOptional(
    _advapi32,
    (lib) => lib.lookupFunction<_RegQueryValueExWNative, _RegQueryValueExWDart>(
      'RegQueryValueExW',
    ),
  );
  static final _RegCloseKeyDart? _regCloseKey = _lookupOptional(
    _advapi32,
    (lib) =>
        lib.lookupFunction<_RegCloseKeyNative, _RegCloseKeyDart>('RegCloseKey'),
  );

  /// Maps a [ProxyResolutionSource] to its redacted [DiagnosticProxyMode].
  static DiagnosticProxyMode diagnosticModeFor(ProxyResolutionSource source) {
    return switch (source) {
      ProxyResolutionSource.override => DiagnosticProxyMode.custom,
      ProxyResolutionSource.environment ||
      ProxyResolutionSource.windowsRegistry => DiagnosticProxyMode.system,
      ProxyResolutionSource.direct => DiagnosticProxyMode.direct,
    };
  }

  /// Resolves the outbound proxy from the global [VelaNetworkSettingsStore] (or
  /// an explicit [settings] snapshot).
  Future<ResolvedProxy> resolveFromSettings([VelaNetworkSettings? settings]) {
    final effective = settings ?? VelaNetworkSettingsStore.instance.value;
    return resolve(
      mode: effective.proxyMode,
      proxyOverride: effective.proxyMode == VelaProxyMode.custom
          ? effective.customProxyUrl
          : '',
    );
  }

  Future<ResolvedProxy> resolveForRule(String ruleId, [VelaNetworkSettings? settings]) async {
    final snapshot = settings ?? VelaNetworkSettingsStore.instance.value;
    final mode = snapshot.effectiveRouteForRule(ruleId);
    final resolved = await resolve(mode: mode,
        proxyOverride: mode == VelaProxyMode.custom ? snapshot.customProxyUrl : '');
    if (snapshot.routeForRule(ruleId) == StreamSourceNetworkRoute.proxy &&
        resolved.isDirect && !resolved.hasError) {
      return const ResolvedProxy(
        source: ProxyResolutionSource.override,
        displayLabel: '代理不可用',
        diagnosticMode: DiagnosticProxyMode.system,
        validationError: '当前规则要求代理，但未找到可用出口',
      );
    }
    return resolved;
  }

  Future<ResolvedProxy> resolve({
    VelaProxyMode mode = VelaProxyMode.system,
    String proxyOverride = '',
  }) async {
    if (mode == VelaProxyMode.direct) {
      return ResolvedProxy.direct;
    }

    final trimmedOverride = proxyOverride.trim();
    if (mode == VelaProxyMode.custom) {
      return _resolveOverride(trimmedOverride);
    }

    if (trimmedOverride.isNotEmpty) {
      return _resolveOverride(trimmedOverride);
    }

    final isWindows = isWindowsOverride ?? Platform.isWindows;
    if (isWindows) {
      // On Windows, Registry ProxyEnable is the sole authoritative system proxy
      // source. Never fall back to stale HTTP_PROXY/HTTPS_PROXY env vars.
      final fromRegistry = await _resolveWindowsRegistry();
      return fromRegistry ?? ResolvedProxy.direct;
    }

    final env = environment ?? Platform.environment;
    final fromEnv = _resolveEnvironment(env);
    return fromEnv ?? ResolvedProxy.direct;
  }

  ResolvedProxy _resolveOverride(String rawOverride) {
    if (rawOverride.isEmpty) {
      return const ResolvedProxy(
        source: ProxyResolutionSource.override,
        displayLabel: '自定义代理（未填写）',
        diagnosticMode: DiagnosticProxyMode.custom,
        validationError: '请输入自定义代理地址，例如 http://127.0.0.1:7897',
      );
    }
    final error = VelaNetworkSettings.validateCustomProxyUrl(rawOverride);
    if (error != null) {
      return ResolvedProxy(
        source: ProxyResolutionSource.override,
        displayLabel: '自定义代理',
        diagnosticMode: DiagnosticProxyMode.custom,
        validationError: error,
      );
    }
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
    final bypassHosts = _parseBypassList(
      rawNoProxy ?? '',
      delimiters: const <String>[',', ';'],
    );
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
    WindowsRegistryProxySettings? settings;
    try {
      settings = await _readWindowsRegistryCoalesced();
    } catch (_) {
      return null;
    }
    if (settings == null) return null;
    final pac = Uri.tryParse(settings.autoConfigUrl.trim());
    final script =
        pac != null &&
            const {'https', 'http'}.contains(pac.scheme) &&
            pac.host.isNotEmpty &&
            pac.userInfo.isEmpty
        ? pac
        : null;
    if (!settings.proxyEnable) {
      if (script == null) return null;
      // Do not download/execute scripts or silently bypass a PAC policy.
      return ResolvedProxy(
        source: ProxyResolutionSource.windowsRegistry,
        diagnosticMode: DiagnosticProxyMode.system,
        pacUrl: script,
        displayLabel: '系统自动代理',
        validationError: '检测到自动代理脚本，请指定代理或选择直连',
      );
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
      pacUrl: script,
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
    var autoConfigUrl = '';
    var sawAnyValue = false;

    final linePattern = RegExp(
      r'^\s*(ProxyEnable|ProxyServer|ProxyOverride|AutoConfigURL)\s+REG_[A-Z_]+\s*(.*)$',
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
        case 'autoconfigurl':
          autoConfigUrl = value;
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
      autoConfigUrl: autoConfigUrl,
    );
  }

  Future<WindowsRegistryProxySettings?> _readWindowsRegistryCoalesced() {
    final customReader = registryReader;
    if (customReader != null) {
      final existing = _instanceRegistryInFlight;
      if (existing != null) {
        return existing;
      }
      final future = Future<WindowsRegistryProxySettings?>.sync(customReader)
          .whenComplete(() {
            _instanceRegistryInFlight = null;
          });
      _instanceRegistryInFlight = future;
      return future;
    }

    final existing = _defaultRegistryInFlight;
    if (existing != null) {
      return existing;
    }
    final future =
        Future<WindowsRegistryProxySettings?>.sync(_queryWindowsRegistry)
            .whenComplete(() {
              _defaultRegistryInFlight = null;
            });
    _defaultRegistryInFlight = future;
    return future;
  }

  static DynamicLibrary? _openLibrary(String name) {
    if (!Platform.isWindows) {
      return null;
    }
    try {
      return DynamicLibrary.open(name);
    } catch (_) {
      return null;
    }
  }

  static T? _lookupOptional<T>(
    DynamicLibrary? library,
    T Function(DynamicLibrary) lookup,
  ) {
    if (library == null) {
      return null;
    }
    try {
      return lookup(library);
    } catch (_) {
      return null;
    }
  }

  static Future<WindowsRegistryProxySettings?> _queryWindowsRegistry() async {
    final user = _queryWindowsRegistrySync();
    if (user?.proxyEnable == true ||
        (user?.autoConfigUrl.isNotEmpty ?? false)) {
      return user;
    }
    return _winHttpDefaults() ?? user;
  }

  // Static machine defaults only. No network auto-discovery or PAC execution.
  static WindowsRegistryProxySettings? _winHttpDefaults() {
    if (!Platform.isWindows) return null;
    try {
      final read = _openLibrary('winhttp.dll')!
          .lookupFunction<
            Int32 Function(Pointer<_ProxyInfo>),
            int Function(Pointer<_ProxyInfo>)
          >('WinHttpGetDefaultProxyConfiguration');
      final free = _kernel32!
          .lookupFunction<
            Pointer<Void> Function(Pointer<Void>),
            Pointer<Void> Function(Pointer<Void>)
          >('GlobalFree');
      final heap = _getProcessHeap!();
      final info = _heapAlloc!(
        heap,
        _heapZeroMemory,
        sizeOf<_ProxyInfo>(),
      ).cast<_ProxyInfo>();
      if (info == nullptr) return null;
      String decode(Pointer<Uint16> s) {
        if (s == nullptr) return '';
        var length = 0;
        while (length < _maxRegistryStringBytes ~/ 2 && s[length] != 0) {
          length++;
        }
        return String.fromCharCodes(s.asTypedList(length));
      }

      try {
        if (read(info) == 0 || info.ref.access != 3) return null;
        return WindowsRegistryProxySettings(
          proxyEnable: true,
          proxyServer: decode(info.ref.server),
          proxyOverride: decode(info.ref.bypass),
        );
      } finally {
        if (info.ref.server != nullptr) free(info.ref.server.cast());
        if (info.ref.bypass != nullptr) free(info.ref.bypass.cast());
        _heapFree!(heap, 0, info.cast());
      }
    } catch (_) {
      return null;
    }
  }

  static WindowsRegistryProxySettings? _queryWindowsRegistrySync() {
    if (!Platform.isWindows) {
      return null;
    }
    final getProcessHeap = _getProcessHeap;
    final heapAlloc = _heapAlloc;
    final heapFree = _heapFree;
    final regOpenKeyExW = _regOpenKeyExW;
    final regQueryValueExW = _regQueryValueExW;
    final regCloseKey = _regCloseKey;
    if (getProcessHeap == null ||
        heapAlloc == null ||
        heapFree == null ||
        regOpenKeyExW == null ||
        regQueryValueExW == null ||
        regCloseKey == null) {
      return null;
    }

    try {
      final heap = getProcessHeap();
      if (heap == nullptr) {
        return null;
      }

      final subKeyPtr = _allocUtf16(heap, heapAlloc, _internetSettingsSubKey);
      final phkResult = heapAlloc(
        heap,
        _heapZeroMemory,
        sizeOf<IntPtr>(),
      ).cast<IntPtr>();
      if (subKeyPtr == nullptr || phkResult == nullptr) {
        if (subKeyPtr != nullptr) heapFree(heap, 0, subKeyPtr.cast<Void>());
        if (phkResult != nullptr) heapFree(heap, 0, phkResult.cast<Void>());
        return null;
      }

      var hKey = 0;
      try {
        final openStatus = regOpenKeyExW(
          _hkeyCurrentUser,
          subKeyPtr,
          0,
          _keyQueryValue,
          phkResult,
        );
        if (openStatus != _errorSuccess) {
          return null;
        }
        hKey = phkResult.value;
      } finally {
        heapFree(heap, 0, subKeyPtr.cast<Void>());
        heapFree(heap, 0, phkResult.cast<Void>());
      }

      if (hKey == 0) {
        return null;
      }

      try {
        final enableDword = _readRegDword(
          heap,
          heapAlloc,
          heapFree,
          regQueryValueExW,
          hKey,
          'ProxyEnable',
        );
        final proxyServer = _readRegString(
          heap,
          heapAlloc,
          heapFree,
          regQueryValueExW,
          hKey,
          'ProxyServer',
        );
        final proxyOverride = _readRegString(
          heap,
          heapAlloc,
          heapFree,
          regQueryValueExW,
          hKey,
          'ProxyOverride',
        );
        final pac = _readRegString(
          heap,
          heapAlloc,
          heapFree,
          regQueryValueExW,
          hKey,
          'AutoConfigURL',
        );
        if (pac == null &&
            enableDword == null &&
            proxyServer == null &&
            proxyOverride == null) {
          return null;
        }
        return WindowsRegistryProxySettings(
          proxyEnable: enableDword == 1,
          proxyServer: proxyServer ?? '',
          proxyOverride: proxyOverride ?? '',
          autoConfigUrl: pac ?? '',
        );
      } finally {
        regCloseKey(hKey);
      }
    } catch (_) {
      return null;
    }
  }

  static Pointer<Uint16> _allocUtf16(
    Pointer<Void> heap,
    _HeapAllocDart heapAlloc,
    String value,
  ) {
    final units = value.codeUnits;
    final mem = heapAlloc(heap, _heapZeroMemory, (units.length + 1) * 2);
    if (mem == nullptr) {
      return nullptr;
    }
    final ptr = mem.cast<Uint16>();
    for (var i = 0; i < units.length; i++) {
      ptr[i] = units[i];
    }
    ptr[units.length] = 0;
    return ptr;
  }

  static int? _readRegDword(
    Pointer<Void> heap,
    _HeapAllocDart heapAlloc,
    _HeapFreeDart heapFree,
    _RegQueryValueExWDart regQueryValueExW,
    int hKey,
    String valueName,
  ) {
    final namePtr = _allocUtf16(heap, heapAlloc, valueName);
    final typePtr = heapAlloc(heap, _heapZeroMemory, 4).cast<Uint32>();
    final dataPtr = heapAlloc(heap, _heapZeroMemory, 4).cast<Uint8>();
    final cbDataPtr = heapAlloc(heap, _heapZeroMemory, 4).cast<Uint32>();
    if (namePtr == nullptr ||
        typePtr == nullptr ||
        dataPtr == nullptr ||
        cbDataPtr == nullptr) {
      if (namePtr != nullptr) heapFree(heap, 0, namePtr.cast<Void>());
      if (typePtr != nullptr) heapFree(heap, 0, typePtr.cast<Void>());
      if (dataPtr != nullptr) heapFree(heap, 0, dataPtr.cast<Void>());
      if (cbDataPtr != nullptr) heapFree(heap, 0, cbDataPtr.cast<Void>());
      return null;
    }
    try {
      cbDataPtr.value = 4;
      final status = regQueryValueExW(
        hKey,
        namePtr,
        nullptr,
        typePtr,
        dataPtr,
        cbDataPtr,
      );
      if (status != _errorSuccess ||
          typePtr.value != _regDword ||
          cbDataPtr.value < 4) {
        return null;
      }
      return dataPtr.cast<Uint32>().value;
    } finally {
      heapFree(heap, 0, namePtr.cast<Void>());
      heapFree(heap, 0, typePtr.cast<Void>());
      heapFree(heap, 0, dataPtr.cast<Void>());
      heapFree(heap, 0, cbDataPtr.cast<Void>());
    }
  }

  static String? _readRegString(
    Pointer<Void> heap,
    _HeapAllocDart heapAlloc,
    _HeapFreeDart heapFree,
    _RegQueryValueExWDart regQueryValueExW,
    int hKey,
    String valueName,
  ) {
    final namePtr = _allocUtf16(heap, heapAlloc, valueName);
    final typePtr = heapAlloc(heap, _heapZeroMemory, 4).cast<Uint32>();
    final cbDataPtr = heapAlloc(heap, _heapZeroMemory, 4).cast<Uint32>();
    if (namePtr == nullptr || typePtr == nullptr || cbDataPtr == nullptr) {
      if (namePtr != nullptr) heapFree(heap, 0, namePtr.cast<Void>());
      if (typePtr != nullptr) heapFree(heap, 0, typePtr.cast<Void>());
      if (cbDataPtr != nullptr) heapFree(heap, 0, cbDataPtr.cast<Void>());
      return null;
    }
    Pointer<Uint8> dataPtr = nullptr;
    try {
      final probeStatus = regQueryValueExW(
        hKey,
        namePtr,
        nullptr,
        typePtr,
        nullptr,
        cbDataPtr,
      );
      if (probeStatus != _errorSuccess) {
        return null;
      }
      final valueType = typePtr.value;
      if (valueType != _regSz && valueType != _regExpandSz) {
        return null;
      }
      final byteLen = cbDataPtr.value;
      if (byteLen == 0) {
        return '';
      }
      if (byteLen > _maxRegistryStringBytes) {
        return null;
      }
      dataPtr = heapAlloc(heap, _heapZeroMemory, byteLen + 2).cast<Uint8>();
      if (dataPtr == nullptr) {
        return null;
      }
      cbDataPtr.value = byteLen;
      final readStatus = regQueryValueExW(
        hKey,
        namePtr,
        nullptr,
        typePtr,
        dataPtr,
        cbDataPtr,
      );
      if (readStatus != _errorSuccess) {
        return null;
      }
      final readType = typePtr.value;
      if (readType != _regSz && readType != _regExpandSz) {
        return null;
      }
      final actualUnits = cbDataPtr.value ~/ 2;
      final utf16Ptr = dataPtr.cast<Uint16>();
      var end = actualUnits;
      while (end > 0 && utf16Ptr[end - 1] == 0) {
        end--;
      }
      if (end <= 0) {
        return '';
      }
      final units = List<int>.generate(
        end,
        (i) => utf16Ptr[i],
        growable: false,
      );
      return String.fromCharCodes(units).trim();
    } finally {
      if (dataPtr != nullptr) heapFree(heap, 0, dataPtr.cast<Void>());
      heapFree(heap, 0, namePtr.cast<Void>());
      heapFree(heap, 0, typePtr.cast<Void>());
      heapFree(heap, 0, cbDataPtr.cast<Void>());
    }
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

final class _ProxyInfo extends Struct {
  @Uint32()
  external int access;
  external Pointer<Uint16> server;
  external Pointer<Uint16> bypass;
}
