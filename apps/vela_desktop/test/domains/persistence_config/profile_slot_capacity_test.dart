import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

void main() {
  late VelaDataDir data;
  late SqliteLibraryRepository db;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('vela-profile-');
    addTearDown(() => root.delete(recursive: true));
    data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    await Directory(data.rootPath).create(recursive: true);
    db = await SqliteLibraryRepository.open(data);
    addTearDown(() => db.close());
  });

  File getConfig() => File(data.child('vela_enhancement.json'));

  Future<EnhancementPreferences> readConfig() async =>
      EnhancementPreferences.fromJson(
        jsonDecode(await getConfig().readAsString()),
      )!;

  Future<void> seed(String ids) async {
    final prefs = EnhancementPreferences.defaults.copyWith(
      enabled: true,
      customSlots: [
        for (final id in ids.split(''))
          CustomEnhancementSlot(
            id: id,
            name: 'Local $id',
            postProcess: MpvPostProcessConfig(
              glslShaderPaths: [data.child('$id.glsl')],
            ),
          ),
      ],
      activeCustomSlotId: ids[ids.length - 1],
    );
    await getConfig().writeAsString(jsonEncode(prefs.toJson()));
    await db.m3Transaction(
      (tx) => tx.setPreference(
        'series',
        SeriesPreference(
          slotRef: prefs.activeCustomSlotId,
          audioLanguage: 'chi',
        ),
      ),
    );
  }

  Future<VelaProfileTransferResult> restore(String id) async {
    final profile = VelaProfileBackup.sanitized(
      schemaVersion: VelaProfileBackup.v2SchemaVersion,
      exportedAtUtcIso: '2026-12-12T00:00:00Z',
      appVersion: '1.0.0',
      customEnhancementSlots: [
        CustomEnhancementSlot(id: id, name: 'Imported $id'),
      ],
      seriesPreferences: [
        ProfileSeriesPreferenceEntry(
          seriesId: 'series',
          slotRef: id,
          audioLanguage: 'jpn',
        ),
      ],
    );
    final file = await File(data.child('slots.vela-profile'))
        .writeAsString(profile.encodePrettyJson());
    return VelaProfileBackupService(
      directory: Directory(data.rootPath),
      repository: db,
    ).importFromFile(file);
  }

  Future<Map<String, Object?>> preferences() => db.readM3Snapshot(
    (v) async => {
      for (final entry in (await v.allPreferences()).entries)
        entry.key: entry.value.toJson(),
    },
  );

  test(
    '5 + 1 rejects overflow before mutating settings or SQLite references',
    () async {
      await seed('ABCDE');
      final bytes = await getConfig().readAsBytes();
      final before = await preferences();
      expect((await readConfig()).activeCustomSlotId, 'E');
      final result = await restore('F');
      expect(result.success, isFalse, reason: result.message);
      expect(result.message, contains('配置校验失败'));
      expect(await getConfig().readAsBytes(), bytes);
      expect((await readConfig()).activeCustomSlotId, 'E');
      expect(await preferences(), before);
      expect(await db.readM3Snapshot((v) => v.pendingImport()), isNull);
      expect(
        (await db.readM3Snapshot((v) => v.preference('series')))?.slotRef,
        'E',
      );
    },
  );

  test('4 + 1 accepts new ID and resolves its SQLite reference', () async {
    await seed('ABCD');
    final result = await restore('F');
    expect(result.success, isTrue, reason: result.message);
    expect(
      (await readConfig()).customSlots.map((s) => s.id),
      unorderedEquals('ABCDF'.split('')),
    );
    expect(
      (await db.readM3Snapshot((v) => v.preference('series')))?.slotRef,
      'F',
    );
  });

  test('same ID updates parameters and retains local shader paths', () async {
    await seed('ABCDE');
    final result = await restore('E');
    expect(result.success, isTrue, reason: result.message);
    final prefs = await readConfig();
    expect(prefs.customSlots, hasLength(kMaxCustomEnhancementSlots));
    expect(prefs.activeCustomSlot?.name, 'Imported E');
    expect(prefs.activeCustomSlot?.postProcess.glslShaderPaths, [
      data.child('E.glsl'),
    ]);
  });
}
