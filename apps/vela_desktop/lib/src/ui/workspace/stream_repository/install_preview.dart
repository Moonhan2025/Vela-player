import 'dart:async';
import 'dart:convert';

import '../../../app/stream_play/management_index.dart';
import '../../../app/playback_orchestrator/index.dart' show StreamStorageRejected;
import '../stream_repository_view.dart';
import 'binding_state.dart';

mixin InstallPreviewActions on RepositoryBindingState {
  // --------------------------------------------------------------- preview

  Future<void> runPreviewSelection(
    StreamRepositorySelectionRequest request,
  ) async {
    if (repoBusy) return;
    final token = ++repoGeneration;
    final cancellation = StreamRequestCancellation();
    repoCancellation = cancellation;
    setState(() {
      repoBusy = true;
      repoLoadingStage = '正在下载并校验所选播放来源…';
      repoErrorMessage = null;
      repoPendingInstall = null;
      repoInstallPreview = null;
      repoInstallResult = null;
    });
    try {
      final grouped =
          <String, Map<String, List<StreamRepositoryCandidateRef>>>{};
      for (final ref in request.refs) {
        final collections = grouped.putIfAbsent(ref.repositoryId, () => {});
        collections.putIfAbsent(ref.collectionId, () => []).add(ref);
      }
      final groups = <GroupPreview>[];
      var totalBytes = 0;
      for (final repoEntry in grouped.entries) {
        final session = repoSessions[repoEntry.key];
        if (session == null) {
          finishBusy(error: '仓库索引尚未加载，请先手动刷新仓库。');
          return;
        }
        final completed = await withRepositoryClient(session.location, (client) async {
          for (final collectionEntry in repoEntry.value.entries) {
            final selected = collectionEntry.value;
            final selectedNames = selected.map((ref) => ref.name).toSet();
            final entries = session.index.entries.where((entry) =>
                session.collectionIds[entry.collection] == collectionEntry.key &&
                selectedNames.contains(entry.name)).toList();
            if (entries.isEmpty) {
              finishBusy(error: '所选条目与当前索引不匹配，请重新读取仓库。');
              return false;
            }
            final keys = entries.map((entry) => entry.key).toSet();
            final batch = await client.downloadRules(
              session.index,
              keys: keys,
              cancellation: cancellation,
            );
            if (repoDisposed || token != repoGeneration) return false;
            final resultsByKey = <String, StreamRepositoryRuleResult>{
              for (final result in batch.results) result.entry.key: result,
            };
            totalBytes += batch.totalBytes;
            final expectedDigests = <String, String>{
              for (final result in batch.results)
                if (result.digest != null) result.entry.key: result.digest!,
            };
            final confirmed = client.confirmBatch(
              session.index,
              batch,
              expectedDigests: expectedDigests,
            );
            final confirmedByKey = <String, StreamRepositoryRuleResult>{
              for (final result in confirmed.results) result.entry.key: result,
            };
            final selectionResults = <String, StreamRepositoryRuleResult>{
              for (final entry in entries)
                entry.key: confirmedByKey[entry.key] ?? resultsByKey[entry.key]!,
            };
            final ruleJsonByFile = _ruleJsonByFile(
              selectionResults,
              selectedNames,
            );
            final candidate = withShells(repoCollection, session);
            final preview = previewSourceUpdates(
              candidate,
              repositoryId: session.repositoryId,
              collectionId: collectionEntry.key,
              index: session.index,
              ruleJsonByFile: ruleJsonByFile,
            );
            if (!preview.indexReachable ||
                preview.updatesStopped ||
                preview.collectionPaused) {
              finishBusy(
                error: !preview.indexReachable
                    ? '仓库来源已失效，已停止更新。'
                    : preview.updatesStopped
                    ? '仓库已停用或停止更新，已停止更新。'
                    : '集合已暂停，已停止更新。',
              );
              return false;
            }
            final qualifiedNames = _qualifiedNamesFor(preview, selectedNames);
            final fingerprint = _previewFingerprint(preview, qualifiedNames);
            groups.add(
              GroupPreview(
                session: session,
                collectionId: collectionEntry.key,
                selectedNames: selectedNames,
                resultsByKey: selectionResults,
                expectedDigests: expectedDigests,
                fingerprint: fingerprint,
                qualifiedNames: qualifiedNames,
              ),
            );
          }
          return true;
        });
        if (!completed || repoDisposed || token != repoGeneration) return;
      }
      final pending = PendingInstall(
        baseSnapshotId: repoDocument?.snapshotId,
        groups: groups,
        viewPreview: _buildInstallPreviewModel(groups),
        downloadsBytes: totalBytes,
      );
      if (repoDisposed || token != repoGeneration) return;
      repoPendingInstall = pending;
      repoInstallPreview = pending.viewPreview;
      if (repoForcedTab != StreamRepositoryTab.discover && mounted) {
        setState(() => forceTab(StreamRepositoryTab.discover));
      }
      finishBusy(notice: '预览已生成，确认前不会写入配置。');
    } on StreamRepositoryException catch (error) {
      if (!repoDisposed && token == repoGeneration) {
        finishBusy(error: error.message.isEmpty ? '仓库请求失败' : error.message);
      }
    } catch (error) {
      if (!repoDisposed && token == repoGeneration) {
        finishBusy(
          error: error is StreamSourceCollectionException
              ? error.message
              : '预览失败，未写入配置。',
        );
      }
    }
  }

  Map<String, String> _ruleJsonByFile(
    Map<String, StreamRepositoryRuleResult> results,
    Set<String> selectedNames,
  ) {
    final map = <String, String>{};
    for (final result in results.values) {
      if (!selectedNames.contains(result.entry.name)) continue;
      final rule = result.rule;
      if (result.status != StreamRepositoryRuleStatus.confirmed ||
          rule == null) {
        continue;
      }
      map['${result.entry.name}.json'] = jsonEncode(rule.payload);
    }
    return map;
  }

  bool _isApplicableChangeKind(StreamSourceUpdateKind kind) =>
      kind == StreamSourceUpdateKind.added ||
      kind == StreamSourceUpdateKind.versionChanged ||
      kind == StreamSourceUpdateKind.contentChanged ||
      kind == StreamSourceUpdateKind.metadataChanged ||
      kind == StreamSourceUpdateKind.permissionExpanded;

  Set<String> _qualifiedNamesFor(
    StreamSourceUpdatePreview preview,
    Set<String> selectedNames,
  ) {
    final changesByKey = <String, StreamSourceUpdateChange>{
      for (final change in preview.changes) change.key: change,
    };
    final qualified = <String>{};
    for (final name in selectedNames) {
      final change = changesByKey[name];
      if (change != null &&
          change.canApply &&
          _isApplicableChangeKind(change.kind)) {
        qualified.add(name);
      }
    }
    return qualified;
  }

  String _previewFingerprint(
    StreamSourceUpdatePreview preview,
    Set<String> selectedNames, {
    int? baseRevision,
  }) {
    final changes = <String>[];
    for (final change in preview.changes) {
      if (!selectedNames.contains(change.key)) continue;
      final draftPermissions =
          change.draft?.permissions.toJson().toString() ?? '';
      changes.add(
        '${change.kind.name}:${change.key}:${change.oldItem?.version}:'
        '${change.newVersion}:${change.oldRuleDigest}:${change.newRuleDigest}:'
        '${change.permissionExpanded}:${change.canApply}:${change.reasonCode}:'
        '$draftPermissions',
      );
    }
    changes.sort();
    return '${preview.indexDigest}|${baseRevision ?? preview.localRevision}|'
        '${preview.indexReachable}|${preview.updatesStopped}|'
        '${preview.collectionPaused}|${changes.join('||')}';
  }

  StreamRepositoryPreview _buildInstallPreviewModel(List<GroupPreview> groups) {
    final entries = <StreamRepositoryPreviewEntry>[];
    for (final group in groups) {
      final session = group.session;
      final r1Collection = session.index.collections.firstWhere(
        (collection) =>
            session.collectionIds[collection.name] == group.collectionId,
        orElse: () => session.index.collections.first,
      );
      final candidate = withShells(repoCollection, session);
      final ruleJsonByFile = _ruleJsonByFile(
        group.resultsByKey,
        group.selectedNames,
      );
      final preview = previewSourceUpdates(
        candidate,
        repositoryId: session.repositoryId,
        collectionId: group.collectionId,
        index: session.index,
        ruleJsonByFile: ruleJsonByFile,
      );
      final byKey = <String, StreamSourceUpdateChange>{
        for (final change in preview.changes) change.key: change,
      };
      final collection = candidate.collectionOrNull(
        session.repositoryId,
        group.collectionId,
      );
      final existingByUpstream = <String, StreamSourceItem>{
        for (final item in collection?.items ?? const <StreamSourceItem>[])
          if (item.upstreamId != null) item.upstreamId!: item,
      };
      final resultsByName = <String, StreamRepositoryRuleResult>{
        for (final result in group.resultsByKey.values)
          result.entry.name: result,
      };
      for (final entry in session.index.entries) {
        if (entry.collection != r1Collection.name) continue;
        if (!group.selectedNames.contains(entry.name)) continue;
        final result = resultsByName[entry.name];
        if (result != null && !result.declarativeReady) {
          entries.add(StreamRepositoryPreviewEntry.rejected(
            name: entry.name, version: entry.version, status: result.status,
            diagnosticCode: result.code, httpStatusCode: result.statusCode,
            repositoryId: session.repositoryId, collectionId: group.collectionId,
            reason: result.status == StreamRepositoryRuleStatus.rejected ? result.message : null,
          ));
          continue;
        }
        final change = byKey[entry.name];
        if (change == null) {
          if (existingByUpstream.containsKey(entry.name)) {
            entries.add(
              StreamRepositoryPreviewEntry(
                kind: StreamRepositoryPreviewKind.duplicate,
                name: entry.name,
                version: entry.version,
                message: '已安装且内容一致',
                repositoryId: session.repositoryId,
                collectionId: group.collectionId,
                qualifiedOverride: false,
              ),
            );
          }
          continue;
        }
        final detail = result == null
            ? null
            : [
                result.status.label,
                if (result.message.trim().isNotEmpty) result.message.trim(),
              ].join(' · ');
        entries.add(
          _mapChange(
            session.repositoryId,
            group.collectionId,
            change,
            detail: detail,
          ),
        );
      }
      for (final change in preview.changes) {
        if (change.kind == StreamSourceUpdateKind.delisted) {
          entries.add(
            _mapChange(
              session.repositoryId,
              group.collectionId,
              change,
              overrideMessage: '播放来源已下架；不会随本次确认自动下架，请在已安装中单独处理',
            ),
          );
        }
      }
      for (final rejected in session.index.rejectedEntries) {
        if (rejected.collection != r1Collection.name) continue;
        final message = rejected.message.trim().isEmpty
            ? '无法读取这条规则'
            : rejected.message.trim();
        entries.add(
          StreamRepositoryPreviewEntry(
            kind: rejected.code == 'duplicateEntry'
                ? StreamRepositoryPreviewKind.conflict
                : StreamRepositoryPreviewKind.excluded,
            name: rejected.name ?? 'rejected-${rejected.sourceOrder}',
            message: message,
            repositoryId: session.repositoryId,
            collectionId: group.collectionId,
            qualifiedOverride: false,
          ),
        );
      }
    }
    return StreamRepositoryPreview(entries: entries);
  }

  StreamRepositoryPreviewEntry _mapChange(
    String repositoryId,
    String collectionId,
    StreamSourceUpdateChange change, {
    String? detail,
    String? overrideMessage,
  }) {
    final kind = switch (change.kind) {
      StreamSourceUpdateKind.added => StreamRepositoryPreviewKind.added,
      StreamSourceUpdateKind.versionChanged ||
      StreamSourceUpdateKind.contentChanged ||
      StreamSourceUpdateKind.metadataChanged ||
      StreamSourceUpdateKind.permissionExpanded =>
        StreamRepositoryPreviewKind.updated,
      StreamSourceUpdateKind.delisted => StreamRepositoryPreviewKind.removed,
      StreamSourceUpdateKind.lost ||
      StreamSourceUpdateKind.invalid => StreamRepositoryPreviewKind.excluded,
      StreamSourceUpdateKind.dangerous ||
      StreamSourceUpdateKind.blocked => StreamRepositoryPreviewKind.excluded,
    };
    var message = overrideMessage ?? (change.kind == StreamSourceUpdateKind.lost
        ? '已拒绝 · 未取得有效规则正文' : change.reasonMessage);
    if (overrideMessage == null &&
        detail != null &&
        detail.trim().isNotEmpty &&
        detail.trim() != message.trim()) {
      message = message.trim().isEmpty
          ? detail.trim()
          : '${message.trim()}：${detail.trim()}';
    }
    return StreamRepositoryPreviewEntry(
      kind: kind,
      name: change.upstreamId,
      version: change.newVersion ?? change.oldVersion,
      message: message,
      permissionExpansion: change.permissionExpanded,
      diagnosticCode: change.reasonCode,
      repositoryId: repositoryId,
      collectionId: collectionId,
      qualifiedOverride:
          change.canApply && _isApplicableChangeKind(change.kind),
    );
  }

  Future<void> retryPreviewFailure(StreamRepositoryPreviewEntry entry) async {
    final pending = repoPendingInstall;
    if (pending == null || repoBusy) return;
    if (entry.qualified || !entry.isRetryable ||
        !pending.viewPreview.entries.contains(entry)) {
      return;
    }
    final repoId = entry.repositoryId;
    final collectionId = entry.collectionId;
    if (repoId == null || collectionId == null) return;
    final group = pending.groups
        .where(
          (g) =>
              g.session.repositoryId == repoId &&
              g.collectionId == collectionId,
        )
        .firstOrNull;
    if (group == null) return;
    final stored = group.resultsByKey.values
        .where((result) => result.entry.name == entry.name)
        .firstOrNull;
    if (stored == null || stored.status != StreamRepositoryRuleStatus.failed ||
        stored.code != entry.diagnosticCode || stored.statusCode != entry.httpStatusCode) {
      return;
    }
    final storedKey = stored.entry.key;
    final token = repoGeneration;
    final cancellation = StreamRequestCancellation();
    repoCancellation = cancellation;
    setState(() {
      repoBusy = true;
      repoLoadingStage = '正在重试失败项…';
      repoErrorMessage = null;
    });
    try {
      await withRepositoryClient(group.session.location, (client) async {
        final result = await client.retryEntry(
          group.session.index,
          storedKey,
          cancellation: cancellation,
        );
        if (repoDisposed || token != repoGeneration) return;
        final updatedResults = Map<String, StreamRepositoryRuleResult>.from(
          group.resultsByKey,
        );
        updatedResults[result.entry.key] = result;
        final updatedDigests = Map<String, String>.from(group.expectedDigests);
        if (result.digest != null) {
          updatedDigests[result.entry.key] = result.digest!;
        }
        final batch = StreamRepositoryDownloadBatch(
          results: updatedResults.values.toList(growable: false),
        );
        final confirmed = client.confirmBatch(
          group.session.index,
          batch,
          expectedDigests: updatedDigests,
        );
        final confirmedByKey = <String, StreamRepositoryRuleResult>{
          for (final item in confirmed.results) item.entry.key: item,
        };
        for (final item in updatedResults.entries) {
          final replacement = confirmedByKey[item.key];
          if (replacement != null) updatedResults[item.key] = replacement;
        }
        final ruleJsonByFile = _ruleJsonByFile(
          updatedResults,
          group.selectedNames,
        );
        final candidate = withShells(repoCollection, group.session);
        final preview = previewSourceUpdates(
          candidate,
          repositoryId: group.session.repositoryId,
          collectionId: group.collectionId,
          index: group.session.index,
          ruleJsonByFile: ruleJsonByFile,
        );
        if (!preview.indexReachable ||
            preview.updatesStopped ||
            preview.collectionPaused) {
          finishBusy(error: '仓库或集合状态已失效，已停止更新。');
          return;
        }
        final qualifiedNames = _qualifiedNamesFor(preview, group.selectedNames);
        group.qualifiedNames = qualifiedNames;
        group.fingerprint = _previewFingerprint(preview, qualifiedNames);
        final rebuiltGroups = pending.groups
            .map(
              (item) => identical(item, group)
                  ? GroupPreview(
                      session: group.session,
                      collectionId: group.collectionId,
                      selectedNames: group.selectedNames,
                      resultsByKey: updatedResults,
                      expectedDigests: updatedDigests,
                      fingerprint: group.fingerprint,
                      qualifiedNames: qualifiedNames,
                    )
                  : item,
            )
            .toList(growable: false);
        final nextPending = PendingInstall(
          baseSnapshotId: pending.baseSnapshotId,
          groups: rebuiltGroups,
          viewPreview: _buildInstallPreviewModel(rebuiltGroups),
          downloadsBytes: pending.downloadsBytes,
        );
        repoPendingInstall = nextPending;
        repoInstallPreview = nextPending.viewPreview;
        finishBusy(notice: '失败项已重试并重新预览。');
      });
    } on StreamRepositoryException catch (error) {
      if (!repoDisposed && token == repoGeneration) {
        finishBusy(error: error.message);
      }
    } catch (_) {
      if (!repoDisposed && token == repoGeneration) {
        finishBusy(error: '重试失败，未写入配置。');
      }
    }
  }

  Future<void> cancelInstallPreview() async {
    if (repoDisposed || repoBusy || repoPendingInstall == null) return;
    setState(() {
      repoPendingInstall = null;
      repoInstallPreview = null;
      repoInstallResult = null;
      repoContinueAfterSourceAdded = false;
      repoErrorMessage = null;
      repoNoticeMessage = '已取消预览，未写入任何更改。';
    });
  }

  Future<void> dismissResult() async {
    if (repoBusy) return;
    if (mounted) {
      setState(() {
        repoInstallResult = null;
        repoContinueAfterSourceAdded = false;
      });
    }
  }

  Future<void> continueFromResult() async {
    if (repoBusy) return;
    final result = repoInstallResult;
    if (result == null || !result.canContinue) return;
    setState(() {
      repoInstallResult = null;
    });
    if (repoContinueAfterSourceAdded) {
      repoContinueAfterSourceAdded = false;
      widget.onContinueOriginalIntent?.call();
    }
  }

  Future<void> confirmInstallPreview() async {
    final pending = repoPendingInstall;
    if (repoDisposed || pending == null || repoBusy) return;
    final previewSummary = pending.viewPreview;
    final token = ++repoGeneration;
    final cancellation = StreamRequestCancellation();
    repoCancellation = cancellation;
    setState(() {
      repoBusy = true;
      repoLoadingStage = '正在复核索引、权限与本地修订…';
      repoErrorMessage = null;
    });
    try {
      final latestDoc = await repoSnapshotBinding.read();
      if (repoDisposed || token != repoGeneration) return;
      final latestCollection =
          latestDoc?.aggregate.collection ?? repoCollection;
      for (final group in pending.groups) {
        final repo = latestCollection.repositoryOrNull(
          group.session.repositoryId,
        );
        if (repo == null) continue;
        final collection = repo.collectionOrNull(group.collectionId);
        if (!repo.enabled ||
            repo.updatesStopped ||
            repo.detached ||
            (collection != null && collection.paused)) {
          rejectPendingInstall('仓库或集合状态已失效，已停止更新。');
          return;
        }
      }
      if (latestDoc?.snapshotId != pending.baseSnapshotId) {
        rejectPendingInstall('播放来源配置已变化，请重新预览。');
        return;
      }
      if (!pending.groups.any((group) => group.qualifiedNames.isNotEmpty)) {
        rejectPendingInstall('没有可应用的合格播放来源，请重试失败项或取消。');
        return;
      }
      var evolving = latestCollection;
      Future<bool> recheck(
        GroupPreview group, StreamRepositoryClient client, int baseRevision,
      ) async {
        evolving = withShells(evolving, group.session);
        final currentRepo = evolving.repositoryOrNull(group.session.repositoryId);
        final currentCollection = currentRepo?.collectionOrNull(group.collectionId);
        if (currentRepo == null ||
            !currentRepo.enabled ||
            currentRepo.updatesStopped ||
            currentRepo.detached ||
            currentCollection == null ||
            currentCollection.paused) {
          rejectPendingInstall('仓库或集合状态已失效，已停止更新。');
          return false;
        }
        final latestIndex = await client.loadIndex(
          group.session.location.indexUri.toString(),
          cancellation: cancellation,
        );
        if (repoDisposed || token != repoGeneration) return false;
        if (latestIndex.indexDigest != group.session.index.indexDigest ||
            latestIndex.recomputeIndexDigest() !=
                group.session.index.indexDigest ||
            latestIndex.origin != group.session.index.origin) {
          rejectPendingInstall('索引正文已变化，请重新读取并预览。');
          return false;
        }
        final qualifiedNames = group.qualifiedNames;
        if (qualifiedNames.isEmpty) return true;
        final selectedEntries = latestIndex.entries.where((entry) =>
            group.session.collectionIds[entry.collection] == group.collectionId &&
            qualifiedNames.contains(entry.name)).toList();
        final foundNames = selectedEntries.map((entry) => entry.name).toSet();
        if (foundNames.length != qualifiedNames.length ||
            !foundNames.containsAll(qualifiedNames)) {
          rejectPendingInstall('选中的合格播放来源索引条目已变化，请重新预览。');
          return false;
        }
        final keys = selectedEntries.map((entry) => entry.key).toSet();
        final freshBatch = await client.downloadRules(
          latestIndex,
          keys: keys,
          cancellation: cancellation,
        );
        if (repoDisposed || token != repoGeneration) return false;
        final freshByKey = <String, StreamRepositoryRuleResult>{
          for (final result in freshBatch.results) result.entry.key: result,
        };
        final freshConfirmedResults = <String, StreamRepositoryRuleResult>{};
        final freshExpectedDigests = <String, String>{};
        for (final entry in selectedEntries) {
          final fresh = freshByKey[entry.key];
          if (fresh == null) {
            rejectPendingInstall('复核失败：未返回选中的播放来源正文，请重新预览。');
            return false;
          }
          if ((fresh.status != StreamRepositoryRuleStatus.pendingConfirmation &&
                  fresh.status != StreamRepositoryRuleStatus.confirmed) ||
              fresh.digest == null) {
            final detail = fresh.message.isEmpty ? '正文获取或校验失败' : fresh.message;
            rejectPendingInstall('复核失败：${entry.name} · $detail');
            return false;
          }
          final oldDigest = group.expectedDigests[entry.key];
          if (oldDigest != null &&
              oldDigest.toLowerCase() != fresh.digest!.toLowerCase()) {
            rejectPendingInstall('播放来源正文在预览后已变化，请重新预览。');
            return false;
          }
          freshExpectedDigests[entry.key] = fresh.digest!;
          freshConfirmedResults[entry.key] = fresh;
        }
        final rechecked = client.confirmBatch(
          latestIndex,
          freshBatch,
          expectedDigests: freshExpectedDigests,
        );
        final recheckedByKey = <String, StreamRepositoryRuleResult>{
          for (final result in rechecked.results) result.entry.key: result,
        };
        for (final entry in selectedEntries) {
          final result = recheckedByKey[entry.key];
          if (result == null ||
              result.status != StreamRepositoryRuleStatus.confirmed ||
              result.rule == null) {
            rejectPendingInstall('复核失败：选中播放来源正文未通过确认，请重新预览。');
            return false;
          }
          freshConfirmedResults[entry.key] = result;
        }
        final ruleJsonByFile = _ruleJsonByFile(freshConfirmedResults, qualifiedNames);
        if (ruleJsonByFile.length != qualifiedNames.length) {
          rejectPendingInstall('复核失败：选中播放来源正文不完整，请重新预览。');
          return false;
        }
        final freshPreview = previewSourceUpdates(
          evolving,
          repositoryId: group.session.repositoryId,
          collectionId: group.collectionId,
          index: latestIndex,
          ruleJsonByFile: ruleJsonByFile,
          onlyKeys: qualifiedNames,
        );
        if (!freshPreview.indexReachable ||
            freshPreview.updatesStopped ||
            freshPreview.collectionPaused) {
          rejectPendingInstall('仓库或集合状态已失效，已停止更新。');
          return false;
        }
        final freshFingerprint = _previewFingerprint(
          freshPreview, qualifiedNames, baseRevision: baseRevision,
        );
        if (freshFingerprint != group.fingerprint) {
          rejectPendingInstall('播放来源正文、权限或本地修订已变化，请重新预览。');
          return false;
        }
        final changesByKey = <String, StreamSourceUpdateChange>{
          for (final change in freshPreview.changes) change.key: change,
        };
        final applyKeys = <String>{};
        for (final name in qualifiedNames) {
          final change = changesByKey[name];
          if (change == null ||
              !change.canApply ||
              !_isApplicableChangeKind(change.kind)) {
            rejectPendingInstall('选中的合格播放来源已变化，请重新预览。');
            return false;
          }
          applyKeys.add(name);
        }
        if (applyKeys.isEmpty) {
          rejectPendingInstall('没有可应用的合格播放来源，请重试失败项或取消。');
          return false;
        }
        final ticket = createSourceUpdateTicket(
          freshPreview,
          selectedKeys: applyKeys,
          now: repoNow(),
          ttl: const Duration(minutes: 10),
        );
        final applyResult = applySourceUpdate(
          evolving,
          ticket,
          index: latestIndex,
          ruleJsonByFile: ruleJsonByFile,
          now: repoNow(),
        );
        if (!applyResult.applied) {
          rejectPendingInstall(applyResult.message);
          return false;
        }
        evolving = applyResult.snapshot;
        group.session.index = latestIndex;
        return true;
      }

      final bySession = <RepositoryRemoteSession, List<GroupPreview>>{};
      for (final group in pending.groups) {
        bySession.putIfAbsent(group.session, () => []).add(group);
      }
      for (final entry in bySession.entries) {
        // Earlier groups advance evolving, but all previews share the original base.
        final baseRevision = withShells(latestCollection, entry.key).revision;
        final completed = await withRepositoryClient(entry.key.location, (client) async {
          for (final group in entry.value) {
            final valid = await recheck(group, client, baseRevision);
            if (!valid || repoDisposed || token != repoGeneration) return false;
          }
          return true;
        });
        if (!completed || repoDisposed || token != repoGeneration) return;
      }
      if (repoDisposed || token != repoGeneration) return;
      final saved = await commitCollection(
        evolving,
        notice: '已应用所选更新。',
        preservePendingInstall: true,
        guardToken: token,
      );
      if (repoDisposed || token != repoGeneration || !saved || !mounted) return;
      final canContinue =
          repoContinueAfterSourceAdded &&
          widget.onContinueOriginalIntent != null;
      final appliedCount =
          previewSummary.countOf(StreamRepositoryPreviewKind.added) +
          previewSummary.countOf(StreamRepositoryPreviewKind.updated);
      final skippedCount = previewSummary.entries
          .where((entry) => !entry.qualified)
          .length;
      setState(() {
        clearPendingInstallState();
        repoBusy = false;
        repoLoadingStage = null;
        repoInstallResult = StreamRepositoryResult(
          title: '安装结果',
          message: canContinue
              ? skippedCount > 0
                    ? '已保存 $appliedCount 项合格播放来源；其余 $skippedCount 项未应用，可继续原请求，不会自动播放。'
                    : '已保存 $appliedCount 项合格播放来源；可继续原请求，不会自动播放。'
              : skippedCount > 0
              ? '已保存 $appliedCount 项合格播放来源；其余 $skippedCount 项未应用。'
              : '已保存 $appliedCount 项合格播放来源。',
          added: previewSummary.countOf(StreamRepositoryPreviewKind.added),
          updated: previewSummary.countOf(StreamRepositoryPreviewKind.updated),
          removed: 0,
          duplicate: previewSummary.countOf(
            StreamRepositoryPreviewKind.duplicate,
          ),
          conflict: previewSummary.countOf(
            StreamRepositoryPreviewKind.conflict,
          ),
          failed: previewSummary.summaryCount(StreamRepositoryPreviewKind.failed),
          excluded: previewSummary.summaryCount(
            StreamRepositoryPreviewKind.excluded,
          ),
          canContinue: canContinue,
        );
      });
    } on StreamRepositoryException catch (error) {
      if (!repoDisposed && token == repoGeneration) {
        rejectPendingInstall(error.message);
      }
    } catch (error) {
      if (!repoDisposed && token == repoGeneration) {
        rejectPendingInstall(
          error is StreamSourceCollectionException
              ? error.message
              : error is StreamStorageRejected
              ? error.message
              : '确认失败，请重新读取来源配置核实。',
        );
      }
    }
  }
}
