import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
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

    test('in-memory mode does not touch disk', () async {
      final store = AppSettingsStore(stateFilePath: path, persistToDisk: false);
      await store.setAllowSpeedWithEnhancement(true);
      expect(store.allowSpeedWithEnhancement, isTrue);
      expect(File(path).existsSync(), isFalse);
    });
  });
}