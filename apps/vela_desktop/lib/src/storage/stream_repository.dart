part of 'sqlite_library_repository.dart';

// Stream storage stays in the existing v4 library database. Every write goes
// through the host repository queue and transaction wrapper so the shared
// writer lock and rollback semantics stay single-sourced.

final class StreamStorageRejected implements Exception {
  const StreamStorageRejected(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'StreamStorageRejected($code)';
}

enum StreamProgressTimelineKind {
  timeline('timeline'),
  sourceRevision('source_revision');

  const StreamProgressTimelineKind(this.dbValue);

  final String dbValue;

  static StreamProgressTimelineKind parse(Object? value) => switch (value) {
        'timeline' => timeline,
        'source_revision' => sourceRevision,
        _ => throw StateError('Unknown stream timeline kind'),
      };
}

final class StreamProgressPartition {
  StreamProgressPartition({
    required String workId,
    required String chapterKey,
    required this.timelineKind,
    required String timelineRef,
    required String partKey,
    required this.bindingRevision,
    this.timelineFingerprint,
    this.sourceEndpointId,
    this.sourceProviderItemId,
    this.assetRevision,
    required this.continuable,
  })  : workId = workId.trim(),
        chapterKey = chapterKey.trim(),
        timelineRef = timelineRef.trim(),
        partKey = partKey.trim() {
    if (this.workId.isEmpty ||
        this.chapterKey.isEmpty ||
        this.timelineRef.isEmpty ||
        this.partKey.isEmpty) {
      throw ArgumentError('Incomplete stream progress partition');
    }
    if (bindingRevision != null && bindingRevision!.trim().isEmpty) {
      throw ArgumentError('Empty stream binding revision');
    }
    if (assetRevision != null && assetRevision!.trim().isEmpty) {
      throw ArgumentError('Empty stream asset revision');
    }
    if (timelineKind == StreamProgressTimelineKind.timeline) {
      if (timelineFingerprint == null || timelineFingerprint!.trim().isEmpty) {
        throw ArgumentError('Missing stream timeline fingerprint');
      }
      if (!continuable) {
        throw ArgumentError('Trusted timeline partition must be continuable');
      }
    } else {
      if (sourceEndpointId == null ||
          sourceEndpointId!.trim().isEmpty ||
          sourceProviderItemId == null ||
          sourceProviderItemId!.trim().isEmpty) {
        throw ArgumentError('Missing stream source revision identity');
      }
      if (continuable !=
          (assetRevision != null && bindingRevision != null)) {
        throw ArgumentError('Inconsistent stream progress continuable flag');
      }
    }
  }

  factory StreamProgressPartition.fromIdentity(StreamIdentity identity) {
    final timeline = identity.timeline;
    final partKey = _streamPartKey(identity.part);
    if (timeline != null && timeline.trusted) {
      final ref = jsonEncode(<Object?>[
        _streamProgressTupleTag,
        _streamProgressTupleVersion,
        StreamProgressTimelineKind.timeline.dbValue,
        timeline.fingerprint,
        identity.bindingRevision,
      ]);
      return StreamProgressPartition(
        workId: identity.episode.resolvedSeriesId,
        chapterKey: identity.episode.episodeKey,
        timelineKind: StreamProgressTimelineKind.timeline,
        timelineRef: ref,
        partKey: partKey,
        bindingRevision: identity.bindingRevision,
        timelineFingerprint: timeline.fingerprint,
        continuable: true,
      );
    }
    final ref = jsonEncode(<Object?>[
      _streamProgressTupleTag,
      _streamProgressTupleVersion,
      StreamProgressTimelineKind.sourceRevision.dbValue,
      identity.sourceKey.endpointId,
      identity.sourceKey.providerItemId,
      identity.assetRevision,
      identity.bindingRevision,
      _streamTimelineEvidenceTuple(timeline),
    ]);
    return StreamProgressPartition(
      workId: identity.episode.resolvedSeriesId,
      chapterKey: identity.episode.episodeKey,
      timelineKind: StreamProgressTimelineKind.sourceRevision,
      timelineRef: ref,
      partKey: partKey,
      bindingRevision: identity.bindingRevision,
      timelineFingerprint: timeline?.fingerprint,
      sourceEndpointId: identity.sourceKey.endpointId,
      sourceProviderItemId: identity.sourceKey.providerItemId,
      assetRevision: identity.assetRevision,
      continuable:
          identity.assetRevision != null && identity.bindingRevision != null,
    );
  }

  factory StreamProgressPartition.decode({
    required String workId,
    required String chapterKey,
    required StreamProgressTimelineKind timelineKind,
    required String timelineRef,
    required String partKey,
  }) {
    final Object? decoded;
    try {
      decoded = jsonDecode(timelineRef);
    } on FormatException {
      throw StateError('Invalid stream progress partition tuple');
    }
    if (decoded is! List ||
        decoded.length < 5 ||
        decoded[0] != _streamProgressTupleTag ||
        decoded[1] != _streamProgressTupleVersion ||
        decoded[2] != timelineKind.dbValue) {
      throw StateError('Invalid stream progress partition tuple');
    }
    String requireText(Object? value) {
      if (value is! String || value.trim().isEmpty) {
        throw StateError('Invalid stream progress partition field');
      }
      return value;
    }

    String? optionalText(Object? value) =>
        value == null ? null : requireText(value);

    if (timelineKind == StreamProgressTimelineKind.timeline) {
      if (decoded.length != 5) {
        throw StateError('Invalid stream timeline partition tuple');
      }
      final fingerprint = requireText(decoded[3]);
      final revision = optionalText(decoded[4]);
      return StreamProgressPartition(
        workId: workId,
        chapterKey: chapterKey,
        timelineKind: timelineKind,
        timelineRef: timelineRef,
        partKey: partKey,
        bindingRevision: revision,
        timelineFingerprint: fingerprint,
        continuable: true,
      );
    }
    if (decoded.length != 8) {
      throw StateError('Invalid stream source revision partition tuple');
    }
    final endpoint = requireText(decoded[3]);
    final providerItem = requireText(decoded[4]);
    final asset = optionalText(decoded[5]);
    final revision = optionalText(decoded[6]);
    final timelineRaw = decoded[7];
    String? timelineFingerprint;
    if (timelineRaw != null) {
      if (timelineRaw is! List ||
          timelineRaw.length != 5 ||
          timelineRaw[0] != 'timeline' ||
          timelineRaw[3] != false ||
          timelineRaw[4] is! bool) {
        throw StateError('Invalid stream source revision timeline tuple');
      }
      requireText(timelineRaw[1]);
      requireText(timelineRaw[2]);
      timelineFingerprint = timelineRaw[1] as String;
    }
    return StreamProgressPartition(
      workId: workId,
      chapterKey: chapterKey,
      timelineKind: timelineKind,
      timelineRef: timelineRef,
      partKey: partKey,
      bindingRevision: revision,
      timelineFingerprint: timelineFingerprint,
      sourceEndpointId: endpoint,
      sourceProviderItemId: providerItem,
      assetRevision: asset,
      continuable: asset != null && revision != null,
    );
  }

  final String workId;
  final String chapterKey;
  final StreamProgressTimelineKind timelineKind;
  final String timelineRef;
  final String partKey;
  final String? bindingRevision;
  final String? timelineFingerprint;
  final String? sourceEndpointId;
  final String? sourceProviderItemId;
  final String? assetRevision;
  final bool continuable;
}

final class StreamProgress {
  StreamProgress({
    required this.partition,
    required this.positionMs,
    required this.durationMs,
    required this.watchedMs,
    required this.completed,
    required this.revision,
    required this.updatedAt,
  }) {
    if (positionMs < 0 || durationMs < 0 || watchedMs < 0) {
      throw ArgumentError('Negative stream progress value');
    }
    if (revision <= 0) {
      throw ArgumentError('Stream progress revision must be positive');
    }
  }

