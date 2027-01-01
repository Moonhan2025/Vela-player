import 'package:vela_core/vela_core.dart';

import 'models.dart';
import 'validation.dart';

enum StreamPackageAssignmentAction { assign, keep, exclude, unknown, locked }

final class StreamPackageAssignmentTarget {
  StreamPackageAssignmentTarget({
    required String workId,
    required String chapterKey,
    String partKey = 'main',
  }) : workId = streamPackageKeyToken(workId, 'work_id'),
       chapterKey = streamPackageKeyToken(chapterKey, 'chapter_key'),
       partKey = streamPackageKeyToken(partKey, 'part_key');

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
  }) : sourceKey = _streamPackageSourceKey(sourceKey),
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
  }) : packageId = streamPackageKeyToken(packageId, 'package_id'),
       workId = streamPackageKeyToken(workId, 'work_id'),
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
          ? StreamPackageAssignmentTarget.fromJson(streamPackageMap(rawTarget))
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
    'sourceKey': <String>[sourceKey.endpointId, sourceKey.providerItemId],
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
  }) : packageId = streamPackageKeyToken(packageId, 'package_id'),
       workId = streamPackageKeyToken(workId, 'work_id'),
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
  }) : activeBindings = List<StreamBinding>.unmodifiable(activeBindings),
       items = List<StreamPackageStoredItem>.unmodifiable(items);

  final String packageId;
  final String workId;
  final int revision;
  final int baseRevision;
  final DateTime updatedAt;
  final List<StreamBinding> activeBindings;
  final List<StreamPackageStoredItem> items;
}

String streamPackageKeyToken(String value, String field) {
  final trimmed = streamToken(value, field);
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
  if (trimmed.length > 128 || RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) {
    throw ArgumentError('Invalid package reason code');
  }
  return trimmed;
}

Map<String, Object?> streamPackageMap(Object? raw) {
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
