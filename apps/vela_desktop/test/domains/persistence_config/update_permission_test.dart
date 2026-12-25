import 'dart:io';

import 'package:crypto/crypto.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/quality/enhancement_downloader.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';
import 'package:vela_desktop/src/ui/control_center/general_update_pane.dart';
import 'package:vela_desktop/src/update/vela_self_update_controller.dart';
import 'package:vela_desktop/src/update/windows_update_handoff.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_desktop/src/update/installer_update_state.dart';
import 'package:vela_desktop/src/update/windows_update_scripts.dart';

final _digest = sha256.convert([42]).toString();

class _Release extends ReleaseUpdateChecker {
  _Release() : super(currentVersion: '1.0.0');
  @override
  Future<VelaReleaseInfo?> checkChannel(UpdateChannel channel) async {
    final uri = Uri.https(
      'github.com',
      '/Moonhan2025/Vela-player/releases/download/v2.0.0',
    );
    return VelaReleaseInfo(
      tagName: 'v2.0.0',
      version: const SemanticVersion(major: 2, minor: 0, patch: 0),
      htmlUrl: uri.toString(),
      installer: VelaReleaseAsset('setup.exe', uri, 1, sha256: _digest),
      checksums: VelaReleaseAsset('SHA256SUMS.txt', uri, 100),
    );
  }
}

class _Download extends EnhancementDownloader {
  _Download(String path) : super(cacheDir: path);
  @override
  Future<String> readSmallText(
    Uri uri, {
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    int maxBytes = 100,
  }) async => '$_digest  setup.exe';
  @override
  Future<String> downloadFile({
    List<Uri> candidateUris = const [],
    void Function(DownloadHitSource)? onSourceResolved,
    required Uri uri,
    required String fileName,
    required int sizeBytes,
    required String sha256Hex,
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    required ComponentDownloadProgressCallback onProgress,
    void Function()? onVerifying,
  }) async => (await File(p.join(cacheDir, fileName)).writeAsBytes([42])).path;
}

class _Bridge extends WindowsUpdateHandoff {
  _Bridge(String root) : super(dataRoot: root);
  final events = <String>[];
  String failure = 'permissionDenied';
  @override
  bool processElevated = false;
  @override
  Future<UpdateInstallMode> detectMode() async => UpdateInstallMode.installer;
  @override
  Future<WindowsUpdatePlan> prepare({
    required UpdateInstallMode mode,
    required Directory work,
    required String payloadPath,
    required String expectedSha256,
    bool elevated = false,
  }) async {
    events.add(elevated ? 'elevated' : 'preflight');
    if (!elevated) throw InstallerPreflightFailure(failure);
    expect(expectedSha256, _digest);
    return (installer: true, script: '', path: '', approval: 'fixture');
  }

  @override
  Future<Process> start(
    WindowsUpdatePlan plan, {
    ProcessStartMode mode = ProcessStartMode.detached,
  }) async {
    events.add('start');
    throw const InstallerPreflightFailure('uacCancelled');
  }
}

VelaSelfUpdateController _controller(_Bridge bridge) {
  final checker = _Release();
  addTearDown(checker.close);
  final update = VelaSelfUpdateController(
    settings: AppSettingsStore(persistToDisk: false),
    windows: bridge,
    checker: checker,
    downloader: _Download.new,
    proxyResolver: WindowsProxyResolver(
      environment: {},
      isWindowsOverride: false,
    ),
    beforeShutdown: () async => bridge.events.add('before'),
    shutdownPlayback: () async => bridge.events.add('release'),
    exitApplication: () => bridge.events.add('exit'),
  );
  addTearDown(update.dispose);
  return update;
}

