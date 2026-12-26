import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../config/vela_runtime_config.dart';
import 'installer_update_state.dart';
import 'windows_update_scripts.dart';

const _applicationName = 'vela_desktop.exe';
const _uninstallKey = r'HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\Vela';

/// Either installed evidence on its own is ambiguous. Never choose the
/// portable destructive path when the registry or the uninstaller disagrees.
UpdateInstallMode detectWindowsInstallMode({
  required String executableDirectory,
  required Iterable<String> registeredDirectories,
  required bool hasUninstaller,
}) {
  String normalize(String path) {
    final absolute = p.windows.normalize(path.trim());
    return absolute.replaceFirst(RegExp(r'[\\/]+$'), '').toLowerCase();
  }
  final current = normalize(executableDirectory);
  final registered = registeredDirectories.any(
    (path) => p.windows.isAbsolute(path.trim()) && normalize(path) == current,
  );
  if (registered != hasUninstaller) {
    throw const FormatException('安装登记与卸载程序不一致，无法安全识别当前安装形态');
  }
  return registered ? UpdateInstallMode.installer : UpdateInstallMode.portable;
}

class InstallerPreflightFailure extends FormatException {
  const InstallerPreflightFailure(this.reason) : super(reason);
  final String reason;
}

typedef WindowsUpdatePlan = ({String script, String path, bool installer, String? approval});

class WindowsUpdateHandoff {
  WindowsUpdateHandoff({
    String? dataRoot,
    String? executablePath,
    int? ownerPid,
    this.powerShell,
    this.waitTimeout = const Duration(seconds: 15),
    Future<List<String>> Function()? readInstallLocations,
    this._readProtectedPaths,
  }) : dataRoot = dataRoot ?? VelaDataDir.current().rootPath,
       _executablePathOverride = executablePath,
       ownerPid = ownerPid ?? pid,
       _readInstallLocations = readInstallLocations ?? _queryInstallLocations;

  final String dataRoot;
  final String? _executablePathOverride;
  late final String executablePath =
      _executablePathOverride ?? Platform.resolvedExecutable;
  final int ownerPid;
  final String? powerShell;
  final Duration waitTimeout;
  final Future<List<String>> Function() _readInstallLocations;
  final Future<List<String>> Function()? _readProtectedPaths;

  Directory get updates => Directory(p.join(dataRoot, 'updates'));

