import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/quality/enhancement_downloader.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';
import 'package:vela_desktop/src/ui/control_center/general_update_pane.dart';
import 'package:vela_desktop/src/update/vela_self_update_controller.dart';
import 'package:vela_desktop/src/update/windows_update_handoff.dart';

const _releaseUrl = 'https://github.com/Moonhan2025/Vela-player/releases/tag/v1.0.0-rc.1';
const _assetName = 'Vela-Setup-rc.exe';
final _package = utf8.encode('fixture installer');
final _digest = sha256.convert(_package).toString();
final _wrongDigest = sha256.convert([0]).toString();

void main() {
  test('update channel persists atomically alongside playback settings', () async {
    final sandbox = await _sandbox();
    final path = p.join(sandbox.path, 'vela_settings.json');
    await File(path).writeAsString('{"playback":{"autoNextEpisode":false}}');
    final current = AppSettingsStore(stateFilePath: path);
    await current.load();
    expect(current.updateChannel, UpdateChannel.stable);
    await Future.wait([
      current.setUpdateChannel(UpdateChannel.prerelease),
      current.setAllowSpeedWithEnhancement(true),
    ]);
    final reloaded = AppSettingsStore(stateFilePath: path);
    await reloaded.load();
    expect(reloaded.updateChannel, UpdateChannel.prerelease);
    expect(reloaded.autoNextEpisode, isFalse);
    expect(reloaded.allowSpeedWithEnhancement, isTrue);
    expect(await File('$path.tmp').exists(), isFalse);
  });

  test('verified online download reuses streaming downloader and reports each phase', () =>
    HttpOverrides.runWithHttpOverrides(() async {
      final sandbox = await _sandbox();
      final server = await _releaseServer('$_digest  $_assetName');
      final controller = await _controller(sandbox, release: _release(server.base));
      final phases = <UpdatePhase>[];
      controller.progress.addListener(() => phases.add(controller.progress.value.phase));

      await controller.check();
      await controller.download();

      expect(server.requests, ['/sums', '/package']);
      expect(phases, containsAllInOrder([
        UpdatePhase.checking, UpdatePhase.available, UpdatePhase.downloading,
        UpdatePhase.verifying, UpdatePhase.readyToApply,
      ]));
      final state = controller.progress.value;
      expect(state.expectedSha256, _digest);
      expect(state.actualSha256, _digest);
      expect(state.receivedBytes, _package.length);
      expect(state.installMode, UpdateInstallMode.installer);
      final candidate = (await sandbox.list(recursive: true).toList())
          .whereType<File>().singleWhere((file) => p.basename(file.path) == 'update.exe');
      expect(await candidate.readAsBytes(), _package);
    }, _DirectHttpOverrides()),
  );

  test('a missing or non-matching manifest blocks the asset request', () =>
    HttpOverrides.runWithHttpOverrides(() async {
      for (final manifest in [null, '$_digest  different.exe']) {
        final sandbox = await _sandbox();
        final server = await _releaseServer(manifest ?? '');
        final controller = await _controller(
          sandbox, release: _release(server.base, hasManifest: manifest != null),
        );
        await controller.check();
        await controller.download();

        expect(controller.progress.value.phase, UpdatePhase.failed);
        expect(controller.progress.value.errorCode,
            manifest == null ? 'missingChecksums' : 'missingDigest');
        expect(server.requests, manifest == null ? isEmpty : ['/sums']);
        expect(await _downloadArtifacts(sandbox), isEmpty);
      }
    }, _DirectHttpOverrides()),
  );

  test('a wrong remote digest deletes the completed part and metadata', () =>
    HttpOverrides.runWithHttpOverrides(() async {
      final sandbox = await _sandbox();
      final server = await _releaseServer('$_wrongDigest  $_assetName');
      final controller = await _controller(sandbox, release: _release(server.base));
      await controller.check();
      await controller.download();

      expect(controller.progress.value.phase, UpdatePhase.failed);
      expect(controller.progress.value.errorCode, 'digestMismatch');
      expect(controller.progress.value.canRetry, isTrue);
      expect(await _downloadArtifacts(sandbox), isEmpty);
      expect(await Directory(p.join(sandbox.path, 'VelaData', 'updates'))
          .list().any((entry) => p.basename(entry.path).startsWith('work-')), isFalse);
    }, _DirectHttpOverrides()),
  );

  test('local import enforces mode and any matching sidecar digest', () async {
    final sandbox = await _sandbox();
    final controller = await _controller(sandbox);
    final installer = await File(p.join(sandbox.path, 'Vela-Setup.EXE')).writeAsBytes(_package);
    final sums = File(p.join(sandbox.path, 'SHA256SUMS.txt'));
    await controller.importPackage(p.join(sandbox.path, 'Vela-portable.zip'));
    expect(controller.progress.value.errorCode, 'modeMismatch');

    await sums.writeAsString('$_wrongDigest *vela-setup.exe');
    await controller.importPackage(installer.path);
    expect(controller.progress.value.errorCode, 'digestMismatch');
    expect(controller.progress.value.actualSha256, _digest);
    expect(await installer.readAsBytes(), _package);

    await sums.writeAsString('$_digest *vela-setup.exe');
    await controller.importPackage(installer.path);
    expect(controller.progress.value.phase, UpdatePhase.readyToApply);
    expect(controller.needsLocalConfirmation, isFalse);
  });

  test('local ZIP selection stages a private verified copy', () async {
    final sandbox = await _sandbox();
    final target = await _target(sandbox, installer: false);
    final windows = _RecordingPortable(
      dataRoot: p.join(sandbox.path, 'VelaData'), executablePath: target.path,
    );
    final controller = VelaSelfUpdateController(
      settings: AppSettingsStore(persistToDisk: false), windows: windows,
    );
    addTearDown(controller.dispose);
    final zip = await File(p.join(sandbox.path, 'portable.ZIP')).writeAsBytes(_package);
    await File(p.join(sandbox.path, 'SHA256SUMS.txt'))
        .writeAsString('$_digest  portable.ZIP');

    await controller.importPackage(zip.path);

    expect(windows.stagedBytes, _package);
    expect(controller.progress.value.phase, UpdatePhase.readyToApply);
    expect(controller.progress.value.installMode, UpdateInstallMode.portable);
    expect(controller.needsLocalConfirmation, isFalse);
    expect(await zip.readAsBytes(), _package);
  });

  test('a local package without a matching digest cannot apply without explicit confirmation', () async {
    final sandbox = await _sandbox();
    final controller = await _controller(sandbox);
    final installer = await File(p.join(sandbox.path, 'Vela-Setup.exe')).writeAsBytes(_package);
    await controller.importPackage(installer.path);
    expect(controller.progress.value.phase, UpdatePhase.readyToApply);
    expect(controller.progress.value.actualSha256, _digest);
    expect(controller.progress.value.expectedSha256, isNull);
    expect(controller.needsLocalConfirmation, isTrue);

    await controller.apply();
    await controller.apply(confirmedSha256: _wrongDigest);
    expect(controller.progress.value.phase, UpdatePhase.readyToApply);

    await controller.apply(confirmedSha256: _digest);
    // This fixture intentionally supplies no application shutdown callback.
    expect(controller.progress.value.errorCode, 'unavailable');
  });

  testWidgets('600px update pane toggles channel, displays download progress and controls cancel/retry/apply', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(600, 600);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final downloader = _ControlledDownloader();
    final controller = (await tester.runAsync(() async {
      final sandbox = await _sandbox();
      return _controller(
        sandbox, release: _release(Uri.parse('https://fixture.invalid')),
        downloader: (path) => downloader..outputDir = path,
      );
    }))!;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: GeneralUpdatePane(controller: controller)),
    ));
    final toggle = find.byKey(const ValueKey('general-prerelease-channel'));
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);

    final check = find.byKey(const ValueKey('general-check-update'));
    await tester.tap(check);
    await tester.pumpAndSettle();
    expect(find.text('实验性版本'), findsOneWidget);
    final download = find.byKey(const ValueKey('general-download-update'));
    final cancel = find.byKey(const ValueKey('general-cancel-update'));
    final retry = find.byKey(const ValueKey('general-retry-update'));
    final apply = find.byKey(const ValueKey('general-apply-update'));
    await tester.ensureVisible(download);
    await tester.tap(download);
    await _pumpUntil(tester, () => downloader.started.isCompleted);
    final bar = tester.widget<LinearProgressIndicator>(
      find.byKey(const ValueKey('general-update-progress')),
    );
    expect(bar.value, closeTo(4 / _package.length, .001));
    expect(tester.widget<FilledButton>(check).onPressed, isNull);
    expect(tester.widget<SwitchListTile>(toggle).onChanged, isNull);
    expect(apply, findsNothing);

    await tester.ensureVisible(cancel);
    await tester.tap(cancel);
    await _pumpUntil(tester, () => controller.progress.value.phase == UpdatePhase.failed);
    expect(find.textContaining('已取消'), findsOneWidget);
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await _pumpUntil(tester, () => controller.progress.value.phase == UpdatePhase.readyToApply);
    expect(find.text('SHA-256 校验通过'), findsOneWidget);
    expect(tester.widget<FilledButton>(apply).onPressed, isNotNull);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

