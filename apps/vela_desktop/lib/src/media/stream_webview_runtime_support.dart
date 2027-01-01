import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../config/index.dart' show VelaDataDir;

/// Shared error code emitted when the host lacks Microsoft Edge WebView2 Runtime.
const String kWebViewRuntimeMissingErrorCode = 'webview_runtime_missing';

/// User-facing guidance for missing Microsoft Edge WebView2 Runtime.
const String kWebViewRuntimeMissingHint =
    '未检测到 Microsoft Edge WebView2 运行时，需安装后才能解析该片源';

/// Official Microsoft Edge WebView2 Evergreen Bootstrapper URL (HTTPS only).
const String kWebView2BootstrapperUrl =
    'https://go.microsoft.com/fwlink/p/?LinkId=2124703';

final Uri kWebView2BootstrapperUri = Uri.parse(kWebView2BootstrapperUrl);

/// Plain Dart record shape safe to expose across barrel boundaries without
/// adding new exported class names to locked barrel manifests.
typedef WebView2RuntimeSummary = ({
  bool installed,
  String? version,
  String label,
  String diagnosticsLine,
});

/// Returns true only for Microsoft's official WebView2 Evergreen Bootstrapper URI.
bool isOfficialWebView2InstallerUri(Uri uri) =>
    uri.scheme.toLowerCase() == 'https' &&
    uri.host.toLowerCase() == 'go.microsoft.com' &&
    uri.path == '/fwlink/p/' &&
    uri.queryParameters['LinkId'] == '2124703' &&
    uri.userInfo.isEmpty &&
    !uri.hasFragment &&
    uri.queryParameters.length == 1;

@immutable
final class WebView2RuntimeInfo {
  const WebView2RuntimeInfo({
    required this.installed,
    required this.source,
    this.version,
  });

  final bool installed;
  final String? version;
  final String source;

  String get displayLabel {
    if (source == 'unsupported') return '仅 Windows 需要（当前平台跳过）';
    if (installed) {
      final ver = version?.trim();
      return ver != null && ver.isNotEmpty ? '已安装 $ver' : '已安装';
    }
    return '未安装（点击安装官方运行组件）';
  }

  String get diagnosticsLine {
    if (source == 'unsupported') {
      return 'WebView2 Runtime = unsupported-platform';
    }
    if (installed) {
      final ver = version?.trim();
      final detail = ver != null && ver.isNotEmpty ? ' ($ver)' : '';
      return 'WebView2 Runtime = installed$detail [$source]';
    }
    return 'WebView2 Runtime = missing [$source]';
  }

  WebView2RuntimeSummary toSummary() => (
    installed: installed,
    version: version,
    label: displayLabel,
    diagnosticsLine: diagnosticsLine,
  );
}

final RegExp _dottedVersionPattern = RegExp(r'^\d+(?:\.\d+){1,3}$');
const String _webView2ClientGuid = '{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}';

String? _normalizeVersion(String? raw) {
  final value = raw?.trim() ?? '';
  if (value.isEmpty || !_dottedVersionPattern.hasMatch(value)) return null;
  final parts = value.split('.').map(int.tryParse).toList();
  if (parts.any((part) => part == null) || parts.every((part) => part == 0)) {
    return null;
  }
  return value;
}

int _compareVersions(String a, String b) {
  final left = a.split('.').map(int.parse).toList();
  final right = b.split('.').map(int.parse).toList();
  final count = left.length > right.length ? left.length : right.length;
  for (var i = 0; i < count; i++) {
    final l = i < left.length ? left[i] : 0;
    final r = i < right.length ? right[i] : 0;
    if (l != r) return l.compareTo(r);
  }
  return 0;
}

