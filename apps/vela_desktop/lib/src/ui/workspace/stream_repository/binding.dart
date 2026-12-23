import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../../media/remote/auth/stream_transport.dart';
import '../../../media/stream_repository_index.dart';
import '../../../media/stream_source_collection.dart';
import '../../../media/stream_source_collection/validation.dart';
import '../../../storage/sqlite_library_repository.dart';
import '../stream_repository_view.dart';
import '../stream_rule_binding.dart';
import '../stream_share_binding.dart';
import '../stream_share_view.dart';
import '../stream_source_snapshot_binding.dart';
import 'binding_state.dart';
import 'install_preview.dart';
import 'management.dart';
import 'direct_import.dart';

class StreamRepositoryBindingView extends StatefulWidget {
  const StreamRepositoryBindingView({
    super.key,
    required this.repositoryResolver,
    this.onSaved,
    this.repositoryFetcher,
    this.healthRequestForTesting,
    this.repositoryCapabilities = const StreamRepositoryCapabilities.standard(),
    this.pickDirectRuleFiles,
    this.pasteDirectRuleText,
    this.shareEntry,
    this.shareClipboard,
    this.shareFiles,
    this.approvedPublicReferences = const <String>{},
    this.sharePolicies = const <String, StreamShareSourcePolicy>{},
    this.onContinueOriginalIntent,
    this.clock,
    this.onTabChanged,
    this.initialTab = StreamRepositoryTab.discover,
  });

  final Future<SqliteLibraryRepository?> Function() repositoryResolver;
  final VoidCallback? onSaved;
  final StreamRepositoryFetcher? repositoryFetcher;
  final Future<int> Function(Uri, StreamRequestCancellation)?
  healthRequestForTesting;
  final StreamRepositoryCapabilities repositoryCapabilities;
  final Future<List<String>?> Function()? pickDirectRuleFiles;
  final Future<String?> Function()? pasteDirectRuleText;
  final ValueChanged<String>? shareEntry;
  final StreamShareClipboardAdapter? shareClipboard;
  final StreamShareFileAdapter? shareFiles;
  final Set<String> approvedPublicReferences;
  final Map<String, StreamShareSourcePolicy> sharePolicies;
  final VoidCallback? onContinueOriginalIntent;
  final DateTime Function()? clock;
  final ValueChanged<StreamRepositoryTab>? onTabChanged;
  final StreamRepositoryTab initialTab;

  static StreamTransport defaultTransportForHost(String host) =>
      StreamTransport(
        allowedHosts: <String>{host},
        addressPolicy: const StreamAddressPolicy.production(),
      );

  @override
  State<StreamRepositoryBindingView> createState() =>
      _StreamRepositoryBindingViewState();
}

final class _RepositoryShareClipboard implements StreamShareClipboardAdapter {
  const _RepositoryShareClipboard({this.delegate, this.onWrite});

  final StreamShareClipboardAdapter? delegate;
  final ValueChanged<String>? onWrite;

  @override
  Future<bool> writeText(String text) async {
    final selected = delegate;
    if (selected != null) return selected.writeText(text);
    final callback = onWrite;
    if (callback != null) {
      callback(text);
      return true;
    }
    return const SystemStreamShareClipboardAdapter().writeText(text);
  }

  @override
  Future<String?> readText() async {
    final selected = delegate ?? const SystemStreamShareClipboardAdapter();
    return selected.readText();
  }
}

