import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/ui/update_notice.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/quality/enhancement_downloader.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';
import 'package:vela_desktop/src/ui/control_center/general_update_pane.dart';
import 'package:vela_desktop/src/update/vela_self_update_controller.dart';
import 'package:vela_desktop/src/update/windows_update_handoff.dart';

import 'loopback_download_client.dart';

const _releaseUrl = 'https://github.com/Moonhan2025/Vela-player/releases/tag/v1.0.0-rc.1';
const _assetName = 'Vela-Setup-rc.exe';
final _package = utf8.encode('fixture installer');
final _digest = sha256.convert(_package).toString();
final _wrongDigest = sha256.convert([0]).toString();

class _NoticePlayer extends ChangeNotifier implements VelaPlayerController {
  _NoticePlayer(this.selfUpdate);

  @override
  final VelaSelfUpdateController selfUpdate;
  @override
  final ValueNotifier<MediaOpeningState> openingMediaNotifier = ValueNotifier(const MediaOpeningState());
  @override
  bool mediaVisible = true;
  @override
  WindowStateSnapshot get windowState => const WindowStateSnapshot();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'all release routes failed never exposes exception or endpoint',
    () async {
      final seen = <Uri>[];
      final checker = ReleaseUpdateChecker(
        client: MockClient((request) async {
          seen.add(request.url);
          throw http.ClientException('private');
        }),
      );
      final controller = VelaSelfUpdateController(
        settings: AppSettingsStore(persistToDisk: false),
        checker: checker,
      );
      addTearDown(controller.dispose);
      await controller.check();
      expect(seen.map((e) => e.host), [
        'gh-proxy.com',
        'ghfast.top',
        'api.github.com',
      ]);
      expect(seen.last.path, endsWith('/latest'));
      final progress = controller.progress.value;
      expect(progress.errorCode, 'mirrorsUnavailable');
      expect(progress.errorMessage, contains('镜像'));
      expect(progress.errorMessage, isNot(contains('ClientException')));
      expect(progress.errorMessage, isNot(contains('private')));
    },
  );

  testWidgets('standalone update pane borrows an externally provided checker', (tester) async {
    final checker = _FixtureChecker(null);
    addTearDown(checker.close);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: GeneralUpdatePane(checker: checker)),
    ));
    await tester.pumpWidget(const SizedBox.shrink());
    expect(checker.closed, isFalse);
  });

  test('release checker inherits controller proxy and stops when disposed during resolution', () async {
    final pending = Completer<WindowsRegistryProxySettings?>();
    final resolving = Completer<void>();
    final sandbox = await _sandbox();
    final controller = VelaSelfUpdateController(
      settings: AppSettingsStore(persistToDisk: false),
      windows: WindowsUpdateHandoff(dataRoot: sandbox.path),
      proxyResolver: WindowsProxyResolver(
        environment: const {},
        isWindowsOverride: true,
        registryReader: () {
          resolving.complete();
          return pending.future;
        },
      ),
    );
    var clients = 0;
    await controller.load();
    await HttpOverrides.runZoned(() async {
      final checking = controller.check();
      await Future.any([resolving.future, checking]);
      controller.dispose();
      pending.complete(null);
      await checking;
    }, createHttpClient: (_) {
      clients++;
      throw StateError('no outbound request permitted');
    });
    expect(resolving.isCompleted, isTrue);
    expect(clients, 0);
  });

  testWidgets('session checks once, waits for idle, and remembers later', (tester) async {
    final player = (await tester.runAsync(() async {
      final sandbox = await _sandbox();
      final controller = await _controller(sandbox,
          release: _release(Uri.parse('https://example.invalid/')));
      await controller.load();
      return _NoticePlayer(controller);
    }))!;
    addTearDown(player.dispose);
    addTearDown(player.openingMediaNotifier.dispose);
    Widget app() => MaterialApp(home: Scaffold(body: WorkspaceUpdateNotice(
      controller: player, autoCheck: true, obscured: false, preview: false,
      dismissPreview: () {}, onSettings: () {},
    )));
    await tester.pumpWidget(app());
    await tester.pump(const Duration(seconds: 5));
    expect(player.selfUpdate.progress.value.phase, UpdatePhase.idle);
    await tester.pump(const Duration(seconds: 2));
    // The settings store was loaded in runAsync and its completion crosses zones.
    for (var i = 0; i < 10 &&
        player.selfUpdate.progress.value.phase == UpdatePhase.checking; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(player.selfUpdate.progress.value.phase, UpdatePhase.available);
    expect(find.text('立即更新'), findsNothing);
    player.mediaVisible = false;
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.text('立即更新'), findsOneWidget);
    await tester.tap(find.text('稍后'));
    await tester.pumpWidget(app());
    await tester.pump(const Duration(seconds: 10));
    expect(find.text('立即更新'), findsNothing);
  });

  testWidgets('saved UI mirror routes checksums and payloads, retries restore progress, direct bypasses mirrors', (tester) async {
    final store = AppSettingsStore(persistToDisk: false);
    final seen = <Uri>[];
    final base = Uri.parse('https://github.com/Moonhan2025/Vela-player/releases/download/v1.0.0-rc.1/');
    final asset = base.resolve(_assetName);
    final sums = base.resolve('SHA256SUMS.txt');
    var corruptAll = false;
    var acceptMirror = false;
    late Directory sandbox;
    final controller = (await tester.runAsync(() => HttpOverrides.runWithHttpOverrides(() async {
      sandbox = await _sandbox();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((r) async {
        final url = seen.last;
        if (url == sums || url.toString() == 'https://edge.example.org/fast/$sums') {
          r.response.write('$_digest  $_assetName');
        } else if (url.host == 'ghfast.top') {
          r.response.statusCode = 503;
        } else if (url.host == 'gh-proxy.com') {
          r.response.statusCode = 404;
        } else if (corruptAll || (url != asset && !acceptMirror)) {
          r.response.add(List.filled(_package.length, 0));
        } else {
          r.response.add(_package);
        }
        await r.response.close();
      });
      return _controller(sandbox,
        settings: store,
        release: VelaReleaseInfo(
          tagName: 'v1.0.0-rc.1', version: SemanticVersion.tryParse('v1.0.0-rc.1')!,
          htmlUrl: _releaseUrl,
          installer: VelaReleaseAsset(_assetName, asset, _package.length),
          checksums: VelaReleaseAsset('SHA256SUMS.txt', sums, 128, sha256: sha256.convert(utf8.encode('$_digest  $_assetName')).toString()),
        ),
        downloader: (path) => EnhancementDownloader(
          cacheDir: path, retryBaseDelay: Duration.zero,
          httpClientFactory: () => LoopbackDownloadClient(server, seen.add),
        ),
      );
    }, _DirectHttpOverrides())))!;
    await tester.runAsync(() => controller.load().timeout(const Duration(seconds: 5)));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: GeneralUpdatePane(controller: controller))));
    Future<void> save(String value) async {
      final field = find.byKey(const ValueKey('download-source-prefix'));
      await tester.ensureVisible(field);
      await tester.enterText(field, value);
      final button = find.byKey(const ValueKey('download-source-save'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
    }
    await save('https://edge.example.org/fast');
    expect(store.downloadSourcePreferences.customMirrorPrefix, 'https://edge.example.org/fast/');
    await save('http://bad.invalid/?secret');
    expect(find.textContaining('请填写 HTTPS'), findsOneWidget);
    expect(store.downloadSourcePreferences.customMirrorPrefix, 'https://edge.example.org/fast/');
    final phases = <UpdatePhase>[];
    controller.progress.addListener(() => phases.add(controller.progress.value.phase));
    Future<void> download({bool reset = true}) async {
      seen.clear();
      await tester.runAsync(() => HttpOverrides.runWithHttpOverrides(() async {
        if (reset) {
          for (final file in await _downloadArtifacts(sandbox)) {
            await file.writeAsBytes([0]);
          }
        }
        await controller.download().timeout(const Duration(seconds: 8));
      }, _DirectHttpOverrides()));
      await tester.pump();
    }
    await tester.runAsync(() => controller.check().timeout(const Duration(seconds: 5)));
    await download();
    expect(seen, [
      Uri.parse('https://edge.example.org/fast/$sums'), Uri.parse('https://edge.example.org/fast/$asset'),
      Uri.parse('https://gh-proxy.com/$asset'),
      Uri.parse('https://ghfast.top/$asset'), Uri.parse('https://ghfast.top/$asset'), asset,
    ]);
    expect(phases, containsAllInOrder([UpdatePhase.verifying, UpdatePhase.downloading,
      UpdatePhase.verifying, UpdatePhase.readyToApply]));
    expect(find.text('下载来源 · 官方直连'), findsOneWidget);
    await download(reset: false);
    expect(seen, [Uri.parse('https://edge.example.org/fast/$sums')]);
    expect(controller.progress.value.source, DownloadHitSource.cache);
    acceptMirror = true;
    await download();
    expect(controller.progress.value.source, DownloadHitSource.mirror);
    expect(seen, [Uri.parse('https://edge.example.org/fast/$sums'), Uri.parse('https://edge.example.org/fast/$asset')]);
    corruptAll = true;
    await download();
    expect(controller.progress.value.errorCode, 'digestMismatch');
    expect(controller.progress.value.source, isNull);
    expect(controller.progress.value.errorMessage, isNot(contains('example.org')));
    await save('');
    expect(store.downloadSourcePreferences, DownloadSourcePreferences.defaults);
    final mode = find.byKey(const ValueKey('download-source-mode'));
    await tester.ensureVisible(mode);
    await tester.tap(mode);
    await tester.pumpAndSettle();
    await tester.tap(find.text('官方直连').last);
    await tester.pumpAndSettle();
    expect(store.downloadSourcePreferences.mode, DownloadSourceMode.officialDirect);
    corruptAll = false;
    await download();
    expect(seen, [sums, asset]);
    expect(controller.progress.value.source, DownloadHitSource.officialDirect);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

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

  test('cancel on first downloading notification prevents a package request', () =>
    HttpOverrides.runWithHttpOverrides(() async {
      final sandbox = await _sandbox();
      final server = await _releaseServer('$_digest  $_assetName');
      final controller = await _controller(sandbox, release: _release(server.base));
      await controller.check();
      var once = false;
      controller.progress.addListener(() {
        if (!once && controller.progress.value.phase == UpdatePhase.downloading) {
          once = true;
          controller.cancel();
        }
      });
      await controller.download();
      expect(controller.progress.value.errorCode, 'cancelled');
      expect(server.requests, isEmpty);
    }, _DirectHttpOverrides()),
  );

  for (final interrupted in [false, true]) {
    test('one click only restarts when still idle after verification, interrupted=$interrupted', () =>
        HttpOverrides.runWithHttpOverrides(() async {
      final sandbox = await _sandbox();
      final executable = await _target(sandbox, installer: true);
      final server = await _releaseServer('$_digest  $_assetName');
      final events = <String>[];
      var idle = true;
      final controller = VelaSelfUpdateController(
        settings: AppSettingsStore(persistToDisk: false),
        checker: _FixtureChecker(_release(server.base)),
        windows: _RecordingInstaller(dataRoot: p.join(sandbox.path, 'VelaData'),
          executablePath: executable.path, events: events),
        beforeShutdown: () async { idle = !interrupted; },
        shutdownPlayback: () async { events.add('shutdown'); },
        exitApplication: () => events.add('exit'),
      );
      addTearDown(controller.dispose);
      await controller.check();
      expect(server.requests, isEmpty);
      await controller.updateNow(mayRestart: () => idle);
      expect(server.requests, ['/sums', '/package']);
      expect(controller.progress.value.actualSha256, _digest);
      if (interrupted) {
        expect(events, isEmpty);
        expect(controller.progress.value.phase, UpdatePhase.readyToApply);
      } else {
        expect(events, ['shutdown', 'detached', 'exit']);
      }
    }, _DirectHttpOverrides()));
  }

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
      final candidates = await _downloadArtifacts(sandbox);
      expect(candidates, hasLength(2));
      for (final candidate in candidates) {
        expect(await candidate.readAsBytes(), _package);
      }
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

  test('portable staging retry rehashes the retained download without a second package request', () =>
    HttpOverrides.runWithHttpOverrides(() async {
      final sandbox = await _sandbox();
      final executable = await _target(sandbox, installer: false);
      final windows = _RecordingPortable(
        dataRoot: p.join(sandbox.path, 'VelaData'), executablePath: executable.path,
      )..failStaging = true;
      final server = await _releaseServer('$_digest  Vela-portable.zip');
      final checker = _FixtureChecker(_release(server.base));
      final controller = VelaSelfUpdateController(
        settings: AppSettingsStore(persistToDisk: false),
        checker: checker,
        windows: windows,
        proxyResolver: WindowsProxyResolver(environment: {}, isWindowsOverride: false),
      );
      addTearDown(controller.dispose);
      addTearDown(checker.close);
      var verified = 0;
      controller.progress.addListener(() {
        if (controller.progress.value.phase == UpdatePhase.verifying) verified++;
      });

      await controller.check();
      await controller.download();
      expect(controller.progress.value.phase, UpdatePhase.failed);
      final cache = (await _downloadArtifacts(sandbox)).single;
      expect(await cache.readAsBytes(), _package);
      expect(server.requests.where((request) => request == '/package'), hasLength(1));
      final beforeRetry = verified;

      windows.failStaging = false;
      await controller.retry();
      expect(controller.progress.value.phase, UpdatePhase.readyToApply);
      expect(verified, greaterThan(beforeRetry));
      expect(windows.stagedBytes, _package);
      expect(server.requests, ['/sums', '/package', '/sums']);

      await cache.writeAsBytes(List.filled(_package.length, 0));
      await controller.download();
      expect(controller.progress.value.phase, UpdatePhase.readyToApply);
      expect(server.requests, ['/sums', '/package', '/sums', '/sums', '/package']);
      expect(await cache.readAsBytes(), _package);
    }, _DirectHttpOverrides()),
  );

  test('a junction cannot redirect the update cache outside VelaDataDir', () =>
    HttpOverrides.runWithHttpOverrides(() async {
      final sandbox = await _sandbox();
      final outside = await Directory(p.join(sandbox.path, 'outside')).create();
      final updates = await Directory(p.join(sandbox.path, 'VelaData', 'updates')).create(recursive: true);
      final script = await File(p.join(sandbox.path, 'junction.ps1')).writeAsString(r'''
param($Path, $Target)
$ErrorActionPreference = 'Stop'
New-Item -ItemType Junction -Path $Path -Target $Target | Out-Null
''');
      final link = p.join(updates.path, 'downloads');
      final junction = await Process.run('pwsh.exe', [
        '-NoProfile', '-NonInteractive', '-File', script.path, '-Path', link, '-Target', outside.path,
      ]);
      expect(junction.exitCode, 0, reason: junction.stderr.toString());
      final server = await _releaseServer('$_digest  $_assetName');
      final controller = await _controller(sandbox, release: _release(server.base));

      await controller.check();
      await controller.download();

      expect(controller.progress.value.phase, UpdatePhase.failed);
      expect(server.requests, ['/sums']);
      expect(await outside.list().toList(), isEmpty);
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
    expect(await zip.readAsBytes(), _package);
  });

  test('missing or unrelated local checksums block staging until retry', () async {
    final sandbox = await _sandbox();
    final controller = await _controller(sandbox);
    final installer = await File(p.join(sandbox.path, 'Vela-Setup.exe')).writeAsBytes(_package);
    await controller.importPackage(installer.path);
    expect(controller.progress.value.phase, UpdatePhase.failed);
    expect(controller.progress.value.errorCode, 'missingDigest');
    expect(controller.progress.value.actualSha256, isNull);
    expect(controller.progress.value.expectedSha256, isNull);
    await controller.apply();
    final sums = File(p.join(sandbox.path, 'SHA256SUMS.txt'));
    await sums.writeAsString('$_digest  unrelated.exe');
    await controller.retry();
    expect(controller.progress.value.errorCode, 'missingDigest');
    await sums.writeAsString('$_digest  Vela-Setup.exe');
    await controller.retry();
    expect(controller.progress.value.phase, UpdatePhase.readyToApply);
    expect(controller.progress.value.expectedSha256, _digest);
  });

  test('installer startup failure redacts quoted spaced paths and credentials before storage', () async {
    final sandbox = await _sandbox();
    final executable = await _target(sandbox, installer: true);
    final windows = WindowsUpdateHandoff(
      dataRoot: p.join(sandbox.path, 'VelaData'),
      executablePath: executable.path,
      readInstallLocations: () async => [executable.parent.path],
    );
    final source = await File(p.join(sandbox.path, 'setup.exe')).writeAsBytes(_package);
    await File(p.join(sandbox.path, 'SHA256SUMS.txt')).writeAsString('$_digest  setup.exe');
    final sensitivePath = p.join(sandbox.path, 'Private Surname', 'secret.dll');
    final controller = VelaSelfUpdateController(
      settings: AppSettingsStore(persistToDisk: false),
      windows: windows,
      shutdownPlayback: () async => throw FormatException(
        'Cannot release "$sensitivePath" proxy=http://proxyUser:proxyPassword@fixture.invalid',
      ),
    );
    await controller.importPackage(source.path);
    await controller.apply();
    final progressError = controller.progress.value.errorMessage!;
    controller.dispose();

    final reloaded = VelaSelfUpdateController(
      settings: AppSettingsStore(persistToDisk: false), windows: windows,
    );
    addTearDown(reloaded.dispose);
    await reloaded.load();
    final failure = reloaded.installerFailure!;
    final persisted = await File(p.join(failure.directory.path, 'installer_failure.json')).readAsString();
    for (final message in [progressError, failure.summary, persisted]) {
      expect(message, contains('更新信息格式异常'));
      expect(message, isNot(contains('Cannot release')));
      expect(message, isNot(contains('Surname')));
      expect(message, isNot(contains('secret.dll')));
      expect(message, isNot(contains('proxyPassword')));
    }
    expect(failure.summary, contains('updates/${p.basename(failure.directory.path)}'));
    expect(await File(p.join(failure.directory.path, 'update.exe')).readAsBytes(), _package);
  });

  testWidgets('update pane surfaces the retained installer failure and opens its directory', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 900);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final reloaded = (await tester.runAsync(() async {
      final sandbox = await _sandbox();
      final executable = await _target(sandbox, installer: true);
      final windows = WindowsUpdateHandoff(
        dataRoot: p.join(sandbox.path, 'VelaData'),
        executablePath: executable.path,
        readInstallLocations: () async => [executable.parent.path],
      );
      final source = await File(p.join(sandbox.path, 'setup.exe')).writeAsBytes(_package);
      await File(p.join(sandbox.path, 'SHA256SUMS.txt')).writeAsString('$_digest  setup.exe');
      final failed = VelaSelfUpdateController(
        settings: AppSettingsStore(persistToDisk: false),
        windows: windows,
        shutdownPlayback: () async =>
            throw const FormatException('fixture installer handoff failure'),
      );
      await failed.importPackage(source.path);
      await failed.apply();
      failed.dispose();
      final controller = VelaSelfUpdateController(
        settings: AppSettingsStore(persistToDisk: false), windows: windows,
      );
      await controller.load();
      return controller;
    }))!;
    addTearDown(reloaded.dispose);
    expect(reloaded.installerFailure, isNotNull);

    Directory? opened;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: GeneralUpdatePane(
        controller: reloaded,
        openDirectory: (directory) async => opened = directory,
      )),
    ));
    await tester.pump();
    expect(find.text('上次安装未完成'), findsOneWidget);
    final summary = find.byKey(
      const ValueKey<String>('general-installer-failure-summary'),
    );
    expect(summary, findsOneWidget);
    expect(tester.widget<SelectableText>(summary).data, contains('安装包目录'));

    final openButton = find.byKey(
      const ValueKey<String>('general-open-installer-directory'),
    );
    await tester.ensureVisible(openButton);
    await tester.tap(openButton);
    await tester.pump();
    expect(opened?.path, reloaded.installerFailure!.directory.path);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('apply awaits thumbnail release, playback shutdown and detached start before exit', () async {
    final sandbox = await _sandbox();
    final executable = await _target(sandbox, installer: true);
    final events = <String>[];
    final windows = _RecordingInstaller(
      dataRoot: p.join(sandbox.path, 'VelaData'), executablePath: executable.path,
      events: events,
    );
    final source = await File(p.join(sandbox.path, 'setup.exe')).writeAsBytes(_package);
    await File(p.join(sandbox.path, 'SHA256SUMS.txt')).writeAsString('$_digest  setup.exe');
    final thumbnailStarted = Completer<void>();
    final thumbnailReleased = Completer<void>();
    final controller = VelaSelfUpdateController(
      settings: AppSettingsStore(persistToDisk: false),
      windows: windows,
      beforeShutdown: () async {
        thumbnailStarted.complete();
        await thumbnailReleased.future;
        events.add('thumbnail');
      },
      shutdownPlayback: () async {
        events.add('sidecar');
        await Future<void>.value();
        events.add('libmpv');
      },
      exitApplication: () => events.add('exit'),
    );
    addTearDown(controller.dispose);
    await controller.importPackage(source.path);
    final applying = controller.apply();
    await thumbnailStarted.future.timeout(const Duration(seconds: 8));
    expect(controller.progress.value.phase, UpdatePhase.applying);
    expect(events, isEmpty);
    await controller.apply();
    thumbnailReleased.complete();
    await applying;
    expect(events, ['thumbnail', 'sidecar', 'libmpv', 'detached', 'exit']);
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

  test('download emits sliding-window bytesPerSecond and clears it outside downloading', () async {
    final sandbox = await _sandbox();
    final downloader = _ControlledDownloader();
    final controller = await _controller(
      sandbox,
      release: _release(Uri.parse('https://fixture.invalid')),
      downloader: (path) => downloader..outputDir = path,
    );
    final downloadingRates = <int?>[];
    final nonDownloadingRates = <int?>[];
    controller.progress.addListener(() {
      final snap = controller.progress.value;
      if (snap.phase == UpdatePhase.downloading) {
        downloadingRates.add(snap.bytesPerSecond);
      } else {
        nonDownloadingRates.add(snap.bytesPerSecond);
      }
    });

    await controller.check();
    final dlFuture = controller.download();
    await downloader.started.future;
    expect(downloadingRates, contains(10));
    controller.cancel();
    await dlFuture;
    expect(controller.progress.value.phase, UpdatePhase.failed);
    expect(nonDownloadingRates.whereType<int>(), isEmpty);

    await controller.retry();
    expect(controller.progress.value.phase, UpdatePhase.readyToApply);
    expect(nonDownloadingRates.whereType<int>(), isEmpty);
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
  AppSettingsStore? settings,
  EnhancementDownloader Function(String)? downloader,
}) async {
  final executable = await _target(sandbox, installer: true);
  final checker = _FixtureChecker(release);
  final controller = VelaSelfUpdateController(
    checker: checker,
    settings: settings ?? AppSettingsStore(persistToDisk: false),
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
  portable: VelaReleaseAsset('Vela-portable.zip', base.resolve('/package'), _package.length),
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
  bool closed = false;

  @override
  void close() {
    closed = true;
    super.close();
  }

  @override
  Future<VelaReleaseInfo?> checkChannel(UpdateChannel channel) async => release;
}

class _RecordingPortable extends WindowsUpdateHandoff {
  _RecordingPortable({super.dataRoot, super.executablePath})
    : super(readInstallLocations: () async => []);

  List<int>? stagedBytes;
  bool failStaging = false;

  @override
  Future<Directory> stageZip(File zip, Directory work) async {
    stagedBytes = await zip.readAsBytes();
    if (failStaging) throw const FormatException('fixture staging failure');
    return work;
  }
}

class _RecordingInstaller extends WindowsUpdateHandoff {
  _RecordingInstaller({required super.dataRoot, required String executablePath, required this.events})
    : super(executablePath: executablePath, readInstallLocations: () async => [p.dirname(executablePath)]);

  final List<String> events;

  @override
  Future<Process> start(WindowsUpdatePlan plan, {ProcessStartMode mode = ProcessStartMode.detached}) async {
    expect(mode, ProcessStartMode.detached);
    events.add('detached');
    return Process.start(
      p.join(Platform.environment['SystemRoot']!, 'System32', 'where.exe'),
      [],
      mode: mode,
    );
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
