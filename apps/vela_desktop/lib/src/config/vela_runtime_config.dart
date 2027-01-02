import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'danmaku_service_store.dart';
import 'vela_data_dir.dart';
import 'versioned_file_store.dart';

/// Parses an optional `mpvLogLevel` runtime override (json or
/// `VELA_MPV_LOG_LEVEL`). Unknown values fall back to `warn`.
BackendLogLevel parseMpvLogLevelValue(String? raw) {
  return switch ((raw ?? '').trim().toLowerCase()) {
    'trace' => BackendLogLevel.trace,
    'debug' || 'v' || 'verbose' => BackendLogLevel.debug,
    'info' => BackendLogLevel.info,
    'warn' || 'warning' => BackendLogLevel.warn,
    'error' => BackendLogLevel.error,
    'fatal' => BackendLogLevel.fatal,
    _ => BackendLogLevel.warn,
  };
}

/// Machine-local runtime configuration loaded from `vela_runtime.json` and
/// environment variables without hardcoding user-specific drive paths in Git.
class VelaRuntimeConfig {
  const VelaRuntimeConfig({
    required this.ajiRuntimeRoot,
    required this.animejanaiConfPath,
    required this.defaultHwdec,
    required this.defaultMediaDir,
    required this.danmuApiEndpoint,
    required this.danmuApiLauncherPath,
    this.danmakuSourcePresets = const [DanmakuSourcePreset.localSidecar()],
    this.mpvTargetPeak,
    this.mpvLogFile = '',
    this.mpvLogLevel = BackendLogLevel.warn,
    this.sourcePath,
    this.userServicesPath,
  });

  static const String fileName = 'vela_runtime.json';
  static const String defaultConfRelativePath =
      'profiles/win-rtx-tensorrt/animejanai.conf';
  static const localSidecar = DanmakuSourcePreset.localSidecar();

  final String ajiRuntimeRoot;
  final String animejanaiConfPath;
  final String defaultHwdec;
  final String defaultMediaDir;
  final String danmuApiEndpoint;
  final String danmuApiLauncherPath;

  /// The built-in preset stays immutable. Only the runtime transport
  /// substitutes a machine-specific primary endpoint.
  final List<DanmakuSourcePreset> danmakuSourcePresets;
  List<({String url, String label})> get danmuServers {
    final seen = <String>{};
    final servers = <({String url, String label})>[];
    for (final preset in danmakuSourcePresets) {
      if (!preset.enabled) continue;
      final endpoint = preset.isDefault && danmuApiEndpoint.trim().isNotEmpty
          ? danmuApiEndpoint
          : preset.endpointUrl;
      final url = normalizePath(endpoint).replaceFirst(RegExp(r'/+$'), '');
      if (seen.add(canonicalDanmakuEndpointKey(url))) {
        servers.add((url: url, label: preset.name));
      }
    }
    return List.unmodifiable(servers);
  }

  final String? sourcePath;
  final String? userServicesPath;

  /// Optional machine-local mpv log mirror for diagnostics/evidence.
  final String mpvLogFile;
  final int? mpvTargetPeak;

  /// Minimum mpv log severity mirrored into the in-app diagnostics and the
  /// media_kit log stream. The `log-file` mirror itself is always verbose.
  final BackendLogLevel mpvLogLevel;

  bool get hasRuntimeRoot => ajiRuntimeRoot.trim().isNotEmpty;

  String get ajiDllPath =>
      hasRuntimeRoot ? normalizePath(p.join(ajiRuntimeRoot, 'animejanai/inference/aji.dll')) : '';

  String get modelDir =>
      hasRuntimeRoot ? normalizePath(p.join(ajiRuntimeRoot, 'animejanai/onnx')) : '';

  String get rifeModelDir =>
      hasRuntimeRoot ? normalizePath(p.join(ajiRuntimeRoot, 'animejanai/rife')) : '';

  String get statsLogPath =>
      hasRuntimeRoot ? normalizePath(p.join(ajiRuntimeRoot, 'animejanai/currentanimejanai.log')) : '';

  bool get confExists =>
      animejanaiConfPath.isNotEmpty && File(animejanaiConfPath).existsSync();

