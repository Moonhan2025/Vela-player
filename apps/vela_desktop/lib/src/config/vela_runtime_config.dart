import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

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
    this.danmakuRenderer = defaultDanmakuRenderer,
    this.mpvTargetPeak,
    this.mpvLogFile = '',
    this.mpvLogLevel = BackendLogLevel.warn,
    this.danmuServers = const <({String url, String label})>[],
    this.sourcePath,
  });

  static const String fileName = 'vela_runtime.json';
  static const String defaultConfRelativePath =
      'profiles/win-rtx-tensorrt/animejanai.conf';
  static const String defaultDanmuApiEndpoint =
      'http://127.0.0.1:9321/87654321';
  static const String defaultDanmakuRenderer = 'flutter';
  static const String mpvDanmakuRenderer = 'mpv';

  final String ajiRuntimeRoot;
  final String animejanaiConfPath;
  final String defaultHwdec;
  final String defaultMediaDir;
  final String danmuApiEndpoint;
  final String danmuApiLauncherPath;

  /// Ordered danmaku API endpoints (local sidecar first). Populated from the
  /// optional `danmuApiServers` json override, else from the injected
  /// `uosc_danmaku.conf` `api_server` list, else just [danmuApiEndpoint].
  final List<({String url, String label})> danmuServers;

  /// `flutter` (default) draws danmaku on the transparent Flutter overlay;
  /// `mpv` hands rendering to the vendored `uosc_danmaku` mpv script.
  /// Applied at startup, so changing it requires an app restart.
  final String danmakuRenderer;
  final String? sourcePath;

  /// Optional machine-local mpv log mirror for diagnostics/evidence.
  final String mpvLogFile;
  final int? mpvTargetPeak;

  /// Minimum mpv log severity mirrored into the in-app diagnostics and the
  /// media_kit log stream. The `log-file` mirror itself is always verbose.
  final BackendLogLevel mpvLogLevel;

  bool get hasRuntimeRoot => ajiRuntimeRoot.trim().isNotEmpty;

  bool get usesMpvDanmaku => danmakuRenderer == mpvDanmakuRenderer;

  /// `url|label,url|label` spec mirrored into the classic script `api_server`.
  String get danmuApiServersSpec => danmuServers
      .map((server) =>
          server.label.isEmpty ? server.url : '${server.url}|${server.label}')
      .join(',');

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
          json['ajiRuntimeRoot'] as String?,
          Platform.environment['VELA_AJI_ROOT'],
        ]) ??
        '';

    final confBaseDir = source != null ? File(source).parent.path : null;
    final rawConf = _firstNonEmpty(<String?>[
      json['animejanaiConfPath'] as String?,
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
          json['danmuApiLauncherPath'] as String?,
          Platform.environment['VELA_DANMU_API_LAUNCHER'],
        ]) ??
        '';

    final resolvedLauncher = rawLauncher.isNotEmpty
        ? _resolveRelativePath(rawLauncher, confBaseDir)
        : (runtimeRoot.isNotEmpty
            ? normalizePath(p.join(runtimeRoot, 'danmu_api/start_hidden.vbs'))
            : '');

    final resolvedEndpoint = _firstNonEmpty(<String?>[
          json['danmuApiEndpoint'] as String?,
          Platform.environment['VELA_DANMU_API_ENDPOINT'],
        ]) ??
        defaultDanmuApiEndpoint;

    return VelaRuntimeConfig(
      ajiRuntimeRoot: normalizePath(runtimeRoot),
      animejanaiConfPath: resolvedConf,
      defaultHwdec: _firstNonEmpty(<String?>[
            json['defaultHwdec'] as String?,
            Platform.environment['VELA_HWDEC'],
          ]) ??
          'nvdec',
      defaultMediaDir:
          _firstNonEmpty(<String?>[json['defaultMediaDir'] as String?]) ?? '',
      danmuApiEndpoint: resolvedEndpoint,
      danmuServers: _resolveDanmuServers(json, resolvedEndpoint),
      danmuApiLauncherPath: resolvedLauncher,
      danmakuRenderer: _resolveDanmakuRenderer(
        _firstNonEmpty(<String?>[
          json['danmakuRenderer'] as String?,
          Platform.environment['VELA_DANMAKU_RENDERER'],
        ]),
      ),
      mpvTargetPeak: json['mpvTargetPeak'] is int ? json['mpvTargetPeak'] as int : null,
      mpvLogFile: _resolveOptionalPath(
        _firstNonEmpty(<String?>[
          json['mpvLogFile'] as String?,
          Platform.environment['VELA_MPV_LOG_FILE'],
        ]),
        confBaseDir,
      ),
      mpvLogLevel: parseMpvLogLevelValue(_firstNonEmpty(<String?>[
        json['mpvLogLevel'] as String?,
        Platform.environment['VELA_MPV_LOG_LEVEL'],
      ])),
      sourcePath: source,
    );
  }

  static String _resolveOptionalPath(String? raw, String? baseDir) {
    if (raw == null || raw.trim().isEmpty) return '';
    return _resolveRelativePath(raw.trim(), baseDir);
  }

  static String _resolveDanmakuRenderer(String? raw) {
    if (raw != null && raw.trim().toLowerCase() == mpvDanmakuRenderer) {
      return mpvDanmakuRenderer;
    }
    return defaultDanmakuRenderer;
  }

  static String normalizePath(String input) {
    return input.trim().replaceAll('\\', '/');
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

  static List<({String url, String label})> _resolveDanmuServers(
    Map<String, dynamic> json,
    String primaryEndpoint,
  ) {
    var specs = _parseServerSpec(json['danmuApiServers']);
    if (specs.isEmpty) {
      specs = _parseUoscApiServerLine();
    }
    final out = <({String url, String label})>[];
    final seen = <String>{};

    void add(String rawUrl, String rawLabel) {
      final url = normalizePath(rawUrl.trim()).replaceAll(RegExp(r'/+$'), '');
      if (url.isEmpty || !url.toLowerCase().startsWith('http')) return;
      if (!seen.add(url.toLowerCase())) return;
      out.add((
        url: url,
        label: rawLabel.trim().isEmpty ? 'danmu_api' : rawLabel.trim(),
      ));
    }

    add(primaryEndpoint, 'danmu_api');
    for (final spec in specs) {
      add(spec.url, spec.label);
    }
    return out;
  }

  static List<({String url, String label})> _parseServerSpec(Object? raw) {
    final entries = <String>[];
    if (raw is String) {
      entries.addAll(raw.split(','));
    } else if (raw is List<Object?>) {
      entries.addAll(raw.map((value) => '$value'));
    }
    final out = <({String url, String label})>[];
    for (final entry in entries) {
      final trimmed = entry.trim();
      if (trimmed.isEmpty) continue;
      final parts = trimmed.split('|');
      out.add((
        url: parts.first.trim(),
        label: parts.length > 1 ? parts[1].trim() : '',
      ));
    }
    return out;
  }

  /// Reads `api_server=url|label,url|label` from the injected uosc_danmaku
  /// config so both renderers share one server list (弹弹play proxy first,
  /// local sidecar second, exactly like the mpv.net reference).
  static List<({String url, String label})> _parseUoscApiServerLine() {
    final candidates = <String>[];
    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      candidates.add(
        p.join(exeDir, 'portable_config', 'script-opts', 'uosc_danmaku.conf'),
      );
    } catch (_) {
      // resolvedExecutable is unavailable in widget tests.
    }
    final repo = _findRepoFile(
      'packages/danmaku-engine/script-opts/uosc_danmaku.conf',
      Directory.current.path,
    );
    if (repo != null) candidates.add(repo);
    for (final path in candidates) {
      try {
        final file = File(path);
        if (!file.existsSync()) continue;
        for (final line in file.readAsLinesSync()) {
          final trimmed = line.trim();
          if (!trimmed.startsWith('api_server=')) continue;
          return _parseServerSpec(trimmed.substring('api_server='.length));
        }
      } catch (_) {
        // Ignore malformed local overlays.
      }
    }
    return const <({String url, String label})>[];
  }

  static String? _firstNonEmpty(List<String?> values) {
    for (final v in values) {
      if (v != null && v.trim().isNotEmpty) {
        return v.trim();
      }
    }
    return null;
  }
}
