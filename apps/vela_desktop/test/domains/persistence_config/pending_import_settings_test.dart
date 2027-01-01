import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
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

  test('reload keeps usable preferences on corrupt settings', () async {
    final file = File(data.child('vela_settings.json'));
    final settings = AppSettingsStore(stateFilePath: file.path);
    addTearDown(settings.dispose);
    await file.writeAsString(
      '{"version":1,"playback":{"allowSpeedWithEnhancement":true}}',
    );
    await settings.load();
    expect(settings.allowSpeedWithEnhancement, isTrue);
    await file.writeAsString('{');
    await settings.reload();
    expect(settings.allowSpeedWithEnhancement, isTrue);
  });

  for (final existing in [true, false]) {
    test(
      'rollback replaces preloaded settings across two starts (existing=$existing)',
      () async {
        final file = File(data.child('vela_settings.json'));
        if (existing) {
          await file.writeAsString(
            '{"version":1,"playback":{"autoPlayNextEpisode":false}}',
          );
        }
        final profile = VelaProfileBackup.sanitized(
          schemaVersion: VelaProfileBackup.v2SchemaVersion,
          exportedAtUtcIso: '2026-12-12T00:00:00Z',
          appVersion: '1.0.0',
          playback: PlaybackPreferences.defaults.copyWith(
            autoPlayNextEpisode: existing,
          ),
          allowSpeedWithEnhancement: true,
        );
        final input = await File(data.child('pending.vela-profile'))
            .writeAsString(profile.encodePrettyJson());
        final interrupted = await VelaProfileBackupService(
          directory: Directory(data.rootPath),
          repository: db,
          beforePhaseHook: (stage) {
            if (stage == 'before_committed_marker' ||
                stage == 'during_rollback') {
              throw StateError('Interrupted at $stage');
            }
          },
        ).importFromFile(input);
        expect(interrupted.success, isFalse);
        expect(
          (await db.readSnapshot((v) => v.pendingImport()))?.phase,
          LibraryImportPhase.rollingBack,
        );
        const bounds = WindowRectBounds(
          left: 25,
          top: 20,
          width: 900,
          height: 600,
        );
        for (final first in [true, false]) {
          await db.close();
          db = await SqliteLibraryRepository.open(data);
          final settings = AppSettingsStore(stateFilePath: file.path);
          addTearDown(settings.dispose);
          await settings.load();
          if (first) {
            expect(settings.autoNextEpisode, existing);
            expect(settings.allowSpeedWithEnhancement, isTrue);
          }
          final result = await VelaProfileBackupService(
            directory: Directory(data.rootPath),
            repository: db,
          ).recoverPendingImport();
          expect(result.success, isTrue, reason: result.message);
          if (result.needsReload) await settings.reload();
          await settings.load();
          if (first) {
            expect(await file.exists(), existing);
            await settings.setWindowBounds(bounds);
          } else {
            expect(settings.windowBounds?.toJson(), bounds.toJson());
          }
          expect(
            settings.autoNextEpisode,
            !existing,
            reason: 'discard the uncommitted playback preference',
          );
          expect(settings.allowSpeedWithEnhancement, isFalse);
          expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
        }
      },
    );
  }
}
