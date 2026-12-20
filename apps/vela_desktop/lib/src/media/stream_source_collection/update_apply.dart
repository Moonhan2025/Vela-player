import '../stream_repository_index.dart';

import 'operations.dart';
import 'snapshot.dart';
import 'update_models.dart';
import 'update_preview.dart';
import 'validation.dart';

String _changeRejectionCode(StreamSourceUpdateChange change) =>
    switch (change.kind) {
      StreamSourceUpdateKind.blocked => 'blocked_item',
      StreamSourceUpdateKind.lost => 'lost_item',
      StreamSourceUpdateKind.invalid => 'invalid_item',
      StreamSourceUpdateKind.dangerous => 'dangerous_item',
      _ => change.reasonCode,
    };

String _applyRejectionMessage(String code) => switch (code) {
  'stale_revision' => '本地修订已变化，请重新检查更新',
  'ticket_expired' => '确认票据已过期',
  'index_changed' => '索引正文已变化，请重新检查',
  'missing_target' => '目标仓库或集合不存在',
  'updates_stopped' => '仓库已停更或停用',
  'collection_paused' => '集合已暂停',
  'permission_changed' => '规则权限与确认票据不一致',
  'body_changed' => '规则正文与确认票据不一致',
  'blocked_item' => '已撤权或危险项不可复活',
  'lost_item' => '规则正文失联，无法应用',
  'invalid_item' => '规则正文无效，无法应用',
  'dangerous_item' => '规则包含危险内容，无法应用',
  'stale_preview' => '更新预览已变化，请重新确认',
  'missing_change' => '所选更新项已不存在',
  'origin_changed' => '仓库来源域已变化，请重新确认',
  _ => '更新未通过校验',
};

