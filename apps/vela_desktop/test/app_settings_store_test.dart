import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';

void main() {
  group('AppSettingsStore allowSpeedWithEnhancement', () {
    late Directory tempDir;
    late String path;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('vela_settings_');
      path = p.join(tempDir.path, 'vela_settings.json');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test('defaults to false (locked) and autoNext defaults to true', () async {
      final store = AppSettingsStore(stateFilePath: path);
      await store.load();
      expect(store.allowSpeedWithEnhancement, isFalse);
      expect(store.autoNextEpisode, isTrue);
    });

    test('round-trips both keys without dropping autoNextEpisode', () async {
      final writer = AppSettingsStore(stateFilePath: path);
      await writer.setAutoNextEpisode(false);
      await writer.setAllowSpeedWithEnhancement(true);

      final decoded =
          jsonDecode(await File(path).readAsString()) as Map<String, Object?>;
      final playback = decoded['playback'] as Map<String, Object?>;
      expect(playback['autoNextEpisode'], isFalse);
      expect(playback['allowSpeedWithEnhancement'], isTrue);

      final reader = AppSettingsStore(stateFilePath: path);
      await reader.load();
      expect(reader.autoNextEpisode, isFalse);
      expect(reader.allowSpeedWithEnhancement, isTrue);
    });

    test('writing autoNext after allowSpeed keeps the new key', () async {
      final writer = AppSettingsStore(stateFilePath: path);
      await writer.setAllowSpeedWithEnhancement(true);
      await writer.setAutoNextEpisode(false);

      final reader = AppSettingsStore(stateFilePath: path);
      await reader.load();
      expect(reader.allowSpeedWithEnhancement, isTrue);
      expect(reader.autoNextEpisode, isFalse);
    });

    test('corrupted JSON never throws and keeps defaults', () async {
      await File(path).writeAsString(' {{{ not json ');
      final store = AppSettingsStore(stateFilePath: path);
      await store.load();
      expect(store.allowSpeedWithEnhancement, isFalse);
      expect(store.autoNextEpisode, isTrue);
    });

    test('non-bool values are ignored', () async {
      await File(path).writeAsString(
        jsonEncode(<String, Object?>{
          'version': 1,
          'playback': <String, Object?>{
            'autoNextEpisode': 'no',
            'allowSpeedWithEnhancement': 'yes',
          },
        }),
      );
      final store = AppSettingsStore(stateFilePath: path);
      await store.load();
      expect(store.allowSpeedWithEnhancement, isFalse);
      expect(store.autoNextEpisode, isTrue);
    });

    test('poster opt-out survives legacy settings, other edits and restart', () async {
      await File(path).writeAsString('{"version":1,"runtime":{"allowMultiInstance":true}}');
      final settings = AppSettingsStore(stateFilePath: path);
      await settings.load();
      expect(settings.runtimePreferences.alternatePosters, isTrue);
      await settings.setAlternatePosters(false);
      await settings.setSkipStartupSplash(true);
      final restored = AppSettingsStore(stateFilePath: path);
      await restored.load();
      expect(restored.runtimePreferences.alternatePosters, isFalse);
      expect(restored.allowMultiInstance, isTrue);
      expect(restored.skipStartupSplash, isTrue);
      await restored.setAlternatePosters(true);
      await settings.reload();
      expect(settings.runtimePreferences.alternatePosters, isTrue);
    });

    test('failed poster opt-out reports error and keeps this session private', () async {
      final store = AppSettingsStore(stateFilePath: path);
      await store.load();
      await Directory(path).create();
      await expectLater(store.setAlternatePosters(false), throwsA(isA<FileSystemException>()));
      expect(store.runtimePreferences.alternatePosters, isFalse);
    });

    test('a failed source save leaves the previous preference active', () async {
      final store = AppSettingsStore(stateFilePath: path);
      await store.load();
      await Directory(path).create();
      await expectLater(store.setDownloadSourcePreferences(
        DownloadSourcePreferences(mode: DownloadSourceMode.officialDirect),
      ), throwsA(isA<FileSystemException>()));
      expect(store.downloadSourcePreferences, DownloadSourcePreferences.defaults);
    });

    test('persists custom mirror but keeps diagnostics anonymous', () async {
      final store=AppSettingsStore(stateFilePath:path);
      await store.load();
      final prefs=DownloadSourcePreferences(customMirrorPrefix:'https://cdn.example.org/private-route');
      await store.setDownloadSourcePreferences(prefs);
      final second=AppSettingsStore(stateFilePath:path);
      await second.load();
      expect(second.downloadSourcePreferences,prefs);
      expect(jsonEncode(second.downloadSourceDiagnostics),isNot(contains('cdn.example.org')));
      expect(second.downloadSourceDiagnostics['hasCustomMirror'],true);
    });

    test('loads legacy settings and round-trips both runtime flags', () async {
      final legacyBounds = {
        'left': 24,
        'top': 48,
        'width': 1280,
        'height': 720,
        'maximized': false,
      };
      await File(path).writeAsString(
        jsonEncode({
          'version': 1,
          'playback': {'autoPlayNextEpisode': false},
          'windowBounds': legacyBounds,
        }),
      );
      final writer = AppSettingsStore(stateFilePath: path);
      await writer.load();
      expect(writer.allowMultiInstance, isFalse);
      expect(writer.lowMemoryMode, isFalse);
      expect(writer.windowBounds?.width, 1280);

      await Future.wait([
        writer.setAllowMultiInstance(true),
        writer.setLowMemoryMode(true),
      ]);
      await writer.setAutoNextEpisode(false);

      final decoded = jsonDecode(await File(path).readAsString()) as Map;
      expect(decoded['version'], 1);
      expect(decoded['windowBounds'], legacyBounds);
      expect(decoded['runtime'], {
        'allowMultiInstance': true,
        'lowMemoryMode': true,
        'lowMemoryReduceMotion': true,
        'skipStartupSplash': false,
      });
      final reader = AppSettingsStore(stateFilePath: path);
      await reader.load();
      expect(reader.allowMultiInstance, isTrue);
      expect(reader.lowMemoryMode, isTrue);
      expect(reader.autoNextEpisode, isFalse);
    });

    test('updates runtime flags in memory without writing settings', () async {
      final writer = AppSettingsStore(
        stateFilePath: path,
        persistToDisk: false,
      );
      await writer.setAllowMultiInstance(true);
      await writer.setLowMemoryMode(true);
      await writer.setAllowMultiInstance(false);
      expect(writer.allowMultiInstance, isFalse);
      expect(writer.lowMemoryMode, isTrue);
      expect(File(path).existsSync(), isFalse);
    });

    test('in-memory mode does not touch disk', () async {
      final store = AppSettingsStore(stateFilePath: path, persistToDisk: false);
      await store.setAllowSpeedWithEnhancement(true);
      expect(store.allowSpeedWithEnhancement, isTrue);
      expect(File(path).existsSync(), isFalse);
    });
  });
}