  final StreamProgressPartition partition;
  final int positionMs;
  final int durationMs;
  final int watchedMs;
  final bool completed;
  final int revision;
  final DateTime updatedAt;

  String get workId => partition.workId;
  String get chapterKey => partition.chapterKey;
  StreamProgressTimelineKind get timelineKind => partition.timelineKind;
  String get timelineRef => partition.timelineRef;
  String get partKey => partition.partKey;
  String? get bindingRevision => partition.bindingRevision;
  String? get timelineFingerprint => partition.timelineFingerprint;
  String? get sourceEndpointId => partition.sourceEndpointId;
  String? get sourceProviderItemId => partition.sourceProviderItemId;
  String? get assetRevision => partition.assetRevision;
  bool get continuable => partition.continuable;

  SourceItemKey? get sourceKey {
    final endpoint = partition.sourceEndpointId;
    final providerItem = partition.sourceProviderItemId;
    if (endpoint == null || providerItem == null) return null;
    return (endpointId: endpoint, providerItemId: providerItem);
  }
}

final class StreamBinding {
  StreamBinding({
    required String bindingId,
    required String resourceId,
    required String resourceRevision,
    required String workId,
    required String chapterKey,
    required String partKey,
    this.segmentStartMs,
    this.segmentEndMs,
    required this.bindingRevision,
    required String evidenceKind,
    String evidenceRef = '',
    Map<String, Object?> evidence = const <String, Object?>{},
    required this.createdAt,
    DateTime? updatedAt,
    this.retiredAt,
  })  : bindingId = _streamToken(bindingId, 'binding_id'),
        resourceId = _streamToken(resourceId, 'resource_id'),
        resourceRevision = _streamToken(resourceRevision, 'resource_revision'),
        workId = _streamToken(workId, 'work_id'),
        chapterKey = _streamToken(chapterKey, 'chapter_key'),
        partKey = _streamToken(partKey, 'part_key'),
        evidenceKind = _streamToken(evidenceKind, 'evidence_kind'),
        evidenceRef = _streamOptionalText(evidenceRef, field: 'evidence_ref'),
        evidence = _streamValidatedPayload(evidence),
        updatedAt = updatedAt ?? createdAt {
    if (bindingRevision < 0) {
      throw ArgumentError('Negative stream binding revision');
    }
    final start = segmentStartMs;
    final end = segmentEndMs;
    if ((start == null) != (end == null)) {
      throw ArgumentError('Segment endpoints must both be empty or both be set');
    }
    if (start != null && (start < 0 || end! < start)) {
      throw ArgumentError('Invalid stream binding segment');
    }
    if (this.updatedAt.isBefore(createdAt)) {
      throw ArgumentError('Binding updated before creation');
    }
    if (retiredAt != null && retiredAt!.isBefore(createdAt)) {
      throw ArgumentError('Binding retired before creation');
    }
  }

  final String bindingId;
  final String resourceId;
  final String resourceRevision;
  final String workId;
  final String chapterKey;
  final String partKey;
  final int? segmentStartMs;
  final int? segmentEndMs;
  final int bindingRevision;
  final String evidenceKind;
  final String evidenceRef;
  final Map<String, Object?> evidence;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? retiredAt;

  bool get active => retiredAt == null;
  bool get hasSegment => segmentStartMs != null;

  String get evidenceJson => _streamCanonicalJson(evidence);
}

enum StreamBindingAppendOutcome { inserted, duplicate, conflict }

final class StreamBindingAppendResult {
  const StreamBindingAppendResult(this.outcome, {this.binding});

  final StreamBindingAppendOutcome outcome;
  final StreamBinding? binding;
}

enum StreamRuleSnapshotSaveOutcome { added, duplicate, conflict }

enum StreamRuleSnapshotFault { afterComparisonBeforeInsert }

final class StreamRuleSnapshot {
  StreamRuleSnapshot({
    required String snapshotId,
    required String scopeKey,
    required String ruleVersion,
    required String digest,
    required Map<String, Object?> rules,
    String sourceLabel = '',
    DateTime? observedAt,
    required this.createdAt,
  })  : snapshotId = _streamToken(snapshotId, 'snapshot_id'),
        scopeKey = _streamToken(scopeKey, 'scope_key'),
        ruleVersion = _streamToken(ruleVersion, 'rule_version'),
        digest = _streamToken(digest, 'digest'),
        rules = _streamValidatedTemplate(rules),
        sourceLabel = _streamValidatedLabel(sourceLabel),
        observedAt = observedAt ?? createdAt;

  final String snapshotId;
  final String scopeKey;
  final String ruleVersion;
  final String digest;
  final Map<String, Object?> rules;
  final String sourceLabel;
  final DateTime observedAt;
  final DateTime createdAt;

  String get rulesJson => _streamCanonicalJson(rules);
}

final class StreamRuleSnapshotSaveResult {
  const StreamRuleSnapshotSaveResult(this.outcome, {this.snapshot});

  final StreamRuleSnapshotSaveOutcome outcome;
  final StreamRuleSnapshot? snapshot;
}

final class StreamFavorite {
  StreamFavorite({
    required String favoriteId,
    required String workId,
    String chapterKey = '',
    String label = '',
    Map<String, Object?> payload = const <String, Object?>{},
    required this.createdAt,
    DateTime? updatedAt,
  })  : favoriteId = _streamToken(favoriteId, 'favorite_id'),
        workId = _streamToken(workId, 'work_id'),
        chapterKey = _streamChapterKey(chapterKey),
        label = _streamValidatedLabel(label),
        payload = _streamValidatedPayload(payload),
        updatedAt = updatedAt ?? createdAt {
    if (this.updatedAt.isBefore(createdAt)) {
      throw ArgumentError('Favorite updated before creation');
    }
  }

  final String favoriteId;
  final String workId;
  final String chapterKey;
  final String label;
  final Map<String, Object?> payload;
  final DateTime createdAt;
  final DateTime updatedAt;