Future<Directory> _sandbox() async {
  final directory = await Directory.current.createTemp('test-self-update-');
  addTearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });
  return directory;
}

Future<File> _target(Directory sandbox, {required bool installer}) async {
  final dir = await Directory(p.join(sandbox.path, 'app')).create();
  if (installer) await File(p.join(dir.path, 'uninstall.exe')).writeAsString('fixture');
  return File(p.join(dir.path, 'vela_desktop.exe')).writeAsString('fixture');
}

Future<VelaSelfUpdateController> _controller(
  Directory sandbox, {
  VelaReleaseInfo? release,
  EnhancementDownloader Function(String)? downloader,
}) async {
  final executable = await _target(sandbox, installer: true);
  final checker = _FixtureChecker(release);
  final controller = VelaSelfUpdateController(
    checker: checker,
    settings: AppSettingsStore(persistToDisk: false),
    windows: WindowsUpdateHandoff(
      dataRoot: p.join(sandbox.path, 'VelaData'),
      executablePath: executable.path,
      readInstallLocations: () async => [executable.parent.path],
    ),
    proxyResolver: WindowsProxyResolver(environment: {}, isWindowsOverride: false),
    downloader: downloader,
  );
  addTearDown(() {
    controller.dispose();
    checker.close();
  });
  return controller;
}