  bool get ajiDllExists =>
      ajiDllPath.isNotEmpty && File(ajiDllPath).existsSync();

  /// Resolves `libmpv-2.dll` next to the executable first, then under
  /// [ajiRuntimeRoot] if configured.
  String? resolveLibmpvPath() {
    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final besideExe = normalizePath(p.join(exeDir, 'libmpv-2.dll'));
      if (File(besideExe).existsSync()) {
        return besideExe;
      }
    } catch (_) {
      // Ignore in widget tests where resolvedExecutable is flutter_tester.
    }

    if (hasRuntimeRoot) {
      final inRuntime = normalizePath(p.join(ajiRuntimeRoot, 'libmpv-2.dll'));
      if (File(inRuntime).existsSync()) {
        return inRuntime;
      }
    }
    return null;
  }

  QualityRuntimeConfig? toQualityRuntimeConfig() {
    if (!hasRuntimeRoot || !confExists) {
      return null;
    }
    return QualityRuntimeConfig(
      ajiDllPath: ajiDllPath,
      animejanaiConfPath: animejanaiConfPath,
      modelDir: modelDir,
      rifeModelDir: rifeModelDir,
      statsLogPath: statsLogPath,
    );
  }

  static VelaRuntimeConfig load({
    String? resolvedExecutable,
    String? workingDirectory,
    String? userServicesPath,
    String? legacySnapshotPath,
  }) {
    String? source;
    Map<String, dynamic> json = const <String, dynamic>{};

    final located = _locateConfigFile(resolvedExecutable, workingDirectory);
    if (located != null) {
      source = located;
      try {
        final decoded = jsonDecode(File(located).readAsStringSync());
        if (decoded is Map<String, dynamic>) {
          json = decoded;
        }
      } catch (_) {
        // Malformed local override must not prevent the app from booting.
      }
    }

    final runtimeRoot = _firstNonEmpty(<String?>[
          _optionalString(json['ajiRuntimeRoot']),
          Platform.environment['VELA_AJI_ROOT'],
        ]) ??
        '';

    final confBaseDir = source != null ? File(source).parent.path : null;
    final rawConf = _firstNonEmpty(<String?>[
      _optionalString(json['animejanaiConfPath']),
      Platform.environment['VELA_AJI_CONF'],
    ]);

    var resolvedConf = '';
    if (rawConf != null) {
      resolvedConf = _resolveRelativePath(rawConf, confBaseDir);
    }
    if (resolvedConf.isEmpty || !File(resolvedConf).existsSync()) {
      final repoConf = _findRepoFile(defaultConfRelativePath, confBaseDir);
      if (repoConf != null) {
        resolvedConf = repoConf;
      } else if (runtimeRoot.isNotEmpty) {
        final runtimeConf = normalizePath(
          p.join(runtimeRoot, 'animejanai/animejanai.conf'),
        );
        if (File(runtimeConf).existsSync()) {
          resolvedConf = runtimeConf;
        }
      }
    }

    final rawLauncher = _firstNonEmpty(<String?>[
          _optionalString(json['danmuApiLauncherPath']),
          Platform.environment['VELA_DANMU_API_LAUNCHER'],
        ]) ??
        '';

    final resolvedLauncher = rawLauncher.isNotEmpty
        ? _resolveRelativePath(rawLauncher, confBaseDir)
        : (runtimeRoot.isNotEmpty
            ? normalizePath(p.join(runtimeRoot, 'danmu_api/start_hidden.vbs'))
            : '');

    final runtimeEndpoint = _firstNonEmpty(<String?>[
          _optionalString(json['danmuApiEndpoint']),
        ]) ??
        localSidecar.endpointUrl;
    final envEndpoint = _firstNonEmpty(<String?>[
      Platform.environment['VELA_DANMU_API_ENDPOINT'],
    ]);
    final fallbackPresets = _parsePresets(json['danmuApiServers']);
    final enableUserStore = userServicesPath != null ||
        (resolvedExecutable == null && workingDirectory == null);
    String? effectiveUserServicesPath;
    String resolvedEndpoint;
    List<DanmakuSourcePreset> resolvedPresets;
    if (enableUserStore) {
      effectiveUserServicesPath = userServicesPath?.trim().isNotEmpty == true
          ? userServicesPath!.trim()
          : resolveUserDanmakuServicesPath();
      final effectiveLegacyPath = legacySnapshotPath?.trim().isNotEmpty == true
          ? legacySnapshotPath!.trim()
          : p.join(
              p.dirname(effectiveUserServicesPath),
              DanmakuServiceStore.legacyRuntimeSnapshotFileName,
            );
      final hadUserFile =
          FileSystemEntity.typeSync(effectiveUserServicesPath, followLinks: false) !=
              FileSystemEntityType.notFound;
      final hadLegacyFile =
          FileSystemEntity.typeSync(effectiveLegacyPath, followLinks: false) !=
              FileSystemEntityType.notFound;
      final serviceState = DanmakuServiceStore.loadOrMigrateSync(
        userServicesPath: effectiveUserServicesPath,
        legacySnapshotPath: effectiveLegacyPath,
        fallbackEndpoint: runtimeEndpoint,
        fallbackServers: fallbackPresets,
      );
      resolvedPresets = serviceState.servers;
      final isRuntimeDefault =
          canonicalDanmakuEndpointKey(runtimeEndpoint) ==
              canonicalDanmakuEndpointKey(localSidecar.endpointUrl);
      resolvedEndpoint = (!hadUserFile &&
              !hadLegacyFile &&
              isRuntimeDefault &&
              serviceState.activeEndpoint == localSidecar.endpointUrl &&
              envEndpoint != null)
          ? envEndpoint
          : serviceState.activeEndpoint;
    } else {
      resolvedEndpoint = _firstNonEmpty(<String?>[
            _optionalString(json['danmuApiEndpoint']),
            envEndpoint,
          ]) ??
          localSidecar.endpointUrl;
      resolvedPresets = fallbackPresets;
    }

    return VelaRuntimeConfig(
      ajiRuntimeRoot: normalizePath(runtimeRoot),
      animejanaiConfPath: resolvedConf,
      defaultHwdec: _firstNonEmpty(<String?>[
            _optionalString(json['defaultHwdec']),
            Platform.environment['VELA_HWDEC'],
          ]) ??
          'nvdec',
      defaultMediaDir:
          _firstNonEmpty(<String?>[_optionalString(json['defaultMediaDir'])]) ?? '',
      danmuApiEndpoint: resolvedEndpoint,
      danmakuSourcePresets: resolvedPresets,
      danmuApiLauncherPath: resolvedLauncher,
      mpvTargetPeak: json['mpvTargetPeak'] is int ? json['mpvTargetPeak'] as int : null,
      mpvLogFile: _resolveOptionalPath(
        _firstNonEmpty(<String?>[
          _optionalString(json['mpvLogFile']),
          Platform.environment['VELA_MPV_LOG_FILE'],
        ]),
        confBaseDir,
      ),
      mpvLogLevel: parseMpvLogLevelValue(_firstNonEmpty(<String?>[
        _optionalString(json['mpvLogLevel']),
        Platform.environment['VELA_MPV_LOG_LEVEL'],
      ])),
      sourcePath: source,
      userServicesPath: effectiveUserServicesPath,
    );
  }

  static String _resolveOptionalPath(String? raw, String? baseDir) {
    if (raw == null || raw.trim().isEmpty) return '';
    return _resolveRelativePath(raw.trim(), baseDir);
  }

  static String normalizePath(String input) {
    return input.trim().replaceAll('\\', '/');
  }

  /// Canonical comparison key for danmaku service URLs: scheme and host are
  /// compared case-insensitively while path case is preserved and trailing
  /// slashes are stripped.
  static String canonicalDanmakuEndpointKey(String raw) {
    final cleaned = normalizePath(raw);
    final uri = Uri.tryParse(cleaned);
    if (uri != null && uri.hasScheme && uri.hasAuthority && uri.host.isNotEmpty) {
      final cleanPath = uri.path.replaceFirst(RegExp(r'/+$'), '');
      return uri
          .replace(
            scheme: uri.scheme.toLowerCase(),
            host: uri.host.toLowerCase(),
            path: cleanPath,
          )
          .toString();
    }
    return cleaned.replaceFirst(RegExp(r'/+$'), '');
  }

  static String? _locateConfigFile(
    String? resolvedExecutable,
    String? workingDirectory,
  ) {
    Directory? exeDir;
    try {
      exeDir = File(resolvedExecutable ?? Platform.resolvedExecutable).parent;
    } catch (_) {}
    if (exeDir != null) {
      final besideExecutable = p.join(exeDir.path, fileName);
      if (File(besideExecutable).existsSync()) {
        return normalizePath(besideExecutable);
      }
    }

    String? searchAncestors(Directory dir) {
      for (var depth = 0; depth < 8; depth++) {
        final direct = p.join(dir.path, fileName);
        if (File(direct).existsSync()) return normalizePath(direct);
        final app = p.join(dir.path, 'apps', 'vela_desktop', fileName);
        if (File(app).existsSync()) return normalizePath(app);
        final parent = dir.parent;
        if (parent.path == dir.path) break;
        dir = parent;
      }
      return null;
    }

    final cwd = workingDirectory == null
        ? Directory.current
        : Directory(workingDirectory).absolute;
    return searchAncestors(cwd) ??
        (exeDir == null ? null : searchAncestors(exeDir.parent));
  }

  static String _resolveRelativePath(String raw, String? configDir) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (p.isAbsolute(trimmed)) return normalizePath(trimmed);

    final bases = <String>[
      if (configDir != null && configDir.isNotEmpty) configDir,
      Directory.current.path,
    ];
    for (final base in bases) {
      final found = _findRepoFile(trimmed, base);
      if (found != null) return found;
    }
    return normalizePath(p.normalize(p.join(bases.first, trimmed)));
  }

  static String? _findRepoFile(String relative, String? startDir) {
    var dir = Directory(startDir ?? Directory.current.path).absolute.path;
    for (var depth = 0; depth < 8; depth++) {
      final direct = normalizePath(p.normalize(p.join(dir, relative)));
      if (File(direct).existsSync()) return direct;
      final inApp = normalizePath(
        p.normalize(p.join(dir, 'apps', 'vela_desktop', relative)),
      );
      if (File(inApp).existsSync()) return inApp;
      final parent = Directory(dir).parent.path;
      if (parent == dir) break;
      dir = parent;
    }
    return null;
  }

  /// Parses legacy `url|label` strings and structured preset rows.
  static List<DanmakuSourcePreset> parseDanmakuPresets(Object? raw) =>
      _parsePresets(raw);

  // Accept legacy url|label strings as well as frozen preset rows.
  static List<DanmakuSourcePreset> _parsePresets(Object? raw) {
    final entries = raw is String ? raw.split(',') : raw;
    if (entries is! List<Object?>) return const [localSidecar];
    final rows = <Object?>[];
    for (final entry in entries) {
      if (entry is! String) {
        rows.add(entry);
        continue;
      }
      final parts = entry.split('|');
      final label = parts.length > 1 ? parts[1].trim() : '';
      rows.add({
        'id': 'server-${rows.length}',
        'name': label.isEmpty ? localSidecar.name : label,
        'endpointUrl': normalizePath(parts.first),
      });
    }
    return DanmakuSourcePreset.parse(rows);
  }

  static String? _optionalString(Object? v) => v is String ? v : null;

  static String? _firstNonEmpty(List<String?> values) {
    for (final v in values) {
      if (v != null && v.trim().isNotEmpty) {
        return v.trim();
      }
    }
    return null;
  }

  /// Resolves the target `vela_runtime.json` path for persisting settings.
  String resolvePersistPath({String? resolvedExecutable}) {
    if (sourcePath != null && sourcePath!.trim().isNotEmpty) {
      return sourcePath!.trim();
    }
    final exeDir = File(resolvedExecutable ?? Platform.resolvedExecutable).parent.path;
    return normalizePath(p.join(exeDir, fileName));
  }

  /// Resolves the user-scoped `danmaku_services.json` path under [VelaDataDir].
  static String resolveUserDanmakuServicesPath() =>
      VelaDataDir.current().child(DanmakuServiceStore.userServicesFileName);

  /// Atomically persists user-scoped danmaku services into `danmaku_services.json`.
  static Future<File> persistUserDanmakuServices({
    String? filePath,
    required String activeEndpoint,
    required List<DanmakuSourcePreset> servers,
    String? legacySnapshotPath,
  }) {
    final targetPath = (filePath != null && filePath.trim().isNotEmpty)
        ? filePath.trim()
        : resolveUserDanmakuServicesPath();
    return DanmakuServiceStore.persist(
      filePath: targetPath,
      activeEndpoint: activeEndpoint,
      servers: servers,
      legacySnapshotPath: legacySnapshotPath,
    );
  }

  static final RegExp _controlOrSpace = RegExp(r'[\x00-\x20\x7f\\]');
  static final RegExp _numericHost = RegExp(
    r'^(?:0x[0-9a-f]+|[0-9]+)(?:\.(?:0x[0-9a-f]+|[0-9]+))*$',
    caseSensitive: false,
  );
  static final RegExp _dnsLabel = RegExp(
    r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
  );
  static const List<String> _forbiddenHostSuffixes = <String>[
    '.localhost',
    '.local',
    '.lan',
    '.internal',
    '.home.arpa',
    '.intranet',
    '.arpa',
  ];

  /// Validates a user-supplied external danmaku service endpoint URL.
  ///
  /// Allows public `https://` URLs or explicit loopback `http://127.0.0.1:<port>`
  /// / `http://localhost:<port>` / `http://[::1]:<port>` for local self-hosted
  /// services. Rejects non-loopback plain HTTP, userinfo, control chars,
  /// query/fragment, and private/internal HTTPS hosts.
  static ({bool isValid, String? normalizedUrl, String? errorMessage})
      validateExternalDanmakuServiceUrl(String raw) {
    if (raw.contains('\n') || raw.contains('\r')) {
      return (
        isValid: false,
        normalizedUrl: null,
        errorMessage: '服务地址不能包含空格、反斜杠或控制字符',
      );
    }
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return (isValid: false, normalizedUrl: null, errorMessage: '请输入服务地址');
    }
    if (_controlOrSpace.hasMatch(trimmed)) {
      return (
        isValid: false,
        normalizedUrl: null,
        errorMessage: '服务地址不能包含空格、反斜杠或控制字符',
      );
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasAuthority || uri.host.trim().isEmpty) {
      return (isValid: false, normalizedUrl: null, errorMessage: '请输入合法的服务地址');
    }
    if (uri.userInfo.isNotEmpty || trimmed.contains('@')) {
      return (
        isValid: false,
        normalizedUrl: null,
        errorMessage: '服务地址不允许包含用户名或密码',
      );
    }
    if (uri.hasQuery || uri.hasFragment) {
      return (
        isValid: false,
        normalizedUrl: null,
        errorMessage: '服务地址不能包含查询参数或锚点',
      );
    }
    if (uri.hasPort && (uri.port <= 0 || uri.port > 65535)) {
      return (
        isValid: false,
        normalizedUrl: null,
        errorMessage: '端口必须在 1 到 65535 之间',
      );
    }
    final scheme = uri.scheme.toLowerCase();
    final host = uri.host.toLowerCase().replaceAll(RegExp(r'^\[|\]$'), '');
    final isLoopback = host == '127.0.0.1' || host == 'localhost' || host == '::1';
    if (scheme == 'http') {
      if (!isLoopback) {
        return (
          isValid: false,
          normalizedUrl: null,
          errorMessage: '外置服务必须使用 https:// 协议（仅本机回环地址允许 http://）',
        );
      }
      if (!uri.hasPort) {
        return (
          isValid: false,
          normalizedUrl: null,
          errorMessage: '本机回环服务地址必须显式指定端口',
        );
      }
    } else if (scheme == 'https') {
      if (isLoopback ||
          !host.contains('.') ||
          host.contains(':') ||
          host.length > 253 ||
          InternetAddress.tryParse(host) != null ||
          _numericHost.hasMatch(host) ||
          !host.split('.').every(_dnsLabel.hasMatch) ||
          _forbiddenHostSuffixes.any(host.endsWith)) {
        return (
          isValid: false,
          normalizedUrl: null,
          errorMessage: '出于安全限制，https:// 地址必须是公开域名',
        );
      }
    } else {
      return (
        isValid: false,
        normalizedUrl: null,
        errorMessage: '仅支持 https:// 或本机回环 http:// 协议',
      );
    }
    final cleanPath = uri.path.replaceFirst(RegExp(r'/+$'), '');
    final normalized = uri.replace(scheme: scheme, path: cleanPath).toString();
    return (isValid: true, normalizedUrl: normalized, errorMessage: null);
  }

  /// Persists `danmuApiEndpoint` and `danmuApiServers` into `vela_runtime.json`
  /// while preserving all unrelated keys already on disk.
  static Future<File> persistDanmakuServices({
    required String filePath,
    required String activeEndpoint,
    required List<DanmakuSourcePreset> servers,
  }) async {
    final target = File(filePath);
    final map = <String, dynamic>{};
    String? original;
    try {
      original = await target.readAsString();
      final decoded = jsonDecode(original);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected a runtime configuration object');
      }
      map.addAll(decoded);
    } on PathNotFoundException {
      if (await FileSystemEntity.type(filePath, followLinks: false) !=
          FileSystemEntityType.notFound) {
        rethrow;
      }
    }
    final normalizedActive = normalizePath(activeEndpoint).replaceFirst(RegExp(r'/+$'), '');
    map['danmuApiEndpoint'] = normalizedActive.isEmpty
        ? localSidecar.endpointUrl
        : normalizedActive;
    map['danmuApiServers'] = <Map<String, Object?>>[
      for (final server in servers) if (!server.isDefault) server.toJson(),
    ];
    await target.parent.create(recursive: true);
    final tmp = File('${target.path}.${DateTime.now().microsecondsSinceEpoch}.tmp');
    const encoder = JsonEncoder.withIndent('  ');
    await tmp.create(exclusive: true);
    try {
      await tmp.writeAsString('${encoder.convert(map)}\n', flush: true);
      if (original == null && Platform.isWindows) {
        // A checked rename can still overwrite a file created after the check.
        // MoveFileW publishes the flushed sibling only if the name is free.
        final kernel = DynamicLibrary.open('kernel32.dll');
        try {
          final alloc = kernel.lookupFunction<Pointer<Uint16> Function(Uint32, UintPtr),
              Pointer<Uint16> Function(int, int)>('LocalAlloc');
          final free = kernel.lookupFunction<Pointer<Void> Function(Pointer<Void>),
              Pointer<Void> Function(Pointer<Void>)>('LocalFree');
          final move = kernel.lookupFunction<Int32 Function(Pointer<Uint16>, Pointer<Uint16>),
              int Function(Pointer<Uint16>, Pointer<Uint16>)>('MoveFileW');
          final lastError = kernel.lookupFunction<Uint32 Function(), int Function()>('GetLastError', isLeaf: true);
          final from = p.absolute(tmp.path).codeUnits;
          final to = p.absolute(filePath).codeUnits;
          final size = from.length + to.length + 2;
          final names = alloc(0x40, size * sizeOf<Uint16>());
          if (names == nullptr) throw FileSystemException('Cannot allocate configuration paths', filePath);
          try {
            names.asTypedList(size).setAll(0, [...from, 0, ...to, 0]);
            final destination = names + (from.length + 1);
            for (var attempt = 0; move(names, destination) == 0; attempt++) {
              final code = lastError();
              if (attempt != 0 || !const {5, 32, 33}.contains(code)) {
                throw FileSystemException('Cannot create runtime configuration', filePath, OSError('MoveFileW', code));
              }
              await Future<void>.delayed(const Duration(milliseconds: 35));
            }
          } finally {
            free(names.cast());
          }
        } finally {
          kernel.close();
        }
      } else {
        // Revalidate after the asynchronous flush and again on sharing retry.
        await VersionedFileStore.replaceFlushed(tmp, filePath, checkWrite: () {
          final unchanged = original == null
              ? FileSystemEntity.typeSync(filePath, followLinks: false) == FileSystemEntityType.notFound
              : target.readAsStringSync() == original;
          if (!unchanged) {
            throw FileSystemException('Runtime configuration changed before replacement', filePath);
          }
        });
      }
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
    return target;
  }
}
