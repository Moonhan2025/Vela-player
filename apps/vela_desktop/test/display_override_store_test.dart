import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

void main() {
  late Directory tempDir;
  late String statePath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_override_test');
    statePath = p.join(tempDir.path, 'vela_state.json');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  RecentWatchEntry entry(String locator) => RecentWatchEntry(
        locator: locator,
        displayTitle: p.basename(locator),
        episodeKey: 'md5-$locator',
        lastPosition: const Duration(seconds: 10),
        duration: const Duration(minutes: 24),
        lastOpenedAt: DateTime.now(),
      );

  group('LocalWatchHistoryStore displayOverrides persistence', () {
    test('manual title round-trips alongside recent entries', () async {
      final store = LocalWatchHistoryStore(stateFilePath: statePath);
      await store.load();
      await store.upsert(entry('/media/anime/Frieren/01.mkv'));
      await store.setManualTitle('md5-key-1', '葬送的芙莉莲');
      await store.setManualTitle('md5-key-2', '  自定义标题  ');

      final reloaded = LocalWatchHistoryStore(stateFilePath: statePath);
      await reloaded.load();
      expect(reloaded.entries, hasLength(1));
      expect(reloaded.getManualTitle('md5-key-1'), '葬送的芙莉莲');
      expect(reloaded.getManualTitle('md5-key-2'), '自定义标题');
    });

    test('clearing with null or blank removes the override, keeps recent',
        () async {
      final store = LocalWatchHistoryStore(stateFilePath: statePath);
      await store.load();
      await store.upsert(entry('/media/anime/Frieren/01.mkv'));
      await store.setManualTitle('md5-key-1', '标题');
      await store.setManualTitle('md5-key-1', null);
      await store.setManualTitle('md5-key-2', '标题2');
      await store.setManualTitle('md5-key-2', '   ');

      final reloaded = LocalWatchHistoryStore(stateFilePath: statePath);
      await reloaded.load();
      expect(reloaded.entries, hasLength(1));
      expect(reloaded.getManualTitle('md5-key-1'), isNull);
      expect(reloaded.getManualTitle('md5-key-2'), isNull);
      expect(reloaded.displayOverrides, isEmpty);
    });

    test('fully corrupted state file never throws and stays writable',
        () async {
      await File(statePath).writeAsString('{{{ definitely not json');
      final store = LocalWatchHistoryStore(stateFilePath: statePath);
      await store.load();
      expect(store.entries, isEmpty);
      expect(store.displayOverrides, isEmpty);

      await store.upsert(entry('/media/anime/Frieren/01.mkv'));
      await store.setManualTitle('md5-key-1', '恢复后的标题');
      final reloaded = LocalWatchHistoryStore(stateFilePath: statePath);
      await reloaded.load();
      expect(reloaded.entries, hasLength(1));
      expect(reloaded.getManualTitle('md5-key-1'), '恢复后的标题');
    });

    test('malformed overrides section never loses valid recent data',
        () async {
      final payload = <String, Object?>{
        'version': 1,
        'recent': <Object?>[entry('/media/anime/Frieren/01.mkv').toJson()],
        'displayOverrides': 'oops-not-a-map',
      };
      await File(statePath).writeAsString(jsonEncode(payload));
      final store = LocalWatchHistoryStore(stateFilePath: statePath);
      await store.load();
      expect(store.entries, hasLength(1));
      expect(store.displayOverrides, isEmpty);
    });

    test('invalid override entries are skipped individually', () async {
      final payload = <String, Object?>{
        'version': 1,
        'recent': <Object?>[],
        'displayOverrides': <String, Object?>{
          'good': '有效标题',
          'bad-num': 42,
          'bad-blank': '   ',
          '': 'empty-key',
        },
      };
      await File(statePath).writeAsString(jsonEncode(payload));
      final store = LocalWatchHistoryStore(stateFilePath: statePath);
      await store.load();
      expect(store.displayOverrides, <String, String>{'good': '有效标题'});
    });

    test('legacy state file without displayOverrides loads unchanged',
        () async {
      final payload = <String, Object?>{
        'version': 1,
        'recent': <Object?>[entry('/media/anime/Frieren/01.mkv').toJson()],
      };
      await File(statePath).writeAsString(jsonEncode(payload));
      final store = LocalWatchHistoryStore(stateFilePath: statePath);
      await store.load();
      expect(store.entries, hasLength(1));
      expect(store.displayOverrides, isEmpty);
    });
  });
}