  String get payloadJson => _streamCanonicalJson(payload);
}

extension StreamLibraryRepository on SqliteLibraryRepository {
  Future<StreamProgress?> readStreamProgress(StreamIdentity identity) async {
    if (identity.isolated) return null;
    final partition = StreamProgressPartition.fromIdentity(identity);
    return _run<StreamProgress?, _View>(_View(_db), (view) async {
      final rows = await view._query(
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
    final stamp = _stamp(updatedAt)!;
    return _run<bool, _Transaction>(_Transaction(_db), (tx) async {
      final rows = await tx._query(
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
        await tx._query(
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
      final updated = await tx._query(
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
    final work = _streamToken(workId, 'work_id');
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
    return _run<StreamProgress?, _View>(_View(_db), (view) async {
      final rows = await view._query(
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
    final where = <String>[
      'work_id=?',
      'chapter_key=?',
      'binding_revision=?',
    ];
    final args = <Object?>[
      work,
      chapter,
      _streamProgressBindingRevisionColumn,
    ];
    if (part.isNotEmpty) {
      where.add('part_key=?');
      args.add(part);
    }
    return _run<StreamProgress?, _View>(_View(_db), (view) async {
      final rows = await view._query(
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
    return _run<List<StreamProgress>, _View>(_View(_db), (view) async {
      final rows = await view._query(
        'SELECT * FROM stream_progress WHERE ${where.join(' AND ')} '
        '$_streamProgressRecentOrderSql LIMIT ? OFFSET ?',
        <Object?>[
          _streamProgressBindingRevisionColumn,
          limit,
          offset,
        ],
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
    final work = _streamToken(workId, 'work_id');
    final chapterRaw = chapterKey?.trim() ?? '';
    final chapter =
        chapterRaw.isEmpty ? '' : _streamToken(chapterRaw, 'chapter_key');
    _validateStreamProgressReadWindow(limit: limit, offset: offset);
    final where = <String>['work_id=?', 'binding_revision=?'];
    final args = <Object?>[work, _streamProgressBindingRevisionColumn];
    if (chapter.isNotEmpty) {
      where.add('chapter_key=?');
      args.add(chapter);
    }
    if (continuableOnly) where.add(_streamProgressContinuableSql);
    return _run<List<StreamProgress>, _View>(_View(_db), (view) async {
      final rows = await view._query(
        'SELECT * FROM stream_progress WHERE ${where.join(' AND ')} '
        '$_streamProgressRecentOrderSql LIMIT ? OFFSET ?',
        <Object?>[...args, limit, offset],
      );
      return rows.map(_streamProgressFromRow).toList(growable: false);
    });
  }

  Future<StreamBindingAppendResult> appendStreamBinding(
    StreamBinding binding,
  ) async {
    final evidenceJson = binding.evidenceJson;
    final start = binding.segmentStartMs ?? 0;
    final end = binding.segmentEndMs ?? 0;
    return _run<StreamBindingAppendResult, _Transaction>(
      _Transaction(_db),
      (tx) async {
        final byId = await tx._query(
          'SELECT * FROM stream_bindings WHERE binding_id=?',
          <Object?>[binding.bindingId],
        );
        if (byId.isNotEmpty) {
          final stored = _streamBindingFromRow(byId.single);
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
        final natural = await tx._query(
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
          final stored = _streamBindingFromRow(natural.single);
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
        final activeConflict = await tx._query(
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
        final sameTargetActive = await tx._query(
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
        await tx._query(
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
            _stamp(binding.createdAt)!,
            _stamp(binding.updatedAt)!,
            _stamp(binding.retiredAt),
          ],
        );
        return StreamBindingAppendResult(
          StreamBindingAppendOutcome.inserted,
          binding: binding,
        );
      },
    );
  }

  Future<bool> revokeStreamBinding(
    String bindingId, {
    required DateTime at,
  }) async {
    final id = _streamToken(bindingId, 'binding_id');
    return _run<bool, _Transaction>(_Transaction(_db), (tx) async {
      final rows = await tx._query(
        'SELECT created_at, retired_at FROM stream_bindings WHERE binding_id=?',
        <Object?>[id],
      );
      if (rows.isEmpty) return false;
      final row = rows.single;
      if (row['retired_at'] != null) return false;
      final created = _time(row['created_at']);
      if (at.isBefore(created)) {
        throw ArgumentError('Binding revoked before creation');
      }
      final updated = await tx._query(
        'UPDATE stream_bindings SET retired_at=?, updated_at=? '
        'WHERE binding_id=? AND retired_at IS NULL RETURNING binding_id',
        <Object?>[_stamp(at)!, _stamp(at)!, id],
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
    final id = _streamToken(bindingId, 'binding_id');
    final kind = _streamToken(evidenceKind, 'evidence_kind');
    final ref = _streamOptionalText(evidenceRef, field: 'evidence_ref');
    final safeEvidence = _streamValidatedPayload(evidence);
    final evidenceJson = _streamCanonicalJson(safeEvidence);
    return _run<StreamBinding?, _Transaction>(_Transaction(_db), (tx) async {
      final rows = await tx._query(
        'SELECT retired_at, updated_at FROM stream_bindings WHERE binding_id=?',
        <Object?>[id],
      );
      if (rows.isEmpty) return null;
      final row = rows.single;
      if (row['retired_at'] != null) return null;
      final previous = _time(row['updated_at']);
      if (updatedAt.isBefore(previous)) {
        throw ArgumentError('Evidence revision must not move backwards');
      }
      await tx._query(
        'UPDATE stream_bindings SET evidence_kind=?, evidence_ref=?, '
        'evidence_json=?, updated_at=? WHERE binding_id=? AND retired_at IS NULL',
        <Object?>[
          kind,
          ref,
          evidenceJson,
          _stamp(updatedAt)!,
          id,
        ],
      );
      final updated = await tx._query(
        'SELECT * FROM stream_bindings WHERE binding_id=?',
        <Object?>[id],
      );
      return updated.isEmpty ? null : _streamBindingFromRow(updated.single);
    });
  }

  Future<StreamBinding?> readStreamBinding(String bindingId) async {
    final id = _streamToken(bindingId, 'binding_id');
    return _run<StreamBinding?, _View>(_View(_db), (view) async {
      final rows = await view._query(
        'SELECT * FROM stream_bindings WHERE binding_id=?',
        <Object?>[id],
      );
      return rows.isEmpty ? null : _streamBindingFromRow(rows.single);
    });
  }

  Future<List<StreamBinding>> readStreamBindingsForResource(
    String resourceId,
    String resourceRevision, {
    bool includeRetired = false,
  }) async {
    final resource = _streamToken(resourceId, 'resource_id');
    final revision = _streamToken(resourceRevision, 'resource_revision');
    final active = includeRetired ? '' : 'AND retired_at IS NULL ';
    return _run<List<StreamBinding>, _View>(_View(_db), (view) async {
      final rows = await view._query(
        'SELECT * FROM stream_bindings WHERE resource_id=? AND '
        'resource_revision=? ${active}ORDER BY binding_revision, work_id, '
        'chapter_key, part_key, binding_id',
        <Object?>[resource, revision],
      );
      return rows.map(_streamBindingFromRow).toList(growable: false);
    });
  }

  Future<List<StreamBinding>> readStreamBindingsForChapter(
    String workId,
    String chapterKey, {
    String? partKey,
    bool includeRetired = false,
  }) async {
    final work = _streamToken(workId, 'work_id');
    final chapter = _streamToken(chapterKey, 'chapter_key');
    final where = <String>['work_id=?', 'chapter_key=?'];
    final args = <Object?>[work, chapter];
    if (partKey != null && partKey.trim().isNotEmpty) {
      where.add('part_key=?');
      args.add(_streamToken(partKey, 'part_key'));
    }
    if (!includeRetired) where.add('retired_at IS NULL');
    return _run<List<StreamBinding>, _View>(_View(_db), (view) async {
      final rows = await view._query(
        'SELECT * FROM stream_bindings WHERE ${where.join(' AND ')} '
        'ORDER BY part_key, binding_revision, resource_id, resource_revision, '
        'binding_id',
        args,
      );
      return rows.map(_streamBindingFromRow).toList(growable: false);
    });
  }

  Future<StreamRuleSnapshotSaveResult> saveStreamRuleSnapshot(
    StreamRuleSnapshot snapshot,
  ) async {
    return _run<StreamRuleSnapshotSaveResult, _Transaction>(
      _Transaction(_db),
      (tx) => _streamSaveRuleSnapshotTx(tx, snapshot),
    );
  }

  Future<StreamRuleSnapshotSaveResult> compareAndSaveStreamRuleSnapshot(
    StreamRuleSnapshot snapshot, {
    required String? expectedSnapshotId,
    StreamRuleSnapshotFault? fault,
  }) async {
    final expected = expectedSnapshotId == null
        ? null
        : _streamToken(expectedSnapshotId, 'expected_snapshot_id');
    return _run<StreamRuleSnapshotSaveResult, _Transaction>(
      _Transaction(_db),
      (tx) => _streamSaveRuleSnapshotTx(
        tx,
        snapshot,
        compareAndSwap: true,
        expectedSnapshotId: expected,
        fault: fault,
      ),
    );
  }

  Future<StreamRuleSnapshot?> readStreamRuleSnapshot(
    String scopeKey,
    String snapshotId,
  ) async {
    final scope = _streamToken(scopeKey, 'scope_key');
    final id = _streamToken(snapshotId, 'snapshot_id');
    return _run<StreamRuleSnapshot?, _View>(_View(_db), (view) async {
      final rows = await view._query(
        'SELECT * FROM stream_rule_snapshots WHERE scope_key=? AND '
        'snapshot_id=?',
        <Object?>[scope, id],
      );
      return rows.isEmpty ? null : _streamRuleSnapshotFromRow(rows.single);
    });
  }

  Future<StreamRuleSnapshot?> latestStreamRuleSnapshot(String scopeKey) async {
    final scope = _streamToken(scopeKey, 'scope_key');
    return _run<StreamRuleSnapshot?, _View>(_View(_db), (view) async {
      final rows = await view._query(
        'SELECT * FROM stream_rule_snapshots WHERE scope_key=? '
        'ORDER BY created_at DESC, rowid DESC LIMIT 1',
        <Object?>[scope],
      );
      return rows.isEmpty ? null : _streamRuleSnapshotFromRow(rows.single);
    });
  }

  Future<List<StreamRuleSnapshot>> listStreamRuleSnapshots(
    String scopeKey, {
    int limit = 100,
  }) async {
    final scope = _streamToken(scopeKey, 'scope_key');
    if (limit <= 0) throw ArgumentError('Invalid snapshot limit');
    return _run<List<StreamRuleSnapshot>, _View>(_View(_db), (view) async {
      final rows = await view._query(
        'SELECT * FROM stream_rule_snapshots WHERE scope_key=? '
        'ORDER BY created_at DESC, rowid DESC LIMIT ?',
        <Object?>[scope, limit],
      );
      return rows.map(_streamRuleSnapshotFromRow).toList(growable: false);
    });
  }

  Future<int> rollbackStreamRuleSnapshots(
    String scopeKey, {
    required String toSnapshotId,
  }) async {
    final scope = _streamToken(scopeKey, 'scope_key');
    final target = _streamToken(toSnapshotId, 'snapshot_id');
    return _run<int, _Transaction>(_Transaction(_db), (tx) async {
      final rows = await tx._query(
        'SELECT rowid AS rid FROM stream_rule_snapshots WHERE scope_key=? AND '
        'snapshot_id=?',
        <Object?>[scope, target],
      );
      if (rows.isEmpty) {
        throw StateError('Unknown rule snapshot');
      }
      final rid = rows.single['rid'] as int;
      final deleted = await tx._query(
        'DELETE FROM stream_rule_snapshots WHERE scope_key=? AND rowid > ? '
        'RETURNING snapshot_id',
        <Object?>[scope, rid],
      );
      return deleted.length;
    });
  }

  Future<StreamFavorite> addStreamFavorite({
    required String workId,
    String chapterKey = '',
    String? favoriteId,
    String label = '',
    Map<String, Object?> payload = const <String, Object?>{},
    DateTime? now,
  }) async {
    final work = _streamToken(workId, 'work_id');
    final chapter = _streamChapterKey(chapterKey);
    final safeLabel = _streamValidatedLabel(label);
    final safePayload = _streamValidatedPayload(payload);
    final payloadJson = _streamCanonicalJson(safePayload);
    final stamp = (now ?? DateTime.now()).toUtc();
    final requestedRaw = favoriteId?.trim();
    if (requestedRaw != null && requestedRaw.isEmpty) {
      throw ArgumentError('Invalid favorite ID');
    }
    final requestedId = requestedRaw == null
        ? null
        : _streamToken(requestedRaw, 'favorite_id');
    return _run<StreamFavorite, _Transaction>(_Transaction(_db), (tx) async {
      final existingRows = await tx._query(
        'SELECT * FROM stream_favorites WHERE work_id=? AND chapter_key=?',
        <Object?>[work, chapter],
      );
      if (existingRows.isNotEmpty) {
        final existing = _streamFavoriteFromRow(existingRows.single);
        if (requestedId != null && requestedId != existing.favoriteId) {
          throw const StreamStorageRejected(
            'favorite_conflict',
            '追番标识冲突',
          );
        }
        final updatedAt =
            stamp.isBefore(existing.updatedAt) ? existing.updatedAt : stamp;
        await tx._query(
          'UPDATE stream_favorites SET label=?, payload_json=?, updated_at=? '
          'WHERE favorite_id=?',
          <Object?>[
            safeLabel,
            payloadJson,
            _stamp(updatedAt)!,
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
      final id = requestedId ??
          'fav_${_streamStableHex(jsonEncode(<String>[work, chapter]))}';
      final taken = await tx._query(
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
      await tx._query(
        'INSERT INTO stream_favorites(favorite_id, work_id, chapter_key, label, '
        'payload_json, created_at, updated_at) VALUES (?,?,?,?,?,?,?)',
        <Object?>[
          favorite.favoriteId,
          favorite.workId,
          favorite.chapterKey,
          favorite.label,
          payloadJson,
          _stamp(stamp)!,
          _stamp(stamp)!,
        ],
      );
      return favorite;
    });
  }

  Future<bool> removeStreamFavorite(
    String workId, {
    String chapterKey = '',
  }) async {
    final work = _streamToken(workId, 'work_id');
    final chapter = _streamChapterKey(chapterKey);
    return _run<bool, _Transaction>(_Transaction(_db), (tx) async {
      final rows = await tx._query(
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
    final work = _streamToken(workId, 'work_id');
    final chapter = _streamChapterKey(chapterKey);
    return _run<StreamFavorite?, _View>(_View(_db), (view) async {
      final rows = await view._query(
        'SELECT * FROM stream_favorites WHERE work_id=? AND chapter_key=?',
        <Object?>[work, chapter],
      );
      return rows.isEmpty ? null : _streamFavoriteFromRow(rows.single);
    });
  }

  Future<List<StreamFavorite>> listStreamFavorites({int limit = 100}) async {
    if (limit <= 0) throw ArgumentError('Invalid favorite limit');
    return _run<List<StreamFavorite>, _View>(_View(_db), (view) async {
      final rows = await view._query(
        'SELECT * FROM stream_favorites ORDER BY updated_at DESC, '
        'favorite_id ASC LIMIT ?',
        <Object?>[limit],
      );
      return rows.map(_streamFavoriteFromRow).toList(growable: false);
    });
  }
}

const String _streamProgressTupleTag = 'stream-progress';
const int _streamProgressTupleVersion = 1;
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

String _streamPartKey(String? part) =>
    part == null ? 'part:null' : 'part:${jsonEncode(part)}';

List<Object?>? _streamTimelineEvidenceTuple(StreamTimelineEvidence? timeline) =>
    timeline == null
        ? null
        : <Object?>[
            'timeline',
            timeline.fingerprint,
            timeline.trackId,
            timeline.trusted,
            timeline.trackVerified,
          ];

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
    updatedAt: _time(row['updated_at']),
  );
}

StreamBinding _streamBindingFromRow(SqlRow row) {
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
    evidence: _streamJsonMap(jsonDecode(row['evidence_json'] as String)),
    createdAt: _time(row['created_at']),
    updatedAt: _time(row['updated_at']),
    retiredAt: row['retired_at'] == null ? null : _time(row['retired_at']),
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

StreamRuleSnapshot _streamRuleSnapshotFromRow(SqlRow row) =>
    StreamRuleSnapshot(
      snapshotId: row['snapshot_id'] as String,
      scopeKey: row['scope_key'] as String,
      ruleVersion: row['rule_version'] as String,
      digest: row['digest'] as String,
      rules: _streamJsonMap(jsonDecode(row['rules_json'] as String)),
      sourceLabel: row['source_label'] as String,
      observedAt: _time(row['observed_at']),
      createdAt: _time(row['created_at']),
    );

bool _streamRuleSnapshotEquals(
  StreamRuleSnapshot stored,
  StreamRuleSnapshot input,
  String inputRulesJson,
) =>
    stored.snapshotId == input.snapshotId &&
    stored.scopeKey == input.scopeKey &&
    stored.ruleVersion == input.ruleVersion &&
    stored.digest == input.digest &&
    stored.rulesJson == inputRulesJson &&
    stored.sourceLabel == input.sourceLabel &&
    stored.observedAt.isAtSameMomentAs(input.observedAt) &&
    stored.createdAt.isAtSameMomentAs(input.createdAt);

Future<StreamRuleSnapshotSaveResult> _streamSaveRuleSnapshotTx(
  _Transaction tx,
  StreamRuleSnapshot snapshot, {
  bool compareAndSwap = false,
  String? expectedSnapshotId,
  StreamRuleSnapshotFault? fault,
}) async {
  final rulesJson = snapshot.rulesJson;
  if (compareAndSwap) {
    final latest = await tx._query(
      'SELECT snapshot_id, created_at FROM stream_rule_snapshots WHERE '
      'scope_key=? ORDER BY created_at DESC, rowid DESC LIMIT 1',
      <Object?>[snapshot.scopeKey],
    );
    final latestId = latest.isEmpty
        ? null
        : latest.single['snapshot_id'] as String;
    if (latestId != expectedSnapshotId) {
      return const StreamRuleSnapshotSaveResult(
        StreamRuleSnapshotSaveOutcome.conflict,
      );
    }
    if (latest.isNotEmpty) {
      final latestCreatedAt = _time(latest.single['created_at']);
      if (snapshot.createdAt.isBefore(latestCreatedAt)) {
        return const StreamRuleSnapshotSaveResult(
          StreamRuleSnapshotSaveOutcome.conflict,
        );
      }
    }
  }
  final byId = await tx._query(
    'SELECT * FROM stream_rule_snapshots WHERE snapshot_id=?',
    <Object?>[snapshot.snapshotId],
  );
  if (byId.isNotEmpty) {
    final stored = _streamRuleSnapshotFromRow(byId.single);
    if (compareAndSwap && snapshot.snapshotId != expectedSnapshotId) {
      return const StreamRuleSnapshotSaveResult(
        StreamRuleSnapshotSaveOutcome.conflict,
      );
    }
    final same = _streamRuleSnapshotEquals(stored, snapshot, rulesJson);
    return same
        ? StreamRuleSnapshotSaveResult(
            StreamRuleSnapshotSaveOutcome.duplicate,
            snapshot: stored,
          )
        : const StreamRuleSnapshotSaveResult(
            StreamRuleSnapshotSaveOutcome.conflict,
          );
  }
  final byVersion = await tx._query(
    'SELECT * FROM stream_rule_snapshots WHERE scope_key=? AND '
    'rule_version=? ORDER BY created_at, rowid LIMIT 1',
    <Object?>[snapshot.scopeKey, snapshot.ruleVersion],
  );
  if (byVersion.isNotEmpty) {
    final stored = _streamRuleSnapshotFromRow(byVersion.single);
    final same = stored.digest == snapshot.digest &&
        stored.rulesJson == rulesJson;
    if (compareAndSwap && stored.snapshotId != expectedSnapshotId) {
      return const StreamRuleSnapshotSaveResult(
        StreamRuleSnapshotSaveOutcome.conflict,
      );
    }
    return same
        ? StreamRuleSnapshotSaveResult(
            StreamRuleSnapshotSaveOutcome.duplicate,
            snapshot: stored,
          )
        : const StreamRuleSnapshotSaveResult(
            StreamRuleSnapshotSaveOutcome.conflict,
          );
  }
  if (compareAndSwap &&
      fault == StreamRuleSnapshotFault.afterComparisonBeforeInsert) {
    throw StateError('Injected stream rule snapshot failure');
  }
  await tx._query(
    'INSERT INTO stream_rule_snapshots(snapshot_id, scope_key, '
    'rule_version, digest, rules_json, source_label, observed_at, '
    'created_at) VALUES (?,?,?,?,?,?,?,?)',
    <Object?>[
      snapshot.snapshotId,
      snapshot.scopeKey,
      snapshot.ruleVersion,
      snapshot.digest,
      rulesJson,
      snapshot.sourceLabel,
      _stamp(snapshot.observedAt)!,
      _stamp(snapshot.createdAt)!,
    ],
  );
  return StreamRuleSnapshotSaveResult(
    StreamRuleSnapshotSaveOutcome.added,
    snapshot: snapshot,
  );
}

StreamFavorite _streamFavoriteFromRow(SqlRow row) => StreamFavorite(
      favoriteId: row['favorite_id'] as String,
      workId: row['work_id'] as String,
      chapterKey: row['chapter_key'] as String,
      label: row['label'] as String,
      payload: _streamJsonMap(jsonDecode(row['payload_json'] as String)),
      createdAt: _time(row['created_at']),
      updatedAt: _time(row['updated_at']),
    );

String _streamToken(String value, String field) {
  final trimmed = value.trim();
  if (trimmed.isEmpty ||
      trimmed.length > 256 ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) {
    throw ArgumentError('Invalid $field');
  }
  return trimmed;
}

String _streamChapterKey(String value) {
  final trimmed = value.trim();
  if (trimmed.length > 256 || RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) {
    throw ArgumentError('Invalid chapter_key');
  }
  return trimmed;
}

String _streamOptionalText(String value, {required String field}) {
  final trimmed = value.trim();
  if (trimmed.length > 4096 || RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) {
    throw ArgumentError('Invalid $field');
  }
  if (trimmed.isNotEmpty) {
    _streamRejectUnsafeString(trimmed, template: false);
  }
  return trimmed;
}

String _streamValidatedLabel(String value) {
  final cleaned = value.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
  if (cleaned.length > 512) {
    throw const StreamStorageRejected('invalid_field', '文本字段过长');
  }
  if (cleaned.isNotEmpty) {
    _streamRejectUnsafeString(cleaned, template: false);
  }
  return cleaned;
}

Map<String, Object?> _streamJsonMap(Object? decoded) {
  if (decoded is! Map) {
    throw StateError('Invalid stored JSON object');
  }
  final result = <String, Object?>{};
  for (final entry in decoded.entries) {
    final key = entry.key;
    if (key is! String) throw StateError('Invalid stored JSON key');
    result[key] = entry.value;
  }
  return result;
}

Map<String, Object?> _streamValidatedTemplate(Map<String, Object?> rules) =>
    _streamNormalizeJsonMap(rules, template: true);

Map<String, Object?> _streamValidatedPayload(
  Map<String, Object?> value,
) =>
    _streamNormalizeJsonMap(value, template: false);

Map<String, Object?> _streamNormalizeJsonMap(
  Map<String, Object?> raw, {
  required bool template,
}) {
  var nodes = 0;
  Object? clone(Object? value, int depth, {bool antiCrawlerConfig = false}) {
    if (depth > 32) {
      throw const StreamStorageRejected('payload_too_deep', '存储内容嵌套过深');
    }
    nodes += 1;
    if (nodes > 10000) {
      throw const StreamStorageRejected('payload_too_large', '存储内容节点过多');
    }
    if (value == null || value is bool) return value;
    if (value is num) {
      if (!value.isFinite) {
        throw const StreamStorageRejected('invalid_payload', '存储内容包含非法数值');
      }
      return value;
    }
    if (value is String) {
      if (value.length > 65536) {
        throw const StreamStorageRejected('invalid_payload', '存储内容字段过长');
      }
      _streamRejectUnsafeString(value, template: template);
      return value;
    }
    if (value is List) {
      return List<Object?>.unmodifiable(<Object?>[
        for (final item in value) clone(item, depth + 1),
      ]);
    }
    if (value is Map) {
      final result = <String, Object?>{};
      for (final entry in value.entries) {
        final key = entry.key;
        if (key is! String) {
          throw const StreamStorageRejected(
            'invalid_payload',
            '存储内容字段名必须为字符串',
          );
        }
        if (key.length > 128) {
          throw const StreamStorageRejected('invalid_payload', '存储内容字段名过长');
        }
        final joinedKey = _streamKeyTokens(key).join();
        final allowSafeHeaders = template &&
            _streamHeaderKeys.contains(joinedKey) &&
            _streamIsSafeDeclarativeHeaderMap(entry.value);
        final allowAntiCrawler = antiCrawlerConfig &&
            _streamAntiCrawlerDeclarativeKeys.contains(joinedKey);
        _streamRejectUnsafeKey(
          key,
          template: template,
          allowSafeHeaders: allowSafeHeaders,
          allowAntiCrawlerDeclarative: allowAntiCrawler,
        );
        result[key] = clone(
          entry.value,
          depth + 1,
          antiCrawlerConfig: joinedKey == 'anticrawlerconfig',
        );
      }
      return Map<String, Object?>.unmodifiable(result);
    }
    throw const StreamStorageRejected('invalid_payload', '存储内容包含不支持的数据类型');
  }

  final cloned = clone(raw, 1) as Map<String, Object?>;
  if (utf8.encode(_streamCanonicalJson(cloned)).length > 256 * 1024) {
    throw const StreamStorageRejected('payload_too_large', '存储内容过大');
  }
  return cloned;
}

String _streamCanonicalJson(Object? value) {
  Object? normalize(Object? current) {
    if (current is Map) {
      final keys = current.keys.map((key) => key.toString()).toList()..sort();
      return <String, Object?>{
        for (final key in keys) key: normalize(current[key]),
      };
    }
    if (current is List) {
      return current.map(normalize).toList(growable: false);
    }
    return current;
  }

  return jsonEncode(normalize(value));
}

const Set<String> _streamHeaderKeys = <String>{
  'headers',
  'header',
  'requestheaders',
  'requestheader',
  'httpheaders',
  'httpheader',
  'xheaders',
};

const Set<String> _streamSensitiveTokens = <String>{
  'authorization',
  'cookie',
  'cookies',
  'password',
  'passwd',
  'secret',
  'secrets',
  'token',
  'tokens',
  'apikey',
  'apikeys',
  'credential',
  'credentials',
  'auth',
  'bearer',
  'session',
  'sessionid',
  'signature',
  'jwt',
  'passcode',
  'csrftoken',
};

const Set<String> _streamSensitivePairs = <String>{
  'apikey',
  'accesstoken',
  'refreshtoken',
  'idtoken',
  'clientsecret',
  'privatekey',
  'secretkey',
  'sessionid',
  'authtoken',
};

const Set<String> _streamDangerousKeyTokens = <String>{
  'script',
  'scripts',
  'javascript',
  'eval',
  'exec',
  'execute',
  'command',
  'commands',
  'cmd',
  'shell',
  'powershell',
  'bash',
  'plugin',
  'plugins',
  'webview',
  'function',
  'functions',
  'sourcecode',
  'inject',
  'injection',
  'hook',
  'hooks',
};

List<String> _streamKeyTokens(String key) {
  final spaced = key.replaceAllMapped(
    RegExp(r'([a-z0-9])([A-Z])'),
    (match) => '${match[1]}_${match[2]}',
  );
  return spaced
      .toLowerCase()
      .split(RegExp(r'[^a-z0-9]+'))
      .where((token) => token.isNotEmpty)
      .toList(growable: false);
}

const Set<String> _streamAntiCrawlerDeclarativeKeys = <String>{
  'enabled',
  'captchatype',
  'captchaimage',
  'captchainput',
  'captchabutton',
  'captchadetecttype',
  'captchadetectvalue',
  'captchascript',
};

const Set<String> _streamSafeDeclarativeHeaderNames = <String>{
  'accept',
  'accept-language',
  'content-type',
};

bool _streamIsSafeDeclarativeHeaderMap(Object? value) {
  if (value is! Map) return false;
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) return false;
    if (!_streamSafeDeclarativeHeaderNames.contains(key.trim().toLowerCase())) {
      return false;
    }
    if (entry.value is! String) return false;
  }
  return true;
}

void _streamRejectUnsafeKey(
  String key, {
  required bool template,
  bool allowSafeHeaders = false,
  bool allowAntiCrawlerDeclarative = false,
}) {
  final tokens = _streamKeyTokens(key);
  final joined = tokens.join();
  if (_streamHeaderKeys.contains(joined) && !allowSafeHeaders) {
    throw const StreamStorageRejected('header_not_allowed', '不保存请求头');
  }
  if (_streamIsSensitiveKey(tokens)) {
    throw StreamStorageRejected(
      'secret_field',
      template ? '规则包含敏感参数，已拒绝保存' : '存储内容包含敏感字段，已拒绝保存',
    );
  }
  if (!allowAntiCrawlerDeclarative &&
      _streamIsDangerousKey(tokens, joined)) {
    throw const StreamStorageRejected('dangerous_field', '存储内容包含危险字段，已拒绝保存');
  }
}

bool _streamIsSensitiveKey(List<String> tokens) {
  if (tokens.isEmpty) return false;
  for (final token in tokens) {
    if (_streamSensitiveTokens.contains(token)) return true;
  }
  for (var i = 0; i + 1 < tokens.length; i++) {
    if (_streamSensitivePairs.contains('${tokens[i]}${tokens[i + 1]}')) {
      return true;
    }
  }
  return false;
}

bool _streamIsDangerousKey(List<String> tokens, String joined) {
  if (joined == 'usewebview') return false;
  if (joined == 'code' || joined == 'expression') return true;
  return tokens.any(_streamDangerousKeyTokens.contains);
}

final RegExp _streamSensitiveQuery = RegExp(
  r'[?&](?:token|access_token|refresh_token|id_token|api_?key|apikey|'
  r'password|passwd|secret|client_secret|signature|sig|auth|authorization|'
  r'cookie|session|sessionid|expires|expire|exp|x-amz-signature|'
  r'x-amz-credential|x-amz-security-token|x-oss-signature|'
  r'x-oss-credential|x-oss-security-token|ossaccesskeyid|awsaccesskeyid|'
  r'key-pair-id|policy)(?:=[^&#\s]*)?(?=[&#]|$)',
  caseSensitive: false,
);
final RegExp _streamTokenLikeQueryValue = RegExp(
  r'[?&][A-Za-z0-9_.-]+=(?:[A-Za-z0-9_-]{24,}|[A-Fa-f0-9]{16,})(?=[&#]|$)',
);
final RegExp _streamUserInfoUrl = RegExp(r'://[^/\s@]+@');
final RegExp _streamJwt = RegExp(
  r'\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}\b',
);
final RegExp _streamPrivateKey = RegExp(r'-----BEGIN [A-Z ]*PRIVATE KEY-----');
final RegExp _streamBearer = RegExp(
  r'^\s*(?:bearer|basic)\s+\S{4,}',
  caseSensitive: false,
);
final RegExp _streamCookieLike = RegExp(
  r'(?:^|;\s*)(?:cookie|session(?:id)?|token|auth|authorization|password|'
  r'passwd|secret|sid|csrftoken)\s*=',
  caseSensitive: false,
);
final RegExp _streamDangerousValue = RegExp(
  r'(?:javascript\s*:|vbscript\s*:|data\s*:\s*text/html|file\s*:|'
  r'<script\b|document\.cookie|\beval\s*\()',
  caseSensitive: false,
);

void _streamRejectUnsafeString(
  String value, {
  required bool template,
}) {
  if (_streamPrivateKey.hasMatch(value) ||
      _streamJwt.hasMatch(value) ||
      _streamUserInfoUrl.hasMatch(value) ||
      _streamBearer.hasMatch(value) ||
      _streamCookieLike.hasMatch(value)) {
    throw const StreamStorageRejected('secret_field', '存储内容包含凭据，已拒绝保存');
  }
  if (_streamSensitiveQuery.hasMatch(value) ||
      _streamTokenLikeQueryValue.hasMatch(value)) {
    throw StreamStorageRejected(
      'sensitive_url',
      template ? '规则包含敏感参数，已拒绝保存' : '不保存临时地址或敏感参数',
    );
  }
  if (_streamDangerousValue.hasMatch(value)) {
    throw const StreamStorageRejected('dangerous_value', '存储内容包含危险内容，已拒绝保存');
  }
}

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

enum StreamPackageAssignmentAction { assign, keep, exclude, unknown, locked }

final class StreamPackageAssignmentTarget {
  StreamPackageAssignmentTarget({
    required String workId,
    required String chapterKey,
    String partKey = 'main',
  })  : workId = _streamPackageKeyToken(workId, 'work_id'),
        chapterKey = _streamPackageKeyToken(chapterKey, 'chapter_key'),
        partKey = _streamPackageKeyToken(partKey, 'part_key');

  factory StreamPackageAssignmentTarget.fromJson(Map<String, Object?> json) =>
      StreamPackageAssignmentTarget(
        workId: json['workId'] as String,
        chapterKey: json['chapterKey'] as String,
        partKey: json['partKey'] as String? ?? 'main',
      );

  final String workId;
  final String chapterKey;
  final String partKey;

  Map<String, Object?> toJson() => <String, Object?>{
        'workId': workId,
        'chapterKey': chapterKey,
        'partKey': partKey,
      };

  @override
  bool operator ==(Object other) =>
      other is StreamPackageAssignmentTarget &&
      workId == other.workId &&
      chapterKey == other.chapterKey &&
      partKey == other.partKey;

  @override
  int get hashCode => Object.hash(workId, chapterKey, partKey);
}

final class StreamPackageAssignmentItem {
  StreamPackageAssignmentItem({
    required SourceItemKey sourceKey,
    required this.action,
    this.target,
    String reasonCode = '',
    this.locked = false,
  })  : sourceKey = _streamPackageSourceKey(sourceKey),
        reasonCode = _streamPackageReasonCode(reasonCode) {
    if (action == StreamPackageAssignmentAction.assign && target == null) {
      throw ArgumentError('Package assignment target required');
    }
  }

  final SourceItemKey sourceKey;
  final StreamPackageAssignmentAction action;
  final StreamPackageAssignmentTarget? target;
  final String reasonCode;
  final bool locked;
}

final class StreamPackageCommitRequest {
  StreamPackageCommitRequest({
    required String packageId,
    required String workId,
    required this.expectedRevision,
    required List<StreamPackageAssignmentItem> items,
    DateTime? at,
    this.fault,
  })  : packageId = _streamPackageKeyToken(packageId, 'package_id'),
        workId = _streamPackageKeyToken(workId, 'work_id'),
        items = List<StreamPackageAssignmentItem>.unmodifiable(items),
        at = at ?? DateTime.now().toUtc() {
    if (expectedRevision < 0) {
      throw ArgumentError('Negative package revision');
    }
    if (this.items.length > 10000) {
      throw ArgumentError('Too many package assignment items');
    }
    final seen = <SourceItemKey>{};
    for (final item in this.items) {
      if (!seen.add(item.sourceKey)) {
        throw ArgumentError('Duplicate package assignment source key');
      }
    }
  }

  final String packageId;
  final String workId;
  final int expectedRevision;
  final List<StreamPackageAssignmentItem> items;
  final DateTime at;
  final StreamPackageAssignmentFault? fault;
}

enum StreamPackageAssignmentFault {
  afterBindingsBeforeManifest,
  afterManifestBeforeCommit,
}

enum StreamPackageCommitOutcome { committed, staleRevision, invalid }

final class StreamPackageStoredItem {
  const StreamPackageStoredItem({
    required this.sourceKey,
    required this.action,
    this.target,
    this.reasonCode = '',
    this.locked = false,
    this.bindingIds = const <String>[],
  });

  factory StreamPackageStoredItem.fromJson(Map<String, Object?> json) {
    final rawSource = json['sourceKey'];
    if (rawSource is! List || rawSource.length != 2) {
      throw StateError('Invalid stored package source key');
    }
    final actionName = json['action'] as String?;
    StreamPackageAssignmentAction? action;
    for (final candidate in StreamPackageAssignmentAction.values) {
      if (candidate.name == actionName) action = candidate;
    }
    if (action == null) {
      throw StateError('Invalid stored package assignment action');
    }
    final rawTarget = json['target'];
    final rawBindingIds = json['bindingIds'];
    return StreamPackageStoredItem(
      sourceKey: _streamPackageSourceKey((
        endpointId: rawSource[0] as String,
        providerItemId: rawSource[1] as String,
      )),
      action: action,
      target: rawTarget is Map
          ? StreamPackageAssignmentTarget.fromJson(_streamPackageMap(rawTarget))
          : null,
      reasonCode: json['reasonCode'] as String? ?? '',
      locked: json['locked'] == true,
      bindingIds: rawBindingIds is List
          ? List<String>.unmodifiable(rawBindingIds.cast<String>())
          : const <String>[],
    );
  }

  final SourceItemKey sourceKey;
  final StreamPackageAssignmentAction action;
  final StreamPackageAssignmentTarget? target;
  final String reasonCode;
  final bool locked;
  final List<String> bindingIds;

  Map<String, Object?> toJson() => <String, Object?>{
        'sourceKey': <String>[
          sourceKey.endpointId,
          sourceKey.providerItemId,
        ],
        'action': action.name,
        if (target != null) 'target': target!.toJson(),
        if (reasonCode.isNotEmpty) 'reasonCode': reasonCode,
        'locked': locked,
        'bindingIds': bindingIds,
      };
}

final class StreamPackageCommitResult {
  const StreamPackageCommitResult({
    required this.outcome,
    required this.revision,
    this.previousRevision = 0,
    this.assignedCount = 0,
    this.keptCount = 0,
    this.excludedCount = 0,
    this.unknownCount = 0,
    this.lockedCount = 0,
    this.preservedBindingCount = 0,
    this.items = const <StreamPackageStoredItem>[],
    this.message,
  });

  final StreamPackageCommitOutcome outcome;
  final int revision;
  final int previousRevision;
  final int assignedCount;
  final int keptCount;
  final int excludedCount;
  final int unknownCount;
  final int lockedCount;
  final int preservedBindingCount;
  final List<StreamPackageStoredItem> items;
  final String? message;

  bool get succeeded => outcome == StreamPackageCommitOutcome.committed;
}

final class StreamPackageRevertRequest {
  StreamPackageRevertRequest({
    required String packageId,
    required String workId,
    required this.revision,
    required this.baseRevision,
    DateTime? at,
  })  : packageId = _streamPackageKeyToken(packageId, 'package_id'),
        workId = _streamPackageKeyToken(workId, 'work_id'),
        at = at ?? DateTime.now().toUtc() {
    if (revision <= 0 || baseRevision < 0) {
      throw ArgumentError('Invalid package revision rollback request');
    }
  }

  final String packageId;
  final String workId;
  final int revision;
  final int baseRevision;
  final DateTime at;
}

enum StreamPackageRevertOutcome {
  reverted,
  alreadyReverted,
  staleRevision,
  missing,
}

final class StreamPackageRevertResult {
  const StreamPackageRevertResult({
    required this.outcome,
    required this.revision,
    this.previousRevision,
    this.restoredBindingCount = 0,
    this.retiredBindingCount = 0,
    this.message,
  });

  final StreamPackageRevertOutcome outcome;
  final int revision;
  final int? previousRevision;
  final int restoredBindingCount;
  final int retiredBindingCount;
  final String? message;

  bool get succeeded => outcome == StreamPackageRevertOutcome.reverted;
}

final class StreamPackageAssignmentState {
  StreamPackageAssignmentState({
    required this.packageId,
    required this.workId,
    required this.revision,
    required this.baseRevision,
    required this.updatedAt,
    required List<StreamBinding> activeBindings,
    required List<StreamPackageStoredItem> items,
  })  : activeBindings = List<StreamBinding>.unmodifiable(activeBindings),
        items = List<StreamPackageStoredItem>.unmodifiable(items);

  final String packageId;
  final String workId;
  final int revision;
  final int baseRevision;
  final DateTime updatedAt;
  final List<StreamBinding> activeBindings;
  final List<StreamPackageStoredItem> items;
}

extension StreamPackageAssignmentRepository on SqliteLibraryRepository {
  Future<StreamPackageCommitResult> commitStreamPackageAssignment(
    StreamPackageCommitRequest request,
  ) async {
    final packageResourceId = _streamPackageManifestResourceId(
      request.packageId,
      request.workId,
    );
    return _run<StreamPackageCommitResult, _Transaction>(
      _Transaction(_db),
      (tx) async {
        final activeManifestRows = await tx._query(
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
        final activeManifest =
            activeManifestRows.isEmpty ? null : activeManifestRows.single;
        final currentRevision =
            activeManifest == null ? 0 : activeManifest['binding_revision'] as int;
        if (request.expectedRevision != currentRevision) {
          return StreamPackageCommitResult(
            outcome: StreamPackageCommitOutcome.staleRevision,
            revision: currentRevision,
            previousRevision: currentRevision,
            message: '整包修订已变化，请刷新后重试',
          );
        }
        final maxRows = await tx._query(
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
        final stamp = _stamp(request.at)!;
        final guard = await tx._matchGuard();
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
          final activeRows = await tx._query(
            'SELECT * FROM stream_bindings WHERE resource_id=? AND '
            'evidence_kind<>? AND retired_at IS NULL '
            'ORDER BY binding_revision, binding_id',
            <Object?>[resourceId, _streamPackageManifestKind],
          );
          var action = item.action;
          var reasonCode = item.reasonCode;
          var locked = item.locked ||
              action == StreamPackageAssignmentAction.locked;
          if (!locked) {
            final sourceRows = await tx._query(
              'SELECT series_id FROM source_items WHERE endpoint_id=? AND '
              'provider_item_id=?',
              <Object?>[sourceKey.endpointId, sourceKey.providerItemId],
            );
            if (sourceRows.isNotEmpty) {
              final seriesId = sourceRows.single['series_id'] as String?;
              if (seriesId != null && seriesId.trim().isNotEmpty) {
                final root = guard.engine.resolveSeries(seriesId);
                if (guard.manual.contains(root) ||
                    guard.titles.contains(root)) {
                  locked = true;
                  if (reasonCode.isEmpty) reasonCode = 'manual_lock';
                }
              }
            }
            if (!locked &&
                activeRows.any(
                  (row) => _streamPackageLockedEvidenceKinds
                      .contains(row['evidence_kind']),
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
                await tx._query(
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
                await tx._query(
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
              await tx._query(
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
                  _streamCanonicalJson(evidence),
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
          final retired = await tx._query(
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
        await tx._query(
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
            _streamCanonicalJson(manifest),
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
      },
    );
  }

  Future<StreamPackageCommitResult> correctStreamPackageItem({
    required String packageId,
    required String workId,
    required int expectedRevision,
    required StreamPackageAssignmentItem item,
    DateTime? at,
    StreamPackageAssignmentFault? fault,
  }) =>
      commitStreamPackageAssignment(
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
    return _run<StreamPackageRevertResult, _Transaction>(
      _Transaction(_db),
      (tx) async {
        final activeRows = await tx._query(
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
        final sameRows = await tx._query(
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
        final manifest = _streamPackageMap(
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
        final stamp = _stamp(request.at)!;
        final createdIds = (manifest['createdBindingIds'] as List?)
                ?.cast<String>() ??
            const <String>[];
        for (final bindingId in createdIds) {
          await tx._query(
            'UPDATE stream_bindings SET retired_at=?, updated_at=? '
            'WHERE binding_id=? AND retired_at IS NULL',
            <Object?>[stamp, stamp, bindingId],
          );
        }
        var restoredBindingCount = 0;
        final previousActive = manifest['previousActive'];
        if (previousActive is List) {
          for (final raw in previousActive) {
            final snapshot = _streamPackageMap(raw);
            final bindingId = snapshot['binding_id'] as String;
            final updated = await tx._query(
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
        final retiredManifest = await tx._query(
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
          final previous = _streamPackageMap(previousManifest);
          final previousId = previous['binding_id'] as String;
          final restoredManifest = await tx._query(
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
      },
    );
  }

  Future<StreamPackageAssignmentState?> readStreamPackageAssignment(
    String packageId,
    String workId,
  ) async {
    final package = _streamPackageKeyToken(packageId, 'package_id');
    final work = _streamPackageKeyToken(workId, 'work_id');
    final packageResourceId = _streamPackageManifestResourceId(package, work);
    return _run<StreamPackageAssignmentState?, _View>(
      _View(_db),
      (view) async {
        final rows = await view._query(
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
        final manifest = _streamPackageMap(
          jsonDecode(row['evidence_json'] as String),
        );
        final createdIds = (manifest['createdBindingIds'] as List?)
                ?.cast<String>() ??
            const <String>[];
        final activeBindings = <StreamBinding>[];
        if (createdIds.isNotEmpty) {
          final placeholders = List.filled(createdIds.length, '?').join(',');
          final bindingRows = await view._query(
            'SELECT * FROM stream_bindings WHERE binding_id IN ($placeholders) '
            'AND retired_at IS NULL ORDER BY binding_id',
            createdIds,
          );
          for (final bindingRow in bindingRows) {
            activeBindings.add(_streamBindingFromRow(bindingRow));
          }
        }
        final rawItems = manifest['items'];
        final items = <StreamPackageStoredItem>[];
        if (rawItems is List) {
          for (final raw in rawItems) {
            items.add(
              StreamPackageStoredItem.fromJson(_streamPackageMap(raw)),
            );
          }
        }
        return StreamPackageAssignmentState(
          packageId: package,
          workId: work,
          revision: row['binding_revision'] as int,
          baseRevision: manifest['baseRevision'] as int? ?? 0,
          updatedAt: _time(row['updated_at']),
          activeBindings: activeBindings,
          items: items,
        );
      },
    );
  }
}

String _streamPackageKeyToken(String value, String field) {
  final trimmed = _streamToken(value, field);
  if (trimmed.contains('/') ||
      trimmed.contains('\\') ||
      trimmed.contains('://')) {
    throw ArgumentError('Invalid $field');
  }
  return trimmed;
}

SourceItemKey _streamPackageSourceKey(SourceItemKey key) {
  String token(String value, String field) {
    final trimmed = value.trim();
    if (trimmed.isEmpty ||
        trimmed.length > 512 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) {
      throw ArgumentError('Invalid $field');
    }
    return trimmed;
  }

  return (
    endpointId: token(key.endpointId, 'endpoint_id'),
    providerItemId: token(key.providerItemId, 'provider_item_id'),
  );
}

String _streamPackageReasonCode(String value) {
  final trimmed = value.trim();
  if (trimmed.length > 128 ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) {
    throw ArgumentError('Invalid package reason code');
  }
  return trimmed;
}

String _streamPackageStableToken(List<Object?> values) =>
    base64Url.encode(utf8.encode(jsonEncode(values))).replaceAll('=', '');

String _streamPackageResourceId(SourceItemKey sourceKey) =>
    'src:${_streamPackageStableToken(<Object?>[
      sourceKey.endpointId,
      sourceKey.providerItemId,
    ])}';

String _streamPackageManifestResourceId(String packageId, String workId) =>
    'pkg:${_streamPackageStableToken(<Object?>[workId, packageId])}';

String _streamPackageManifestBindingId(
  String packageId,
  String workId,
  int revision,
) =>
    'pkgrev:${_streamPackageStableToken(<Object?>[
      packageId,
      workId,
      revision,
    ])}';

String _streamPackageBindingId({
  required String packageId,
  required String workId,
  required int revision,
  required SourceItemKey sourceKey,
  required StreamPackageAssignmentTarget target,
}) =>
    'pkgbind:${_streamPackageStableToken(<Object?>[
      packageId,
      workId,
      revision,
      sourceKey.endpointId,
      sourceKey.providerItemId,
      target.workId,
      target.chapterKey,
      target.partKey,
    ])}';

Map<String, Object?> _streamPackageMap(Object? raw) {
  if (raw is! Map) {
    throw StateError('Invalid stored package assignment payload');
  }
  final result = <String, Object?>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) {
      throw StateError('Invalid stored package assignment key');
    }
    result[key] = entry.value;
  }
  return result;
}

Map<String, Object?> _streamPackageRowJson(SqlRow row) => <String, Object?>{
      for (final entry in row.entries) entry.key: entry.value,
    };
