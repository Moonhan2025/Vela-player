import 'dart:convert';

import '../sqlite_database_isolate.dart';
import 'database.dart';
import 'models.dart';
import 'validation.dart';

final class BindingQueries {
  const BindingQueries(this._db);

  final StreamDatabase _db;

  Future<StreamBindingAppendResult> appendStreamBinding(
    StreamBinding binding,
  ) async {
    final evidenceJson = binding.evidenceJson;
    final start = binding.segmentStartMs ?? 0;
    final end = binding.segmentEndMs ?? 0;
    return _db.write<StreamBindingAppendResult>((tx) async {
      final byId = await tx.query(
        'SELECT * FROM stream_bindings WHERE binding_id=?',
        <Object?>[binding.bindingId],
      );
      if (byId.isNotEmpty) {
        final stored = bindingFromRow(byId.single);
        final same = _streamBindingEquals(stored, binding, evidenceJson);
        return same
            ? StreamBindingAppendResult(
                StreamBindingAppendOutcome.duplicate,
                binding: stored,
              )
            : const StreamBindingAppendResult(
                StreamBindingAppendOutcome.conflict,
              );
      }
      final natural = await tx.query(
        'SELECT * FROM stream_bindings WHERE resource_id=? AND '
        'resource_revision=? AND work_id=? AND chapter_key=? AND part_key=? '
        'AND binding_revision=?',
        <Object?>[
          binding.resourceId,
          binding.resourceRevision,
          binding.workId,
          binding.chapterKey,
          binding.partKey,
          binding.bindingRevision,
        ],
      );
      if (natural.isNotEmpty) {
        final stored = bindingFromRow(natural.single);
        final same = _streamBindingEquals(stored, binding, evidenceJson);
        return same
            ? StreamBindingAppendResult(
                StreamBindingAppendOutcome.duplicate,
                binding: stored,
              )
            : const StreamBindingAppendResult(
                StreamBindingAppendOutcome.conflict,
              );
      }
      final activeConflict = await tx.query(
        'SELECT binding_id FROM stream_bindings WHERE retired_at IS NULL '
        'AND resource_id=? AND resource_revision=? '
        'AND NOT (work_id=? AND chapter_key=? AND part_key=?) LIMIT 1',
        <Object?>[
          binding.resourceId,
          binding.resourceRevision,
          binding.workId,
          binding.chapterKey,
          binding.partKey,
        ],
      );
      if (activeConflict.isNotEmpty) {
        return const StreamBindingAppendResult(
          StreamBindingAppendOutcome.conflict,
        );
      }
      final sameTargetActive = await tx.query(
        'SELECT binding_id FROM stream_bindings WHERE retired_at IS NULL '
        'AND resource_id=? AND resource_revision=? AND work_id=? AND '
        'chapter_key=? AND part_key=? LIMIT 1',
        <Object?>[
          binding.resourceId,
          binding.resourceRevision,
          binding.workId,
          binding.chapterKey,
          binding.partKey,
        ],
      );
      if (sameTargetActive.isNotEmpty) {
        return const StreamBindingAppendResult(
          StreamBindingAppendOutcome.conflict,
        );
      }
      await tx.query(
        'INSERT INTO stream_bindings(binding_id, resource_id, '
        'resource_revision, work_id, chapter_key, part_key, '
        'segment_start_ms, segment_end_ms, binding_revision, evidence_kind, '
        'evidence_ref, evidence_json, created_at, updated_at, retired_at) '
        'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
        <Object?>[
          binding.bindingId,
          binding.resourceId,
          binding.resourceRevision,
          binding.workId,
          binding.chapterKey,
          binding.partKey,
          start,
          end,
          binding.bindingRevision,
          binding.evidenceKind,
          binding.evidenceRef,
          evidenceJson,
          _db.stamp(binding.createdAt)!,
          _db.stamp(binding.updatedAt)!,
          _db.stamp(binding.retiredAt),
        ],
      );
      return StreamBindingAppendResult(
        StreamBindingAppendOutcome.inserted,
        binding: binding,
      );
    });
  }

  Future<bool> revokeStreamBinding(
    String bindingId, {
    required DateTime at,
  }) async {
    final id = streamToken(bindingId, 'binding_id');
    return _db.write<bool>((tx) async {
      final rows = await tx.query(
        'SELECT created_at, retired_at FROM stream_bindings WHERE binding_id=?',
        <Object?>[id],
      );
      if (rows.isEmpty) return false;
      final row = rows.single;
      if (row['retired_at'] != null) return false;
      final created = _db.time(row['created_at']);
      if (at.isBefore(created)) {
        throw ArgumentError('Binding revoked before creation');
      }
      final updated = await tx.query(
        'UPDATE stream_bindings SET retired_at=?, updated_at=? '
        'WHERE binding_id=? AND retired_at IS NULL RETURNING binding_id',
        <Object?>[_db.stamp(at)!, _db.stamp(at)!, id],
      );
      return updated.isNotEmpty;
    });
  }

