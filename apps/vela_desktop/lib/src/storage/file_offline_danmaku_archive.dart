import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'sqlite_library_repository.dart';

final class FileOfflineDanmakuArchive implements OfflineDanmakuArchive {
  FileOfflineDanmakuArchive(this._repository)
      : _root = Directory(_repository.dataDir.child('danmaku_archive'));

  final SqliteLibraryRepository _repository;
  final Directory _root;

  File _file(String hash) => File(p.join(_root.path, hash.substring(0, 2), '$hash.bin'));

  @override
  Future<List<OfflineDanmakuIndexEntry>> list(DanmakuBindingKey episode) =>
      _repository.readSnapshot((view) => view.offlineIndex(episode));

  bool _valid(OfflineDanmakuIndexEntry entry, Uint8List bytes) =>
      bytes.length == entry.byteCount && sha256.convert(bytes).toString() == entry.sha256;

  @override
  Future<Uint8List?> read(OfflineDanmakuIndexEntry entry) async {
    try {
      final bytes = await _file(entry.sha256).readAsBytes();
      return _valid(entry, bytes) ? bytes : null;
    } on PathNotFoundException {
      return null;
    }
  }

  // Serialize install -> commit and unlink -> collect across archive handles.
  // Never hold a SQLite transaction across a file operation.
  static Future<void> _tail = Future.value();

  Future<void> _exclusive(Future<void> Function() action) {
    final result = _tail.then((_) => _locked(action));
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _locked(Future<void> Function() action) async {
    await _root.create(recursive: true);
    final handle = await File(p.join(_root.path, '.archive.lock')).open(mode: FileMode.append);
    try {
      await handle.lock(FileLock.blockingExclusive);
      await action();
    } finally {
      await handle.close();
    }
  }

  @override
  Future<void> write(OfflineDanmakuIndexEntry entry, Uint8List body) async {
    final bytes = Uint8List.fromList(body);
    if (!_valid(entry, bytes)) throw ArgumentError('Invalid archive body');
    await _exclusive(() async {
      final dest = _file(entry.sha256);
      await dest.parent.create(recursive: true);
      final nonce = Random.secure().nextInt(1 << 32);
      final tmp = File('${dest.path}.$pid.$nonce.tmp');
      await tmp.create(exclusive: true);
      try {
        await tmp.writeAsBytes(bytes, flush: true);
        await tmp.rename(dest.path);
      } finally {
        if (await tmp.exists()) await tmp.delete();
      }
      await _repository.transaction((tx) => tx.putOfflineIndex(entry));
    });
  }

  @override
  Future<void> remove(DanmakuBindingKey episode, String sourceId) => _exclusive(() async {
    final hash = await _repository.transaction((tx) async {
      final entries = await tx.offlineIndex(episode);
      final match = entries.where((e) => e.sourceId == sourceId).singleOrNull;
      if (match != null) await tx.removeOfflineIndex(episode, sourceId);
      return match?.sha256;
    });
    if (hash != null && !await _repository.referencesBody(hash)) {
      final file = _file(hash);
      if (await file.exists()) await file.delete();
    }
  });
}