class _StreamRepositoryBindingViewState extends RepositoryBindingState
    with InstallPreviewActions, RepositoryManagement, DirectImportActions {
  // ------------------------------------------------------------- unified share

  Future<void> _openShare() async {
    if (!mounted) return;
    await StreamShareBinding.open(
      context,
      repositoryResolver: widget.repositoryResolver,
      clock: widget.clock,
      approvedPublicReferences: widget.approvedPublicReferences,
      policies: widget.sharePolicies,
      clipboard: _RepositoryShareClipboard(
        delegate: widget.shareClipboard,
        onWrite: widget.shareEntry,
      ),
      files: widget.shareFiles ?? const FileSelectorStreamShareFileAdapter(),
      initialTab: StreamShareTab.send,
    );
    if (repoDisposed || !mounted) return;
    final updated = await repoSnapshotBinding.read();
    if (repoDisposed || !mounted) return;
    setState(() {
      health = {};
      repoDocument = updated ?? repoDocument;
    });
  }

  void _addSourceAndContinue() {
    repoContinueAfterSourceAdded = true;
    setState(() {
      repoInstallResult = null;
      repoNoticeMessage = '请添加播放来源；保存成功后将继续原请求。';
      forceTab(StreamRepositoryTab.manage);
    });
  }

  void _cancelMissingSource() {
    repoContinueAfterSourceAdded = false;
    if (mounted) {
      setState(() {
        repoNoticeMessage = '已取消添加播放来源，不会触发播放。';
        repoErrorMessage = null;
      });
    }
  }

  // -------------------------------------------------------------- view model

  StreamRepositoryViewModel _buildViewModel(
    StreamRuleBindingSnapshot topSnapshot,
  ) {
    final aggregate = repoAggregate;
    final collection = aggregate.collection;
    final compiled = {for (final r in topSnapshot.rules) r.ruleId: r.compiled};
    final duplicates = duplicateStreamSourceHosts({
      for (final r in compiled.entries)
        r.key: ?r.value.baseUri,
    }).values.expand((ids) => ids).toSet();
    final topVersionById = <String, String>{
      for (final rule in topSnapshot.rules)
        rule.document.id: rule.document.version,
    };
    DateTime? recentFor(String ruleId) {
      final version = topVersionById[ruleId];
      if (version == null) {
        final entries = aggregate.ruleBinding.recentPlayback[ruleId];
        if (entries != null && entries.isNotEmpty) {
          final values = entries.values.toList()..sort();
          return values.last;
        }
        return null;
      }
      return aggregate.projectedRecentPlayback[ruleId]?[version] ??
          aggregate.ruleBinding.recentPlayback[ruleId]?[version];
    }

    final repositories = <StreamRepositoryViewData>[];
    final collections = <StreamRepositoryCollectionViewData>[];
    final installed = <StreamRepositorySourceViewData>[];
    for (final repo in collection.repositories) {
      final syntheticEntries = <StreamRepositoryEntry>[];
      for (final col in repo.collections) {
        collections.add(
          StreamRepositoryCollectionViewData(
            repositoryId: repo.repositoryId,
            repositoryName: repo.name,
            collectionId: col.collectionId,
            name: col.name,
            paused: col.paused,
            enabled: repo.enabled,
            itemCount: col.items.length,
          ),
        );
        for (final (index, item) in col.orderedItems.indexed) {
          syntheticEntries.add(_entryFromItem(item, col, index));
          final projectedId =
              StreamSourceSnapshotCodec.projectedRepositoryRuleId(
                repositoryId: repo.repositoryId,
                collectionId: col.collectionId,
                itemId: item.itemId,
              );
          installed.add(
            StreamRepositorySourceViewData(
              repositoryId: repo.repositoryId,
              repositoryName: repo.name,
              entry: _entryFromItem(item, col, index),
              collectionId: col.collectionId,
              collectionName: col.name,
              itemId: item.itemId,
              rule: compiled[projectedId],
              duplicateHost: duplicates.contains(projectedId),
              deprecated: isStreamSourceDeprecated(compiled[projectedId]?.document.payload ?? const {}) ||
                  repoSessions.values.any((s) => s.repositoryId == repo.repositoryId &&
                    s.index.entries.any((e) => e.name == item.upstreamId &&
                      s.collectionIds[e.collection] == col.collectionId && isStreamSourceDeprecated(e.extra))),
              healthLabel: healthLabel(projectedId),
              maintainerDeclaration: '作者自述，未获 Vela 审核',
              compatible: !item.isBlocked,
              authorized: false,
              authorizationLabel:
                  StreamSourceAuthorizationStatus.unreviewed.label,
              repositoryEnabled: repo.enabled,
              lastPlayedAt:
                  item.enabled && !item.isBlocked && repo.enabled && !col.paused
                  ? recentFor(projectedId)
                  : null,
              installedVersion: item.version,
              paused: !item.enabled,
              preferred: col.preferredItemIds.contains(item.itemId),
              blocked: item.isBlocked,
            ),
          );
        }
      }
      final status =
          repoStatus[repo.repositoryId] ??
          (repo.updatesStopped
              ? StreamRepositoryStatus.idle
              : StreamRepositoryStatus.ready);
      repositories.add(
        StreamRepositoryViewData(
          repositoryId: repo.repositoryId,
          displayName: repo.name,
          locationLabel: repo.upstreamId ?? repo.sourceOrigin ?? '本地索引',
          enabled: repo.enabled,
          status: status,
          statusMessage:
              repoStatusMessage[repo.repositoryId] ??
              (repo.detached ? '仓库已分离，仅保留已安装来源' : null),
          canRollback: repo.safeVersion != null,
          entries: syntheticEntries,
        ),
      );
    }
    for (final rule in aggregate.ruleBinding.rules) {
      final payload = rule.document.payload;
      final nativeRecentMap =
          aggregate.ruleBinding.recentPlayback[rule.document.id];
      final nativeRecent = nativeRecentMap?[rule.document.version];
      final nativeEntry = StreamRepositoryEntry(
        collection: 'direct',
        sourceOrder: 0,
        name: rule.document.name,
        version: rule.document.declaredVersion ?? rule.document.version,
        useNativePlayer: payload['useNativePlayer'] == true,
        antiCrawlerEnabled: payload['antiCrawlerEnabled'] == true,
        requiredCapabilities: const <String>[],
        extra: const <String, Object?>{},
        author: rule.document.author,
        lastUpdate: '',
      );
      installed.add(
        StreamRepositorySourceViewData(
          repositoryId: 'direct-native',
          repositoryName: '直导播放来源',
          entry: nativeEntry,
          collectionId: 'direct',
          collectionName: '直导播放来源',
          itemId: rule.document.id,
          rule: rule.compiled,
          duplicateHost: duplicates.contains(rule.ruleId),
          deprecated: isStreamSourceDeprecated(rule.document.payload),
          healthLabel: healthLabel(rule.ruleId),
          maintainerDeclaration: '作者自述，未获 Vela 审核',
          compatible:
              rule.compiled.compatible &&
              (rule.compiled.playReady || rule.compiled.requiresWebview),
          authorized: false,
          authorizationLabel: StreamSourceAuthorizationStatus.unreviewed.label,
          repositoryEnabled: true,
          lastPlayedAt: rule.enabled ? nativeRecent : null,
          installedVersion: rule.document.version,
          paused: !rule.enabled,
          blocked: false,
          readOnly: true,
        ),
      );
    }

    final sources = <StreamRepositorySourceViewData>[];
    for (final session in repoSessions.values) {
      final repo = collection.repositoryOrNull(session.repositoryId);
      final repoEnabled = repo?.enabled ?? true;
      for (final r1Collection in session.index.collections) {
        final localCollectionId = session.collectionIds[r1Collection.name];
        if (localCollectionId == null) continue;
        final localCollection =
            repo?.collectionOrNull(localCollectionId)?.items ??
            (collection
                    .collectionOrNull(session.repositoryId, localCollectionId)
                    ?.items ??
                const <StreamSourceItem>[]);
        for (final entry in session.index.entries) {
          if (entry.collection != r1Collection.name) continue;
          final existing = localCollection
              .where((item) => item.upstreamId == entry.name)
              .firstOrNull;
          final caps = <String>[
            ...entry.requiredCapabilities,
            if (entry.useNativePlayer) 'nativeplayer',
            if (entry.antiCrawlerEnabled) 'anticrawler',
          ];
          final verdict = widget.repositoryCapabilities.evaluate(caps);
          DateTime? recent;
          if (existing != null) {
            final projectedId =
                StreamSourceSnapshotCodec.projectedRepositoryRuleId(
                  repositoryId: session.repositoryId,
                  collectionId: localCollectionId,
                  itemId: existing.itemId,
                );
            recent = recentFor(projectedId);
          }
          sources.add(
            StreamRepositorySourceViewData(
              repositoryId: session.repositoryId,
              repositoryName: repo?.name ?? session.repositoryName,
              entry: entry,
              collectionId: localCollectionId,
              collectionName: r1Collection.name == 'default'
                  ? '默认集合'
                  : r1Collection.name,
              itemId: existing?.itemId,
              maintainerDeclaration: '作者自述，未获 Vela 审核',
              compatible: verdict.allowed,
              authorized: false,
              authorizationLabel:
                  StreamSourceAuthorizationStatus.unreviewed.label,
              repositoryEnabled: repoEnabled,
              lastPlayedAt:
                  existing != null &&
                      existing.enabled &&
                      !existing.isBlocked &&
                      repoEnabled
                  ? recent
                  : null,
              installedVersion: existing?.version,
              paused: existing == null ? false : !existing.enabled,
              preferred:
                  existing != null &&
                  (collection
                          .collectionOrNull(
                            session.repositoryId,
                            localCollectionId,
                          )
                          ?.preferredItemIds
                          .contains(existing.itemId) ??
                      false),
              blocked: existing?.isBlocked ?? false,
            ),
          );
        }
      }
    }

    final anyActive =
        collection.repositories.any((repo) {
          if (!repo.enabled) return false;
          for (final col in repo.collections) {
            if (activeItemsInCollection(
              collection,
              repo.repositoryId,
              col.collectionId,
            ).isNotEmpty) {
              return true;
            }
          }
          return false;
        }) ||
        activeDirectItems(collection).isNotEmpty ||
        aggregate.ruleBinding.rules.any((rule) => rule.enabled);

    final sourceState = repoNetworkFailure
        ? StreamRepositorySourceState.networkFailure
        : repositories.isEmpty &&
              repoSessions.isEmpty &&
              aggregate.ruleBinding.rules.isEmpty
        ? StreamRepositorySourceState.noConfiguration
        : repositories.isNotEmpty &&
              repositories.every((repo) => !repo.enabled) &&
              repoSessions.isEmpty &&
              aggregate.ruleBinding.rules.isEmpty
        ? StreamRepositorySourceState.allDisabled
        : repoSessions.isNotEmpty && repositories.isEmpty
        ? StreamRepositorySourceState.ready
        : anyActive
        ? StreamRepositorySourceState.ready
        : StreamRepositorySourceState.noEpisodeSource;

    return StreamRepositoryViewModel(
      repositories: repositories,
      collections: collections,
      sources: sources,
      installed: installed,
      installPreview: repoInstallPreview,
      installResult: repoInstallResult,
      episodeSourceAvailable: anyActive,
      networkFailure: repoNetworkFailure,
      sourceStateOverride: sourceState,
      initialTab: repoForcedTab ?? widget.initialTab,
      isLoading: repoBusy || repoLoading,
      loadingStageLabel: repoLoading ? '正在恢复来源配置…' : repoLoadingStage,
      actionErrorMessage: repoErrorMessage,
      actionNoticeMessage: repoNoticeMessage,
    );
  }

  StreamRepositoryEntry _entryFromItem(
    StreamSourceItem item,
    StreamSourceCollection collection,
    int order,
  ) => StreamRepositoryEntry(
    collection: collection.upstreamId ?? collection.collectionId,
    sourceOrder: order,
    name: item.name,
    version: item.version,
    useNativePlayer: item.useNativePlayer,
    antiCrawlerEnabled: item.antiCrawlerEnabled,
    requiredCapabilities: const <String>[],
    extra: const <String, Object?>{},
    author: item.author,
    lastUpdate: item.lastUpdate,
  );

  Widget? _lastView;
  @override
  Widget build(BuildContext context) {
    if (!repoActive && _lastView != null) return _lastView!;
    final topSnapshot = repoDocument?.top ?? StreamRuleBindingSnapshot.empty();
    final viewModel = _buildViewModel(topSnapshot);
    return _lastView = StreamRepositoryView(
      key: ValueKey<String>('stream-repository-binding-view-$repoViewRevision'),
      model: viewModel,
      onSubscribe: (raw) => unawaited(subscribe(raw)),
      onEditSubscription: (id) => unawaited(editSubscription(id)),
      onTabChanged: widget.onTabChanged,
      healthPanel: healthPanel(topSnapshot),
      installedHealthPanel: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        healthPanel(topSnapshot, showResults: false),
        if (viewModel.installed.any((i) => i.deprecated && !i.paused && i.rule != null))
          TextButton(
            onPressed: repoBusy ? null : () => disableDead(deprecated: {
              for (final item in viewModel.installed)
                if (item.deprecated && !item.paused) ?item.rule?.document.id,
            }),
            child: const Text('一键停用已下架来源'),
          ),
      ]),
      onReviewHttpsRepository: (value) => unawaited(reviewHttps(value)),
      onPickDirectRuleFiles: () => unawaited(repoPickDirectRuleFiles()),
      onPasteDirectRuleText: () => unawaited(repoPasteDirectRuleText()),
      onRefreshRepository: (id) => unawaited(refreshRepository(id)),
      onToggleRepositoryEnabled: (id, enabled) =>
          unawaited(toggleRepository(id, enabled)),
      onRemoveRepository: (id, action) =>
          unawaited(removeRepository(id, action)),
      onRollbackRepository: (id) => unawaited(rollbackRepository(id)),
      onPreviewSelection: (request) => unawaited(runPreviewSelection(request)),
      onRetryInstallFailed: (entry) => unawaited(retryPreviewFailure(entry)),
      onConfirmInstallPreview: () => unawaited(confirmInstallPreview()),
      onCancelInstallPreview: () => unawaited(cancelInstallPreview()),
      onPauseAllInstalled: () => unawaited(pauseAll(true)),
      onResumeAllInstalled: () => unawaited(pauseAll(false)),
      onUpdateAllInstalled: () => unawaited(updateAllInstalled()),
      onToggleCollectionPaused: (repoId, collectionId, paused) =>
          unawaited(toggleCollectionPaused(repoId, collectionId, paused)),
      onUpdateCollection: (repoId, collectionId) =>
          unawaited(updateCollection(repoId, collectionId)),
      onToggleInstalledPaused: (ref, paused) =>
          unawaited(toggleItemPaused(ref, paused)),
      onOverrideInstalled: (ref) => unawaited(overrideItem(ref)),
      onMoveInstalled: repoBusy || healthToken != null
          ? null
          : (ref, toIndex) => unawaited(moveItem(ref, toIndex)),
      onOpenShare: () => unawaited(_openShare()),
      onExportShare: () => unawaited(_openShare()),
      onRetryNetwork: () => unawaited(retryNetwork()),
      onAddSourceAndContinue: _addSourceAndContinue,
      onCancelMissingSource: _cancelMissingSource,
      onCancelLoading: repoCancellation == null
          ? null
          : () => unawaited(cancelLoading()),
      onContinueResult: () => unawaited(continueFromResult()),
      onDismissResult: () => unawaited(dismissResult()),
    );
  }
}
