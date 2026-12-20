import 'dart:convert';

import 'package:vela_core/vela_core.dart';

import 'binding_queries.dart';
import 'package_models.dart';
import '../sqlite_database_isolate.dart';
import 'database.dart';
import 'models.dart';
import 'validation.dart';

// ---------------------------------------------------------------------------
// Formal whole-package / single-item correction transaction layer.
// Persists to the existing stream_bindings table in a single host transaction.

const String _streamPackageManifestKind = 'package_revision';
const String _streamPackageManifestChapterKey = '__package_revision__';
const String _streamPackageManifestPartKey = 'package_revision';
const String _streamPackageBindingResourceRevision = 'package-assignment';
const String _streamPackageManifestResourceRevision = 'package-revision';
const String _streamPackageBindingEvidenceKind = 'package_assignment';
const int _streamPackageManifestVersion = 1;
const Set<String> _streamPackageLockedEvidenceKinds = <String>{
  'manual',
  'manual_lock',
  'locked',
};

final class PackageQueries {
  const PackageQueries(this._db);

  final StreamDatabase _db;

  Future<StreamPackageCommitResult> commitStreamPackageAssignment(
    StreamPackageCommitRequest request,
  ) async {
    final packageResourceId = _streamPackageManifestResourceId(
      request.packageId,
      request.workId,
    );
    return _db.write<StreamPackageCommitResult>((tx) async {
      final activeManifestRows = await tx.query(
        'SELECT * FROM stream_bindings WHERE resource_id=? AND '
        'evidence_kind=? AND chapter_key=? AND part_key=? AND '
        'retired_at IS NULL ORDER BY binding_revision DESC LIMIT 1',
        <Object?>[
          packageResourceId,
          _streamPackageManifestKind,
          _streamPackageManifestChapterKey,
          _streamPackageManifestPartKey,
        ],
      );
      final activeManifest = activeManifestRows.isEmpty
          ? null
          : activeManifestRows.single;
      final currentRevision = activeManifest == null
          ? 0
          : activeManifest['binding_revision'] as int;
      if (request.expectedRevision != currentRevision) {
        return StreamPackageCommitResult(
          outcome: StreamPackageCommitOutcome.staleRevision,
          revision: currentRevision,
          previousRevision: currentRevision,
          message: '整包修订已变化，请刷新后重试',
        );
      }
      final maxRows = await tx.query(
        'SELECT max(binding_revision) AS m FROM stream_bindings '
        'WHERE resource_id=? AND evidence_kind=? AND chapter_key=? AND '
        'part_key=?',
        <Object?>[
          packageResourceId,
          _streamPackageManifestKind,
          _streamPackageManifestChapterKey,
          _streamPackageManifestPartKey,
        ],
      );
      final maxUsed = (maxRows.single['m'] as int?) ?? 0;
      final newRevision = maxUsed + 1;
      final stamp = _db.stamp(request.at)!;
      final guard = await tx.matchGuard();
      final manifestItems = <Map<String, Object?>>[];
      final previousActiveRows = <Map<String, Object?>>[];
      final createdBindingIds = <String>[];
      final retiredBindingIds = <String>[];
      var assignedCount = 0;
      var keptCount = 0;
      var excludedCount = 0;
      var unknownCount = 0;
      var lockedCount = 0;
      var preservedBindingCount = 0;

      for (final item in request.items) {
        final sourceKey = item.sourceKey;
        final resourceId = _streamPackageResourceId(sourceKey);
        final activeRows = await tx.query(
          'SELECT * FROM stream_bindings WHERE resource_id=? AND '
          'evidence_kind<>? AND retired_at IS NULL '
          'ORDER BY binding_revision, binding_id',
          <Object?>[resourceId, _streamPackageManifestKind],
        );
        var action = item.action;
        var reasonCode = item.reasonCode;
        var locked =
            item.locked || action == StreamPackageAssignmentAction.locked;
        if (!locked) {
          final sourceRows = await tx.query(
            'SELECT series_id FROM source_items WHERE endpoint_id=? AND '
            'provider_item_id=?',
            <Object?>[sourceKey.endpointId, sourceKey.providerItemId],
          );
          if (sourceRows.isNotEmpty) {
            final seriesId = sourceRows.single['series_id'] as String?;
            if (seriesId != null && seriesId.trim().isNotEmpty) {
              final root = guard.engine.resolveSeries(seriesId);
              if (guard.manual.contains(root) || guard.titles.contains(root)) {
                locked = true;
                if (reasonCode.isEmpty) reasonCode = 'manual_lock';
              }
            }
          }
          if (!locked &&
              activeRows.any(
                (row) => _streamPackageLockedEvidenceKinds.contains(
                  row['evidence_kind'],
                ),
              )) {
            locked = true;
            if (reasonCode.isEmpty) reasonCode = 'manual_lock';
          }
        }
        if (locked) {
          lockedCount++;
          if (reasonCode.isEmpty) reasonCode = 'locked';
          if (activeRows.isNotEmpty) {
            preservedBindingCount += activeRows.length;
          }
          manifestItems.add(
            StreamPackageStoredItem(
              sourceKey: sourceKey,
              action: StreamPackageAssignmentAction.locked,
              target: item.target,
              reasonCode: reasonCode,
              locked: true,
              bindingIds: <String>[
                for (final row in activeRows) row['binding_id'] as String,
              ],
            ).toJson(),
          );
          continue;
        }
        switch (action) {
          case StreamPackageAssignmentAction.keep:
            keptCount++;
            if (activeRows.isNotEmpty) {
              preservedBindingCount += activeRows.length;
            }
            manifestItems.add(
              StreamPackageStoredItem(
                sourceKey: sourceKey,
                action: StreamPackageAssignmentAction.keep,
                target: item.target,
                reasonCode: reasonCode,
                bindingIds: <String>[
                  for (final row in activeRows) row['binding_id'] as String,
                ],
              ).toJson(),
            );
            break;
          case StreamPackageAssignmentAction.unknown:
            unknownCount++;
            if (activeRows.isNotEmpty) {
              preservedBindingCount += activeRows.length;
            }
            manifestItems.add(
              StreamPackageStoredItem(
                sourceKey: sourceKey,
                action: StreamPackageAssignmentAction.unknown,
                target: item.target,
                reasonCode: reasonCode,
                bindingIds: <String>[
                  for (final row in activeRows) row['binding_id'] as String,
                ],
              ).toJson(),
            );
            break;
          case StreamPackageAssignmentAction.exclude:
            excludedCount++;
            final bindingIds = <String>[];
            for (final row in activeRows) {
              final bindingId = row['binding_id'] as String;
              bindingIds.add(bindingId);
              previousActiveRows.add(_streamPackageRowJson(row));
              retiredBindingIds.add(bindingId);
              await tx.query(
                'UPDATE stream_bindings SET retired_at=?, updated_at=? '
                'WHERE binding_id=? AND retired_at IS NULL',
                <Object?>[stamp, stamp, bindingId],
              );
            }
            manifestItems.add(
              StreamPackageStoredItem(
                sourceKey: sourceKey,
                action: StreamPackageAssignmentAction.exclude,
                target: item.target,
                reasonCode: reasonCode,
                bindingIds: bindingIds,
              ).toJson(),
            );
            break;
          case StreamPackageAssignmentAction.assign:
            final target = item.target!;
            for (final row in activeRows) {
              final bindingId = row['binding_id'] as String;
              previousActiveRows.add(_streamPackageRowJson(row));
              retiredBindingIds.add(bindingId);
              await tx.query(
                'UPDATE stream_bindings SET retired_at=?, updated_at=? '
                'WHERE binding_id=? AND retired_at IS NULL',
                <Object?>[stamp, stamp, bindingId],
              );
            }
            final bindingId = _streamPackageBindingId(
              packageId: request.packageId,
              workId: request.workId,
              revision: newRevision,
              sourceKey: sourceKey,
              target: target,
            );
            final evidence = <String, Object?>{
              'schema': 'vela.stream_package_assignment.binding.v1',
              'packageId': request.packageId,
              'workId': request.workId,
              'revision': newRevision,
              'baseRevision': request.expectedRevision,
              'sourceEndpointId': sourceKey.endpointId,
              'sourceProviderItemId': sourceKey.providerItemId,
              'sourceResourceId': resourceId,
              'target': target.toJson(),
              if (reasonCode.isNotEmpty) 'reasonCode': reasonCode,
            };
            await tx.query(
              'INSERT INTO stream_bindings(binding_id, resource_id, '
              'resource_revision, work_id, chapter_key, part_key, '
              'segment_start_ms, segment_end_ms, binding_revision, '
              'evidence_kind, evidence_ref, evidence_json, created_at, '
              'updated_at, retired_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
              <Object?>[
                bindingId,
                resourceId,
                _streamPackageBindingResourceRevision,
                target.workId,
                target.chapterKey,
                target.partKey,
                0,
                0,
                newRevision,
                _streamPackageBindingEvidenceKind,
                'package:${request.packageId}',
                streamCanonicalJson(evidence),
                stamp,
                stamp,
                null,
              ],
            );
            createdBindingIds.add(bindingId);
            assignedCount++;
            manifestItems.add(
              StreamPackageStoredItem(
                sourceKey: sourceKey,
                action: StreamPackageAssignmentAction.assign,
                target: target,
                reasonCode: reasonCode,
                bindingIds: <String>[bindingId],
              ).toJson(),
            );
            break;
          case StreamPackageAssignmentAction.locked:
            break;
        }
      }

      if (request.fault ==
          StreamPackageAssignmentFault.afterBindingsBeforeManifest) {
        throw StateError('Injected package assignment failure');
      }

      Map<String, Object?>? previousManifest;
      if (activeManifest != null) {
        previousManifest = <String, Object?>{
          'binding_id': activeManifest['binding_id'],
          'revision': activeManifest['binding_revision'],
          'updated_at': activeManifest['updated_at'],
        };
        final retired = await tx.query(
          'UPDATE stream_bindings SET retired_at=?, updated_at=? '
          'WHERE binding_id=? AND retired_at IS NULL RETURNING binding_id',
          <Object?>[stamp, stamp, activeManifest['binding_id']],
        );
        if (retired.isEmpty) {
          throw StateError('Package revision changed during commit');
        }
      }
      final manifestBindingId = _streamPackageManifestBindingId(
        request.packageId,
        request.workId,
        newRevision,
      );
      final manifest = <String, Object?>{
        'v': _streamPackageManifestVersion,
        'packageId': request.packageId,
        'workId': request.workId,
        'revision': newRevision,
        'baseRevision': request.expectedRevision,
        'previousRevision': currentRevision,
        'previousManifest': previousManifest,
        'previousActive': previousActiveRows,
        'retiredBindingIds': retiredBindingIds,
        'createdBindingIds': createdBindingIds,
        'items': manifestItems,
      };
      await tx.query(
        'INSERT INTO stream_bindings(binding_id, resource_id, '
        'resource_revision, work_id, chapter_key, part_key, '
        'segment_start_ms, segment_end_ms, binding_revision, evidence_kind, '
        'evidence_ref, evidence_json, created_at, updated_at, retired_at) '
        'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
        <Object?>[
          manifestBindingId,
          packageResourceId,
          _streamPackageManifestResourceRevision,
          request.workId,
          _streamPackageManifestChapterKey,
          _streamPackageManifestPartKey,
          0,
          0,
          newRevision,
          _streamPackageManifestKind,
          'package:${request.packageId}',
          streamCanonicalJson(manifest),
          stamp,
          stamp,
          null,
        ],
      );
      if (request.fault ==
          StreamPackageAssignmentFault.afterManifestBeforeCommit) {
        throw StateError('Injected package assignment failure');
      }
      return StreamPackageCommitResult(
        outcome: StreamPackageCommitOutcome.committed,
        revision: newRevision,
        previousRevision: currentRevision,
        assignedCount: assignedCount,
        keptCount: keptCount,
        excludedCount: excludedCount,
        unknownCount: unknownCount,
        lockedCount: lockedCount,
        preservedBindingCount: preservedBindingCount,
        items: List<StreamPackageStoredItem>.unmodifiable(
          <StreamPackageStoredItem>[
            for (final raw in manifestItems)
              StreamPackageStoredItem.fromJson(raw),
          ],
        ),
      );
    });
  }

