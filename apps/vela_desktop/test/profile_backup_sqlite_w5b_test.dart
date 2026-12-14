import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/startup/local_startup_service.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

void main() {
  const fixtures = 'test/fixtures/m1_legacy';
  late Directory dir;
  late VelaDataDir data;
  late SqliteLibraryRepository db;
  late File source;
  late File state;
  late File bindings;
  late File settings;

  VelaProfileBackupService service({void Function(String)? hook}) =>
      VelaProfileBackupService(directory: Directory(data.rootPath),
          repository: db, beforeWriteHook: hook);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vela-profile-db-');
    data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
    await Directory(data.rootPath).create();
    state = await File('$fixtures/vela_state.v2.json').copy(data.child('vela_state.json'));
    bindings = await File('$fixtures/vela_danmaku_bindings.json')
        .copy(data.child('vela_danmaku_bindings.json'));
    db = await SqliteLibraryRepository.open(data);
    addTearDown(() async {
      await db.close();
      await dir.delete(recursive: true);
    });
    settings = await File(data.child('vela_settings.json')).writeAsString('{"version":1}');
    final raw = jsonDecode(await File('$fixtures/portable.vela-profile').readAsString());
    raw['allowSpeedWithEnhancement'] = true;
    raw['runtime'] = const AppRuntimePreferences(allowMultiInstance: true).toJson();
    raw['recentWatch'][0]['lastPositionMs'] = 88000;
    raw['recentWatch'][0]['lastOpenedAt'] = '2026-12-12T12:00:00.000Z';
    raw['recentWatch'].add({'displayTitle': 'Other', 'lastPositionMs': 19000});
    source = await File(data.child('in.vela-profile')).writeAsString(jsonEncode(raw));
    expect(VelaProfileBackup.decodeAndValidate(await source.readAsString()).isValid, isTrue);
  });

  test('v1 export ignores stale JSON and includes pending progress and bindings', () async {
    await state.writeAsString('{}');
    await bindings.writeAsString('{"version":1,"danmakuPreferences":{"opacity":0.5}}');
    final file = File(data.child('out.vela-profile'));
    expect((await service().exportToFile(file)).success, isTrue);
    final raw = await file.readAsString();
    expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(raw), isEmpty);
    expect(raw, isNot(contains('orbit-01.mkv')));
    final profile = VelaProfileBackup.decodeAndValidate(raw).profile!;
    expect(profile.schemaVersion, VelaProfileBackup.currentSchemaVersion);
    expect(profile.recentWatch.map((r) => r['lastPositionMs']), unorderedEquals([30000, 45000]));
    expect(profile.danmakuBindings.single['episodeId'], 401);
    expect(profile.danmakuSeriesBindings.single['bangumiId'], 301);
    expect(profile.danmakuPreferences!['opacity'], 0.5);
  });

  test('non-v1 slot metadata cannot block an otherwise portable progress export', () async {
    await db.transaction((tx) => tx.putWatch(LibraryWatchRecord(
      recordId: 'custom', lastOpenedAt: DateTime.utc(2026),
      lastPositionMs: 6789, durationMs: 120000, displayTitle: 'Custom',
      metadata: {'lastSlot': 'custom-slot'},
    )));
    final profile = await service().buildProfile();
    expect(profile.recentWatch.map((r) => r['lastPositionMs']), contains(6789));
    expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(profile.toJson()), isEmpty);
  });

  test('file failure rolls back files and leaves SQLite applied for restart', () async {
    final oldState = await state.readAsBytes();
    final oldBindings = await bindings.readAsBytes();
    var sawWrite = false;
    final result = await service(hook: (name) {
      if (name == 'vela_danmaku_bindings.json') {
        sawWrite = settings.readAsStringSync().contains('allowSpeedWithEnhancement');
        throw const FileSystemException('injected');
      }
    }).importFromFile(source);
    expect(result.success, isFalse);
    expect(sawWrite, isTrue);
    expect(await settings.readAsString(), '{"version":1}');
    expect(await state.readAsBytes(), oldState);
    expect(await bindings.readAsBytes(), oldBindings);
    final journal = await db.readSnapshot((v) => v.pendingImport());
    expect(journal?.phase, LibraryImportPhase.applied);
    expect((await db.readSnapshot((v) => v.watchHistory())).single.lastPositionMs, 88000);
    expect((await db.readSnapshot((v) => v.pendingWatch())).map((r) => r.watch.lastPositionMs),
        unorderedEquals([45000, 19000]));
    final snapshot = File(data.child('library/.profile-import.json'));
    expect(await snapshot.exists(), isTrue);
    final savedJournal = await snapshot.readAsBytes();
    expect((await service().importFromFile(source)).success, isFalse);
    expect(await snapshot.readAsBytes(), savedJournal);
    // A second merge would restore 88000 or append a duplicate pending row.
    await db.transaction((tx) async {
      final old = (await tx.watchHistory()).single;
      await tx.putWatch(LibraryWatchRecord(
        recordId: old.recordId, lastOpenedAt: DateTime.utc(2024),
        lastPositionMs: 777, durationMs: old.durationMs, displayTitle: old.displayTitle,
        metadata: old.metadata, locator: old.locator, episodeKey: old.episodeKey,
      ));
    });
    await db.close();
    await settings.writeAsString('{"partiallyWritten":true}');
    db = await SqliteLibraryRepository.open(data);
    final retry = await service().recoverPendingImport();
    expect(retry.success, isTrue);
    expect((await db.readSnapshot((v) => v.watchHistory())).single.lastPositionMs, 777);
    expect(await db.readSnapshot((v) => v.pendingWatch()), hasLength(2));
    expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
    expect(await snapshot.exists(), isFalse);
    expect(await settings.readAsString(), isNot(contains('partiallyWritten')));
    expect(await settings.readAsString(), contains('allowSpeedWithEnhancement'));
    expect(await File(data.child(LocalStartupService.multiInstanceMarker)).exists(), isTrue);
    expect(jsonDecode(await bindings.readAsString()), {
      'version': 1, 'danmakuPreferences': {'opacity': 0.6},
    });
    expect(await state.readAsBytes(), oldState);
    expect((await service().recoverPendingImport()).needsReload, isFalse);
  });

  test('phase two row failure rolls back history and leaves only prepared', () async {
    final raw = jsonDecode(await source.readAsString());
    raw['danmakuSeriesBindings'] = [{'seriesKey': 'invalid'}];
    await source.writeAsString(jsonEncode(raw));
    expect((await service().importFromFile(source)).success, isFalse);
    await db.readSnapshot((v) async {
      expect((await v.pendingImport())?.phase, LibraryImportPhase.prepared);
      expect((await v.watchHistory()).single.lastPositionMs, 30000);
      expect(await v.pendingWatch(), hasLength(1));
    });
    await db.close();
    db = await SqliteLibraryRepository.open(data);
    expect((await service().recoverPendingImport()).success, isTrue);
    expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
    expect(await settings.readAsString(), '{"version":1}');
  });

  test('marker failure restores seven file snapshots before applied retry', () async {
    final full = VelaProfileBackup.sanitized(
      exportedAtUtcIso: '2026-12-12T00:00:00Z', appVersion: '1',
      shortcuts: ShortcutConfig.defaults,
      appearance: AppearancePreferences.defaults,
      playback: PlaybackPreferences.defaults,
      runtime: const AppRuntimePreferences(allowMultiInstance: true),
      enhancementEnabled: true,
      audio: AudioPreferences.defaults,
      danmakuPreferences: {'opacity': 0.7},
      danmakuBlockRules: DanmakuBlockListConfig.defaults,
    );
    await source.writeAsString(full.encodePrettyJson());
    final oldBindings = await bindings.readAsBytes();
    final names = <String>[];
    final result = await service(hook: (name) {
      if (name == LocalStartupService.multiInstanceMarker) throw StateError('marker');
      names.add(name);
    }).importFromFile(source);
    expect(result.success, isFalse);
    expect(names, hasLength(7));
    expect(await bindings.readAsBytes(), oldBindings);
    expect(await settings.readAsString(), '{"version":1}');
    for (final name in names) {
      if (name != 'vela_settings.json' && name != 'vela_danmaku_bindings.json') {
        expect(await File(data.child(name)).exists(), isFalse);
      }
    }
    expect((await service().recoverPendingImport()).success, isTrue);
    for (final name in [...names, LocalStartupService.multiInstanceMarker]) {
      expect(await File(data.child(name)).exists(), isTrue);
    }
    expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
  });

  test('prepared restart aborts without touching live rows or files', () async {
    final profile = VelaProfileBackup.decodeAndValidate(await source.readAsString()).profile!;
    await db.transaction((tx) => tx.prepareImport('aborted', profile));
    final snapshot = await File(data.child('library/.profile-import.json')).writeAsString('{}');
    await db.close();
    db = await SqliteLibraryRepository.open(data);
    expect((await service().recoverPendingImport()).success, isTrue);
    expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
    expect((await db.readSnapshot((v) => v.watchHistory())).single.lastPositionMs, 30000);
    expect(await db.readSnapshot((v) => v.pendingWatch()), hasLength(1));
    expect(await snapshot.exists(), isFalse);
    expect(await settings.readAsString(), '{"version":1}');
  });

  test('v1 round trip restores both binding types and exact pending match via repository', () async {
    final file = File(data.child('roundtrip.vela-profile'));
    expect((await service().exportToFile(file)).success, isTrue);
    final oldBindings = await bindings.readAsBytes();
    final oldState = await state.readAsBytes();
    await db.transaction((tx) async {
      await tx.setEpisodeBinding((await tx.episodeBindings()).single.key, null);
      await tx.setSeriesBinding('orbit', null);
    });
    expect((await service().importFromFile(file)).success, isTrue);
    expect(await bindings.readAsBytes(), oldBindings);
    expect(await state.readAsBytes(), oldState);
    await db.readSnapshot((v) async {
      expect((await v.episodeBindings()).single.episodeId, 401);
      expect((await v.seriesBindings()).single.bangumiId, 301);
      expect((await v.pendingWatch()).single.watch.lastPositionMs, 45000);
      expect(await v.pendingImport(), isNull);
    });
  });
}
