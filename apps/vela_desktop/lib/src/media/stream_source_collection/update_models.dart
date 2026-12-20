import 'snapshot.dart';
import 'validation.dart';

final class StreamSourceItemDraft {
  const StreamSourceItemDraft({
    required this.name,
    required this.version,
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.author,
    required this.lastUpdate,
    required this.ruleJson,
    required this.ruleDigest,
    required this.permissions,
  });

  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String author;
  final String lastUpdate;
  final String ruleJson;
  final String ruleDigest;
  final StreamSourcePermissions permissions;

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'version': version,
    'useNativePlayer': useNativePlayer,
    'antiCrawlerEnabled': antiCrawlerEnabled,
    'author': author,
    'lastUpdate': lastUpdate,
    'ruleDigest': ruleDigest,
    'permissions': permissions.toJson(),
  };
}

final class StreamSourceUpdateChange {
  const StreamSourceUpdateChange({
    required this.kind,
    required this.key,
    required this.upstreamId,
    this.oldItem,
    this.draft,
    required this.permissionExpanded,
    required this.sameVersionContentChanged,
    required this.canApply,
    required this.reasonCode,
    required this.reasonMessage,
  });

  final StreamSourceUpdateKind kind;
  final String key;
  final String upstreamId;
  final StreamSourceItem? oldItem;
  final StreamSourceItemDraft? draft;
  final bool permissionExpanded;
  final bool sameVersionContentChanged;
  final bool canApply;
  final String reasonCode;
  final String reasonMessage;

  String? get oldVersion => oldItem?.version;
  String? get newVersion => draft?.version;
  String? get oldRuleDigest => oldItem?.ruleDigest;
  String? get newRuleDigest => draft?.ruleDigest;
  StreamSourcePermissions? get oldPermissions => oldItem?.permissions;
  StreamSourcePermissions? get newPermissions => draft?.permissions;
}

final class StreamSourceUpdatePreview {
  StreamSourceUpdatePreview({
    required this.repositoryId,
    required this.collectionId,
    required this.localRevision,
    required this.indexDigest,
    required this.indexReachable,
    this.indexErrorCode,
    required this.updatesStopped,
    required this.collectionPaused,
    List<StreamSourceUpdateChange> changes = const <StreamSourceUpdateChange>[],
  }) : changes = List<StreamSourceUpdateChange>.unmodifiable(changes);

  final String repositoryId;
  final String collectionId;
  final int localRevision;
  final String indexDigest;
  final bool indexReachable;
  final String? indexErrorCode;
  final bool updatesStopped;
  final bool collectionPaused;
  final List<StreamSourceUpdateChange> changes;

  bool get hasChanges => changes.isNotEmpty;

  Set<String> get failedKeys => Set<String>.unmodifiable(<String>{
    for (final change in changes)
      if (!change.canApply) change.key,
  });

  Set<String> get applicableKeys => Set<String>.unmodifiable(<String>{
    for (final change in changes)
      if (change.canApply) change.key,
  });

  bool get canCreateTicket =>
      indexReachable &&
      !updatesStopped &&
      !collectionPaused &&
      applicableKeys.isNotEmpty;

  StreamSourceUpdateChange? changeFor(String key) {
    for (final change in changes) {
      if (change.key == key) return change;
    }
    return null;
  }
}

final class StreamSourceUpdateTicket {
  const StreamSourceUpdateTicket({
    required this.ticketId,
    required this.repositoryId,
    required this.collectionId,
    required this.localRevision,
    required this.indexDigest,
    required this.issuedAt,
    required this.expiresAt,
    required this.selectedKeys,
    required this.bodyDigests,
    required this.permissions,
    required this.previewDigest,
  });

  final String ticketId;
  final String repositoryId;
  final String collectionId;
  final int localRevision;
  final String indexDigest;
  final DateTime issuedAt;
  final DateTime expiresAt;
  final Set<String> selectedKeys;
  final Map<String, String> bodyDigests;
  final Map<String, StreamSourcePermissions> permissions;
  final String previewDigest;

  Map<String, Object?> toJson() => <String, Object?>{
    'ticketId': ticketId,
    'repositoryId': repositoryId,
    'collectionId': collectionId,
    'localRevision': localRevision,
    'indexDigest': indexDigest,
    'issuedAt': issuedAt.toUtc().toIso8601String(),
    'expiresAt': expiresAt.toUtc().toIso8601String(),
    'selectedKeys': selectedKeys.toList()..sort(),
    'bodyDigests': bodyDigests,
    'permissions': <String, Object?>{
      for (final entry in permissions.entries) entry.key: entry.value.toJson(),
    },
    'previewDigest': previewDigest,
  };
}

final class StreamSourceApplyResult {
  const StreamSourceApplyResult({
    required this.applied,
    required this.snapshot,
    required this.appliedKeys,
    required this.failedKeys,
    required this.code,
    required this.message,
  });

  final bool applied;
  final StreamSourceCollectionSnapshot snapshot;
  final Set<String> appliedKeys;
  final Set<String> failedKeys;
  final String code;
  final String message;
}

final class StreamSourceRollbackResult {
  const StreamSourceRollbackResult({
    required this.applied,
    required this.snapshot,
    required this.code,
    required this.message,
  });

  final bool applied;
  final StreamSourceCollectionSnapshot snapshot;
  final String code;
  final String message;
}
