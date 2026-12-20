// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../../media/stream_repository_index.dart';

enum StreamRepositoryTab {
  discover('发现来源'),
  installed('已安装'),
  manage('管理仓库');

  const StreamRepositoryTab(this.label);
  final String label;
}

enum StreamRepositoryStatus {
  idle('待刷新'),
  refreshing('刷新中'),
  ready('可用'),
  networkFailure('网络失败');

  const StreamRepositoryStatus(this.label);
  final String label;
}

enum StreamRepositorySourceState {
  ready('来源可用'),
  noConfiguration('无配置'),
  allDisabled('全停'),
  noEpisodeSource('本集无源'),
  networkFailure('网络失败');

  const StreamRepositorySourceState(this.label);
  final String label;
}

enum StreamRepositoryPreviewKind {
  added('新增'),
  updated('变化'),
  removed('下架'),
  duplicate('重复'),
  conflict('冲突'),
  failed('失败'),
  excluded('排除');

  const StreamRepositoryPreviewKind(this.label);
  final String label;
}

enum StreamRepositoryRemovalAction {
  keepSources('保留已安装并移除'),
  disableRepository('停用仓库'),
  removeSources('移除仓库与已安装');

  const StreamRepositoryRemovalAction(this.label);
  final String label;
}

@immutable
final class StreamRepositoryCollectionRef {
  const StreamRepositoryCollectionRef({
    required this.repositoryId,
    required this.collectionId,
  });

  final String repositoryId;
  final String collectionId;

  String get key => '$repositoryId::$collectionId';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StreamRepositoryCollectionRef &&
          repositoryId == other.repositoryId &&
          collectionId == other.collectionId;

  @override
  int get hashCode => Object.hash(repositoryId, collectionId);
}

@immutable
final class StreamRepositoryItemRef {
  const StreamRepositoryItemRef({
    required this.repositoryId,
    required this.collectionId,
    required this.itemId,
  });

  final String repositoryId;
  final String collectionId;
  final String itemId;

  String get key => '$repositoryId::$collectionId::$itemId';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StreamRepositoryItemRef &&
          repositoryId == other.repositoryId &&
          collectionId == other.collectionId &&
          itemId == other.itemId;

  @override
  int get hashCode => Object.hash(repositoryId, collectionId, itemId);
}

@immutable
final class StreamRepositoryViewData {
  StreamRepositoryViewData({
    required this.repositoryId,
    required this.displayName,
    this.locationLabel = '',
    this.enabled = true,
    this.status = StreamRepositoryStatus.ready,
    this.statusMessage,
    this.canRollback = false,
    List<StreamRepositoryEntry> entries = const <StreamRepositoryEntry>[],
  }) : entries = List<StreamRepositoryEntry>.unmodifiable(entries);

  final String repositoryId;
  final String displayName;
  final String locationLabel;
  final bool enabled;
  final StreamRepositoryStatus status;
  final String? statusMessage;
  final bool canRollback;
  final List<StreamRepositoryEntry> entries;
}

@immutable
final class StreamRepositoryCollectionViewData {
  const StreamRepositoryCollectionViewData({
    required this.repositoryId,
    required this.repositoryName,
    required this.collectionId,
    required this.name,
    required this.paused,
    required this.enabled,
    required this.itemCount,
  });

  final String repositoryId;
  final String repositoryName;
  final String collectionId;
  final String name;
  final bool paused;
  final bool enabled;
  final int itemCount;

  String get key => '$repositoryId::$collectionId';
}

@immutable
final class StreamRepositorySourceViewData {
  const StreamRepositorySourceViewData({
    required this.repositoryId,
    required this.repositoryName,
    required this.entry,
    this.collectionId = 'default',
    this.collectionName = '',
    this.itemId,
    this.healthLabel,
    this.maintainerDeclaration = '',
    this.compatible = false,
    this.authorized = false,
    this.authorizationLabel,
    this.repositoryEnabled = true,
    this.lastPlayedAt,
    this.installedVersion,
    this.paused = false,
    this.preferred = false,
    this.blocked = false,
    this.readOnly = false,
    this.manageable = true,
  });

  final String repositoryId;
  final String repositoryName;
  final StreamRepositoryEntry entry;
  final String collectionId;
  final String collectionName;
  final String? itemId;
  final String? healthLabel;
  final String maintainerDeclaration;
  final bool compatible;
  final bool authorized;
  final String? authorizationLabel;
  final bool repositoryEnabled;
  final DateTime? lastPlayedAt;
  final String? installedVersion;
  final bool paused;
  final bool preferred;
  final bool blocked;
  final bool readOnly;
  final bool manageable;

  String get name => entry.name;
  String get version => entry.version;
  String get candidateKey => '$repositoryId::$collectionId::${entry.name}';
  String get installedKey =>
      '$repositoryId::$collectionId::${itemId ?? entry.name}';
  bool get installed =>
      installedVersion != null && installedVersion!.trim().isNotEmpty;
  bool get eligible => compatible && !blocked && repositoryEnabled;
  bool get updateAvailable => installed && installedVersion != version;
  StreamRepositoryItemRef? get itemRef => itemId == null
      ? null
      : StreamRepositoryItemRef(
          repositoryId: repositoryId,
          collectionId: collectionId,
          itemId: itemId!,
        );
  String get authorizationText =>
      authorizationLabel ?? (authorized ? '已授权' : '未授权');
}

@immutable
final class StreamRepositoryPreviewEntry {
  const StreamRepositoryPreviewEntry({
    required this.kind,
    required this.name,
    this.version,
    this.message,
    this.permissionExpansion = false,
    this.retryable = false,
    this.repositoryId,
    this.collectionId,
    this.qualifiedOverride,
  });

