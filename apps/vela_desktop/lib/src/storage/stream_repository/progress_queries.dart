import 'package:vela_core/vela_core.dart';

import '../sqlite_database_isolate.dart';
import 'database.dart';
import 'models.dart';
import 'validation.dart';

final class ProgressQueries {
  ProgressQueries(this._db);

  int _workReads = 0;
  int get workReads => _workReads;

  final StreamDatabase _db;

  Future<StreamProgress?> readStreamProgress(StreamIdentity identity) async {
    if (identity.isolated) return null;
    final partition = StreamProgressPartition.fromIdentity(identity);
    return _db.read<StreamProgress?>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_progress WHERE work_id=? AND chapter_key=? '
        'AND timeline_kind=? AND timeline_ref=? AND part_key=? AND binding_revision=?',
        <Object?>[
          partition.workId,
          partition.chapterKey,
          partition.timelineKind.dbValue,
          partition.timelineRef,
          partition.partKey,
          _streamProgressBindingRevisionColumn,
        ],
      );
      return rows.isEmpty ? null : _streamProgressFromRow(rows.single);
    });
  }

  Future<bool> writeStreamProgress({
    required StreamIdentity identity,
    required int positionMs,
    required int durationMs,
    required int watchedMs,
    required bool completed,
    required int revision,
    required int expectedRevision,
    required DateTime updatedAt,
  }) async {
    if (identity.isolated) {
      throw const StreamStorageRejected(
        'isolated_identity',
        '冲突或已撤销的流版本不可写入进度',
      );
    }
    if (expectedRevision < 0) {
      throw ArgumentError('Negative expected revision');
    }
    if (revision <= 0 || revision <= expectedRevision) {
      throw ArgumentError('Revision must advance expected revision');
    }
    if (positionMs < 0 || durationMs < 0 || watchedMs < 0) {
      throw ArgumentError('Negative stream progress value');
    }
    final partition = StreamProgressPartition.fromIdentity(identity);
    final stamp = _db.stamp(updatedAt)!;
    return _db.write<bool>((tx) async {
      final rows = await tx.query(
        'SELECT revision FROM stream_progress WHERE work_id=? AND chapter_key=? '
        'AND timeline_kind=? AND timeline_ref=? AND part_key=? AND binding_revision=?',
        <Object?>[
          partition.workId,
          partition.chapterKey,
          partition.timelineKind.dbValue,
          partition.timelineRef,
          partition.partKey,
          _streamProgressBindingRevisionColumn,
        ],
      );
      if (rows.isEmpty) {
        if (expectedRevision != 0) return false;
        await tx.query(
          'INSERT INTO stream_progress(work_id, chapter_key, timeline_kind, '
          'timeline_ref, part_key, binding_revision, position_ms, duration_ms, '
          'watched_ms, completed, revision, updated_at) '
          'VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
          <Object?>[
            partition.workId,
            partition.chapterKey,
            partition.timelineKind.dbValue,
            partition.timelineRef,
            partition.partKey,
            _streamProgressBindingRevisionColumn,
            positionMs,
            durationMs,
            watchedMs,
            completed ? 1 : 0,
            revision,
            stamp,
          ],
        );
        return true;
      }
      if ((rows.single['revision'] as int) != expectedRevision) return false;
      final updated = await tx.query(
        'UPDATE stream_progress SET position_ms=?, duration_ms=?, watched_ms=?, '
        'completed=?, revision=?, updated_at=? '
        'WHERE work_id=? AND chapter_key=? AND timeline_kind=? AND timeline_ref=? '
        'AND part_key=? AND binding_revision=? AND revision=? RETURNING revision',
        <Object?>[
          positionMs,
          durationMs,
          watchedMs,
          completed ? 1 : 0,
          revision,
          stamp,
          partition.workId,
          partition.chapterKey,
          partition.timelineKind.dbValue,
          partition.timelineRef,
          partition.partKey,
          _streamProgressBindingRevisionColumn,
          expectedRevision,
        ],
      );
      return updated.isNotEmpty;
    });
  }

  Future<StreamProgress?> resumeStreamProgressForWork(
    String workId, {
    String? chapterKey,
    String? partKey,
  }) async {
    final work = streamToken(workId, 'work_id');
    final chapter = chapterKey?.trim() ?? '';
    final part = partKey?.trim() ?? '';
    final where = <String>['work_id=?'];
    final args = <Object?>[work];
    if (chapter.isNotEmpty) {
      where.add('chapter_key=?');
      args.add(chapter);
    }
    if (part.isNotEmpty) {
      where.add('part_key=?');
      args.add(part);
    }
    return _db.read<StreamProgress?>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_progress WHERE ${where.join(' AND ')} '
        "ORDER BY CASE timeline_kind WHEN 'timeline' THEN 0 ELSE 1 END, "
        'updated_at DESC, revision DESC, chapter_key, timeline_ref, part_key, '
        'binding_revision',
        args,
      );
      for (final row in rows) {
        if ((row['binding_revision'] as int) !=
            _streamProgressBindingRevisionColumn) {
          continue;
        }
        final progress = _streamProgressFromRow(row);
        if (progress.continuable) return progress;
      }
      return null;
    });
  }

  Future<StreamProgress?> readStreamContinueProgress(
    LogicalEpisodeKey episode, {
    SourceItemKey? originalSource,
    String? partKey,
  }) async {
    final work = episode.resolvedSeriesId.trim();
    final chapter = episode.episodeKey.trim();
    if (work.isEmpty || chapter.isEmpty) return null;
    final part = partKey?.trim() ?? '';
    final where = <String>['work_id=?', 'chapter_key=?', 'binding_revision=?'];
    final args = <Object?>[work, chapter, _streamProgressBindingRevisionColumn];
    if (part.isNotEmpty) {
      where.add('part_key=?');
      args.add(part);
    }
    return _db.read<StreamProgress?>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_progress WHERE ${where.join(' AND ')} '
        "ORDER BY CASE timeline_kind WHEN 'timeline' THEN 0 ELSE 1 END, "
        'updated_at DESC, revision DESC, timeline_ref, part_key, '
        'binding_revision',
        args,
      );
      for (final row in rows) {
        final progress = _streamProgressFromRow(row);
        if (!progress.continuable) continue;
        if (originalSource != null &&
            progress.timelineKind != StreamProgressTimelineKind.timeline) {
          if (progress.sourceEndpointId != originalSource.endpointId ||
              progress.sourceProviderItemId != originalSource.providerItemId) {
            continue;
          }
        }
        return progress;
      }
      return null;
    });
  }

  Future<List<StreamProgress>> listRecentStreamProgress({
    int limit = 50,
    int offset = 0,
    bool continuableOnly = true,
  }) async {
    _validateStreamProgressReadWindow(limit: limit, offset: offset);
    final where = <String>[
      'binding_revision=?',
      if (continuableOnly) _streamProgressContinuableSql,
    ];
    return _db.read<List<StreamProgress>>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_progress WHERE ${where.join(' AND ')} '
        '$_streamProgressRecentOrderSql LIMIT ? OFFSET ?',
        <Object?>[_streamProgressBindingRevisionColumn, limit, offset],
      );
      return rows.map(_streamProgressFromRow).toList(growable: false);
    });
  }

  /// One snapshot for the online work and every mapped library root.
  /// Keep all partitions. The UI ranks candidates after matching sources.
  Future<List<StreamProgress>> listStreamProgressForWorks(Set<String> ids) {
    final works = [for (final id in ids) streamToken(id, 'work_id')];
    if (works.isEmpty) return Future.value(const []);
    final slots = List.filled(works.length, '?').join(',');
    return _db.read<List<StreamProgress>>((view) async {
      _workReads++;
      final rows = await view.query(
        'SELECT * FROM stream_progress WHERE work_id IN ($slots) '
        'AND binding_revision=? AND $_streamProgressContinuableSql',
        [...works, _streamProgressBindingRevisionColumn],
      );
      return rows.map(_streamProgressFromRow).toList(growable: false);
    });
  }

  Future<List<StreamProgress>> listStreamProgressForWork(
    String workId, {
    String? chapterKey,
    int limit = 200,
    int offset = 0,
    bool continuableOnly = true,
  }) async {
    final work = streamToken(workId, 'work_id');
    final chapterRaw = chapterKey?.trim() ?? '';
    final chapter = chapterRaw.isEmpty
        ? ''
        : streamToken(chapterRaw, 'chapter_key');
    _validateStreamProgressReadWindow(limit: limit, offset: offset);
    final where = <String>['work_id=?', 'binding_revision=?'];
    final args = <Object?>[work, _streamProgressBindingRevisionColumn];
    if (chapter.isNotEmpty) {
      where.add('chapter_key=?');
      args.add(chapter);
    }
    if (continuableOnly) where.add(_streamProgressContinuableSql);
    return _db.read<List<StreamProgress>>((view) async {
      _workReads++;
      final rows = await view.query(
        'SELECT * FROM stream_progress WHERE ${where.join(' AND ')} '
        '$_streamProgressRecentOrderSql LIMIT ? OFFSET ?',
        <Object?>[...args, limit, offset],
      );
      return rows.map(_streamProgressFromRow).toList(growable: false);
    });
  }

  StreamProgress _streamProgressFromRow(SqlRow row) {
    final kind = StreamProgressTimelineKind.parse(row['timeline_kind']);
    final partition = StreamProgressPartition.decode(
      workId: row['work_id'] as String,
      chapterKey: row['chapter_key'] as String,
      timelineKind: kind,
      timelineRef: row['timeline_ref'] as String,
      partKey: row['part_key'] as String,
    );
    return StreamProgress(
      partition: partition,
      positionMs: row['position_ms'] as int,
      durationMs: row['duration_ms'] as int,
      watchedMs: row['watched_ms'] as int,
      completed: row['completed'] == 1,
      revision: row['revision'] as int,
      updatedAt: _db.time(row['updated_at']),
    );
  }
}

const int _streamProgressBindingRevisionColumn = 0;
const int _streamProgressReadMaxLimit = 200;
const String _streamProgressContinuableSql =
    "(timeline_kind='timeline' OR ("
    "json_extract(timeline_ref, '\$[5]') IS NOT NULL AND "
    "json_extract(timeline_ref, '\$[6]') IS NOT NULL))";
const String _streamProgressRecentOrderSql =
    "ORDER BY updated_at DESC, CASE timeline_kind WHEN 'timeline' THEN 0 "
    "ELSE 1 END, revision DESC, work_id, chapter_key, timeline_kind, "
    "timeline_ref, part_key, binding_revision";

void _validateStreamProgressReadWindow({
  required int limit,
  required int offset,
}) {
  if (limit <= 0 || limit > _streamProgressReadMaxLimit) {
    throw ArgumentError('Invalid stream progress page limit');
  }
  if (offset < 0) {
    throw ArgumentError('Invalid stream progress page offset');
  }
}