/// Builds standard Windows Evergreen WebView2 installation roots purely from
/// environment variables (zero hardcoded drive letters or user paths).
List<String> defaultWebView2SearchRoots({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  final roots = <String>[];
  final seen = <String>{};
  for (final key in const <String>[
    'ProgramFiles(x86)',
    'ProgramFiles',
    'LOCALAPPDATA',
  ]) {
    final base = env[key]?.trim();
    if (base == null || base.isEmpty) continue;
    final candidate = p.join(base, 'Microsoft', 'EdgeWebView', 'Application');
    final normalized = candidate.toLowerCase();
    if (seen.add(normalized)) roots.add(candidate);
  }
  return List<String>.unmodifiable(roots);
}

String? _scanFilesystemForWebView2(List<String> roots) {
  String? best;
  for (final rootPath in roots) {
    try {
      final root = Directory(rootPath);
      if (!root.existsSync()) continue;
      for (final entity in root.listSync(followLinks: false)) {
        if (entity is Link) continue;
        final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
        if (type != FileSystemEntityType.directory) continue;
        final version = _normalizeVersion(p.basename(entity.path));
        if (version == null) continue;
        final executable = File(p.join(entity.path, 'msedgewebview2.exe'));
        if (!executable.existsSync()) continue;
        if (best == null || _compareVersions(version, best) > 0) {
          best = version;
        }
      }
    } catch (_) {
      // Ignore inaccessible installation roots; fall back to next root/registry.
    }
  }
  return best;
}

Future<String?> _queryRegistryForWebView2() async {
  const keys = <String>[
    r'HKLM\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\'
        '$_webView2ClientGuid',
    r'HKLM\SOFTWARE\Microsoft\EdgeUpdate\Clients\' '$_webView2ClientGuid',
    r'HKCU\SOFTWARE\Microsoft\EdgeUpdate\Clients\' '$_webView2ClientGuid',
  ];
  final linePattern = RegExp(r'^\s*pv\s+REG_SZ\s+(\S+)\s*$', caseSensitive: false);
  for (final key in keys) {
    try {
      final result = await Process.run(
        'reg',
        <String>['query', key, '/v', 'pv'],
        runInShell: false,
      ).timeout(const Duration(seconds: 2));
      if (result.exitCode != 0) continue;
      final output = result.stdout?.toString() ?? '';
      for (final line in output.split(RegExp(r'\r?\n'))) {
        final match = linePattern.firstMatch(line);
        final version = _normalizeVersion(match?.group(1));
        if (version != null) return version;
      }
    } catch (_) {
      // Fail-open when reg.exe is unavailable or times out.
    }
  }
  return null;
}

/// Detects Microsoft Edge WebView2 Runtime version cleanly on Windows.
///
/// Injectable seams allow unit tests to verify installed, missing, and
/// fallback detection paths without modifying the host system.
Future<WebView2RuntimeInfo> probeWebView2Runtime({
  bool? isWindows,
  Map<String, String>? environment,
  List<String>? searchRoots,
  Future<String?> Function()? registryProbe,
}) async {
  final windows = isWindows ?? Platform.isWindows;
  if (!windows) {
    return const WebView2RuntimeInfo(installed: false, source: 'unsupported');
  }
  final roots =
      searchRoots ?? defaultWebView2SearchRoots(environment: environment);
  final fileVersion = _scanFilesystemForWebView2(roots);
  if (fileVersion != null) {
    return WebView2RuntimeInfo(
      installed: true,
      version: fileVersion,
      source: 'filesystem',
    );
  }
  final regVersion = _normalizeVersion(
    await (registryProbe ?? _queryRegistryForWebView2)(),
  );
  if (regVersion != null) {
    return WebView2RuntimeInfo(
      installed: true,
      version: regVersion,
      source: 'registry',
    );
  }
  return const WebView2RuntimeInfo(installed: false, source: 'none');
}

/// Launches Microsoft's official WebView2 Evergreen Bootstrapper URL via the
/// OS default browser/handler. Zero bundled binaries, HTTPS strictly enforced.
Future<bool> launchWebView2OfficialInstaller({
  Uri? uri,
  bool? isWindows,
  Future<bool> Function(Uri target)? launcher,
}) async {
  final target = uri ?? kWebView2BootstrapperUri;
  if (!isOfficialWebView2InstallerUri(target)) return false;
  if (launcher != null) {
    try {
      return await launcher(target);
    } catch (_) {
      return false;
    }
  }
  if (!(isWindows ?? Platform.isWindows)) return false;
  try {
    await Process.start(
      'rundll32.exe',
      <String>['url.dll,FileProtocolHandler', target.toString()],
      mode: ProcessStartMode.detached,
    );
    return true;
  } catch (_) {
    return false;
  }
}

final RegExp _sniffGuidDirPattern = RegExp(
  r'^webview_sniff_\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}$',
);
final RegExp _sniffGuidPendingPattern = RegExp(
  r'^webview_sniff_\{[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}\.pending$',
);

@immutable
final class WebViewCleanupResult {
  const WebViewCleanupResult({
    this.deletedDirs = 0,
    this.deletedPendingFiles = 0,
    this.skippedRecent = 0,
    this.failed = 0,
  });

  final int deletedDirs;
  final int deletedPendingFiles;
  final int skippedRecent;
  final int failed;
}

bool _isSafeNonLink(String path, FileSystemEntityType expected) {
  try {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    return type == expected;
  } catch (_) {
    return false;
  }
}

DateTime? _modifiedOrNull(String path) {
  try {
    return FileStat.statSync(path).modified;
  } catch (_) {
    return null;
  }
}

/// Removes stale leftover `webview_sniff_{GUID}` directories and `.pending`
/// marker files under [baseDirs] (default: `VelaDataDir` and system temp).
///
/// Strictly matches the exact native GUID naming pattern, skips symlinks and
/// entries newer than [maxAge], and fails open on locked files or OS errors.
Future<WebViewCleanupResult> cleanupStaleWebViewSniffDirs({
  List<Directory>? baseDirs,
  Duration maxAge = const Duration(hours: 6),
  DateTime? now,
}) async {
  final clockNow = now ?? DateTime.now();
  final targets = baseDirs ?? _defaultCleanupBaseDirs();
  var deletedDirs = 0;
  var deletedPending = 0;
  var skippedRecent = 0;
  var failed = 0;
  final visitedRoots = <String>{};

  for (final root in targets) {
    final normalizedRoot = p.normalize(p.absolute(root.path)).toLowerCase();
    if (!visitedRoots.add(normalizedRoot)) continue;
    List<FileSystemEntity> entries;
    try {
      if (!root.existsSync()) continue;
      entries = root.listSync(followLinks: false);
    } catch (_) {
      continue;
    }
    final freshKeys = <String>{};
    for (final entity in entries) {
      if (entity is Link) continue;
      final name = p.basename(entity.path);
      final isDir = _sniffGuidDirPattern.hasMatch(name);
      final isPending = !isDir && _sniffGuidPendingPattern.hasMatch(name);
      if (!isDir && !isPending) continue;
      final key = isDir ? name.toLowerCase() : name.substring(0, name.length - 8).toLowerCase();
      final modified = _modifiedOrNull(entity.path);
      if (modified == null || clockNow.difference(modified) < maxAge) {
        freshKeys.add(key);
      }
    }
    for (final entity in entries) {
      if (entity is Link) continue;
      final name = p.basename(entity.path);
      final isDir = _sniffGuidDirPattern.hasMatch(name);
      final isPending = !isDir && _sniffGuidPendingPattern.hasMatch(name);
      if (!isDir && !isPending) continue;
      final key = isDir ? name.toLowerCase() : name.substring(0, name.length - 8).toLowerCase();
      if (freshKeys.contains(key)) {
        skippedRecent++;
        continue;
      }
      if (isDir) {
        if (!_isSafeNonLink(entity.path, FileSystemEntityType.directory)) {
          continue;
        }
        try {
          await Directory(entity.path).delete(recursive: true);
          deletedDirs++;
        } catch (_) {
          failed++;
        }
      } else {
        if (!_isSafeNonLink(entity.path, FileSystemEntityType.file)) {
          continue;
        }
        try {
          await File(entity.path).delete();
          deletedPending++;
        } catch (_) {
          failed++;
        }
      }
    }
  }
  return WebViewCleanupResult(
    deletedDirs: deletedDirs,
    deletedPendingFiles: deletedPending,
    skippedRecent: skippedRecent,
    failed: failed,
  );
}

List<Directory> _defaultCleanupBaseDirs() {
  final dirs = <Directory>[];
  try {
    dirs.add(Directory(VelaDataDir.current().rootPath));
  } catch (_) {}
  try {
    dirs.add(Directory.systemTemp);
  } catch (_) {}
  return dirs;
}

bool _startupCleanupScheduled = false;

/// Triggers stale `webview_sniff_*` cleanup at most once per process without
/// blocking caller execution.
void scheduleStartupWebViewSniffCleanupOnce() {
  if (_startupCleanupScheduled) return;
  _startupCleanupScheduled = true;
  unawaited(cleanupStaleWebViewSniffDirs().catchError(
    (_) => const WebViewCleanupResult(),
  ));
}

final Stopwatch _diagClock = Stopwatch()..start();
final Queue<String> _sniffDiagEvents = Queue<String>();
const int _maxSniffDiagEvents = 24;
final RegExp _safeDiagCodePattern = RegExp(r'^[A-Za-z0-9_:=(),.-]{1,96}$');
final RegExp _safeOperationPattern = RegExp(r'^[A-Za-z0-9_-]{1,32}$');

/// Records a strictly redacted terminal WebView sniff/capture failure code.
/// Raw URLs, cookies, headers, and arbitrary messages are rejected.
void recordWebViewSniffDiagnostic({
  required String operation,
  required String code,
  int? iframeDepth,
}) {
  final safeOp = _safeOperationPattern.hasMatch(operation) ? operation : 'op';
  final trimmed = code.trim();
  final safeCode =
      _safeDiagCodePattern.hasMatch(trimmed) ? trimmed : 'unknown';
  final depthSuffix =
      iframeDepth != null && iframeDepth >= 0 && iframeDepth <= 3
          ? ':iframe:$iframeDepth'
          : '';
  final entry = '+${_diagClock.elapsedMilliseconds}ms $safeOp=$safeCode$depthSuffix';
  if (_sniffDiagEvents.length == _maxSniffDiagEvents) {
    _sniffDiagEvents.removeFirst();
  }
  _sniffDiagEvents.add(entry);
  debugPrint('[webview] $safeOp=$safeCode$depthSuffix');
}

/// Returns a compact, redacted summary of recent WebView sniff failure codes.
String formatWebViewSniffDiagnostics() =>
    _sniffDiagEvents.isEmpty ? 'none' : _sniffDiagEvents.join(' | ');

/// Clears recorded WebView sniff diagnostics (for unit tests only).
@visibleForTesting
void clearWebViewSniffDiagnosticsForTesting() {
  _sniffDiagEvents.clear();
  _diagClock.reset();
}
