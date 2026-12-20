import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/storage/file_offline_danmaku_archive.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

void main() {
  final bytes = Uint8List.fromList([1, 2, 3]);
  final hash = sha256.convert(bytes).toString();
  OfflineDanmakuIndexEntry entry(String episode, String source) => OfflineDanmakuIndexEntry(
    episode: DanmakuBindingKey(mediaCanonicalId: 'A', episodeKey: episode),
    sourceId: source, sha256: hash, byteCount: bytes.length, archivedAt: DateTime.utc(2026),
  );
  final a = entry('1', 'x');
  final b = entry('2', 'y');
  late File file;
  late FileOfflineDanmakuArchive archive;
  late SqliteLibraryRepository db;
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('vela-archive-');
    final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
    db = await SqliteLibraryRepository.open(data);
    archive = FileOfflineDanmakuArchive(db);
    file = File(data.child(p.join('danmaku_archive', hash.substring(0, 2), '$hash.bin')));
    addTearDown(() async {
      await db.close();
      await dir.delete(recursive: true);
    });
  });

  test('SQLite keeps multiple seasons and deletes only the requested scope', () async {
    final store = DiskDanmakuBindingStore(repository: db);
    for (final season in [1, 2]) {
      await store.putSeries(DanmakuSeriesBinding(
        seriesKey: 'Orbit', seasonNumber: season, numberingMode: 'season',
        startEpisode: 3, bangumiId: season, bangumiTitle: 'Orbit',
        serverUrl: '', serverLabel: '', updatedAt: DateTime.now(),
      ));
    }
    final reopened = DiskDanmakuBindingStore(repository: db);
    await reopened.load();
    expect(reopened.seriesLength, 2);
    await reopened.removeSeries(DanmakuSeriesBinding.scopedKey('orbit', 1, null));
    final rows = await db.readSnapshot((view) => view.seriesBindings());
    expect(rows.single.seasonNumber, 2);
    expect(rows.single.startEpisode, 3);
  });

  test('targeted archive reset keeps manual, direct, imported and foreign sources', () async {
    final pipeline = VelaDanmakuPipeline(offlineArchive: archive, userDanmakuDir: file.parent.path);
    addTearDown(pipeline.dispose);
    for (final source in ['danmu_api', VelaDanmakuPipeline.supplementalSourceId, 'file_xml']) {
      await archive.write(entry('1', source), bytes);
    }
    await archive.write(entry('2', 'danmu_api'), bytes);
    for (final (id, ep, platform) in [('A','3','bilibili'), ('B','1','')]) {
      await archive.write(OfflineDanmakuIndexEntry(
        episode: DanmakuBindingKey(mediaCanonicalId: id, episodeKey: ep),
        sourceId: 'danmu_api', providerKey: platform,
        sha256: hash, byteCount: bytes.length, archivedAt: DateTime.utc(2026),
      ), bytes);
    }
    await pipeline.invalidateRemoteArchives(keys: {},
        includes: (key) => key.mediaCanonicalId.toLowerCase() == 'a',
        protected: (key) => key.episodeKey == '2');
    expect((await archive.list(a.episode)).single.sourceId, 'file_xml');
    expect(await archive.listAllEntries(), hasLength(4));
    expect(await file.exists(), isTrue);
  });

  test('fresh primary cannot survive a subject or release change', () async {
    final pipeline = VelaDanmakuPipeline(
      offlineArchive: archive,
      userDanmakuDir: file.parent.path,
    );
    addTearDown(pipeline.dispose);
    Future<void> load(int subject, int year) async {
      pipeline.prepareEpisodeContext(
        mediaCanonicalId: 'A',
        subjectId: subject,
        releaseYear: year,
      );
      await pipeline.loadLocalOnly(episodeKey: '1');
    }

    await load(42, 2008);
    await pipeline.applyRemoteArchiveComments(
      episodeKey: '1',
      label: 'Show',
      episodeId: 8,
      serverUrl: 'https://mock.invalid',
      serverLabel: 'test',
      comments: [
        const DanmakuComment(
          id: '1',
          sourceId: 'danmu_api',
          timestamp: Duration.zero,
          text: 'ok',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xffffffff,
        ),
      ],
    );
    await load(42, 2008);
    expect(pipeline.lastMatchedEpisodeId, 8);
    await load(43, 2008);
    expect(pipeline.lastMatchedEpisodeId, isNull);
    await load(42, 2024);
    expect(pipeline.lastMatchedEpisodeId, isNull);
  });

  test('shared SHA survives first removal until last reference', () async {
    await archive.write(a, bytes);
    await archive.write(b, bytes);
    await archive.remove(a.episode, a.sourceId);
    expect(await archive.list(a.episode), isEmpty);
    expect(await file.exists(), isTrue);
    expect(await archive.read((await archive.list(b.episode)).single), bytes);
    await archive.remove(b.episode, b.sourceId);
    expect(await file.exists(), isFalse);
    await archive.remove(b.episode, b.sourceId);
  });

  test('concurrent archive handles serialize last removal against new reference', () async {
    final second = await SqliteLibraryRepository.open(db.dataDir);
    addTearDown(second.close);
    final other = FileOfflineDanmakuArchive(second);
    await archive.write(a, bytes);
    await Future.wait([archive.remove(a.episode, a.sourceId), other.write(b, bytes)]);
    expect(await archive.read((await archive.list(b.episode)).single), bytes);
  });

  test('reject bad length and same-size corruption before and after install', () async {
    for (final bad in [Uint8List(1), Uint8List(3)]) {
      await expectLater(archive.write(a, bad), throwsArgumentError);
      expect(await archive.list(a.episode), isEmpty);
      expect(await file.exists(), isFalse);
      await archive.write(a, bytes);
      await file.writeAsBytes(bad);
      expect(await archive.read(a), isNull);
      await archive.write(a, bytes);
      expect(await archive.read(a), bytes);
      await file.delete();
      expect(await archive.read(a), isNull);
      await archive.remove(a.episode, a.sourceId);
    }
    expect(await file.parent.list().toList(), isEmpty);
  });
}
