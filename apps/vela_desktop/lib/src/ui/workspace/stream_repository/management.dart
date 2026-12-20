import 'dart:async';

// ignore: deprecated_member_use

import '../../../media/remote/auth/stream_transport.dart';
import '../../../media/stream_repository_index.dart';
import '../../../media/stream_source_collection.dart';
import '../stream_repository_view.dart';
import 'binding_state.dart';
import 'install_preview.dart';

mixin RepositoryManagement on RepositoryBindingState, InstallPreviewActions {
  // ------------------------------------------------------- repository mgmt

  Future<void> refreshRepository(String repositoryId) async {
    if (repoBusy) return;
    final repo = repoCollection.repositoryOrNull(repositoryId);
    if (repo == null) return;
    final raw = repo.upstreamId;
    if (raw == null || !raw.startsWith('https://')) {
      setState(() => repoErrorMessage = '该仓库没有可刷新的 HTTPS 地址。');
      return;
    }
    final StreamRepositoryLocation location;
    try {
      location = StreamRepositoryLocation.parse(raw);
    } on StreamRepositoryException catch (error) {
      setState(() => repoErrorMessage = error.message);
      return;
    }
    if (await confirmScope(<StreamRepositoryLocation>[location]) != true ||
        !mounted) {
      return;
    }
    await fetchRemote(location: location, repositoryId: repositoryId);
  }

  Future<void> toggleRepository(String id, bool enabled) async {
    if (repoBusy) return;
    try {
      var next = setRepositoryEnabled(repoCollection, id, enabled);
      if (enabled &&
          repoAggregate.workPreferences.containsKey('subscription.$id')) {
        next = setRepositoryUpdatesStopped(next, id, false);
      }
      await commitCollection(next, notice: enabled ? '已启用仓库。' : '已停用仓库。');
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => repoErrorMessage = error.message);
    }
  }

  Future<void> removeRepository(
    String id,
    StreamRepositoryRemovalAction action,
  ) async {
    if (repoBusy) return;
    final choice = switch (action) {
      StreamRepositoryRemovalAction.keepSources =>
        StreamSourceRemovalChoice.keep,
      StreamRepositoryRemovalAction.disableRepository =>
        StreamSourceRemovalChoice.disable,
      StreamRepositoryRemovalAction.removeSources =>
        StreamSourceRemovalChoice.removeInstalled,
    };
    try {
      final next = removeSourceRepository(
        repoCollection,
        repositoryId: id,
        choice: choice,
      );
      final deleting =
          action != StreamRepositoryRemovalAction.disableRepository;
      if (await commitCollection(
            next,
            preferences: deleting
                ? (Map.of(repoAggregate.workPreferences)
                    ..remove('subscription.$id'))
                : null,
            notice: '已处理仓库移除要求。',
          ) &&
          deleting) {
        setState(() {
          repoSessions.remove(id);
          repoStatus.remove(id);
          repoStatusMessage.remove(id);
        });
      }
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => repoErrorMessage = error.message);
    }
  }

  Future<void> rollbackRepository(String id) async {
    if (repoBusy) return;
    final result = rollbackSourceRepository(repoCollection, repositoryId: id);
    if (!result.applied) {
      if (mounted) setState(() => repoErrorMessage = result.message);
      return;
    }
    await commitCollection(result.snapshot, notice: result.message);
  }

  // ------------------------------------------------------ collection/items

  Future<void> toggleCollectionPaused(
    String repositoryId,
    String collectionId,
    bool paused,
  ) async {
    if (repoBusy) return;
    try {
      final next = setCollectionPaused(
        repoCollection,
        repositoryId,
        collectionId,
        paused,
      );
      await commitCollection(next, notice: paused ? '已暂停集合。' : '已恢复集合。');
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => repoErrorMessage = error.message);
    }
  }

  Future<void> pauseAll(bool paused) async {
    if (repoBusy) return;
    var next = repoCollection;
    var changed = false;
    try {
      for (final repo in repoCollection.repositories) {
        for (final collection in repo.collections) {
          if (collection.paused == paused) continue;
          next = setCollectionPaused(
            next,
            repo.repositoryId,
            collection.collectionId,
            paused,
          );
          changed = true;
        }
      }
      if (!changed) {
        setState(() => repoNoticeMessage = paused ? '所有集合已暂停。' : '所有集合已恢复。');
        return;
      }
      await commitCollection(next, notice: paused ? '已暂停全部集合。' : '已恢复全部集合。');
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => repoErrorMessage = error.message);
    }
  }

  Future<void> toggleItemPaused(
    StreamRepositoryItemRef ref,
    bool paused,
  ) async {
    if (repoBusy) return;
    try {
      final next = setSourceItemEnabled(
        repoCollection,
        ref.repositoryId,
        ref.collectionId,
        ref.itemId,
        !paused,
      );
      await commitCollection(next, notice: paused ? '已暂停单项。' : '已恢复单项。');
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => repoErrorMessage = error.message);
    }
  }

  Future<void> overrideItem(StreamRepositoryItemRef ref) async {
    if (repoBusy) return;
    final collection = repoCollection.collectionOrNull(
      ref.repositoryId,
      ref.collectionId,
    );
    final item = collection?.itemOrNull(ref.itemId);
    if (collection == null || item == null) return;
    final nextPreferred = !collection.preferredItemIds.contains(item.itemId);
    try {
      final next = setSourceItemPreferred(
        repoCollection,
        ref.repositoryId,
        ref.collectionId,
        ref.itemId,
        nextPreferred,
      );
      await commitCollection(
        next,
        notice: nextPreferred ? '已单项覆盖。' : '已取消单项覆盖。',
      );
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => repoErrorMessage = error.message);
    }
  }

  Future<void> moveItem(StreamRepositoryItemRef ref, int toIndex) async {
    if (repoBusy || healthToken != null) return;
    final collection = repoCollection.collectionOrNull(
      ref.repositoryId,
      ref.collectionId,
    );
    if (collection == null) return;
    final order = collection.orderedItems.map((item) => item.itemId).toList();
    final from = order.indexOf(ref.itemId);
    if (from < 0 || toIndex < 0 || toIndex >= order.length || from == toIndex) {
      return;
    }
    setState(() {
      repoBusy = true;
      repoLoadingStage = '正在保存排序…';
    });
    final id = order.removeAt(from);
    order.insert(toIndex, id);
    try {
      final next = reorderSourceCollection(
        repoCollection,
        ref.repositoryId,
        ref.collectionId,
        order,
      );
      await commitCollection(next, notice: '已保存排序。', orderOnly: true);
    } on StreamSourceCollectionException catch (error) {
      if (mounted) setState(() => repoErrorMessage = error.message);
    } finally {
      if (mounted) {
        setState(() {
          repoBusy = false;
          repoLoadingStage = null;
        });
      }
    }
  }

  Future<void> updateCollection(
    String repositoryId,
    String collectionId,
  ) async {
    if (repoBusy) return;
    final repo = repoCollection.repositoryOrNull(repositoryId);
    if (repo == null) return;
    final raw = repo.upstreamId;
    if (raw == null || !raw.startsWith('https://')) {
      setState(() => repoErrorMessage = '该集合所在仓库没有可刷新的 HTTPS 地址。');
      return;
    }
    final location = StreamRepositoryLocation.parse(raw);
    if (await confirmScope(<StreamRepositoryLocation>[location]) != true ||
        !mounted) {
      return;
    }
    await fetchRemote(location: location, repositoryId: repositoryId);
    if (!mounted ||
        repoBusy ||
        repoStatus[repositoryId] != StreamRepositoryStatus.ready) {
      return;
    }
    final session = repoSessions[repositoryId];
    if (session == null) return;
    final refs = <StreamRepositoryCandidateRef>[];
    for (final entry in session.index.entries) {
      if (session.collectionIds[entry.collection] != collectionId) continue;
      refs.add(
        StreamRepositoryCandidateRef(
          repositoryId: repositoryId,
          collectionId: collectionId,
          name: entry.name,
        ),
      );
    }
    if (refs.isNotEmpty) {
      finishBusy(); // clear previous fetch notice before preview
      await runPreviewSelection(StreamRepositorySelectionRequest(refs: refs));
    }
  }

  Future<void> updateAllInstalled() async {
    if (repoBusy) return;
    final targets =
        <({StreamRepositoryLocation location, String repositoryId})>[];
    for (final repo in repoCollection.repositories) {
      final raw = repo.upstreamId;
      if (!repo.enabled || raw == null || !raw.startsWith('https://')) continue;
      try {
        targets.add((
          location: StreamRepositoryLocation.parse(raw),
          repositoryId: repo.repositoryId,
        ));
      } on StreamRepositoryException {
        continue;
      }
    }
    if (targets.isEmpty) {
      setState(() => repoErrorMessage = '没有可更新的 HTTPS 仓库。');
      return;
    }
    if (await confirmScope(
              targets.map((item) => item.location).toList(),
              title: '确认批量更新访问范围',
            ) !=
            true ||
        !mounted) {
      return;
    }
    final token = ++repoGeneration;
    final cancellation = StreamRequestCancellation();
    repoCancellation = cancellation;
    setState(() {
      repoBusy = true;
      repoLoadingStage = '正在刷新全部仓库…';
      repoErrorMessage = null;
    });
    for (final target in targets) {
      await fetchRemote(
        location: target.location,
        repositoryId: target.repositoryId,
        cancelAfter: true,
        sharedCancellation: cancellation,
      );
      if (repoDisposed || token != repoGeneration) return;
    }
    repoCancellation = null;
    final refs = <StreamRepositoryCandidateRef>[];
    for (final target in targets) {
      if (repoStatus[target.repositoryId] != StreamRepositoryStatus.ready) {
        continue;
      }
      final session = repoSessions[target.repositoryId];
      if (session == null) continue;
      for (final entry in session.index.entries) {
        final collectionId = session.collectionIds[entry.collection];
        if (collectionId == null) continue;
        final item = repoCollection
            .collectionOrNull(target.repositoryId, collectionId)
            ?.items
            .where((candidate) => candidate.upstreamId == entry.name)
            .firstOrNull;
        if (item == null) continue;
        refs.add(
          StreamRepositoryCandidateRef(
            repositoryId: target.repositoryId,
            collectionId: collectionId,
            name: entry.name,
          ),
        );
      }
    }
    if (refs.isEmpty) {
      final failure = targets
          .where(
            (target) =>
                repoStatus[target.repositoryId] != StreamRepositoryStatus.ready,
          )
          .firstOrNull;
      finishBusy(
        error: repoStatusMessage[failure?.repositoryId] ?? '没有可更新的已安装来源。',
      );
      return;
    }
    finishBusy();
    await runPreviewSelection(StreamRepositorySelectionRequest(refs: refs));
  }

  Future<void> retryNetwork() async {
    final location = repoLastFailedLocation;
    final repoId = repoLastFailedRepositoryId;
    if (location == null) {
      repoNetworkFailure = false;
      if (mounted) setState(() {});
      return;
    }
    await fetchRemote(location: location, repositoryId: repoId);
  }
}
