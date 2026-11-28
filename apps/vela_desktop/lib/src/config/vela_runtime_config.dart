import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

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
    this.mpvLogFile = '',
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

  /// `flutter` (default) draws danmaku on the transparent Flutter overlay;
  /// `mpv` hands rendering to the vendored `uosc_danmaku` mpv script.
  /// Applied at startup, so changing it requires an app restart.
  final String danmakuRenderer;
  final String? sourcePath;

  /// Optional machine-local mpv log mirror for diagnostics/evidence.
  final String mpvLogFile;

  bool get hasRuntimeRoot => ajiRuntimeRoot.trim().isNotEmpty;

  bool get usesMpvDanmaku => danmakuRenderer == mpvDanmakuRenderer;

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

  static VelaRuntimeConfig load() {
    String? source;
    Map<String, dynamic> json = const <String, dynamic>{};

    final located = _locateConfigFile();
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
      danmuApiEndpoint: _firstNonEmpty(<String?>[
            json['danmuApiEndpoint'] as String?,
            Platform.environment['VELA_DANMU_API_ENDPOINT'],
          ]) ??
          defaultDanmuApiEndpoint,
      danmuApiLauncherPath: resolvedLauncher,
      danmakuRenderer: _resolveDanmakuRenderer(
        _firstNonEmpty(<String?>[
          json['danmakuRenderer'] as String?,
          Platform.environment['VELA_DANMAKU_RENDERER'],
        ]),
      ),
      mpvLogFile: _resolveOptionalPath(
        _firstNonEmpty(<String?>[
          json['mpvLogFile'] as String?,
          Platform.environment['VELA_MPV_LOG_FILE'],
        ]),
        confBaseDir,
      ),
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

  static String? _locateConfigFile() {
    final candidates = <String>[];
    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      candidates.add(p.join(exeDir, fileName));
    } catch (_) {}

    var dir = Directory.current.absolute.path;
    for (var depth = 0; depth < 8; depth++) {
      candidates.add(p.join(dir, fileName));
      candidates.add(p.join(dir, 'apps', 'vela_desktop', fileName));
      final parent = Directory(dir).parent.path;
      if (parent == dir) break;
      dir = parent;
    }

    for (final candidate in candidates) {
      if (File(candidate).existsSync()) {
        return normalizePath(candidate);
      }
    }
    return null;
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

  static String? _firstNonEmpty(List<String?> values) {
    for (final v in values) {
      if (v != null && v.trim().isNotEmpty) {
        return v.trim();
      }
    }
    return null;
  }
}
