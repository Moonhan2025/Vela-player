import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/update/windows_update_handoff.dart';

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

  test('real portable handoff waits for the owner and sidecar, then preserves VelaDataDir', () async {
    await _makeApp(target, version: 'old', exe: _systemTool('ping.exe'));
    final stage = await Directory(p.join(work.path, 'stage')).create();
    await _makeApp(stage, version: 'new', exe: _systemTool('whoami.exe'));
    final sidecarDir = await Directory(p.join(target.path, 'danmu_api')).create();
    final sidecarBin = await _systemTool('ping.exe').copy(p.join(sidecarDir.path, 'node.exe'));
    final sidecar = await _startSleeper(sidecarBin.path);
    final owner = await _startSleeper(p.join(target.path, 'vela_desktop.exe'));
    final byor = await Directory(p.join(sandbox.path, 'BYOR')).create();
    final protectedFiles = await _writeProtected(data, byor);
    final windows = bridge(ownerPid: owner.pid, byor: byor.path);
    final plan = await windows.prepare(
      mode: UpdateInstallMode.portable, work: work, payloadPath: stage.path,
    );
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
    expect(await log.readAsString(), contains('Portable update installed (PID '));
    expect(await work.exists(), isFalse);
    expect(await _backups(sandbox), isEmpty);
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
    final plan = await windows.prepare(
      mode: UpdateInstallMode.portable, work: work, payloadPath: stage.path,
    );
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
    final windows = bridge(ownerPid: owner.pid, timeout: const Duration(milliseconds: 650));
    final plan = await windows.prepare(
      mode: UpdateInstallMode.portable, work: work, payloadPath: stage.path,
    );

    final result = await _collect(await windows.start(plan, mode: ProcessStartMode.normal));
    expect(result.code, 1, reason: result.stderr);
    expect(await _version(target), 'old');
    expect(await _backups(sandbox), isEmpty);
    expect(await log.readAsString(), contains('Timed out waiting'));
  });

  test('preflight blocks a target containing a configured BYOR directory', () async {
    await _makeApp(target, version: 'old', exe: _systemTool('where.exe'));
    final stage = await Directory(p.join(work.path, 'stage')).create();
    await _makeApp(stage, version: 'new', exe: _systemTool('where.exe'));
    final byor = await Directory(p.join(target.path, 'data', 'BYOR')).create();
    await expectLater(
      bridge(byor: byor.path).prepare(
        mode: UpdateInstallMode.portable, work: work, payloadPath: stage.path,
      ),
      throwsA(isA<FormatException>().having(
        (failure) => failure.message, 'message', contains('overlaps protected data'),
      )),
    );
    expect(await _version(target), 'old');
  });
}

Future<File> _fixtureZip(Directory scratch, Map<String, String> entries) async {
  final json = await File(p.join(scratch.path, 'fixture.json'))
      .writeAsString(jsonEncode(entries), flush: true);
  final script = await File(p.join(scratch.path, 'fixture.ps1')).writeAsString(r'''
param($Plan, $Archive)
$ErrorActionPreference = 'Stop'
$zip = [IO.Compression.ZipFile]::Open($Archive, 'Create')
try {
    $entries = Get-Content -LiteralPath $Plan -Raw | ConvertFrom-Json -AsHashtable
    foreach ($name in $entries.Keys) {
        $entry = $zip.CreateEntry($name)
        if ($name -eq 'linked.txt') { $entry.ExternalAttributes = -1610612736 }
        $stream = [IO.StreamWriter]::new($entry.Open())
        try { $stream.Write($entries[$name]) } finally { $stream.Dispose() }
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
  final assets = await Directory(p.join(folder.path, 'data')).create();
  await File(p.join(assets.path, 'version')).writeAsString(version);
  if (version == 'old') {
    await File(p.join(assets.path, 'old-only')).writeAsString('old extra asset');
  }
}

Future<String> _version(Directory folder) =>
    File(p.join(folder.path, 'data', 'version')).readAsString();

Future<Process> _startSleeper(String executable) async {
  final process = await Process.start(executable, ['-n', '60', '127.0.0.1']);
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
  fail('The handoff did not log $text');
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
