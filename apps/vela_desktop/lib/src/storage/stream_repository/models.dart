import 'dart:convert';

import 'package:vela_core/vela_core.dart';

import 'validation.dart';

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
  }) : workId = workId.trim(),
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
      if (continuable != (assetRevision != null && bindingRevision != null)) {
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
  }) : bindingId = streamToken(bindingId, 'binding_id'),
       resourceId = streamToken(resourceId, 'resource_id'),
       resourceRevision = streamToken(resourceRevision, 'resource_revision'),
       workId = streamToken(workId, 'work_id'),
       chapterKey = streamToken(chapterKey, 'chapter_key'),
       partKey = streamToken(partKey, 'part_key'),
       evidenceKind = streamToken(evidenceKind, 'evidence_kind'),
       evidenceRef = streamOptionalText(evidenceRef, field: 'evidence_ref'),
       evidence = streamValidatedPayload(evidence),
       updatedAt = updatedAt ?? createdAt {
    if (bindingRevision < 0) {
      throw ArgumentError('Negative stream binding revision');
    }
    final start = segmentStartMs;
    final end = segmentEndMs;
    if ((start == null) != (end == null)) {
      throw ArgumentError(
        'Segment endpoints must both be empty or both be set',
      );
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

  String get evidenceJson => streamCanonicalJson(evidence);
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
  }) : snapshotId = streamToken(snapshotId, 'snapshot_id'),
       scopeKey = streamToken(scopeKey, 'scope_key'),
       ruleVersion = streamToken(ruleVersion, 'rule_version'),
       digest = streamToken(digest, 'digest'),
       rules = streamValidatedTemplate(rules),
       sourceLabel = streamValidatedLabel(sourceLabel),
       observedAt = observedAt ?? createdAt;

  final String snapshotId;
  final String scopeKey;
  final String ruleVersion;
  final String digest;
  final Map<String, Object?> rules;
  final String sourceLabel;
  final DateTime observedAt;
  final DateTime createdAt;

  String get rulesJson => streamCanonicalJson(rules);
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
  }) : favoriteId = streamToken(favoriteId, 'favorite_id'),
       workId = streamToken(workId, 'work_id'),
       chapterKey = streamChapterKey(chapterKey),
       label = streamValidatedLabel(label),
       payload = streamValidatedPayload(payload),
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

  String get payloadJson => streamCanonicalJson(payload);
}

const String _streamProgressTupleTag = 'stream-progress';
const int _streamProgressTupleVersion = 1;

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