  // TokenElevation (20) on the process token, independent of account SID.
  bool get processElevated {
    if (!Platform.isWindows) return false;
    final kernel = ffi.DynamicLibrary.open('kernel32.dll');
    final alloc = kernel.lookupFunction<
        ffi.Pointer<ffi.Uint32> Function(ffi.Uint32, ffi.IntPtr),
        ffi.Pointer<ffi.Uint32> Function(int, int)>('LocalAlloc');
    final free = kernel.lookupFunction<
        ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>),
        ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>)>('LocalFree');
    final query = ffi.DynamicLibrary.open('advapi32.dll').lookupFunction<
        ffi.Int32 Function(ffi.IntPtr, ffi.Int32, ffi.Pointer<ffi.Uint32>,
            ffi.Uint32, ffi.Pointer<ffi.Uint32>),
        int Function(int, int, ffi.Pointer<ffi.Uint32>, int,
            ffi.Pointer<ffi.Uint32>)>('GetTokenInformation');
    final buffer = alloc(0, 8);
    if (buffer == ffi.nullptr) throw const InstallerPreflightFailure('tokenUnknown');
    try {
      // GetCurrentProcessToken() is the pseudo-handle -4, never CloseHandle.
      if (query(-4, 20, buffer, 4, buffer + 1) == 0 || buffer[1] != 4) {
        throw const InstallerPreflightFailure('tokenUnknown');
      }
      return buffer.value != 0;
    } finally {
      free(buffer.cast());
    }
  }

  void requireNormalToken() {
    if (processElevated) throw const InstallerPreflightFailure('playerElevated');
  }

  Future<UpdateInstallMode> detectMode() async {
    final target = await _applicationDirectory();
    final data = await _canonical(dataRoot);
    if (p.equals(target, data) || p.isWithin(target, data) || p.isWithin(data, target)) {
      throw const InstallerPreflightFailure('protected');
    }
    final uninstaller = await Directory(target).list(followLinks: false).any(
      (entry) => entry is File &&
          RegExp(r'^(?:uninstall.*|uninst)\.exe$', caseSensitive: false)
              .hasMatch(p.basename(entry.path)),
    );
    final locations = await _readInstallLocations();
    return detectWindowsInstallMode(
      executableDirectory: target,
      registeredDirectories: <String>[
        for (final location in locations)
          if (p.isAbsolute(location.trim())) await _canonical(location),
      ],
      hasUninstaller: uninstaller,
    );
  }

  Future<Directory> openWorkspaceRoot() async {
    final data = await _canonical(dataRoot);
    final path = await _canonical(updates.path);
    if (!p.equals(path, p.join(data, 'updates'))) {
      throw const FormatException('更新目录必须位于 VelaDataDir 内');
    }
    return Directory(path).create(recursive: true);
  }

  Future<Directory> openDownloadCache(String digest) async {
    final root = await openWorkspaceRoot();
    final path = p.join(root.path, 'downloads', digest);
    if (!p.isWithin(root.path, path) || !p.equals(path, await _canonical(path))) {
      throw const FormatException('更新缓存必须位于 VelaDataDir 内');
    }
    return Directory(path).create(recursive: true);
  }

  Future<String> _applicationDirectory() async {
    if (!Platform.isWindows || p.basename(executablePath).toLowerCase() != _applicationName) {
      throw const FormatException('应用内安装仅支持打包的 Windows 版 Vela');
    }
    final resolved = await File(executablePath).resolveSymbolicLinks();
    if (p.basename(resolved).toLowerCase() != _applicationName) {
      throw const FormatException('无法确认 Vela 可执行文件的位置');
    }
    return p.dirname(resolved);
  }

  /// Extraction processes an archive only inside its private workspace.
  Future<Directory> stageZip(File zip, Directory work) async {
    requireNormalToken();
    final staging = await Directory(p.join(work.path, 'stage')).create();
    final script = await File(p.join(work.path, 'extract.ps1'))
        .writeAsString('\uFEFF$extractUpdateZipScript', flush: true);
    await _runChecked(script.path, [
      '-Archive', zip.absolute.path,
      '-Destination', staging.absolute.path,
    ], '便携包解压失败', timeout: const Duration(minutes: 5));
    final entries = await staging.list(followLinks: false).toList();
    final root = entries.length == 1 && entries.single is Directory
        ? entries.single as Directory
        : staging;
    final config = File(p.join(root.path, VelaRuntimeConfig.fileName));
    if (!await File(p.join(root.path, _applicationName)).exists() ||
        !await config.exists()) {
      throw const FormatException('便携包缺少 vela_desktop.exe 或 vela_runtime.json');
    }
    final settings = jsonDecode(await config.readAsString());
    if (settings is! Map<String, Object?>) {
      throw const FormatException('vela_runtime.json 必须是 JSON 对象');
    }
    for (final key in [
      'ajiRuntimeRoot', 'animejanaiConfPath', 'defaultMediaDir',
      'danmuApiLauncherPath', 'mpvLogFile',
    ]) {
      final value = settings[key];
      if (value == null) continue;
      if (value is! String || !_isRelativeRuntimePath(value)) {
        throw FormatException('vela_runtime.json 的 $key 必须使用包内相对路径');
      }
    }
    return root;
  }

  static bool _isRelativeRuntimePath(String raw) {
    final path = raw.trim().replaceAll(r'\', '/');
    return !path.startsWith('/') && !path.contains(':') &&
        !path.contains('\x00') && !path.contains('%') &&
        !path.split('/').contains('..');
  }

  /// Checks the final target again before any playback resources are closed.
  Future<WindowsUpdatePlan> prepare({
    required UpdateInstallMode mode,
    required Directory work,
    required String payloadPath,
    required String expectedSha256,
    bool elevated = false,
  }) async {
    requireNormalToken();
    final installer = mode == UpdateInstallMode.installer;
    if (elevated && (!installer ||
        !p.equals(payloadPath, p.join(work.path, 'update.exe')) ||
        !p.equals(await _canonical(payloadPath), p.absolute(payloadPath)) ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(expectedSha256))) {
      throw const InstallerPreflightFailure('unsafeTarget');
    }
    if (installer) {
      if (!await File(executablePath).exists()) {
        throw const InstallerPreflightFailure('targetMissing');
      }
      if (!p.equals(p.dirname(p.normalize(p.absolute(executablePath))), await _applicationDirectory())) {
        throw const InstallerPreflightFailure('unsafeTarget');
      }
      try {
        if (await detectMode() != mode) throw const InstallerPreflightFailure('targetChanged');
      } on InstallerPreflightFailure {
        rethrow;
      } on FormatException {
        throw const InstallerPreflightFailure('targetChanged');
      }
    } else if (await detectMode() != mode) {
      throw const FormatException('当前安装形态已变更，请重新选择更新包');
    }
    final target = await _applicationDirectory();
    final data = await _canonical(dataRoot);
    final protected = await _readProtectedPaths?.call() ?? const <String>[];
    if (mode == UpdateInstallMode.portable) {
      await File(p.join(work.path, 'extract.ps1'))
          .writeAsString('\uFEFF$extractUpdateZipScript', flush: true);
    }
    final encoded = jsonEncode({
        'mode': mode.name,
        if (elevated)
          'previousSha256': (await sha256.bind(File(executablePath).openRead()).first).toString(),
        'target': target,
        'data': data,
        'work': await work.resolveSymbolicLinks(),
        'payload': await _canonical(payloadPath),
        'sha256': expectedSha256,
        'ownerPid': ownerPid,
        'waitMs': waitTimeout.inMilliseconds.clamp(1, 15000),
        'protected': <String>{
          data,
          for (final path in protected)
            if (path.trim().isNotEmpty) await _canonical(path),
        }.toList(),
      });
    final plan = await File(p.join(work.path, 'handoff.json')).writeAsString(encoded, flush: true);
    final script = await File(p.join(work.path, 'handoff.ps1'))
        .writeAsString('\uFEFF$windowsUpdateHandoffScript', flush: true);
    final prepared = (
      script: await script.resolveSymbolicLinks(),
      path: await plan.resolveSymbolicLinks(),
      installer: installer,
      // Never enable runas based on a mutable workspace flag.
      approval: elevated ? sha256.convert(utf8.encode(encoded)).toString() : null,
    );
    await _runChecked(prepared.script, [..._arguments(prepared), '-Validate'],
        '更新交接预检失败', timeout: const Duration(seconds: 30));
    return prepared;
  }

  Future<Process> start(
    WindowsUpdatePlan plan, {
    ProcessStartMode mode = ProcessStartMode.detached,
  }) async {
    requireNormalToken();
    if (mode == ProcessStartMode.detached) {
      return _runChecked(
        plan.script, [..._arguments(plan), '-Launch'], '无法启动独立更新助手',
        timeout: const Duration(seconds: 10),
      );
    }
    return _start(plan.script, _arguments(plan), mode: mode);
  }

  static List<String> _arguments(WindowsUpdatePlan plan) => [
    '-Plan', plan.path, if (plan.installer) '-Installer',
    if (plan.approval case final digest?) ...['-Approval', digest],
  ];

  Future<Process> _runChecked(
    String script,
    List<String> arguments,
    String message, {
    required Duration timeout,
  }) async {
    final process = await _start(script, arguments);
    final stdout = process.stdout.drain<void>();
    final stderr = const Utf8Decoder(allowMalformed: true).bind(process.stderr).join();
    final exitCode = await process.exitCode.timeout(timeout, onTimeout: () async {
      process.kill();
      await process.exitCode;
      throw FormatException('$message（超时）');
    });
    await stdout;
    final detail = (await stderr).trim();
    if (exitCode != 0) {
      if (detail == 'playerElevated' || detail == 'tokenUnknown' ||
          (arguments.contains('-Installer') && installerIssue(detail) != null)) {
        throw InstallerPreflightFailure(detail);
      }
      final reason = switch (detail) {
        'checksum' => 'SHA-256 校验失败',
        'protected' => '应用目录与受保护的数据目录重叠',
        _ => '更新助手退出码 $exitCode',
      };
      throw FormatException('$message（$reason）');
    }
    return process;
  }

  Future<Process> _start(
    String script,
    List<String> arguments, {
    ProcessStartMode mode = ProcessStartMode.normal,
  }) async {
    final env = Platform.environment;
    final windows = env['SystemRoot'] ?? env['WINDIR'];
    for (final host in <String>{
      ?powerShell,
      if (windows != null)
        p.join(windows, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe'),
    }) {
      try {
        return await Process.start(
          host,
          [
            '-NoLogo', '-NoProfile', '-NonInteractive',
            if (mode == ProcessStartMode.normal) ...['-WindowStyle', 'Hidden'],
            '-ExecutionPolicy', 'Bypass', '-File', script, ...arguments,
          ],
          // The helper must not inherit a cwd inside the directory it renames.
          workingDirectory: updates.absolute.path,
          mode: mode,
        );
      } on ProcessException {
        // The Store alias can exist while native CreateProcess rejects it.
        continue;
      }
    }
    throw const FormatException('无法启动 Windows 更新助手');
  }

  static Future<String> _canonical(String raw) async {
    final absolute = p.normalize(p.absolute(raw.trim()));
    try {
      return await File(absolute).resolveSymbolicLinks();
    } on FileSystemException {
      // A missing protected child still needs its existing parent resolved.
      final parent = p.dirname(absolute);
      if (parent == absolute || parent == '.') return absolute;
      return p.join(await _canonical(parent), p.basename(absolute));
    }
  }

  static Future<List<String>> _queryInstallLocations() async {
    final results = await Future.wait([
      for (final view in ['64', '32'])
        Process.run('reg.exe', ['query', _uninstallKey, '/v', 'InstallLocation', '/reg:$view']),
    ]);
    final pattern = RegExp(r'^\s*InstallLocation\s+REG_(?:EXPAND_)?SZ\s+(.+)$',
        multiLine: true, caseSensitive: false);
    return [
      for (final result in results)
        if (result.exitCode == 0)
          for (final match in pattern.allMatches(result.stdout as String))
            match.group(1)!.trim(),
    ];
  }
}