  final StreamRepositoryPreviewKind kind;
  final String name;
  final String? version;
  final String? message;
  final bool permissionExpansion;
  final bool retryable;
  final String? repositoryId;
  final String? collectionId;
  final bool? qualifiedOverride;

  bool get isRetryable =>
      kind == StreamRepositoryPreviewKind.failed || retryable;

  bool get qualified =>
      qualifiedOverride ??
      (kind == StreamRepositoryPreviewKind.added ||
          kind == StreamRepositoryPreviewKind.updated);
}

@immutable
final class StreamRepositoryPreview {
  StreamRepositoryPreview({required List<StreamRepositoryPreviewEntry> entries})
    : entries = List<StreamRepositoryPreviewEntry>.unmodifiable(entries);

  final List<StreamRepositoryPreviewEntry> entries;

  int countOf(StreamRepositoryPreviewKind kind) =>
      entries.where((entry) => entry.kind == kind).length;

  bool get hasPermissionExpansion =>
      entries.any((entry) => entry.permissionExpansion);

  List<StreamRepositoryPreviewEntry> get permissionExpansions =>
      <StreamRepositoryPreviewEntry>[
        for (final entry in entries)
          if (entry.permissionExpansion) entry,
      ];

  List<StreamRepositoryPreviewEntry> get excludedEntries =>
      <StreamRepositoryPreviewEntry>[
        for (final entry in entries)
          if (entry.kind == StreamRepositoryPreviewKind.excluded) entry,
      ];

  int get successCount =>
      countOf(StreamRepositoryPreviewKind.added) +
      countOf(StreamRepositoryPreviewKind.updated) +
      countOf(StreamRepositoryPreviewKind.removed);

  int get qualifiedCount => entries.where((entry) => entry.qualified).length;
}

@immutable
final class StreamRepositoryResult {
  const StreamRepositoryResult({
    required this.title,
    required this.message,
    this.added = 0,
    this.updated = 0,
    this.removed = 0,
    this.duplicate = 0,
    this.conflict = 0,
    this.failed = 0,
    this.excluded = 0,
    this.canContinue = false,
  });

  final String title;
  final String message;
  final int added;
  final int updated;
  final int removed;
  final int duplicate;
  final int conflict;
  final int failed;
  final int excluded;
  final bool canContinue;

  int get successCount => added + updated + removed;
}

@immutable
final class StreamRepositoryCandidateRef {
  const StreamRepositoryCandidateRef({
    required this.repositoryId,
    required this.collectionId,
    required this.name,
  });

  final String repositoryId;
  final String collectionId;
  final String name;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StreamRepositoryCandidateRef &&
          repositoryId == other.repositoryId &&
          collectionId == other.collectionId &&
          name == other.name;

  @override
  int get hashCode => Object.hash(repositoryId, collectionId, name);
}

@immutable
final class StreamRepositorySelectionRequest {
  StreamRepositorySelectionRequest({
    required List<StreamRepositoryCandidateRef> refs,
  }) : refs = List<StreamRepositoryCandidateRef>.unmodifiable(refs);

  final List<StreamRepositoryCandidateRef> refs;
}

@immutable
final class StreamRepositoryViewModel {
  StreamRepositoryViewModel({
    List<StreamRepositoryViewData> repositories =
        const <StreamRepositoryViewData>[],
    List<StreamRepositorySourceViewData> sources =
        const <StreamRepositorySourceViewData>[],
    List<StreamRepositorySourceViewData> installed =
        const <StreamRepositorySourceViewData>[],
    List<StreamRepositoryCollectionViewData> collections =
        const <StreamRepositoryCollectionViewData>[],
    this.installPreview,
    this.installResult,
    this.episodeSourceAvailable = true,
    this.networkFailure = false,
    this.sourceStateOverride,
    this.initialTab = StreamRepositoryTab.discover,
    this.isLoading = false,
    this.loadingStageLabel,
    this.actionErrorMessage,
    this.actionNoticeMessage,
  }) : repositories = List<StreamRepositoryViewData>.unmodifiable(repositories),
       sources = List<StreamRepositorySourceViewData>.unmodifiable(sources),
       installed = List<StreamRepositorySourceViewData>.unmodifiable(installed),
       collections = List<StreamRepositoryCollectionViewData>.unmodifiable(
         collections,
       );

  final List<StreamRepositoryViewData> repositories;
  final List<StreamRepositorySourceViewData> sources;
  final List<StreamRepositorySourceViewData> installed;
  final List<StreamRepositoryCollectionViewData> collections;
  final StreamRepositoryPreview? installPreview;
  final StreamRepositoryResult? installResult;
  final bool episodeSourceAvailable;
  final bool networkFailure;
  final StreamRepositorySourceState? sourceStateOverride;
  final StreamRepositoryTab initialTab;
  final bool isLoading;
  final String? loadingStageLabel;
  final String? actionErrorMessage;
  final String? actionNoticeMessage;

  StreamRepositorySourceState get sourceState {
    final override = sourceStateOverride;
    if (override != null) return override;
    if (repositories.isEmpty) {
      return StreamRepositorySourceState.noConfiguration;
    }
    if (repositories.every((repository) => !repository.enabled)) {
      return StreamRepositorySourceState.allDisabled;
    }
    if (networkFailure) return StreamRepositorySourceState.networkFailure;
    if (!episodeSourceAvailable) {
      return StreamRepositorySourceState.noEpisodeSource;
    }
    return StreamRepositorySourceState.ready;
  }
}