StreamSourceApplyResult applySourceUpdate(
  StreamSourceCollectionSnapshot snapshot,
  StreamSourceUpdateTicket ticket, {
  required StreamRepositoryIndexSnapshot index,
  required Map<String, String> ruleJsonByFile,
  required DateTime now,
}) {
  StreamSourceApplyResult reject(
    String code,
    String message, {
    Set<String> failedKeys = const <String>{},
  }) => StreamSourceApplyResult(
    applied: false,
    snapshot: snapshot,
    appliedKeys: const <String>{},
    failedKeys: Set<String>.unmodifiable(failedKeys),
    code: code,
    message: message,
  );

  if (snapshot.revision != ticket.localRevision) {
    return reject('stale_revision', _applyRejectionMessage('stale_revision'));
  }
  if (!now.isBefore(ticket.expiresAt)) {
    return reject('ticket_expired', _applyRejectionMessage('ticket_expired'));
  }
  final repository = snapshot.repositoryOrNull(ticket.repositoryId);
  final collection = repository?.collectionOrNull(ticket.collectionId);
  if (repository == null || collection == null) {
    return reject('missing_target', _applyRejectionMessage('missing_target'));
  }
  if (repository.updatesStopped || repository.detached || !repository.enabled) {
    return reject('updates_stopped', _applyRejectionMessage('updates_stopped'));
  }
  if (collection.paused) {
    return reject(
      'collection_paused',
      _applyRejectionMessage('collection_paused'),
    );
  }
  if (index.recomputeIndexDigest() != ticket.indexDigest ||
      index.indexDigest != ticket.indexDigest) {
    return reject('index_changed', _applyRejectionMessage('index_changed'));
  }
  if (repository.sourceOrigin != null &&
      repository.sourceOrigin != index.origin) {
    return reject('origin_changed', '仓库来源域与确认票据不一致');
  }
  final fresh = previewSourceUpdates(
    snapshot,
    repositoryId: ticket.repositoryId,
    collectionId: ticket.collectionId,
    index: index,
    ruleJsonByFile: ruleJsonByFile,
    onlyKeys: ticket.selectedKeys,
  );
  if (!fresh.indexReachable) {
    return reject('index_changed', _applyRejectionMessage('index_changed'));
  }
  if (fresh.updatesStopped) {
    return reject('updates_stopped', _applyRejectionMessage('updates_stopped'));
  }
  if (fresh.collectionPaused) {
    return reject(
      'collection_paused',
      _applyRejectionMessage('collection_paused'),
    );
  }
  final byKey = <String, StreamSourceUpdateChange>{
    for (final change in fresh.changes) change.key: change,
  };
  final sortedKeys = ticket.selectedKeys.toList()..sort();
  final failedReasons = <String, String>{};
  for (final key in sortedKeys) {
    final change = byKey[key];
    if (change == null) {
      failedReasons[key] = 'missing_change';
      continue;
    }
    if (!change.canApply) {
      failedReasons[key] = _changeRejectionCode(change);
      continue;
    }
    final draft = change.draft;
    if (draft != null) {
      final expectedPermissions = ticket.permissions[key];
      if (expectedPermissions == null ||
          expectedPermissions != draft.permissions) {
        failedReasons[key] = 'permission_changed';
        continue;
      }
      final expectedDigest = ticket.bodyDigests[key];
      if (expectedDigest == null || expectedDigest != draft.ruleDigest) {
        failedReasons[key] = 'body_changed';
        continue;
      }
    }
  }
  if (failedReasons.isNotEmpty) {
    final failedKeys = failedReasons.keys.toSet();
    final firstKey = sortedKeys.firstWhere(failedReasons.containsKey);
    final code = failedReasons[firstKey]!;
    return reject(code, _applyRejectionMessage(code), failedKeys: failedKeys);
  }
  final freshDigest = computePreviewDigest(fresh, ticket.selectedKeys);
  if (freshDigest != ticket.previewDigest) {
    return reject(
      'stale_preview',
      _applyRejectionMessage('stale_preview'),
      failedKeys: ticket.selectedKeys,
    );
  }

  final items = List<StreamSourceItem>.from(collection.items);
  final order = List<String>.from(collection.itemOrder);
  final preferred = List<String>.from(collection.preferredItemIds);
  for (final change in fresh.changes) {
    if (!ticket.selectedKeys.contains(change.key)) continue;
    if (change.kind == StreamSourceUpdateKind.delisted) {
      final oldItem = change.oldItem;
      final index = items.indexWhere(
        (item) =>
            (oldItem != null && item.itemId == oldItem.itemId) ||
            item.upstreamId == change.key,
      );
      if (index >= 0) {
        final removedId = items[index].itemId;
        items.removeAt(index);
        order.removeWhere((id) => id == removedId);
        preferred.removeWhere((id) => id == removedId);
      }
      continue;
    }
    final draft = change.draft!;
    final existing = change.oldItem;
    if (existing != null) {
      final updated = StreamSourceItem(
        itemId: existing.itemId,
        upstreamId: change.upstreamId,
        name: draft.name,
        version: draft.version,
        useNativePlayer: draft.useNativePlayer,
        antiCrawlerEnabled: draft.antiCrawlerEnabled,
        author: draft.author,
        lastUpdate: draft.lastUpdate,
        enabled: existing.enabled,
        safety: StreamSourceItemSafety.active,
        ruleJson: draft.ruleJson,
        ruleDigest: draft.ruleDigest,
        permissions: draft.permissions,
      );
      final index = items.indexWhere((item) => item.itemId == existing.itemId);
      if (index >= 0) {
        items[index] = updated;
      } else {
        items.add(updated);
      }
      if (!order.contains(updated.itemId)) order.add(updated.itemId);
    } else {
      final newId = allocateLocalId(
        items.map((item) => item.itemId).toSet(),
        'item',
      );
      items.add(
        StreamSourceItem(
          itemId: newId,
          upstreamId: change.upstreamId,
          name: draft.name,
          version: draft.version,
          useNativePlayer: draft.useNativePlayer,
          antiCrawlerEnabled: draft.antiCrawlerEnabled,
          author: draft.author,
          lastUpdate: draft.lastUpdate,
          enabled: true,
          safety: StreamSourceItemSafety.active,
          ruleJson: draft.ruleJson,
          ruleDigest: draft.ruleDigest,
          permissions: draft.permissions,
        ),
      );
      order.add(newId);
    }
  }
  final itemIds = items.map((item) => item.itemId).toSet();
  final normalizedOrder = <String>[];
  for (final id in order) {
    if (itemIds.contains(id) && !normalizedOrder.contains(id)) {
      normalizedOrder.add(id);
    }
  }
  for (final item in items) {
    if (!normalizedOrder.contains(item.itemId)) {
      normalizedOrder.add(item.itemId);
    }
  }
  final activeIds = <String>{
    for (final item in items)
      if (item.safety == StreamSourceItemSafety.active) item.itemId,
  };
  final normalizedPreferred = <String>[];
  for (final id in preferred) {
    if (itemIds.contains(id) &&
        activeIds.contains(id) &&
        !normalizedPreferred.contains(id)) {
      normalizedPreferred.add(id);
    }
  }
  final updatedCollection = collection.copyWith(
    items: items,
    itemOrder: normalizedOrder,
    preferredItemIds: normalizedPreferred,
  );
  final updatedRepository = repository.copyWith(
    collections: <StreamSourceCollection>[
      for (final current in repository.collections)
        if (current.collectionId == collection.collectionId)
          updatedCollection
        else
          current,
    ],
    lastIndexDigest: ticket.indexDigest,
    sourceOrigin: index.origin,
    safeVersion: StreamSourceSafeVersion(
      savedAtRevision: snapshot.revision,
      indexDigest: repository.lastIndexDigest,
      collections: repository.collections,
    ),
  );
  final updatedSnapshot = snapshot.copyWith(
    revision: snapshot.revision + 1,
    repositories: <StreamSourceRepository>[
      for (final current in snapshot.repositories)
        if (current.repositoryId == repository.repositoryId)
          updatedRepository
        else
          current,
    ],
  );
  return StreamSourceApplyResult(
    applied: true,
    snapshot: updatedSnapshot,
    appliedKeys: Set<String>.unmodifiable(ticket.selectedKeys),
    failedKeys: const <String>{},
    code: 'applied',
    message: '已原子应用所选更新',
  );
}

