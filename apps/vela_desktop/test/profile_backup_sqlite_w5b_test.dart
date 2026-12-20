import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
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

  VelaProfileBackupService service({
    void Function(String)? hook,
    Future<void> Function(String)? phaseHook,
  }) => VelaProfileBackupService(
    directory: Directory(data.rootPath),
    repository: db,
    beforeWriteHook: hook,
    beforePhaseHook: phaseHook,
  );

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

  test('profile reload preserves SQLite metadata and merges source keys', () async {
    final target = DanmakuDirectTargetBinding(
      mediaCanonicalId: 'series',
      episodeKey: 'ep-1',
      platformId: 'bilibili',
      canonicalTargetKey: 'bilibili:video:BV1xx411c7mD:p2',
      updatedAt: DateTime.utc(2026, 6, 1),
    );
    final direct = [target.toJson()];
    await bindings.writeAsString(jsonEncode({
      'version': 1,
      'directTargetBindings': direct,
      'danmakuPreferences': {'opacity': 0.5},
      'danmakuSourceStates': [
        {'sourceKey': 'bili', 'enabled': false},
        {'sourceKey': 'dandan', 'enabled': true},
      ],
    }));
    final store = DiskDanmakuBindingStore(repository: db, persistToDisk: false);
    await store.load();
    expect(store.danmakuPreferences?['opacity'], 0.5);
    await source.writeAsString(const VelaProfileBackup(
      exportedAtUtcIso: '2026-12-12T00:00:00Z',
      appVersion: '1.0.0',
      danmakuPreferences: {'opacity': 0.72},
      danmakuSourceStates: [DanmakuSourceStateEntry(sourceKey: 'dandan', enabled: false)],
    ).encodePrettyJson());
    expect((await service().importFromFile(source)).success, isTrue);
    final saved = jsonDecode(await bindings.readAsString());
    expect(saved['directTargetBindings'], direct);
    expect(saved['danmakuPreferences']['opacity'], 0.72);
    expect(saved['danmakuSourceStates'], unorderedEquals([
      {'sourceKey': 'bili', 'enabled': false},
      {'sourceKey': 'dandan', 'enabled': false},
    ]));
    await store.reload();
    expect(store.danmakuPreferences?['opacity'], 0.72);
    expect(store.danmakuSourceStates, hasLength(2));
    expect(await service().readStoredDanmakuSourceStates(), store.danmakuSourceStates);
    expect(store.danmakuSourceStates.every((state) => !state.enabled), isTrue);
    expect(store.getDirectTarget(target.key)?.toJson(), target.toJson());
    await source.writeAsString(const VelaProfileBackup(
      exportedAtUtcIso: '2026-12-12T00:00:00Z',
      appVersion: '1.0.0',
      danmakuSourceStates: [],
    ).encodePrettyJson());
    expect((await service().importFromFile(source)).success, isTrue);
    await store.reload();
    expect(store.danmakuSourceStates, isEmpty);
    expect(store.getDirectTarget(target.key)?.toJson(), target.toJson());
    expect(store.danmakuPreferences?['opacity'], 0.72);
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

  test('file failure rolls back both files and SQLite atomically under 5-phase transaction', () async {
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
    expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
    expect((await db.readSnapshot((v) => v.watchHistory())).single.lastPositionMs, 30000);
    expect(
      (await db.readSnapshot((v) => v.pendingWatch()))
          .where((r) => r.status == PendingWatchStatus.pending)
          .map((r) => r.watch.lastPositionMs),
      equals([45000]),
    );
    final snapshot = File(data.child('library/.profile-import.json'));
    expect(await snapshot.exists(), isFalse);
    // Repeated recoverPendingImport on a clean rolled-back database is idempotent.
    final recovery = await service().recoverPendingImport();
    expect(recovery.success, isTrue);
    expect(recovery.needsReload, isFalse);
  });

  test('phase two row failure rolls back history and cleans journal atomically', () async {
    final raw = jsonDecode(await source.readAsString());
    raw['danmakuSeriesBindings'] = [{'seriesKey': 'invalid'}];
    await source.writeAsString(jsonEncode(raw));
    expect((await service().importFromFile(source)).success, isFalse);
    await db.readSnapshot((v) async {
      expect(await v.pendingImport(), isNull);
      expect((await v.watchHistory()).single.lastPositionMs, 30000);
      expect(
        (await v.pendingWatch())
            .where((r) => r.status == PendingWatchStatus.pending),
        hasLength(1),
      );
    });
    expect(await File(data.child('library/.profile-import.json')).exists(), isFalse);
    await db.close();
    db = await SqliteLibraryRepository.open(data);
    expect((await service().recoverPendingImport()).success, isTrue);
    expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
    expect(await settings.readAsString(), '{"version":1}');
  });

  test('marker failure restores seven file snapshots and rolls back SQLite atomically', () async {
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
    for (final name in [...names, LocalStartupService.multiInstanceMarker]) {
      if (name != 'vela_settings.json' && name != 'vela_danmaku_bindings.json') {
        expect(await File(data.child(name)).exists(), isFalse);
      }
    }
    expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
    expect((await service().recoverPendingImport()).success, isTrue);
    expect(await settings.readAsString(), '{"version":1}');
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

  test('v4 schema keeps pending profile import journal recoverable', () async {
    final profile = VelaProfileBackup.decodeAndValidate(await source.readAsString()).profile!;
    await db.transaction((tx) => tx.prepareImport('v4-journal', profile));
    await db.close();
    db = await SqliteLibraryRepository.open(data);
    expect(db.schemaVersion, 4);
    expect((await db.readSnapshot((v) => v.pendingImport()))?.operationId, 'v4-journal');
    final recovery = await service().recoverPendingImport();
    expect(recovery.success, isTrue);
    expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
    expect((await service().importFromFile(source)).success, isTrue);
    await db.readSnapshot((v) async {
      expect(await v.pendingImport(), isNull);
      expect((await v.watchHistory()).single.lastPositionMs, 88000);
    });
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