  Future<StreamPackageCommitResult> correctStreamPackageItem({
    required String packageId,
    required String workId,
    required int expectedRevision,
    required StreamPackageAssignmentItem item,
    DateTime? at,
    StreamPackageAssignmentFault? fault,
  }) => commitStreamPackageAssignment(
    StreamPackageCommitRequest(
      packageId: packageId,
      workId: workId,
      expectedRevision: expectedRevision,
      items: <StreamPackageAssignmentItem>[item],
      at: at,
      fault: fault,
    ),
  );

  Future<StreamPackageRevertResult> revertStreamPackageAssignment(
    StreamPackageRevertRequest request,
  ) async {
    final packageResourceId = _streamPackageManifestResourceId(
      request.packageId,
      request.workId,
    );
    return _db.write<StreamPackageRevertResult>((tx) async {
      final activeRows = await tx.query(
        'SELECT * FROM stream_bindings WHERE resource_id=? AND '
        'evidence_kind=? AND chapter_key=? AND part_key=? AND '
        'retired_at IS NULL ORDER BY binding_revision DESC LIMIT 1',
        <Object?>[
          packageResourceId,
          _streamPackageManifestKind,
          _streamPackageManifestChapterKey,
          _streamPackageManifestPartKey,
        ],
      );
      final sameRows = await tx.query(
        'SELECT * FROM stream_bindings WHERE resource_id=? AND '
        'evidence_kind=? AND binding_revision=? ORDER BY rowid LIMIT 1',
        <Object?>[
          packageResourceId,
          _streamPackageManifestKind,
          request.revision,
        ],
      );
      if (activeRows.isEmpty) {
        if (sameRows.isNotEmpty) {
          return StreamPackageRevertResult(
            outcome: StreamPackageRevertOutcome.alreadyReverted,
            revision: request.baseRevision,
            message: '该整包修订已撤回',
          );
        }
        return const StreamPackageRevertResult(
          outcome: StreamPackageRevertOutcome.missing,
          revision: 0,
          message: '未找到整包修订',
        );
      }
      final activeRow = activeRows.single;
      final activeRevision = activeRow['binding_revision'] as int;
      if (activeRevision != request.revision) {
        if (sameRows.isNotEmpty && sameRows.single['retired_at'] != null) {
          return StreamPackageRevertResult(
            outcome: StreamPackageRevertOutcome.alreadyReverted,
            revision: activeRevision,
            message: '该整包修订已撤回',
          );
        }
        return StreamPackageRevertResult(
          outcome: StreamPackageRevertOutcome.staleRevision,
          revision: activeRevision,
          message: '仅可撤回当前最新整包修订',
        );
      }
      final manifest = streamPackageMap(
        jsonDecode(activeRow['evidence_json'] as String),
      );
      final baseRevision = manifest['baseRevision'] as int? ?? -1;
      if (baseRevision != request.baseRevision) {
        return StreamPackageRevertResult(
          outcome: StreamPackageRevertOutcome.staleRevision,
          revision: activeRevision,
          message: '基础修订不一致',
        );
      }
      final stamp = _db.stamp(request.at)!;
      final createdIds =
          (manifest['createdBindingIds'] as List?)?.cast<String>() ??
          const <String>[];
      for (final bindingId in createdIds) {
        await tx.query(
          'UPDATE stream_bindings SET retired_at=?, updated_at=? '
          'WHERE binding_id=? AND retired_at IS NULL',
          <Object?>[stamp, stamp, bindingId],
        );
      }
      var restoredBindingCount = 0;
      final previousActive = manifest['previousActive'];
      if (previousActive is List) {
        for (final raw in previousActive) {
          final snapshot = streamPackageMap(raw);
          final bindingId = snapshot['binding_id'] as String;
          final updated = await tx.query(
            'UPDATE stream_bindings SET retired_at=?, updated_at=? '
            'WHERE binding_id=? RETURNING binding_id',
            <Object?>[
              snapshot['retired_at'],
              snapshot['updated_at'],
              bindingId,
            ],
          );
          if (updated.isEmpty) {
            throw StateError('Missing binding evidence during rollback');
          }
          restoredBindingCount++;
        }
      }
      final retiredManifest = await tx.query(
        'UPDATE stream_bindings SET retired_at=?, updated_at=? '
        'WHERE binding_id=? AND retired_at IS NULL RETURNING binding_id',
        <Object?>[stamp, stamp, activeRow['binding_id']],
      );
      if (retiredManifest.isEmpty) {
        throw StateError('Package revision changed during rollback');
      }
      var resultingRevision = manifest['previousRevision'] as int? ?? 0;
      final previousManifest = manifest['previousManifest'];
      if (previousManifest is Map) {
        final previous = streamPackageMap(previousManifest);
        final previousId = previous['binding_id'] as String;
        final restoredManifest = await tx.query(
          'UPDATE stream_bindings SET retired_at=NULL, updated_at=? '
          'WHERE binding_id=? RETURNING binding_id',
          <Object?>[previous['updated_at'], previousId],
        );
        if (restoredManifest.isEmpty) {
          throw StateError('Missing previous package revision during rollback');
        }
        resultingRevision = previous['revision'] as int? ?? resultingRevision;
      }
      return StreamPackageRevertResult(
        outcome: StreamPackageRevertOutcome.reverted,
        revision: resultingRevision,
        previousRevision: activeRevision,
        restoredBindingCount: restoredBindingCount,
        retiredBindingCount: createdIds.length,
        message: '已撤回整包修订 $activeRevision',
      );
    });
  }