VelaReleaseInfo _release(Uri base, {bool hasManifest = true}) => VelaReleaseInfo(
  tagName: 'v1.0.0-rc.1',
  version: SemanticVersion.tryParse('v1.0.0-rc.1')!,
  htmlUrl: _releaseUrl,
  installer: VelaReleaseAsset(_assetName, base.resolve('/package'), _package.length),
  checksums: hasManifest ? VelaReleaseAsset('SHA256SUMS.txt', base.resolve('/sums'), 100) : null,
  isPrerelease: true,
);

Future<({Uri base, List<String> requests})> _releaseServer(String sums) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  final requests = <String>[];
  server.listen((request) async {
    requests.add(request.uri.path);
    final body = switch (request.uri.path) {
      '/sums' => utf8.encode(sums),
      '/package' => _package,
      _ => <int>[],
    };
    request.response.contentLength = body.length;
    request.response.add(body);
    await request.response.close();
  });
  return (base: Uri(scheme: 'http', host: server.address.address, port: server.port), requests: requests);
}

Future<List<File>> _downloadArtifacts(Directory sandbox) => sandbox.list(recursive: true)
    .where((entry) => entry is File && (p.basename(entry.path).startsWith('update.') ||
        entry.path.endsWith('.part') || entry.path.endsWith('.meta.json')))
    .cast<File>().toList();

class _FixtureChecker extends ReleaseUpdateChecker {
  _FixtureChecker(this.release);
  final VelaReleaseInfo? release;

  @override
  Future<VelaReleaseInfo?> checkChannel(UpdateChannel channel) async => release;
}

class _RecordingPortable extends WindowsUpdateHandoff {
  _RecordingPortable({super.dataRoot, super.executablePath})
    : super(readInstallLocations: () async => []);

  List<int>? stagedBytes;

  @override
  Future<Directory> stageZip(File zip, Directory work) async {
    stagedBytes = await zip.readAsBytes();
    return work;
  }
}

class _ControlledDownloader extends EnhancementDownloader {
  _ControlledDownloader() : super(cacheDir: '');

  final started = Completer<void>();
  late String outputDir;

  @override
  Future<String> readSmallText(
    Uri uri, {
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    int maxBytes = 256 * 1024,
  }) async => '$_digest  $_assetName';

  @override
  Future<String> downloadFile({
    required Uri uri,
    required String fileName,
    required int sizeBytes,
    required String sha256Hex,
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    required ComponentDownloadProgressCallback onProgress,
    void Function()? onVerifying,
  }) async {
    if (!started.isCompleted) {
      final cancelled = Completer<void>();
      cancelToken.addListener(cancelled.complete);
      onProgress(receivedBytes: 4, totalBytes: sizeBytes, speedBytesPerSec: 10, resumed: false);
      started.complete();
      await cancelled.future;
      throw const EnhancementInstallerException(EnhancementDownloadErrorCode.cancelled, 'cancelled');
    }
    onVerifying?.call();
    return (await File(p.join(outputDir, fileName)).writeAsBytes(_package)).path;
  }
}

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final elapsed = Stopwatch()..start();
  while (!condition()) {
    if (elapsed.elapsed > timeout) {
      fail('Timed out waiting for widget condition');
    }
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    await tester.pump();
  }
}

class _DirectHttpOverrides extends HttpOverrides {}
