import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/index.dart';

const _path = 'local/ep09.mkv';
const _r1 = 'size:100:modified:1000:changed:1000';
const _r2 = 'size:200:modified:2000:changed:2000';

RecentWatchEntry _row(
  int seconds, {
  String? revision = _r1,
  String? hash,
  int episode = 9,
  int opened = 1,
  String? title,
}) => RecentWatchEntry(
  locator: _path,
  displayTitle: 'episode $episode',
  episodeKey: 'show-$episode',
  seriesKey: 'show',
  episodeNumber: episode,
  lastPosition: Duration(seconds: seconds),
  lastOpenedAt: DateTime.utc(2026, 1, opened),
  duration: const Duration(minutes: 24),
  lastSlot: opened,
  partialHash16Mb: hash,
  localFileRevision: revision,
  bangumiChineseTitle: title,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late LocalWatchHistoryStore store;
  setUp(() {
    store = LocalWatchHistoryStore(persistToDisk: false);
    addTearDown(store.close);
  });

  for (final seconds in [0, 5, 120, 121]) {
    test('a later timestamp only advances the same partition at ${seconds}s', () async {
      final original = _row(120, title: 'original');
      await store.upsert(original);
      final candidate = _row(seconds, opened: 2, title: 'later');
      expect(await store.advanceProgress(candidate), seconds > 120);
      if (seconds > 120) {
        expect(store.entries.single.toJson(), candidate.toJson());
      } else {
        expect(store.entries.single, same(original));
      }
    });
  }

  test('ordinary upsert still allows an explicit rewind and preserves metadata', () async {
    await store.upsert(_row(120, hash: 'a' * 32, title: 'saved'));
    await store.upsert(_row(5, opened: 2));
    final saved = store.entries.single;
    expect(saved.lastPosition.inSeconds, 5);
    expect(saved.partialHash16Mb, 'a' * 32);
    expect(saved.bangumiChineseTitle, 'saved');
    expect(saved.lastSlot, 2);
    expect(await store.advanceProgress(_row(6, opened: 3)), isTrue);
    expect(store.entries.single.bangumiChineseTitle, 'saved');
    expect(store.entries.single.partialHash16Mb, 'a' * 32);
  });

  for (final kind in ['revision', 'hash', 'episode']) {
    test('a different $kind has its own forward limit', () async {
      final first = _row(120, hash: 'a' * 32);
      RecentWatchEntry other(int seconds) => _row(
        seconds,
        revision: kind == 'revision' ? _r2 : _r1,
        hash: kind == 'hash' ? 'b' * 32 : 'a' * 32,
        episode: kind == 'episode' ? 10 : 9,
      );
      await store.upsert(first);
      expect(await store.advanceProgress(other(5)), isTrue);
      expect(await store.advanceProgress(other(4)), isFalse);
      expect(await store.advanceProgress(other(6)), isTrue);
      expect(store.entries.map((e) => e.lastPosition.inSeconds), [6, 120]);
      expect(store.entries.last, same(first));
    });
  }

  test('a compatible unversioned row cannot be silently replaced by a lower sample', () async {
    final legacy = _row(120, revision: null);
    await store.upsert(legacy);
    expect(await store.advanceProgress(_row(5)), isFalse);
    expect(store.entries.single, same(legacy));
  });

  test('forward writes and ordinary writes have the same metadata merge', () async {
    final ordinary = LocalWatchHistoryStore(persistToDisk: false);
    addTearDown(ordinary.close);
    for (final entry in [
      _row(5, hash: 'a' * 32, title: 'first'),
      _row(6, opened: 2),
      _row(7, revision: _r2, opened: 3),
      _row(8, opened: 4),
    ]) {
      await ordinary.upsert(entry);
      expect(await store.advanceProgress(entry), isTrue);
      expect(store.entries.map((e) => e.toJson()), ordinary.entries.map((e) => e.toJson()));
    }
  });

  for (final loadFirst in [false, true]) {
    test('queued higher progress wins at commit time, cold load = $loadFirst', () async {
      final temp = await Directory.systemTemp.createTemp('vela-admission-');
      addTearDown(() => temp.delete(recursive: true));
      final data = VelaDataDir.resolve({'LOCALAPPDATA': temp.path});
      await Directory(data.rootPath).create(recursive: true);
      final db = await SqliteLibraryRepository.open(data);
      addTearDown(db.close);
      final writer = LocalWatchHistoryStore(repository: db);
      addTearDown(writer.close);
      await writer.load();
      if (loadFirst) await writer.upsert(_row(120));

      final pending = LocalWatchHistoryStore(repository: db);
      addTearDown(pending.close);
      final higher = loadFirst ? pending.load() : pending.upsert(_row(120));
      final shorter = pending.advanceProgress(_row(5, opened: 2));
      expect(pending.entries, isEmpty);
      await higher;
      expect(await shorter, isFalse);
      await pending.flush();
      expect(pending.entries.single.lastPosition.inSeconds, 120);

      final reader = LocalWatchHistoryStore(repository: db);
      addTearDown(reader.close);
      await reader.load();
      expect(reader.entries.single.lastPosition.inSeconds, 120);
      expect(reader.entries.single.localFileRevision, _r1);
      expect(await reader.advanceProgress(_row(121, opened: 3)), isTrue);
      await reader.upsert(_row(30, opened: 4));
      await reader.flush();
      await reader.load();
      expect(reader.entries.single.lastPosition.inSeconds, 30);
    });
  }
}