  Future<StreamPackageAssignmentState?> readStreamPackageAssignment(
    String packageId,
    String workId,
  ) async {
    final package = streamPackageKeyToken(packageId, 'package_id');
    final work = streamPackageKeyToken(workId, 'work_id');
    final packageResourceId = _streamPackageManifestResourceId(package, work);
    return _db.read<StreamPackageAssignmentState?>((view) async {
      final rows = await view.query(
        'SELECT * FROM stream_bindings WHERE resource_id=? AND '
        'evidence_kind=? AND chapter_key=? AND part_key=? AND '
        'retired_at IS NULL ORDER BY binding_revision DESC LIMIT 1',
        <Object?>[
          packageResourceId,
          _streamPackageManifestKind,
          _streamPackageManifestChapterKey,
          _streamPackageManifestPartKey,
        ],
      );
      if (rows.isEmpty) return null;
      final row = rows.single;
      final manifest = streamPackageMap(
        jsonDecode(row['evidence_json'] as String),
      );
      final createdIds =
          (manifest['createdBindingIds'] as List?)?.cast<String>() ??
          const <String>[];
      final activeBindings = <StreamBinding>[];
      if (createdIds.isNotEmpty) {
        final placeholders = List.filled(createdIds.length, '?').join(',');
        final bindingRows = await view.query(
          'SELECT * FROM stream_bindings WHERE binding_id IN ($placeholders) '
          'AND retired_at IS NULL ORDER BY binding_id',
          createdIds,
        );
        for (final bindingRow in bindingRows) {
          activeBindings.add(BindingQueries(_db).bindingFromRow(bindingRow));
        }
      }
      final rawItems = manifest['items'];
      final items = <StreamPackageStoredItem>[];
      if (rawItems is List) {
        for (final raw in rawItems) {
          items.add(StreamPackageStoredItem.fromJson(streamPackageMap(raw)));
        }
      }
      return StreamPackageAssignmentState(
        packageId: package,
        workId: work,
        revision: row['binding_revision'] as int,
        baseRevision: manifest['baseRevision'] as int? ?? 0,
        updatedAt: _db.time(row['updated_at']),
        activeBindings: activeBindings,
        items: items,
      );
    });
  }
}

String _streamPackageStableToken(List<Object?> values) =>
    base64Url.encode(utf8.encode(jsonEncode(values))).replaceAll('=', '');

String _streamPackageResourceId(SourceItemKey sourceKey) =>
    'src:${_streamPackageStableToken(<Object?>[sourceKey.endpointId, sourceKey.providerItemId])}';

String _streamPackageManifestResourceId(String packageId, String workId) =>
    'pkg:${_streamPackageStableToken(<Object?>[workId, packageId])}';

String _streamPackageManifestBindingId(
  String packageId,
  String workId,
  int revision,
) =>
    'pkgrev:${_streamPackageStableToken(<Object?>[packageId, workId, revision])}';

String _streamPackageBindingId({
  required String packageId,
  required String workId,
  required int revision,
  required SourceItemKey sourceKey,
  required StreamPackageAssignmentTarget target,
}) =>
    'pkgbind:${_streamPackageStableToken(<Object?>[packageId, workId, revision, sourceKey.endpointId, sourceKey.providerItemId, target.workId, target.chapterKey, target.partKey])}';

Map<String, Object?> _streamPackageRowJson(SqlRow row) => <String, Object?>{
  for (final entry in row.entries) entry.key: entry.value,
};
