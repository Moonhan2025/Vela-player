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
