import 'dart:convert';

import '../sqlite_database_isolate.dart';
import 'database.dart';
import 'models.dart';
import 'validation.dart';

final class FavoriteQueries {
  const FavoriteQueries(this._db);

  final StreamDatabase _db;

  Future<StreamFavorite> addStreamFavorite({
    required String workId,
    String chapterKey = '',
    String? favoriteId,
    String label = '',
    Map<String, Object?> payload = const <String, Object?>{},
    DateTime? now,
  }) async {
    final work = streamToken(workId, 'work_id');
    final chapter = streamChapterKey(chapterKey);
    final safeLabel = streamValidatedLabel(label);
    final safePayload = streamValidatedPayload(payload);
    final payloadJson = streamCanonicalJson(safePayload);
    final stamp = (now ?? DateTime.now()).toUtc();
    final requestedRaw = favoriteId?.trim();
    if (requestedRaw != null && requestedRaw.isEmpty) {
      throw ArgumentError('Invalid favorite ID');
    }
    final requestedId = requestedRaw == null
        ? null
        : streamToken(requestedRaw, 'favorite_id');
    return _db.write<StreamFavorite>((tx) async {
      final existingRows = await tx.query(
        'SELECT * FROM stream_favorites WHERE work_id=? AND chapter_key=?',
        <Object?>[work, chapter],
      );
      if (existingRows.isNotEmpty) {
        final existing = _streamFavoriteFromRow(existingRows.single);
        if (requestedId != null && requestedId != existing.favoriteId) {
          throw const StreamStorageRejected('favorite_conflict', '追番标识冲突');
        }
        final updatedAt = stamp.isBefore(existing.updatedAt)
            ? existing.updatedAt
            : stamp;
        await tx.query(
          'UPDATE stream_favorites SET label=?, payload_json=?, updated_at=? '
          'WHERE favorite_id=?',
          <Object?>[
            safeLabel,
            payloadJson,
            _db.stamp(updatedAt)!,
            existing.favoriteId,
          ],
        );
        return StreamFavorite(
          favoriteId: existing.favoriteId,
          workId: work,
          chapterKey: chapter,
          label: safeLabel,
          payload: safePayload,
          createdAt: existing.createdAt,
          updatedAt: updatedAt,
        );
      }
      final id =
          requestedId ??
          'fav_${_streamStableHex(jsonEncode(<String>[work, chapter]))}';
      final taken = await tx.query(
        'SELECT work_id, chapter_key FROM stream_favorites WHERE favorite_id=?',
        <Object?>[id],
      );
      if (taken.isNotEmpty) {
        throw const StreamStorageRejected('favorite_conflict', '追番标识冲突');
      }
      final favorite = StreamFavorite(
        favoriteId: id,
        workId: work,
        chapterKey: chapter,
        label: safeLabel,
        payload: safePayload,
        createdAt: stamp,
        updatedAt: stamp,
      );
      await tx.query(
        'INSERT INTO stream_favorites(favorite_id, work_id, chapter_key, label, '
        'payload_json, created_at, updated_at) VALUES (?,?,?,?,?,?,?)',
        <Object?>[
          favorite.favoriteId,
          favorite.workId,
          favorite.chapterKey,
          favorite.label,
          payloadJson,
          _db.stamp(stamp)!,
          _db.stamp(stamp)!,
        ],
      );
      return favorite;
    });
  }

  Future<bool> removeStreamFavorite(
    String workId, {
    String chapterKey = '',
  }) async {
    final work = streamToken(workId, 'work_id');
    final chapter = streamChapterKey(chapterKey);
    return _db.write<bool>((tx) async {
      final rows = await tx.query(
        'DELETE FROM stream_favorites WHERE work_id=? AND chapter_key=? '
        'RETURNING favorite_id',
        <Object?>[work, chapter],
      );
      return rows.isNotEmpty;
    });
  }

  Future<StreamFavorite?> readStreamFavorite(
    String workId, {
    String chapterKey = '',
  }) async {
    final work = streamToken(workId, 'work_id');
    final chapter = streamChapterKey(chapterKey);
    return _db.read<StreamFavorite?>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_favorites WHERE work_id=? AND chapter_key=?',
        <Object?>[work, chapter],
      );
      return rows.isEmpty ? null : _streamFavoriteFromRow(rows.single);
    });
  }

  Future<List<StreamFavorite>> listStreamFavorites({int limit = 100}) async {
    if (limit <= 0) throw ArgumentError('Invalid favorite limit');
    return _db.read<List<StreamFavorite>>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_favorites ORDER BY updated_at DESC, '
        'favorite_id ASC LIMIT ?',
        <Object?>[limit],
      );
      return rows.map(_streamFavoriteFromRow).toList(growable: false);
    });
  }

  StreamFavorite _streamFavoriteFromRow(SqlRow row) => StreamFavorite(
    favoriteId: row['favorite_id'] as String,
    workId: row['work_id'] as String,
    chapterKey: row['chapter_key'] as String,
    label: row['label'] as String,
    payload: streamJsonMap(jsonDecode(row['payload_json'] as String)),
    createdAt: _db.time(row['created_at']),
    updatedAt: _db.time(row['updated_at']),
  );
}

String _streamStableHex(String input) {
  var first = 0x811c9dc5;
  var second = 0x9e3779b9;
  for (final byte in utf8.encode(input)) {
    first = ((first ^ byte) * 0x01000193) & 0xffffffff;
    second = ((second + byte) * 0x85ebca6b) & 0xffffffff;
  }
  return first.toRadixString(16).padLeft(8, '0') +
      second.toRadixString(16).padLeft(8, '0');
}