void main() {
  test('RT6-02 denied file read and write blocks shutdown and elevation', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final target = await Directory(p.join(root.path, 'app')).create();
    final app = await File(p.join(target.path, 'vela_desktop.exe')).create();
    await File(p.join(target.path, 'uninstall.exe')).create();
    final dll = await File(p.join(target.path, 'flutter_windows.dll')).writeAsBytes([1]);
    final bridge = WindowsUpdateHandoff(
      dataRoot: p.join(root.path, 'data'),
      executablePath: app.path,
      readInstallLocations: () async => [target.path],
    );
    final events = <String>[];
    final checker = _Release();
    addTearDown(checker.close);
    final update = VelaSelfUpdateController(
      settings: AppSettingsStore(persistToDisk: false),
      windows: bridge,
      checker: checker,
      downloader: _Download.new,
      proxyResolver: WindowsProxyResolver(environment: {}, isWindowsOverride: false),
      beforeShutdown: () async => events.add('before'),
      shutdownPlayback: () async {
        events.add('release');
        throw StateError('Unexpected shutdown');
      },
    );
    addTearDown(update.dispose);
    await update.check();
    await update.download();
    final acl = await Process.run('icacls.exe', [dll.path, '/deny', '*S-1-1-0:(R,W)']);
    expect(acl.exitCode, 0, reason: acl.stderr.toString());
    addTearDown(() => Process.run('icacls.exe', [dll.path, '/remove:d', '*S-1-1-0']));
    await expectLater(dll.readAsBytes(), throwsA(isA<FileSystemException>()));
    final work = await (await bridge.openWorkspaceRoot()).createTemp('probe-');
    final payload = await File(p.join(work.path, 'update.exe')).writeAsBytes([42]);
    await expectLater(
      bridge.prepare(
        mode: UpdateInstallMode.installer,
        work: work,
        payloadPath: payload.path,
        expectedSha256: _digest,
      ),
      throwsA(isA<InstallerPreflightFailure>().having((e) => e.reason, 'reason', 'scanIncomplete')),
    );
    await update.apply();
    final attempt = update.progress.value;
    await update.applyElevated(attempt);
    expect(events, isEmpty);
    expect(attempt.errorCode, 'installScanIncomplete');
    expect(update.progress.value, same(attempt));
  });

  test('RT5-02 denied enumeration checks the manifest before shutdown', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final target = await Directory(p.join(root.path, 'app')).create();
    final app = await File(p.join(target.path, 'vela_desktop.exe')).create();
    await File(p.join(target.path, 'uninstall.exe')).create();
    final assets = await Directory(p.join(target.path, 'data', 'flutter_assets')).create(recursive: true);
    final manifest = await File(p.join(assets.path, 'NativeAssetsManifest.json')).writeAsString('{}');
    final bridge = WindowsUpdateHandoff(
      dataRoot: p.join(root.path, 'data'),
      executablePath: app.path,
      readInstallLocations: () async => [target.path],
    );
    final work = await (await bridge.openWorkspaceRoot()).createTemp('work-');
    final package = await File(p.join(work.path, 'update.exe')).writeAsBytes([42]);
    Future<WindowsUpdatePlan> prepare() => bridge.prepare(
      mode: UpdateInstallMode.installer,
      work: work,
      payloadPath: package.path,
      expectedSha256: _digest,
    );
    final acl = await Process.run('icacls.exe', [assets.path, '/deny', '*S-1-1-0:(RD)']);
    expect(acl.exitCode, 0, reason: acl.stderr.toString());
    addTearDown(() => Process.run('icacls.exe', [assets.path, '/remove:d', '*S-1-1-0']));
    await expectLater(assets.list().toList(), throwsA(isA<FileSystemException>()));
    expect(await manifest.readAsString(), '{}');
    final writer = await Process.start(
      'pwsh.exe',
      [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        r"$ErrorActionPreference='Stop';"
            r"$h=[IO.File]::Open($env:TEST_FILE,'Open','Write','ReadWrite');"
            r"[Console]::WriteLine('ready'); [void][Console]::ReadLine(); $h.Dispose()",
      ],
      environment: {'TEST_FILE': manifest.path},
    );
    try {
      expect(
        String.fromCharCodes(await writer.stdout.first.timeout(const Duration(seconds: 8))).trim(),
        'ready',
      );
      await expectLater(
        prepare(),
        throwsA(isA<InstallerPreflightFailure>().having((e) => e.reason, 'reason', 'fileInUse')),
      );
    } finally {
      await writer.stdin.close();
      await writer.exitCode;
    }
    await expectLater(
      prepare(),
      throwsA(isA<InstallerPreflightFailure>().having((e) => e.reason, 'reason', 'scanIncomplete')),
    );
    expect(await manifest.readAsString(), '{}');
  });

  for (final denied in [false, true]) {
    test(
      'RT3-02 manifest writer blocks shutdown with directory write denied=$denied',
      () async {
        final root = await Directory.systemTemp.createTemp();
        addTearDown(() => root.delete(recursive: true));
        final target = await Directory(p.join(root.path, 'app')).create();
        final app = await File(p.join(target.path, 'vela_desktop.exe'))
            .create();
        await File(p.join(target.path, 'uninstall.exe')).create();
        final assets = await Directory(
          p.join(target.path, 'data', 'flutter_assets'),
        ).create(recursive: true);
        final runtime = await File(
          p.join(assets.path, 'NativeAssetsManifest.json'),
        ).writeAsString('{}');
        final bridge = WindowsUpdateHandoff(
          dataRoot: p.join(root.path, 'data'),
          executablePath: app.path,
          readInstallLocations: () async => [target.path],
        );
        final events = <String>[];
        final checker = _Release();
        addTearDown(checker.close);
        final update = VelaSelfUpdateController(
          settings: AppSettingsStore(persistToDisk: false),
          windows: bridge,
          checker: checker,
          downloader: _Download.new,
          proxyResolver: WindowsProxyResolver(
            environment: {},
            isWindowsOverride: false,
          ),
          beforeShutdown: () async => events.add('before'),
          shutdownPlayback: () async {
            events.add('release');
            throw StateError('Unexpected shutdown');
          },
        );
        addTearDown(update.dispose);
        await update.check();
        await update.download();
        if (denied) {
          final result = await Process.run('icacls.exe', [
            target.path,
            '/deny',
            '*S-1-1-0:(WD)',
          ]);
          expect(result.exitCode, 0);
          addTearDown(
            () => Process.run('icacls.exe', [
              target.path,
              '/remove:d',
              '*S-1-1-0',
            ]),
          );
          // Isolate the directory failure before adding the independent file conflict.
          final work = await (await bridge.openWorkspaceRoot()).createTemp(
            'acl-',
          );
          final payload = await File(p.join(work.path, 'update.exe'))
              .writeAsBytes([42]);
          await expectLater(
            bridge.prepare(
              mode: UpdateInstallMode.installer,
              work: work,
              payloadPath: payload.path,
              expectedSha256: _digest,
            ),
            throwsA(
              isA<InstallerPreflightFailure>().having(
                (e) => e.reason,
                'reason',
                'permissionDenied',
              ),
            ),
          );
        }
        final writer = await Process.start(
          'pwsh.exe',
          [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            r"$ErrorActionPreference='Stop';"
                r"$h=[IO.File]::Open($env:TEST_FILE,'Open','Write','ReadWrite');"
                r"[Console]::WriteLine('ready'); [void][Console]::ReadLine(); $h.Dispose()",
          ],
          environment: {'TEST_FILE': runtime.path},
        );
        try {
          expect(
            String.fromCharCodes(
              await writer.stdout.first.timeout(const Duration(seconds: 8)),
            ).trim(),
            'ready',
          );
          await update.apply();
          expect(events, isEmpty);
          expect(update.progress.value.errorCode, 'installFileInUse');
        } finally {
          await writer.stdin.close();
          await writer.exitCode;
        }
        expect(await runtime.readAsString(), '{}');
      },
    );
  }

  test('RT2-05 shared writer blocks real preflight before shutdown', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final target = await Directory(p.join(root.path, 'app')).create();
    final app = await File(p.join(target.path, 'vela_desktop.exe')).create();
    await File(p.join(target.path, 'uninstall.exe')).create();
    final runtime = await File(p.join(target.path, 'vela_runtime.json'))
        .writeAsString('{}');
    final bridge = WindowsUpdateHandoff(
      dataRoot: p.join(root.path, 'data'),
      executablePath: app.path,
      readInstallLocations: () async => [target.path],
    );
    final events = <String>[];
    final checker = _Release();
    addTearDown(checker.close);
    final update = VelaSelfUpdateController(
      settings: AppSettingsStore(persistToDisk: false),
      windows: bridge,
      checker: checker,
      downloader: _Download.new,
      proxyResolver: WindowsProxyResolver(environment: {}, isWindowsOverride: false),
      beforeShutdown: () async => events.add('before'),
      shutdownPlayback: () async {
        events.add('release');
        throw StateError('Unexpected shutdown');
      },
    );
    addTearDown(update.dispose);
    await update.check();
    await update.download();
    final writer = await Process.start('pwsh.exe', [
      '-NoProfile', '-NonInteractive', '-Command',
      r"$ErrorActionPreference='Stop';"
      r"$h=[IO.File]::Open($env:TEST_FILE,'Open','Write','ReadWrite');"
      r"[Console]::WriteLine('ready'); [void][Console]::ReadLine(); $h.Dispose()",
    ], environment: {'TEST_FILE': runtime.path});
    try {
      expect(String.fromCharCodes(await writer.stdout.first.timeout(
        const Duration(seconds: 8),
      )).trim(), 'ready');
      await update.apply();
      expect(events, isEmpty);
      expect(update.progress.value.errorCode, 'installFileInUse');
    } finally {
      await writer.stdin.close();
      await writer.exitCode;
    }
    expect(await runtime.readAsString(), '{}');
  });

  test('RT2-05 owner module exception cannot hide a second writer', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final script = windowsUpdateHandoffScript;
    final probe = script.substring(script.indexOf('function Assert-Unlinked'),
        script.indexOf('function Test-InstallWrite'));
    final file = await File(p.join(root.path, 'probe.ps1')).writeAsString(
      probe + r'''
$ErrorActionPreference = 'Stop'
$target = $PSScriptRoot
$application = 'vela_desktop.exe'
$planData = @{ ownerPid = $PID }
$dll = Join-Path $target 'flutter_windows.dll'
[IO.File]::Copy((Join-Path ([Environment]::SystemDirectory) 'version.dll'), $dll)
$module = [Runtime.InteropServices.NativeLibrary]::Load($dll)
try {
    if ((Get-Process -Id $PID).Modules.FileName -notcontains $dll) { throw 'missing module' }
    Test-ManagedAccess
} finally { [Runtime.InteropServices.NativeLibrary]::Free($module) }
[IO.File]::WriteAllText($dll, 'unchanged')
# Model the module list independently of the real Windows sharing checks.
function Get-Process {
    $owner = [PSCustomObject]@{ Modules = @(@{ FileName = $dll }) }
    $owner | Add-Member ScriptMethod Dispose {}
    return $owner
}
$mapping = [IO.File]::Open($dll, 'Open', 'Read', 'Read')
try { Test-ManagedAccess } finally { $mapping.Dispose() }
$writer = [IO.File]::Open($dll, 'Open', 'Write', 'ReadWrite')
try { Test-ManagedAccess } finally { $writer.Dispose() }
[IO.File]::ReadAllText($dll)
''',
    );
    final result = await Process.run('pwsh.exe', [
      '-NoProfile', '-NonInteractive', '-File', file.path,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    expect(result.stdout.toString().trim().split(RegExp(r'\s+')),
        ['writable', 'writable', 'fileInUse', 'unchanged']);
  });

  test('RT-01 reject elevated token before helper dispatch, even with same SID', () {
    final script = windowsUpdateHandoffScript;
    expect(script.indexOf('IsInRole'), inInclusiveRange(0, script.indexOf(r'if ($Launch)')));
    expect(installerIssue('playerElevated')?.$2, contains('普通用户权限'));
    expect(File('lib/src/update/windows_update_handoff.dart').readAsStringSync(),
        contains('TokenElevation'));
  });
  test('RT-01 inherited elevation blocks local and remote handoff before shutdown', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final bridge = _Bridge(root.path)..processElevated = true;
    final update = _controller(bridge);
    await update.check();
    await update.download();
    await update.apply();
    expect(update.progress.value.errorCode, 'playerElevated');
    final setup = await File(p.join(root.path, 'setup.exe')).writeAsBytes([42]);
    await File(p.join(root.path, 'SHA256SUMS.txt')).writeAsString('$_digest  setup.exe');
    await update.importPackage(setup.path);
    await update.apply();
    expect(update.progress.value.errorCode, 'playerElevated');
    expect(update.progress.value.canRetry, isFalse);
    expect(bridge.events, isEmpty);
  });
  test('RT-01 helper refuses simulated admin before opening even a missing plan', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final script = await File(p.join(root.path, 'helper.ps1')).writeAsString(
      windowsUpdateHandoffScript.replaceFirst(
        r'$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)',
        r'$true',
      ),
    );
    for (final args in [['-Validate'], ['-Launch'], <String>[]]) {
      final result = await Process.run('pwsh.exe', [
        '-NoProfile', '-NonInteractive', '-File', script.path, ...args,
      ]);
      expect(result.exitCode, 1);
      expect(result.stderr.toString().trim(), 'playerElevated');
    }
  });
  test('P2-01 seek failure cannot fall through to log write', () {
    final source = File('../../packaging/vela_installer.nsi').readAsStringSync();
    final lines = source.split('\n').map((line) => line.trim()).toList();
    final seek = lines.indexOf(r'FileSeek $9 0 END');
    expect(lines[seek - 1], 'ClearErrors');
    expect(lines[seek + 1], r'${IfNot} ${Errors}');
    expect(lines[seek + 3], r'${EndIf}');
    expect(lines[seek + 4], r'FileClose $9');
  });
  test('RT-07 managed DLL ACL denied while directory writable', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final target = await Directory(p.join(root.path, 'app')).create();
    final app = await File(p.join(target.path, 'vela_desktop.exe')).create();
    await File(p.join(target.path, 'uninstall.exe')).create();
    final dll = await File(p.join(target.path, 'flutter_windows.dll')).writeAsBytes([1,2,3]);
    final bridge = WindowsUpdateHandoff(
      dataRoot: p.join(root.path, 'data'), executablePath: app.path,
      readInstallLocations: () async => [target.path],
    );
    final work = await (await bridge.openWorkspaceRoot()).createTemp('work-');
    final package = await File(p.join(work.path, 'update.exe')).writeAsBytes([42]);
    Future<WindowsUpdatePlan> prepare() => bridge.prepare(
      mode: UpdateInstallMode.installer, work: work,
      payloadPath: package.path, expectedSha256: _digest,
    );
    final acl = await Process.run('icacls.exe', [dll.path, '/deny', '*S-1-1-0:(W)']);
    expect(acl.exitCode, 0, reason: acl.stderr.toString());
    try {
      await expectLater(prepare(), throwsA(isA<InstallerPreflightFailure>()
        .having((e) => e.reason, 'reason', 'permissionDenied')));
    } finally {
      await Process.run('icacls.exe', [dll.path, '/remove:d', '*S-1-1-0']);
    }
    expect(await dll.readAsBytes(), [1,2,3]);
    await prepare();
    expect(await dll.readAsBytes(), [1,2,3]);
    // A read handle denying shared writes is a lock, not an ACL failure.
    final locker = await Process.start('pwsh.exe', [
      '-NoProfile', '-NonInteractive', '-Command',
      r"$h=[IO.File]::Open($env:TEST_DLL,'Open','Read','Read');"
      r"[Console]::WriteLine('ready'); [void][Console]::ReadLine(); $h.Dispose()",
    ], environment: {'TEST_DLL': dll.path});
    try {
      await locker.stdout.first.timeout(const Duration(seconds: 8));
      await expectLater(prepare(), throwsA(isA<InstallerPreflightFailure>()
        .having((e) => e.reason, 'reason', 'fileInUse')));
    } finally {
      await locker.stdin.close();
      await locker.exitCode;
    }
  });
  test('RT-07 recovery replaces retained bytes and still requires a separate UAC click', () async {
    final root = await Directory.systemTemp.createTemp();
    addTearDown(() => root.delete(recursive: true));
    final bridge = _Bridge(root.path);
    final work = await (await bridge.openWorkspaceRoot()).createTemp('work-');
    final old = await File(p.join(work.path, 'update.exe')).writeAsBytes([0]);
    await InstallerUpdateState(bridge.updates).begin(work);
    await File(p.join(work.path, 'installer.result')).writeAsString('20');
    final update = _controller(bridge);
    await update.load();
    await update.recoverInstallation(update.installerFailure!);
    expect(bridge.events, ['elevated']);
    expect(await old.readAsBytes(), [0]);
    final attempt = update.progress.value;
    expect(attempt.errorCode, 'installPermissionDenied');
    expect(attempt.origin, UpdatePackageOrigin.remoteRelease);
    expect(attempt.actualSha256, _digest);
    await update.applyElevated(attempt);
    expect(bridge.events, ['elevated', 'elevated', 'before', 'release', 'start']);
  });
  testWidgets('RT-07 exit 20 offers fresh official verification', (tester) async {
    late VelaSelfUpdateController update;
    await tester.runAsync(() async {
      final root = await Directory.systemTemp.createTemp();
      addTearDown(() => root.delete(recursive: true));
      final bridge = _Bridge(root.path);
      final work = await (await bridge.openWorkspaceRoot()).createTemp('work-');
      await File(p.join(work.path, 'update.exe')).writeAsBytes([0]);
      await InstallerUpdateState(bridge.updates).begin(work);
      await File(p.join(work.path, 'installer.result')).writeAsString('20');
      update = _controller(bridge);
      await update.load();
    });
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: GeneralUpdatePane(controller: update))));
    await tester.pump();
    expect(find.byKey(const ValueKey('general-recover-install')), findsOneWidget);
  });
  test(
    'actual probe handles collision, injected write faults and failed cleanup',
    () async {
      final root = await Directory.systemTemp.createTemp('probe tests ');
      addTearDown(() => root.delete(recursive: true));
      final start = windowsUpdateHandoffScript.indexOf(
        'function Test-InstallWrite',
      );
      final end = windowsUpdateHandoffScript.indexOf(
        'function Assert-Application',
        start,
      );
      final probe = windowsUpdateHandoffScript.substring(start, end);
      final script = File(p.join(root.path, 'probe.ps1'));
      await script.writeAsString(
        [
          r'''$ErrorActionPreference = 'Stop'
$target=$PSScriptRoot
$planData=@{ownerPid=42}''',
          probe,
          'Test-InstallWrite',
          probe.replaceFirst("[Guid]::NewGuid().ToString('N')", "'fixed'"),
          'Test-InstallWrite',
          for (final code in [5, 19, 112, 32, 1117]) ...[
            probe.replaceFirst(
              r'$stream.WriteByte(1)',
              'throw [IO.IOException]::new("fixture", $code)',
            ),
            'Test-InstallWrite',
          ],
          probe.replaceFirst(r'$stream.Dispose()', r'''$stream.Dispose()
        [IO.File]::WriteAllText($path, 'new owner')'''),
          r'''try { Test-InstallWrite } catch { $_.Exception.Message }''',
        ].join('\n'),
      );
      final collision = await File(
        p.join(root.path, '.vela-update-probe-42-fixed.tmp'),
      ).writeAsString('other owner');
      final result = await Process.run('pwsh.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-File',
        script.path,
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(result.stdout.toString().trim().split(RegExp(r'\s+')), [
        'writable',
        'probeConflict',
        'permissionDenied',
        'readOnlyVolume',
        'diskFull',
        'probeConflict',
        'probeFailed',
        'probeCleanupFailed',
      ]);
      expect(await collision.readAsString(), 'other owner');
      final other = await root
          .list()
          .where(
            (file) => file.path != collision.path && file.path != script.path,
          )
          .single;
      expect(await File(other.path).readAsString(), 'new owner');
    },
  );

  for (final reason in [
    'permissionDenied',
    'checksum',
    'fileInUse',
    'readOnlyVolume',
  ]) {
    testWidgets('only directory permission offers UAC and migration: $reason', (
      tester,
    ) async {
      late VelaSelfUpdateController update;
      await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp();
        addTearDown(() => root.delete(recursive: true));
        final bridge = _Bridge(root.path)..failure = reason;
        update = _controller(bridge);
        await update.check();
        await update.download();
        await update.apply();
        expect(bridge.events, ['preflight']);
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: GeneralUpdatePane(controller: update)),
        ),
      );
      await tester.pump();
      final denied = reason == 'permissionDenied';
      expect(
        find.text('以管理员权限启动安装器（UAC）'),
        denied ? findsOneWidget : findsNothing,
      );
      expect(find.text('迁回当前用户目录'), denied ? findsOneWidget : findsNothing);
      if (denied) {
        expect(find.text('当前安装目录需要管理员权限'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('general-retry-update')),
          findsNothing,
        );
        final migrate = find.text('迁回当前用户目录');
        await tester.ensureVisible(migrate);
        await tester.tap(migrate);
        await tester.pumpAndSettle();
        expect(
          find.textContaining(r'%LOCALAPPDATA%\Programs\Vela'),
          findsOneWidget,
        );
      }
    });
  }

  test('real validation leaves no probe, preserves unrelated files and rejects package changes', () async {
    final root = await Directory.systemTemp.createTemp('测试 & (update) ');
    addTearDown(() => root.delete(recursive: true));
    final target = await Directory(p.join(root.path, 'app')).create();
    final app = await File(p.join(target.path, 'vela_desktop.exe')).create();
    await File(p.join(target.path, 'uninstall.exe')).create();
    final sentinel = await File(
      p.join(target.path, '.vela-update-probe-42-existing.tmp'),
    ).writeAsString('safe');
    final bridge = WindowsUpdateHandoff(
      dataRoot: p.join(root.path, 'data'),
      executablePath: app.path,
      readInstallLocations: () async => [target.path],
    );
    final work = await (await bridge.openWorkspaceRoot()).createTemp('work-');
    final package = await File(p.join(work.path, 'update.exe'))
        .writeAsBytes([42]);
    Future<WindowsUpdatePlan> prepare({bool elevated = false}) =>
        bridge.prepare(
          mode: UpdateInstallMode.installer,
          work: work,
          payloadPath: package.path,
          expectedSha256: _digest,
          elevated: elevated,
        );
    expect((await prepare()).approval, isNull);
    expect(await sentinel.readAsString(), 'safe');
    expect(await target.list().length, 3);
    await expectLater(
      prepare(elevated: true),
      throwsA(
        isA<InstallerPreflightFailure>().having(
          (e) => e.reason,
          'reason',
          'uacUnavailable',
        ),
      ),
    );
    await package.writeAsBytes([0]);
    await expectLater(
      prepare(elevated: true),
      throwsA(
        isA<InstallerPreflightFailure>().having(
          (e) => e.reason,
          'reason',
          'checksum',
        ),
      ),
    );
    await target.rename(p.join(root.path, 'moved'));
    await expectLater(
      prepare(),
      throwsA(
        isA<InstallerPreflightFailure>().having(
          (e) => e.reason,
          'reason',
          'targetMissing',
        ),
      ),
    );
    expect(await target.exists(), isFalse);
  });

  test(
    'permission failure blocks shutdown and stale clicks cannot elevate',
    () async {
      final root = await Directory.systemTemp.createTemp();
      addTearDown(() => root.delete(recursive: true));
      final bridge = _Bridge(root.path);
      final update = _controller(bridge);
      await update.check();
      await update.download();
      await update.apply();
      final denied = update.progress.value;
      expect(denied.errorCode, 'installPermissionDenied');
      expect(denied.canRetry, isFalse);
      expect(
        await File(
          p.join(update.installerFailure!.directory.path, 'update.exe'),
        ).exists(),
        isTrue,
      );
      await update.retry();
      await update.apply();
      expect(bridge.events, ['preflight']);
      await update.setChannel(UpdateChannel.prerelease);
      await update.applyElevated(denied);
      expect(bridge.events, ['preflight']);
      await update.check();
      await update.download();
      await update.apply();
      final attempt = update.progress.value;
      await update.applyElevated(denied);
      await Future.wait([
        update.applyElevated(attempt),
        update.applyElevated(attempt),
      ]);
      expect(bridge.events, [
        'preflight',
        'preflight',
        'elevated',
        'before',
        'release',
        'start',
      ]);
      expect(update.progress.value.errorCode, 'installUacCancelled');
    },
  );

  test(
    'preflight uses exclusive creation after hash, never wildcard cleanup',
    () {
      final script = windowsUpdateHandoffScript;
      expect(script.contains('[IO.FileMode]::CreateNew'), isTrue);
      expect(script.contains('[IO.FileOptions]::DeleteOnClose'), isTrue);
      expect(script.contains('[IO.FileShare]::None'), isTrue);
      expect(
        script.lastIndexOf('Test-InstallWrite'),
        greaterThan(script.indexOf(r'if ($hash -ine')),
      );
      expect(script.contains('.vela-update-probe-*'), isFalse);
    },
  );
  test('only an interactive verified setup receives runas', () {
    final script = windowsUpdateHandoffScript;
    expect(script.contains("Verb = 'runas'"), isTrue);
    expect(script.contains('1223'), isTrue);
    expect(script.contains('/VELAUPDATE2'), isTrue);
    expect(script.contains('cmd /c'), isFalse);
  });
  test(
    'installer uses append, controlled target and OPEN_EXISTING access check',
    () {
      final source = File('../../packaging/vela_installer.nsi')
          .readAsStringSync();
      for (final token in [
        r'FileSeek $9 0 END',
        '/VELAUPDATE2',
        'CreateFileW',
        'RequestExecutionLevel user',
        'Call CheckOwnedDirectory',
      ]) {
        expect(source.contains(token), isTrue, reason: token);
      }
    },
  );
  test(
    'detached outcomes retain legacy codes and redact unknown strings',
    () async {
      final updates = await Directory.systemTemp.createTemp();
      addTearDown(() => updates.delete(recursive: true));
      final work = await updates.createTemp('work-');
      await File(p.join(work.path, 'update.exe')).create();
      final state = InstallerUpdateState(updates);
      await state.begin(work);
      for (final entry in {
        '1': '取消',
        '2': '退出码 2',
        '20': '权限',
        '21': '占用',
        '22': '写入',
        '23': '变更',
        'uacCancelled': '取消',
        'uacUnavailable': '无法',
        '99': '退出码 99',
      }.entries) {
        await File(p.join(work.path, 'installer.result'))
            .writeAsString(entry.key);
        expect(
          (await state.read())?.summary,
          contains(entry.value),
          reason: entry.key,
        );
      }
      await File(p.join(work.path, 'installer.result'))
          .writeAsString(work.path);
      expect(await state.read(), isNull);
    },
  );
}
