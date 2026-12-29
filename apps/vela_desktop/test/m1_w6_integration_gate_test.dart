import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/app/desktop_player_factory.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/storage/credentials/credential_store.dart';
import 'package:vela_desktop/src/storage/credentials/win32_dpapi_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

import 'control_center_ui_test.dart'
    show ControlCenterFakeDanmakuPipeline, ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend, ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;
import 'credential_store_w4b_test.dart'
    show credentialSentinel, expectNoCredentialLeak, containsCredentialSentinel;

Future<bool> _sqliteLoaded() async {
  final result = await Process.run('tasklist.exe', [
    '/m', 'sqlite3.dll', '/fi', 'PID eq $pid', '/fo', 'csv', '/nh',
  ], stdoutEncoding: latin1);
  expect(result.exitCode, 0);
  return result.stdout.toString().toLowerCase().contains('sqlite3.dll');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('production pre-frame stores cannot persist legacy JSON', () {
    final graph = DesktopPlayerFactory.createDefault(
      VelaRuntimeConfig.load(),
      onInstallActivated: () async {},
      onBeforeUninstall: () async {},
    );
    expect(graph.history.persistToDisk, isFalse);
    expect(graph.bindingCache.persistToDisk, isFalse);
  });

  test('desktop retirement and controller boundaries', () {
    final app = Directory('lib/src/app');
    final controller = File('lib/src/app/vela_player_controller.dart');
    expect(controller.readAsLinesSync().length, lessThan(1200));
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      final source = file.readAsStringSync();
      expect(source.contains('usesMpv' 'Danmaku'), isFalse, reason: file.path);
      if (file.parent.absolute.path != app.absolute.path) continue;
      if (!file.path.endsWith('vela_player_controller.dart')) {
        expect(source, isNot(contains('vela_player_controller.dart')));
      }
    }
  });

  late Directory root;
  late VelaDataDir data;
  late StartupTimingRecorder timing;
  late DesktopLibrary library;
  late File db;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vela_w6_');
    data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    await Directory(data.rootPath).create();
    db = File(data.child('library/vela.db'));
    timing = StartupTimingRecorder()..startMain();
    library = DesktopLibrary(data, recorder: timing, endOfFrame: () async {});
  });

  tearDown(() async {
    await library.close();
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<void> seed() async {
    for (final name in ['vela_state.v2.json', 'vela_danmaku_bindings.json']) {
      await File('test/fixtures/m1_legacy/$name').copy(data.child(name.replaceFirst('.v2', '')));
    }
  }

  test('prewarm and startup share one open after both frame signals', () async {
    await seed();
    var opens = 0;
    final frame = Completer<void>();
    library = DesktopLibrary(data, recorder: timing, endOfFrame: () => frame.future,
      open: (dir) {
        opens++;
        return SqliteLibraryRepository.open(dir);
      },
    );
    library.bindings.warmUp();
    final pending = library.ready();
    await Future<void>.delayed(Duration.zero);
    expect(opens, 0);
    timing.markAppFirstFrame();
    await Future<void>.delayed(Duration.zero);
    expect(opens, 0);
    expect(await db.exists(), isFalse);
    if (Platform.isWindows) expect(await _sqliteLoaded(), isFalse);
    frame.complete();
    await pending;
    expect(opens, 1);
    expect(library.takeTemporaryStorageWarning(), isFalse);
    if (Platform.isWindows) expect(await _sqliteLoaded(), isTrue);
    final t = timing.snapshot();
    expect(t.sqliteOpenStartedMs!, greaterThanOrEqualTo(t.appFirstFrameMs!));
    expect(t.historyReadyMs!, greaterThanOrEqualTo(t.sqliteOpenStartedMs! + t.sqliteOpenMs!));
    expect(t.initialMigrationMs, isNotNull);
    expect(library.history.entries.single.episodeKey, 'orbit-01');
    expect(library.bindings.length, 1);
    expect(library.history.repository, same(library.backup!.repository));
    expect(library.bindings.repository, same(library.backup!.repository));
    expect((await library.backup!.buildProfile()).recentWatch, hasLength(2));
  });

  test('close before first frame cancels startup without touching disk', () async {
    final pending = library.ready();
    await library.close();
    await pending;
    timing.markAppFirstFrame();
    await library.close();
    expect(await db.exists(), isFalse);
    expect(timing.snapshot().sqliteOpenStartedMs, isNull);
  });

  test('applied v1 import restores preferences before binding prewarm', () async {
    final source = File('test/fixtures/m1_legacy/portable.vela-profile');
    final profile = VelaProfileBackup.decodeAndValidate(await source.readAsString()).profile!;
    final repo = await SqliteLibraryRepository.open(data);
    try {
      await repo.transaction((tx) async {
        await tx.prepareImport('restore-w6', profile);
        await tx.markImportApplied('restore-w6');
      });
    } finally {
      await repo.close();
    }
    library.bindings.warmUp();
    timing.markAppFirstFrame();
    await library.ready();
    expect(library.bindings.danmakuPreferences?['opacity'], 0.6);
    expect(await library.backup!.repository!.readSnapshot((v) => v.pendingImport()), isNull);
  });

  test('held migration lock fails open without a late database creator', () async {
    if (!Platform.isWindows) return;
    await db.parent.create();
    final handle = await File(data.child('library/.migration.lock')).open(mode: FileMode.append);
    try {
      await handle.lock();
      timing.markAppFirstFrame();
      await library.ready().timeout(const Duration(seconds: 6));
      expect(timing.snapshot().libraryFailure, 'open.busyLocked');
      expect(library.takeTemporaryStorageWarning(), isTrue);
      expect(library.takeTemporaryStorageWarning(), isFalse);
      expect(library.backup, isNull);
    } finally {
      await handle.close();
    }
    await library.close();
    expect(await db.exists(), isFalse);
  });

  VelaPlayerController makePlayer(ControlCenterFakePlayerBackend backend) {
    final controller = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: library.history,
      danmakuBindingCache: library.bindings,
      library: library,
    );
    addTearDown(controller.dispose);
    return controller;
  }

  test('immediate local open waits for frame and survives unavailable storage', () async {
    library = DesktopLibrary(data, recorder: timing, endOfFrame: () async {},
      open: (_) async => throw const FileSystemException('denied'));
    final backend = ControlCenterFakePlayerBackend();
    final controller = makePlayer(backend);
    final opening = controller.openMediaItem(const MediaItem(
      id: 'episode', providerId: 'test', kind: MediaSourceKind.localFile,
      displayTitle: 'Episode', locator: 'episode.mkv',
    ));
    await Future<void>.delayed(Duration.zero);
    expect(backend.currentState.status, PlaybackStatus.idle);
    timing.markAppFirstFrame();
    await opening;
    expect(timing.snapshot().libraryFailure, 'open.permissionOrIo');
    expect(backend.currentState.status, PlaybackStatus.playing);
    expect(timing.snapshot().firstPlaybackMs, isNull,
        reason: 'Playing at the initial position is not evidence of advancement');
    await controller.closeWindow();
  });

  test('open failure leaves both stores memory-only and disables transfer', () async {
    library = DesktopLibrary(data, recorder: timing, endOfFrame: () async {},
      open: (_) async => throw const FileSystemException('denied'));
    timing.markAppFirstFrame();
    await library.ready();
    expect(timing.snapshot().libraryFailure, 'open.permissionOrIo');
    expect(library.backup, isNull);
    await _writeBoth(library);
    expect(library.history.entries, hasLength(1));
    expect(library.bindings.length, 1);
    expect(await Directory(data.rootPath).list().isEmpty, isTrue);
  });

  for (final update in [false, true]) {
    test('exit drains outstanding writes before return (update=$update)', () async {
      timing.markAppFirstFrame();
      final controller = makePlayer(ControlCenterFakePlayerBackend());
      await controller.ensureHistoryLoaded();
      final repo = library.backup!.repository!;
      final entered = Completer<void>();
      final release = Completer<void>();
      final barrier = repo.transaction<void>((_) async {
        entered.complete();
        await release.future;
      });
      await Future.any([entered.future, barrier]);
      var written = false;
      final writes = _writeBoth(library).then<void>((_) { written = true; });
      bool? writtenAtReturn;
      Future<void> observe(Future<void> exit) => exit.then<void>((_) {
        writtenAtReturn = written;
      });
      void requireDrained() {
        if (writtenAtReturn != true) throw StateError('Exit preceded writes');
      }

      try {
        await pumpEventQueue();
        expect(written, isFalse);
        await observe(Future<void>.value());
        expect(writtenAtReturn, isFalse);
        expect(requireDrained, throwsStateError);
        writtenAtReturn = null;
        final exit = observe(update ? controller.shutdownForUpdate() : controller.closeWindow());
        try {
          await pumpEventQueue();
          expect(writtenAtReturn, isNull);
          expect(written, isFalse);
        } finally {
          release.complete();
          await exit;
        }
        requireDrained();
      } finally {
        if (!release.isCompleted) release.complete();
        await barrier;
      }
      await writes;
      await expectLater(repo.flush(), throwsStateError);
      expect(await File('${db.path}-wal').exists(), isFalse);
      final reopened = await SqliteLibraryRepository.open(data);
      try {
        await reopened.readSnapshot((v) async {
          final history = await v.watchHistory();
          final bindings = await v.episodeBindings();
          expect(history, hasLength(1));
          expect(bindings, hasLength(1));
          final watch = history.single;
          final binding = bindings.single;
          expect(watch.locator, 'episode.mkv');
          expect(watch.displayTitle, 'Episode');
          expect(watch.episodeKey, 'one');
          expect(watch.lastPositionMs, 12000);
          expect(watch.durationMs, 1440000);
          expect(watch.metadata['partialHash16Mb'], '0123456789abcdef0123456789abcdef');
          expect(binding.mediaCanonicalId, 'series');
          expect(binding.episodeKey, watch.episodeKey);
          expect(binding.episodeId, 42);
          expect(binding.label, 'Episode');
          expect(binding.serverUrl, 'https://example.invalid');
          expect(binding.serverLabel, 'Fixture');
        });
      } finally {
        await reopened.close();
      }
      await root.delete(recursive: true);
      expect(await root.exists(), isFalse);
    });
  }

  test('real vault marker absent from live WAL, database, export and diagnostics', () async {
    if (!Platform.isWindows) return;
    const key = 'endpoint-a';
    final vault = Win32DpapiCredentialStore(dataDir: data);
    expect(containsCredentialSentinel(utf8.encode(credentialSentinel)), isTrue);
    final random = Random.secure();
    final suffix = base64Url.encode(List.generate(32, (_) => random.nextInt(256)));
    await vault.write(key, utf8.encode(credentialSentinel + suffix));
    timing.markAppFirstFrame();
    await library.ready();
    await _writeBoth(library);
    final service = library.backup!;
    await service.repository!.transaction((tx) => tx.putEndpoint(MediaSourceEndpoint(
      endpointId: key, credentialRef: key, kind: MediaSourceKind.privateCloud,
      displayName: 'Cloud', baseUri: Uri.https('example.invalid', '/media'),
    )));
    expect((await service.repository!.readSnapshot((v) => v.endpoints())).single.credentialRef, key);
    final profile = File(data.child('export.vela-profile'));
    expect((await service.exportToFile(profile)).success, isTrue);
    final raw = await profile.readAsString();
    expectNoCredentialLeak(utf8.encode(raw));
    final exported = VelaProfileBackup.decodeAndValidate(raw).profile!;
    expect(exported.schemaVersion, VelaProfileBackup.currentSchemaVersion);
    expect(exported.recentWatch, hasLength(1));
    expect(exported.danmakuBindings.single['episodeId'], 42);
    const snapshot = StartupEnvironmentSnapshot(status: StartupStatus.probeFailed);
    final summary = await StartupDiagnosticsSummary.buildFor(snapshot);
    final log = await vault.withSecret(key, (bytes) => 'Bearer ${utf8.decode(bytes)}');
    final report = StartupDiagnosticsSummary.redact(StartupDiagnosticsSummary.compose(
      snapshot: snapshot, planBLogTail: log, danmuApiLogTail: 'token=$credentialSentinel',
    ));
    expect(report, contains('token=<redacted>'));
    try {
      await vault.withSecret<void>(key, (bytes) => throw StateError(utf8.decode(bytes)));
      fail('Expected sanitized failure');
    } on CredentialStoreException catch (error) {
      expect(error.reason, CredentialFailure.actionFailed);
      await File(data.child('diagnostics.log')).writeAsString('$summary\n$report\n$error');
    }
    final wal = File('${db.path}-wal');
    expect(await wal.length(), greaterThan(32));
    expectNoCredentialLeak(await wal.readAsBytes());
    await for (final file in root.list(recursive: true).where((f) => f is File)) {
      if (!file.path.endsWith('-shm')) expectNoCredentialLeak(await File(file.path).readAsBytes());
    }
    await library.close();
    expectNoCredentialLeak(await db.readAsBytes());
  });
}

Future<void> _writeBoth(DesktopLibrary library) async {
  await Future.wait([
    library.history.upsert(RecentWatchEntry(
      locator: 'episode.mkv', displayTitle: 'Episode', episodeKey: 'one',
      lastPosition: const Duration(seconds: 12), duration: const Duration(minutes: 24),
      lastOpenedAt: DateTime.now(), partialHash16Mb: '0123456789abcdef0123456789abcdef',
    )),
    library.bindings.put(DanmakuEpisodeBinding(
      mediaCanonicalId: 'series', episodeKey: 'one', episodeId: 42, label: 'Episode',
      serverUrl: 'https://example.invalid', serverLabel: 'Fixture', updatedAt: DateTime.now(),
    )),
  ]);
}
