import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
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
