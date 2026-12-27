import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

const _settings = 'vela_settings.json';
const _enhancement = 'vela_enhancement.json';
const _state = 'vela_state.json';
const _audio = 'vela_audio.json';
const _marker = 'vela_multi_instance.flag';

const _bounds = {'x': 50, 'y': 50, 'width': 1200, 'height': 800};
const _byorRoot = 'Z' r':\fixture\byor';
const _device = 'wasapi/{12345678-1234-1234-1234-123456789abc}';
const _hash = 'abcdef0123456789abcdef0123456789';

void main() {
  late Directory directory;
  late File profileFile;
  File config(String name) => File(p.join(directory.path, name));
  Map<String, Object?> read(String name) =>
      jsonDecode(config(name).readAsStringSync()) as Map<String, Object?>;

  final profile = VelaProfileBackup.sanitized(
    exportedAtUtcIso: '2026-12-06T00:00:00Z',
    appVersion: '0.10.2',
    shortcuts: ShortcutConfig.defaults,
    appearance: AppearancePreferences.defaults,
    playback: PlaybackPreferences.defaults.copyWith(
      skipNonMainFeatureOnAutoNext: false,
    ),
    runtime: const AppRuntimePreferences(allowMultiInstance: true),
    allowSpeedWithEnhancement: true,
    enhancementEnabled: true,
    customEnhancementSlots: [
      const CustomEnhancementSlot(id: 'portable', name: 'Portable'),
    ],
    audio: AudioPreferences.defaults,
    danmakuPreferences: {'opacity': 0.6},
    danmakuBlockRules: DanmakuBlockListConfig.defaults,
    recentWatch: [
      {
        'partialHash16Mb': _hash,
        'displayTitle': 'Show EP01',
        'lastPositionMs': 30000,
        'durationMs': 60000,
        'lastOpenedAt': '2026-12-06T00:00:00Z',
      },
    ],
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('vela-profile-test-');
    profileFile = config('test.vela-profile');
    await profileFile.writeAsString(profile.encodePrettyJson());
  });

  tearDown(() => directory.delete(recursive: true));

  test('default runtime import clears obsolete mirror and preserves unknown keys', () async {
    final service = VelaProfileBackupService(directory: directory);
    final pref = DownloadSourcePreferences(customMirrorPrefix: 'https://cdn.example.org/custom');
    await config(_settings).writeAsString(jsonEncode({
      'runtime': {'downloadSource': pref.toJson(), 'futureFlag': true},
    }));
    final custom = config('custom.vela-profile');
    expect((await service.exportToFile(custom)).success, isTrue);
    expect((await service.importFromFile(profileFile)).success, isTrue);
    final restored = read(_settings)['runtime'] as Map;
    expect(restored['futureFlag'], true);
    expect(AppRuntimePreferences.fromJson(restored).downloadSource, DownloadSourcePreferences.defaults);
    expect((await service.importFromFile(custom)).success, isTrue);
    expect(AppRuntimePreferences.fromJson(read(_settings)['runtime']).downloadSource, pref);
  });

  test('last-step fault restores exact existing bytes and deletes new files', () async {
    final original = utf8.encode('{ "windowBounds": {} }\r\n');
    final beforeMarker = <int>[7, 8, 9];
    await config(_settings).writeAsBytes(original);
    await config(_marker).writeAsBytes(beforeMarker);
    var reachedMarker = false;
    var observedNewEnhancement = false;
    List<int>? observedSettings;
    final service = VelaProfileBackupService(
      directory: directory,
      beforeWriteHook: (name) {
        if (name != _marker) return;
        reachedMarker = true;
        observedSettings = config(_settings).readAsBytesSync();
        observedNewEnhancement = config(_enhancement).existsSync();
        throw const FileSystemException('injected write failure');
      },
    );
    final result = await service.importFromFile(profileFile);
    expect(reachedMarker, isTrue);
    expect(observedSettings, isNot(original));
    expect(observedNewEnhancement, isTrue);
    expect(result.success, isFalse);
    expect(result.restoredSections, isEmpty);
    expect(config(_settings).readAsBytesSync(), original);
    expect(config(_marker).readAsBytesSync(), beforeMarker);
    expect(directory.listSync().map((item) => p.basename(item.path)),
        unorderedEquals([_settings, _marker, 'test.vela-profile']));
  });

  for (final kind in ['bad JSON', 'future schema', 'drive path']) {
    test('rejects $kind before touching any configuration', () async {
      final original = utf8.encode('{ "windowBounds": {} }\r\n');
      await config(_settings).writeAsBytes(original);
      final raw = switch (kind) {
        'bad JSON' => '{',
        'future schema' => jsonEncode({...profile.toJson(), 'schemaVersion': 99}),
        _ => jsonEncode({
          ...profile.toJson(),
          'recentWatch': [{'displayTitle': _byorRoot}],
        }),
      };
      await profileFile.writeAsString(raw);
      final expected = VelaProfileBackup.decodeAndValidate(raw);
      final writes = <String>[];
      final result = await VelaProfileBackupService(
        directory: directory,
        beforeWriteHook: writes.add,
      ).importFromFile(profileFile);
      expect(result.success, isFalse);
      expect(result.message, contains(expected.errorMessage!));
      expect(writes, isEmpty);
      expect(config(_settings).readAsBytesSync(), original);
      expect(directory.listSync(), hasLength(2));
    });
  }

  test('round trip preserves local fields and merges history into a real locator', () async {
    await config(_settings).writeAsString(jsonEncode({'windowBounds': _bounds}));
    await config(_enhancement).writeAsString(jsonEncode({
      'schemaVersion': EnhancementPreferences.schemaVersion,
      'byorRoot': _byorRoot,
      'runtimeSource': 'byor',
      'proxyOverride': 'fixture-host.invalid',
    }));
    await config(_audio).writeAsString(encodeVersionedJsonEnvelope(
      schemaVersion: AudioPreferences.currentSchemaVersion,
      payload: AudioPreferences.defaults.copyWith(
        deviceName: _device,
        deviceDelaysSeconds: {_device: 0.14},
      ).toJson(),
    ));
    final locator = p.join(directory.path, 'Show EP01.mkv');
    await config(_state).writeAsString(encodeVersionedJsonEnvelope(
      schemaVersion: LocalWatchHistoryStore.schemaVersion,
      payload: {
        'recent': [{
          'locator': locator,
          'displayTitle': 'Local EP01',
          'partialHash16Mb': _hash,
          'lastOpenedAt': '2026-12-01T00:00:00Z',
        }],
        'displayOverrides': {'ep1': 'Local title'},
      },
    ));
    final service = VelaProfileBackupService(directory: directory);
    final result = await service.importFromFile(profileFile);
    expect(result.success, isTrue, reason: result.message);
    expect(result.needsReload, isTrue);
    expect(result.restoredSections, hasLength(8));
    expect(read(_settings)['windowBounds'], _bounds);
    expect((read(_settings)['playback'] as Map)['allowSpeedWithEnhancement'], true);
    expect(read(_enhancement)['byorRoot'], _byorRoot);
    expect(read(_enhancement)['runtimeSource'], 'byor');
    expect(read(_enhancement)['proxyOverride'], 'fixture-host.invalid');
    expect(read(_enhancement)['enabled'], true);
    expect(read(_enhancement)['customSlots'], hasLength(1));
    expect((read(_audio)['payload'] as Map)['deviceName'], _device);
    expect((read(_audio)['payload'] as Map)['deviceDelaysSeconds'], {_device: 0.14});
    expect(config(_marker).existsSync(), isTrue);
    final history = LocalWatchHistoryStore(stateFilePath: config(_state).path);
    await history.load();
    expect(history.findByLocator(locator)?.lastPosition, const Duration(seconds: 30));
    expect(history.getManualTitle('ep1'), 'Local title');

    final exported = config('export.vela-profile');
    expect((await service.exportToFile(exported)).success, isTrue);
    final raw = await exported.readAsString();
    expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(raw), isEmpty);
    final restored = VelaProfileBackup.decodeAndValidate(raw);
    expect(restored.isValid, isTrue);
    expect(restored.profile!.audio!.deviceName, 'auto');
    expect(restored.profile!.audio!.deviceDelaysSeconds, isEmpty);
    expect(restored.profile!.recentWatch.single['locator'], isNull);
    expect(restored.profile!.allowSpeedWithEnhancement, isTrue);
    expect(config('export.vela-profile.tmp').existsSync(), isFalse);
  });

  test('alternatePosters false survives inspect, export, decode, and import into a fresh profile', () async {
    await config(_settings).writeAsString(jsonEncode({
      'runtime': const AppRuntimePreferences(alternatePosters: false).toJson(),
      'playback': PlaybackPreferences.defaults.copyWith(autoPlayNextEpisode: false).toJson(),
    }));
    final source = VelaProfileBackupService(directory: directory);
    final inspection = await source.inspectExport();
    expect(inspection.profile.runtime?.alternatePosters, isFalse);

    final exported = config('alt-posters-off.vela-profile');
    expect((await source.exportToFile(exported)).success, isTrue);
    final raw = await exported.readAsString();
    expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(raw), isEmpty);
    final decoded = VelaProfileBackup.decodeAndValidate(raw);
    expect(decoded.isValid, isTrue, reason: decoded.errorMessage);
    expect(decoded.profile!.runtime?.alternatePosters, isFalse);

    final targetDir = await Directory.systemTemp.createTemp('vela-profile-target-');
    addTearDown(() => targetDir.delete(recursive: true));
    final imported = await VelaProfileBackupService(directory: targetDir).importFromFile(exported);
    expect(imported.success, isTrue, reason: imported.message);
    final settings = jsonDecode(File(p.join(targetDir.path, _settings)).readAsStringSync()) as Map;
    expect(AppRuntimePreferences.fromJson(settings['runtime']).alternatePosters, isFalse);
    expect(PlaybackPreferences.fromJson(settings['playback']).autoPlayNextEpisode, isFalse);
  });
}