StreamSourceRollbackResult rollbackSourceRepository(
  StreamSourceCollectionSnapshot snapshot, {
  required String repositoryId,
}) {
  final repository = snapshot.repositoryOrNull(repositoryId);
  if (repository == null) {
    return StreamSourceRollbackResult(
      applied: false,
      snapshot: snapshot,
      code: 'missing_repository',
      message: '仓库不存在',
    );
  }
  final safe = repository.safeVersion;
  if (safe == null) {
    return StreamSourceRollbackResult(
      applied: false,
      snapshot: snapshot,
      code: 'no_safe_version',
      message: '没有可回滚的上一安全版',
    );
  }
  final restoredCollections = <StreamSourceCollection>[];
  for (final collection in safe.collections) {
    final items = <StreamSourceItem>[];
    for (final item in collection.items) {
      final block = snapshot.blockForIdentity(
        repositoryId: repositoryId,
        upstreamId: item.upstreamId,
        itemId: item.itemId,
      );
      final safety = block?.safety ?? item.safety;
      items.add(
        item.copyWith(
          safety: safety,
          enabled: safety == StreamSourceItemSafety.active
              ? item.enabled
              : false,
        ),
      );
    }
    final activeIds = <String>{
      for (final item in items)
        if (item.safety == StreamSourceItemSafety.active) item.itemId,
    };
    final preferred = collection.preferredItemIds
        .where(activeIds.contains)
        .toList(growable: false);
    restoredCollections.add(
      collection.copyWith(items: items, preferredItemIds: preferred),
    );
  }
  final updatedRepository = repository.copyWith(
    collections: restoredCollections,
    lastIndexDigest: safe.indexDigest,
    safeVersion: StreamSourceSafeVersion(
      savedAtRevision: snapshot.revision,
      indexDigest: repository.lastIndexDigest,
      collections: repository.collections,
    ),
  );
  final updatedSnapshot = snapshot.copyWith(
    revision: snapshot.revision + 1,
    repositories: <StreamSourceRepository>[
      for (final current in snapshot.repositories)
        if (current.repositoryId == repositoryId)
          updatedRepository
        else
          current,
    ],
  );
  return StreamSourceRollbackResult(
    applied: true,
    snapshot: updatedSnapshot,
    code: 'rolled_back',
    message: '已回滚到上一安全版',
  );
}

StreamSourceCollectionSnapshot removeSourceRepository(
  StreamSourceCollectionSnapshot snapshot, {
  required String repositoryId,
  required StreamSourceRemovalChoice choice,
}) {
  final repository = snapshot.repositoryOrNull(repositoryId);
  if (repository == null) {
    throw const StreamSourceCollectionException('missing_repository', '仓库不存在');
  }
  switch (choice) {
    case StreamSourceRemovalChoice.keep:
      final kept = repository.copyWith(
        detached: true,
        updatesStopped: true,
        clearUpstreamId: true,
      );
      return replaceRepository(snapshot, kept);
    case StreamSourceRemovalChoice.disable:
      final disabled = repository.copyWith(
        enabled: false,
        updatesStopped: true,
      );
      return replaceRepository(snapshot, disabled);
    case StreamSourceRemovalChoice.removeInstalled:
      return snapshot.copyWith(
        revision: snapshot.revision + 1,
        repositories: <StreamSourceRepository>[
          for (final current in snapshot.repositories)
            if (current.repositoryId != repositoryId) current,
        ],
      );
  }
}