  Future<StreamBinding?> reviseStreamBindingEvidence(
    String bindingId, {
    required String evidenceKind,
    String evidenceRef = '',
    Map<String, Object?> evidence = const <String, Object?>{},
    required DateTime updatedAt,
  }) async {
    final id = streamToken(bindingId, 'binding_id');
    final kind = streamToken(evidenceKind, 'evidence_kind');
    final ref = streamOptionalText(evidenceRef, field: 'evidence_ref');
    final safeEvidence = streamValidatedPayload(evidence);
    final evidenceJson = streamCanonicalJson(safeEvidence);
    return _db.write<StreamBinding?>((tx) async {
      final rows = await tx.query(
        'SELECT retired_at, updated_at FROM stream_bindings WHERE binding_id=?',
        <Object?>[id],
      );
      if (rows.isEmpty) return null;
      final row = rows.single;
      if (row['retired_at'] != null) return null;
      final previous = _db.time(row['updated_at']);
      if (updatedAt.isBefore(previous)) {
        throw ArgumentError('Evidence revision must not move backwards');
      }
      await tx.query(
        'UPDATE stream_bindings SET evidence_kind=?, evidence_ref=?, '
        'evidence_json=?, updated_at=? WHERE binding_id=? AND retired_at IS NULL',
        <Object?>[kind, ref, evidenceJson, _db.stamp(updatedAt)!, id],
      );
      final updated = await tx.query(
        'SELECT * FROM stream_bindings WHERE binding_id=?',
        <Object?>[id],
      );
      return updated.isEmpty ? null : bindingFromRow(updated.single);
    });
  }

  Future<StreamBinding?> readStreamBinding(String bindingId) async {
    final id = streamToken(bindingId, 'binding_id');
    return _db.read<StreamBinding?>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_bindings WHERE binding_id=?',
        <Object?>[id],
      );
      return rows.isEmpty ? null : bindingFromRow(rows.single);
    });
  }

  Future<List<StreamBinding>> readStreamBindingsForResource(
    String resourceId,
    String resourceRevision, {
    bool includeRetired = false,
  }) async {
    final resource = streamToken(resourceId, 'resource_id');
    final revision = streamToken(resourceRevision, 'resource_revision');
    final active = includeRetired ? '' : 'AND retired_at IS NULL ';
    return _db.read<List<StreamBinding>>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_bindings WHERE resource_id=? AND '
        'resource_revision=? ${active}ORDER BY binding_revision, work_id, '
        'chapter_key, part_key, binding_id',
        <Object?>[resource, revision],
      );
      return rows.map(bindingFromRow).toList(growable: false);
    });
  }

  Future<List<StreamBinding>> readStreamBindingsForChapter(
    String workId,
    String chapterKey, {
    String? partKey,
    bool includeRetired = false,
  }) async {
    final work = streamToken(workId, 'work_id');
    final chapter = streamToken(chapterKey, 'chapter_key');
    final where = <String>['work_id=?', 'chapter_key=?'];
    final args = <Object?>[work, chapter];
    if (partKey != null && partKey.trim().isNotEmpty) {
      where.add('part_key=?');
      args.add(streamToken(partKey, 'part_key'));
    }
    if (!includeRetired) where.add('retired_at IS NULL');
    return _db.read<List<StreamBinding>>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_bindings WHERE ${where.join(' AND ')} '
        'ORDER BY part_key, binding_revision, resource_id, resource_revision, '
        'binding_id',
        args,
      );
      return rows.map(bindingFromRow).toList(growable: false);
    });
  }

  StreamBinding bindingFromRow(SqlRow row) {
    final start = row['segment_start_ms'] as int?;
    final end = row['segment_end_ms'] as int?;
    final unspecified =
        start == null || end == null || (start == 0 && end == 0);
    return StreamBinding(
      bindingId: row['binding_id'] as String,
      resourceId: row['resource_id'] as String,
      resourceRevision: row['resource_revision'] as String,
      workId: row['work_id'] as String,
      chapterKey: row['chapter_key'] as String,
      partKey: row['part_key'] as String,
      segmentStartMs: unspecified ? null : start,
      segmentEndMs: unspecified ? null : end,
      bindingRevision: row['binding_revision'] as int,
      evidenceKind: row['evidence_kind'] as String,
      evidenceRef: row['evidence_ref'] as String,
      evidence: streamJsonMap(jsonDecode(row['evidence_json'] as String)),
      createdAt: _db.time(row['created_at']),
      updatedAt: _db.time(row['updated_at']),
      retiredAt: row['retired_at'] == null ? null : _db.time(row['retired_at']),
    );
  }

  bool _streamBindingEquals(
    StreamBinding stored,
    StreamBinding input,
    String inputEvidenceJson,
  ) {
    final sameSegment =
        (stored.segmentStartMs ?? 0) == (input.segmentStartMs ?? 0) &&
        (stored.segmentEndMs ?? 0) == (input.segmentEndMs ?? 0);
    final sameRetired = stored.retiredAt == null
        ? input.retiredAt == null
        : input.retiredAt != null &&
              stored.retiredAt!.isAtSameMomentAs(input.retiredAt!);
    return stored.bindingId == input.bindingId &&
        stored.resourceId == input.resourceId &&
        stored.resourceRevision == input.resourceRevision &&
        stored.workId == input.workId &&
        stored.chapterKey == input.chapterKey &&
        stored.partKey == input.partKey &&
        sameSegment &&
        stored.bindingRevision == input.bindingRevision &&
        stored.evidenceKind == input.evidenceKind &&
        stored.evidenceRef == input.evidenceRef &&
        stored.evidenceJson == inputEvidenceJson &&
        stored.createdAt.isAtSameMomentAs(input.createdAt) &&
        stored.updatedAt.isAtSameMomentAs(input.updatedAt) &&
        sameRetired;
  }
}
