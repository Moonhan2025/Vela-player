import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart' show VelaRuntimeConfig;
import 'package:vela_desktop/src/update/installer_update_state.dart';
import 'package:vela_desktop/src/update/windows_update_handoff.dart';
import 'package:vela_desktop/src/update/windows_update_scripts.dart';

void main() {
  test('Windows mode requires registry and uninstaller agreement', () {
    const target = r'\\server\Programs\Vela';
    const matching = [r'\\SERVER\programs\VELA\'];
    expect(
      detectWindowsInstallMode(
        executableDirectory: target, registeredDirectories: matching,
        hasUninstaller: true,
      ),
      UpdateInstallMode.installer,
    );
    expect(
      detectWindowsInstallMode(
        executableDirectory: target, registeredDirectories: [r'\\server\Other'],
        hasUninstaller: false,
      ),
      UpdateInstallMode.portable,
    );
    for (final marker in [true, false]) {
      expect(
        () => detectWindowsInstallMode(
          executableDirectory: target,
          registeredDirectories: marker ? [] : matching,
          hasUninstaller: marker,
        ),
        throwsFormatException,
      );
    }
  });

  late Directory sandbox;
  late Directory data;
  late Directory target;
  late Directory work;
  late File log;

  WindowsUpdateHandoff bridge({int? ownerPid, Duration? timeout, String? byor}) =>
      WindowsUpdateHandoff(
        dataRoot: data.path, executablePath: p.join(target.path, 'vela_desktop.exe'),
        ownerPid: ownerPid, waitTimeout: timeout ?? const Duration(seconds: 15),
        readInstallLocations: () async => [],
        readProtectedPaths: () async => [?byor],
      );

  setUp(() async {
    sandbox = await Directory.current.createTemp("test '包 [update] & ");
    addTearDown(() => sandbox.delete(recursive: true));
    data = await Directory(p.join(sandbox.path, 'VelaData')).create();
    target = await Directory(p.join(sandbox.path, 'Portable')).create();
    final updates = await bridge().updates.create();
    work = await updates.createTemp('work-');
    log = File(p.join(updates.path, 'handoff.log'));
  });

  test('stages both flat and single-wrapper portable ZIP layouts', () async {
    for (final prefix in ['', 'Vela/']) {
      final scratch = await bridge().updates.createTemp('zip-');
      final zip = await _fixtureZip(scratch, {
        '$prefix' 'vela_desktop.exe': 'binary fixture',
        '$prefix' 'vela_runtime.json': '{"danmuApiLauncherPath":"danmu_api/start_hidden.vbs"}',
      });
      final staged = await bridge().stageZip(zip, scratch);
      expect(await File(p.join(staged.path, 'vela_desktop.exe')).readAsString(), 'binary fixture');
      expect(p.basename(staged.path), prefix.isEmpty ? 'stage' : 'Vela');
    }
  });

  test('rejects traversals, absolute paths, streams, linked and case-alias entries', () async {
    for (final entries in [
      {'../escaped.txt': 'traversal'},
      {r'folder\..\escaped.txt': 'traversal'},
      {'/rooted.txt': 'absolute'},
      {r'\\server\rooted.txt': 'absolute'},
      {'data/item.txt:stream': 'stream'},
      {'CON.txt': 'device'},
      {'data/thing.': 'alias'},
      {'one.txt': '', 'ONE.TXT': ''},
      {'linked.txt': 'symlink'},
    ]) {
      final scratch = await bridge().updates.createTemp('zip-');
      final zip = await _fixtureZip(scratch, entries);
      await expectLater(bridge().stageZip(zip, scratch), throwsFormatException);
      expect(await File(p.join(scratch.path, 'escaped.txt')).exists(), isFalse);
      expect(await Directory(p.join(scratch.path, 'stage')).list().isEmpty, isTrue);
    }
  });

  test('rejects missing or unsafe runtime config', () async {
    for (final config in [null, '[]', '{"ajiRuntimeRoot":"../external"}',
        '{"mpvLogFile":"/absolute"}', '{"defaultMediaDir":123}']) {
      final scratch = await bridge().updates.createTemp('zip-');
      final zip = await _fixtureZip(scratch, {
        'vela_desktop.exe': 'fixture',
        'vela_runtime.json': ?config,
      });
      await expectLater(bridge().stageZip(zip, scratch), throwsFormatException);
    }
  });

  test('a ZIP file cannot also be an ancestor of another entry', () async {
    final zip = await _fixtureZip(work, {
      'data': 'file',
      'DATA/child.txt': 'cannot be extracted below a file',
    });
    await expectLater(bridge().stageZip(zip, work), throwsFormatException);
    expect(await Directory(p.join(work.path, 'stage')).list().toList(), isEmpty);
  });

  test('an unreadable handoff plan still publishes the retained installer failure', () async {
    final windows = await _installerBridge(data, target);
    final updates = windows.updates;
    final state = InstallerUpdateState(updates);
    final setup = await _systemTool('ping.exe').copy(p.join(work.path, 'update.exe'));
    final plan = await _prepareInstaller(windows, work, setup);
    await state.begin(work);
    await File(plan.path).writeAsString('{');

    final result = await _collect(await windows.start(plan, mode: ProcessStartMode.normal));
    expect(result.code, 1);
    final failure = await InstallerUpdateState(updates).read();
    expect(failure?.summary, contains('无法交接安装程序'));
    expect(failure?.directory.path, work.path);
    expect(await setup.exists(), isTrue);
  });

  test('installer cancel and failure both persist a safe directory reference', () async {
    final windows = await _installerBridge(data, target);
    for (final (tool, code, message) in [
      ('ping.exe', 1, '安装已取消'),
      ('where.exe', 2, '安装失败（退出码 2）'),
    ]) {
      final attempt = await windows.updates.createTemp('work-');
      final setup = await _systemTool(tool).copy(p.join(attempt.path, 'update.exe'));
      final plan = await _prepareInstaller(windows, attempt, setup);
      await InstallerUpdateState(windows.updates).begin(attempt);

      await windows.start(plan);
      await _waitForLog(log, 'Installer finished (exit code $code)');
      final reloaded = await InstallerUpdateState(windows.updates).read();
      expect(reloaded?.summary, contains(message));
      expect(reloaded?.summary, contains('updates/${p.basename(attempt.path)}'));
      expect(reloaded?.summary, isNot(contains(sandbox.path)));
      expect(reloaded?.directory.path, attempt.path);
      expect(await setup.exists(), isTrue);
      expect(await _version(target), 'old');
    }
    final output = await log.readAsString();
    expect(output, contains('Installer finished (exit code 1)'));
    expect(output, contains('Installer finished (exit code 2)'));
    expect(output, isNot(contains(sandbox.path)));
  });

  test('real portable handoff waits for the owner and sidecar, then preserves VelaDataDir', () async {
    await _makeApp(target, version: 'old', exe: _systemTool('ping.exe'));
    final stage = await Directory(p.join(work.path, 'stage')).create();
    await _makeApp(stage, version: 'new', exe: _systemTool('whoami.exe'));
    final sidecarDir = await Directory(p.join(target.path, 'danmu_api')).create();
    final sidecarBin = await _systemTool('ping.exe').copy(p.join(sidecarDir.path, 'node.exe'));
    final sidecar = await _startSleeper(sidecarBin.path);
    final externalBin = await _systemTool('ping.exe').copy(p.join(sandbox.path, 'node.exe'));
    final external = await _startSleeper(externalBin.path);
    var externalExited = false;
    unawaited(external.exitCode.then<void>((_) { externalExited = true; }));
    final owner = await _startSleeper(p.join(target.path, 'vela_desktop.exe'));
    final byor = await Directory(p.join(sandbox.path, 'BYOR')).create();
    final protectedFiles = await _writeProtected(data, byor);
    final windows = bridge(ownerPid: owner.pid, byor: byor.path);
    final plan = await _preparePortable(windows, work, stage);
    final helper = await windows.start(plan, mode: ProcessStartMode.normal);
    final outcome = _collect(helper);
    await _waitForLog(log, 'Waiting for Vela');
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(await _version(target), 'old');
    owner.kill();
    await owner.exitCode;
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(await _version(target), 'old');
    sidecar.kill();
    await sidecar.exitCode;

    final result = await outcome;
    expect(result.code, 0, reason: result.stderr);
    expect(await _version(target), 'new');
    expect(await File(p.join(target.path, 'sqlite3.dll')).readAsString(), 'new');
    expect(await log.readAsString(), contains('Portable update installed (PID '));
    expect(await work.exists(), isFalse);
    expect(await _backups(sandbox), isEmpty);
    expect(externalExited, isFalse);
    await _expectPreserved(protectedFiles);
  });

  test('real launch failure rolls back every old file and starts the old executable', () async {
    await _makeApp(target, version: 'old', exe: _systemTool('where.exe'));
    final stage = await Directory(p.join(work.path, 'stage')).create();
    await _makeApp(stage, version: 'new');
    await File(p.join(stage.path, 'data', 'new-only')).writeAsString('new');
    final byor = await Directory(p.join(sandbox.path, 'BYOR')).create();
    final protectedFiles = await _writeProtected(data, byor);
    final before = await _treeSnapshot(target);
    final exitedOwner = await Process.start(_systemTool('where.exe').path, []);
    await _collect(exitedOwner);
    final windows = bridge(ownerPid: exitedOwner.pid, byor: byor.path);
    final plan = await _preparePortable(windows, work, stage);
    final result = await _collect(await windows.start(plan, mode: ProcessStartMode.normal));
    expect(result.code, 1, reason: result.stderr);
    expect(await _treeSnapshot(target), before);
    expect(await _backups(sandbox), isEmpty);
    final output = await log.readAsString();
    expect(output, contains('Handoff failed:'));
    expect(output, contains('Previous version restarted (PID '));
    expect(output, isNot(contains('Portable update installed')));
    await _expectPreserved(protectedFiles);
  });

  test('live owner timeout leaves target untouched and records the reason', () async {
    await _makeApp(target, version: 'old', exe: _systemTool('ping.exe'));
    final stage = await Directory(p.join(work.path, 'stage')).create();
    await _makeApp(stage, version: 'new', exe: _systemTool('where.exe'));
    final owner = await _startSleeper(p.join(target.path, 'vela_desktop.exe'));
    final windows = bridge(ownerPid: owner.pid, timeout: const Duration(minutes: 1));
    final plan = await _preparePortable(windows, work, stage);
    final planFile = File(plan.path);
    final planJson = jsonDecode(await planFile.readAsString()) as Map<String, Object?>;
    expect(planJson['waitMs'], 15000);
    // Independently exercise the upper bound inside the helper.
    await planFile.writeAsString(jsonEncode(planJson..['waitMs'] = 60000));

    final timer = Stopwatch()..start();
    final result = await _collect(await windows.start(plan, mode: ProcessStartMode.normal));
    expect(timer.elapsedMilliseconds, inInclusiveRange(14000, 24000));
    expect(result.code, 1, reason: result.stderr);
    expect(await _version(target), 'old');
    expect(await _backups(sandbox), isEmpty);
    expect(await log.readAsString(), contains('Timed out waiting'));
  });

  test('a package changed after preflight fails before portable directory replacement', () async {
    await _makeApp(target, version: 'old', exe: _systemTool('where.exe'));
    final before = await _treeSnapshot(target);
    final stage = await Directory(p.join(work.path, 'candidate')).create();
    await _makeApp(stage, version: 'new', exe: _systemTool('whoami.exe'));
    final retired = await Process.start(_systemTool('where.exe').path, []);
    await _collect(retired);
    final windows = bridge(ownerPid: retired.pid);
    final plan = await _preparePortable(windows, work, stage);
    await File(p.join(work.path, 'test.zip')).writeAsString('changed');

    final result = await _collect(await windows.start(plan, mode: ProcessStartMode.normal));
    expect(result.code, 1);
    expect(await _treeSnapshot(target), before);
    expect(await _backups(sandbox), isEmpty);
    final output = await log.readAsString();
    expect(output, contains('SHA-256 verification failed'));
    expect(output, isNot(contains(sandbox.path)));
  });

  test('a process holding the portable directory open leaves every old file in place', () async {
    await _makeApp(target, version: 'old', exe: _systemTool('where.exe'));
    final before = await _treeSnapshot(target);
    final stage = await Directory(p.join(work.path, 'candidate')).create();
    await _makeApp(stage, version: 'new', exe: _systemTool('whoami.exe'));
    final retired = await Process.start(_systemTool('where.exe').path, []);
    await _collect(retired);
    final windows = bridge(ownerPid: retired.pid);
    final plan = await _preparePortable(windows, work, stage);
    final lockingProcess = await _startSleeper(_systemTool('ping.exe').path, workingDirectory: target.path);

    final result = await _collect(await windows.start(plan, mode: ProcessStartMode.normal));
    expect(result.code, 1, reason: result.stderr);
    expect(await _treeSnapshot(target), before);
    expect(await _backups(sandbox), isEmpty);
    lockingProcess.kill();
    await lockingProcess.exitCode;
  });

  for (final unknown in [false, true]) {
    test('portable preflight with legacy target and unknown entry = $unknown', () async {
      await _makeApp(target, version: 'old', exe: _systemTool('where.exe'));
      await File(p.join(target.path, 'sqlite3.dll')).delete();
      final stage = await Directory(p.join(work.path, 'stage')).create();
      await _makeApp(stage, version: 'new', exe: _systemTool('where.exe'));
      if (unknown) {
        await File(p.join(target.path, 'user.dll')).writeAsString('private');
        await expectLater(_preparePortable(bridge(), work, stage), throwsFormatException);
      } else {
        await _preparePortable(bridge(), work, stage);
      }
      expect(await _version(target), 'old');
    });
  }

  for (final extra in ['clean', 'driver log', 'private file']) {
    test('portable preflight preserves target with $extra', () async {
      await _makeApp(target, version: 'old', exe: _systemTool('where.exe'));
      final stage = await Directory(p.join(work.path, 'candidate')).create();
      await _makeApp(stage, version: 'new', exe: _systemTool('where.exe'));
      if (extra != 'clean') {
        final logs = await Directory(p.join(target.path, 'NVIDIA Corporation')).create();
        await File(p.join(logs.path, 'driver.log')).writeAsString('synthetic');
        if (extra == 'private file') await File(p.join(logs.path, 'notes.txt')).writeAsString('private');
      }
      final before = await _treeSnapshot(target);
      final plan = _preparePortable(bridge(), work, stage);
      if (extra == 'clean') {
        await plan;
      } else {
        await expectLater(plan, throwsA(isA<FormatException>().having(
          (e) => e.message, 'message', contains('更新交接预检失败'),
        )));
      }
      expect(await _treeSnapshot(target), before);
      expect(await _backups(sandbox), isEmpty);
    });
  }

  test('preflight blocks a target containing a configured BYOR directory', () async {
    await _makeApp(target, version: 'old', exe: _systemTool('where.exe'));
    final stage = await Directory(p.join(work.path, 'stage')).create();
    await _makeApp(stage, version: 'new', exe: _systemTool('where.exe'));
    final byor = await Directory(p.join(target.path, 'data', 'BYOR')).create();
    await expectLater(
      _preparePortable(bridge(byor: byor.path), work, stage),
      throwsA(isA<FormatException>().having(
        (failure) => failure.message, 'message', contains('受保护的数据目录重叠'),
      )),
    );
    expect(await _version(target), 'old');
  });

  test('silent /S installer exit 0 skips installer.result, relaunches app, and cleans work', () async {
    expect(windowsUpdateHandoffScript, contains("Start-UpdateProgram \$payload \$work '/S'"));
    final windows = await _installerBridge(data, target);
    // Use whoami.exe as the installed target app so relaunch exits 0 within 1500ms.
    await _systemTool('whoami.exe').copy(p.join(target.path, 'vela_desktop.exe'));
    final setup = await _systemTool('attrib.exe').copy(p.join(work.path, 'update.exe'));
    final plan = await _prepareInstaller(windows, work, setup);
    await InstallerUpdateState(windows.updates).begin(work);

    final result = await _collect(await windows.start(plan, mode: ProcessStartMode.normal));
    expect(result.code, 0, reason: result.stderr);
    expect(await File(p.join(work.path, 'installer.result')).exists(), isFalse);
    expect(await work.exists(), isFalse);
    expect(await InstallerUpdateState(windows.updates).read(), isNull);
    final output = await log.readAsString();
    expect(output, contains('Installer finished (exit code 0)'));
    expect(output, contains('Installer update installed (PID '));
  });

  test('silent /S installer relaunch failure writes relaunch result and retains workspace', () async {
    final windows = await _installerBridge(data, target);
    // target/vela_desktop.exe is where.exe (exits 2 within 1500ms -> relaunch failure).
    final setup = await _systemTool('attrib.exe').copy(p.join(work.path, 'update.exe'));
    final plan = await _prepareInstaller(windows, work, setup);
    await InstallerUpdateState(windows.updates).begin(work);

    final result = await _collect(await windows.start(plan, mode: ProcessStartMode.normal));
    expect(result.code, 1);
    expect(result.stderr.trim(), 'relaunch');
    expect(await File(p.join(work.path, 'installer.result')).readAsString(), 'relaunch');
    expect(await setup.exists(), isTrue);
    final reloaded = await InstallerUpdateState(windows.updates).read();
    expect(reloaded?.summary, contains('安装已完成，但自动重启新版本失败'));
    expect(reloaded?.directory.path, work.path);
  });

  test('portable update snapshots legacy danmaku services for migration and keeps new runtime paths', () async {
    await _makeApp(target, version: 'old', exe: _systemTool('whoami.exe'));
    final oldRuntime = File(p.join(target.path, 'vela_runtime.json'));
    const customUrl = 'https://portable-custom.example.com';
    await oldRuntime.writeAsString(jsonEncode(<String, Object?>{
      'danmuApiLauncherPath': 'danmu_api/old_start.vbs',
      'danmuApiEndpoint': customUrl,
      'danmuApiServers': <Object?>[
        <String, Object?>{
          'id': 'external-1',
          'name': '便携自建节点',
          'endpointUrl': customUrl,
          'enabled': true,
          'type': 'remote',
        },
      ],
    }));
    final stage = await Directory(p.join(work.path, 'stage')).create();
    await _makeApp(stage, version: 'new', exe: _systemTool('whoami.exe'));
    await File(p.join(stage.path, 'vela_runtime.json')).writeAsString(jsonEncode(<String, Object?>{
      'danmuApiLauncherPath': 'danmu_api/new_start.vbs',
      'danmuApiEndpoint': const DanmakuSourcePreset.localSidecar().endpointUrl,
      'danmuApiServers': <Object?>[],
    }));
    final retired = await Process.start(_systemTool('where.exe').path, []);
    await _collect(retired);
    final windows = bridge(ownerPid: retired.pid);
    final plan = await _preparePortable(windows, work, stage);

    final result = await _collect(await windows.start(plan, mode: ProcessStartMode.normal));
    expect(result.code, 0, reason: result.stderr);
    final snapshot = File(p.join(data.path, 'danmaku_services_legacy_runtime.json'));
    expect(await snapshot.exists(), isTrue);

    final userServices = File(p.join(data.path, 'danmaku_services.json'));
    final migrated = VelaRuntimeConfig.load(
      resolvedExecutable: p.join(target.path, 'vela_desktop.exe'),
      workingDirectory: target.path,
      userServicesPath: userServices.path,
    );
    expect(migrated.danmuApiEndpoint, customUrl);
    expect(
      migrated.danmakuSourcePresets.where((item) => !item.isDefault).single.name,
      '便携自建节点',
    );
    expect(migrated.danmuApiLauncherPath, endsWith('danmu_api/new_start.vbs'));
    expect(await snapshot.exists(), isFalse);
    expect(await userServices.exists(), isTrue);
  });

  test('portable rollback deletes the temporary legacy danmaku snapshot created by the failed attempt', () async {
    await _makeApp(target, version: 'old', exe: _systemTool('where.exe'));
    await File(p.join(target.path, 'vela_runtime.json')).writeAsString(jsonEncode(<String, Object?>{
      'danmuApiEndpoint': 'https://rollback.example.com',
      'danmuApiServers': <Object?>[],
    }));
    final stage = await Directory(p.join(work.path, 'stage')).create();
    await _makeApp(stage, version: 'new');
    final retired = await Process.start(_systemTool('where.exe').path, []);
    await _collect(retired);
    final windows = bridge(ownerPid: retired.pid);
    final plan = await _preparePortable(windows, work, stage);

    final result = await _collect(await windows.start(plan, mode: ProcessStartMode.normal));
    expect(result.code, 1, reason: result.stderr);
    expect(
      await File(p.join(data.path, 'danmaku_services_legacy_runtime.json')).exists(),
      isFalse,
    );
    expect(
      await File(p.join(data.path, 'danmaku_services.json')).exists(),
      isFalse,
    );
  });
}

Future<WindowsUpdateHandoff> _installerBridge(Directory data, Directory target) async {
  await _makeApp(target, version: 'old', exe: _systemTool('where.exe'));
  await File(p.join(target.path, 'uninstall.exe')).writeAsString('fixture');
  final retired = await Process.start(_systemTool('where.exe').path, []);
  await _collect(retired);
  return WindowsUpdateHandoff(
    dataRoot: data.path,
    executablePath: p.join(target.path, 'vela_desktop.exe'),
    readInstallLocations: () async => [target.path],
    ownerPid: retired.pid,
  );
}

Future<WindowsUpdatePlan> _prepareInstaller(
  WindowsUpdateHandoff windows,
  Directory work,
  File setup,
) async => windows.prepare(
  mode: UpdateInstallMode.installer,
  work: work,
  payloadPath: setup.path,
  expectedSha256: sha256.convert(await setup.readAsBytes()).toString(),
);

Future<WindowsUpdatePlan> _preparePortable(
  WindowsUpdateHandoff windows,
  Directory work,
  Directory stage,
) async {
  final zip = await _fixtureZip(work, await _treeSnapshot(stage));
  return windows.prepare(
    mode: UpdateInstallMode.portable,
    work: work,
    payloadPath: zip.path,
    expectedSha256: sha256.convert(await zip.readAsBytes()).toString(),
  );
}

Future<File> _fixtureZip(Directory scratch, Map<String, Object> entries) async {
  final json = await File(p.join(scratch.path, 'fixture.json'))
      .writeAsString(jsonEncode({
        for (final entry in entries.entries)
          entry.key: base64Encode(switch (entry.value) {
            final List<int> bytes => bytes,
            final String text => utf8.encode(text),
            _ => throw ArgumentError.value(entry.value),
          }),
      }), flush: true);
  final script = await File(p.join(scratch.path, 'fixture.ps1')).writeAsString(r'''
param($Plan, $Archive)
$ErrorActionPreference = 'Stop'
$zip = [IO.Compression.ZipFile]::Open($Archive, 'Create')
try {
    $entries = Get-Content -LiteralPath $Plan -Raw | ConvertFrom-Json -AsHashtable
    foreach ($name in $entries.Keys) {
        $entry = $zip.CreateEntry($name)
        if ($name -eq 'linked.txt') { $entry.ExternalAttributes = -1610612736 }
        $bytes = [Convert]::FromBase64String($entries[$name])
        $stream = $entry.Open()
        try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
    }
} finally { $zip.Dispose() }
''', flush: true);
  final zip = File(p.join(scratch.path, 'test.zip'));
  final result = await Process.run('pwsh.exe', [
    '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
    '-File', script.absolute.path, '-Plan', json.absolute.path,
    '-Archive', zip.absolute.path,
  ]);
  expect(result.exitCode, 0, reason: result.stderr.toString());
  return zip;
}

File _systemTool(String name) =>
    File(p.join(Platform.environment['SystemRoot']!, 'System32', name));

Future<void> _makeApp(Directory folder, {required String version, File? exe}) async {
  final binary = File(p.join(folder.path, 'vela_desktop.exe'));
  if (exe == null) {
    await binary.writeAsString('invalid Windows executable');
  } else {
    await exe.copy(binary.path);
  }
  await File(p.join(folder.path, 'vela_runtime.json')).writeAsString('{}');
  await File(p.join(folder.path, 'sqlite3.dll')).writeAsString(version);
  final assets = await Directory(p.join(folder.path, 'data')).create();
  await File(p.join(assets.path, 'version')).writeAsString(version);
  if (version == 'old') {
    await File(p.join(assets.path, 'old-only')).writeAsString('old extra asset');
  }
}

Future<String> _version(Directory folder) =>
    File(p.join(folder.path, 'data', 'version')).readAsString();

Future<Process> _startSleeper(String executable, {String? workingDirectory}) async {
  final process = await Process.start(
    executable, ['-n', '60', '127.0.0.1'], workingDirectory: workingDirectory,
  );
  unawaited(process.stdout.drain<void>());
  unawaited(process.stderr.drain<void>());
  addTearDown(() async {
    process.kill();
    await process.exitCode;
  });
  return process;
}

Future<({int code, String stderr})> _collect(Process process) async {
  final output = process.stdout.drain<void>();
  final errors = systemEncoding.decoder.bind(process.stderr).join();
  try {
    final code = await process.exitCode.timeout(const Duration(seconds: 30));
    await output;
    return (code: code, stderr: await errors);
  } finally {
    process.kill();
  }
}

Future<void> _waitForLog(File file, String text) async {
  final timer = Stopwatch()..start();
  while (timer.elapsed < const Duration(seconds: 10)) {
    if (await file.exists() && (await file.readAsString()).contains(text)) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  final output = await file.exists() ? await file.readAsString() : '(no log file)';
  fail('The handoff did not log $text\n$output');
}

Future<Map<File, String>> _writeProtected(Directory data, Directory byor) async {
  final contents = <File, String>{
    File(p.join(data.path, 'vela_state.json')): 'watch history',
    File(p.join(data.path, 'user-danmaku', 'comments.xml')): 'comments',
    File(p.join(data.path, 'enhancement_runtime', 'managed_runtime.json')): 'managed index',
    File(p.join(byor.path, 'runtime.conf')): 'private BYOR',
  };
  for (final entry in contents.entries) {
    await entry.key.parent.create(recursive: true);
    await entry.key.writeAsString(entry.value);
  }
  return contents;
}

Future<void> _expectPreserved(Map<File, String> contents) async {
  for (final entry in contents.entries) {
    expect(await entry.key.readAsString(), entry.value);
  }
}

Future<List<String>> _backups(Directory root) => root.list()
    .map((file) => p.basename(file.path))
    .where((name) => name.startsWith('.update_backup_') || name.startsWith('.update_incoming_'))
    .toList();

Future<Map<String, List<int>>> _treeSnapshot(Directory root) async => {
  await for (final entry in root.list(recursive: true))
    if (entry is File) p.relative(entry.path, from: root.path): await entry.readAsBytes(),
};
