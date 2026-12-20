import 'snapshot.dart';
import 'validation.dart';

StreamSourceCollectionSnapshot addSourceRepository(
  StreamSourceCollectionSnapshot snapshot, {
  String? repositoryId,
  String? upstreamId,
  String? sourceOrigin,
  required String name,
  StreamSourceRepositoryKind kind = StreamSourceRepositoryKind.k1Index,
}) {
  final cleanName = requireText(
    name,
    code: 'invalid_repository_name',
    message: '仓库名称无效',
  );
  final existingIds = snapshot.repositories.map((r) => r.repositoryId).toSet();
  final id = repositoryId == null
      ? allocateLocalId(existingIds, 'repo')
      : requireText(
          repositoryId,
          code: 'invalid_repository_id',
          message: '仓库标识无效',
        );
  if (!validLocalId(id)) {
    throw const StreamSourceCollectionException(
      'invalid_repository_id',
      '仓库标识无效',
    );
  }
  if (existingIds.contains(id)) {
    throw const StreamSourceCollectionException(
      'duplicate_repository',
      '仓库标识已存在',
    );
  }
  final upstream = upstreamId == null
      ? null
      : requireText(
          upstreamId,
          code: 'invalid_upstream_id',
          message: '上游仓库标识无效',
        );
  final repository = StreamSourceRepository(
    repositoryId: id,
    upstreamId: upstream,
    sourceOrigin: sourceOrigin == null
        ? null
        : requireText(
            sourceOrigin,
            code: 'invalid_source_origin',
            message: '仓库来源域无效',
            maxLength: 256,
          ),
    name: cleanName,
    kind: kind,
    enabled: true,
    updatesStopped: false,
    detached: false,
  );
  return snapshot.copyWith(
    revision: snapshot.revision + 1,
    repositories: [...snapshot.repositories, repository],
  );
}

StreamSourceCollectionSnapshot addSourceCollection(
  StreamSourceCollectionSnapshot snapshot, {
  required String repositoryId,
  String? collectionId,
  String? upstreamId,
  required String name,
}) {
  final repository = snapshot.repositoryOrNull(repositoryId);
  if (repository == null) {
    throw const StreamSourceCollectionException('missing_repository', '仓库不存在');
  }
  final cleanName = requireText(
    name,
    code: 'invalid_collection_name',
    message: '集合名称无效',
  );
  final existingIds = repository.collections.map((c) => c.collectionId).toSet();
  final id = collectionId == null
      ? allocateLocalId(existingIds, 'collection')
      : requireText(
          collectionId,
          code: 'invalid_collection_id',
          message: '集合标识无效',
        );
  if (!validLocalId(id)) {
    throw const StreamSourceCollectionException(
      'invalid_collection_id',
      '集合标识无效',
    );
  }
  if (existingIds.contains(id)) {
    throw const StreamSourceCollectionException(
      'duplicate_collection',
      '集合标识已存在',
    );
  }
  final upstream = upstreamId == null
      ? null
      : requireText(
          upstreamId,
          code: 'invalid_upstream_id',
          message: '上游集合标识无效',
        );
  final collection = StreamSourceCollection(
    collectionId: id,
    upstreamId: upstream,
    name: cleanName,
    paused: false,
  );
  final updatedRepository = repository.copyWith(
    collections: [...repository.collections, collection],
  );
  return replaceRepository(snapshot, updatedRepository);
}

StreamSourceCollectionSnapshot importDirectSourceRule(
  StreamSourceCollectionSnapshot snapshot, {
  required String ruleJson,
  String? itemId,
  bool enabled = true,
}) {
  final result = parseRuleBody(
    ruleJson,
    entryUseNativePlayer: null,
    entryAntiCrawlerEnabled: null,
  );
  if (result.rule == null) {
    throw StreamSourceCollectionException(
      result.failedKind == StreamSourceUpdateKind.dangerous
          ? 'dangerous_rule'
          : 'invalid_rule',
      result.failedMessage ?? '规则正文无效',
    );
  }
  final rule = result.rule!;
  final existingIds = snapshot.directItems.map((i) => i.itemId).toSet();
  final id = itemId == null
      ? allocateLocalId(existingIds, 'direct')
      : requireText(itemId, code: 'invalid_item_id', message: '规则标识无效');
  if (!validLocalId(id)) {
    throw const StreamSourceCollectionException('invalid_item_id', '规则标识无效');
  }
  if (existingIds.contains(id)) {
    throw const StreamSourceCollectionException('duplicate_item', '规则标识已存在');
  }
  final payload = rule.document.payload;
  final permissions = StreamSourcePermissions(
    useNativePlayer: payload['useNativePlayer'] == true,
    antiCrawlerEnabled: payload['antiCrawlerEnabled'] == true,
    useWebview: payload['useWebview'] == true,
    domains: extractRuleDomains(rule.document),
  );
  final item = StreamSourceItem(
    itemId: id,
    upstreamId: null,
    name: rule.document.name,
    version: rule.document.declaredVersion ?? rule.document.version,
    useNativePlayer: permissions.useNativePlayer,
    antiCrawlerEnabled: permissions.antiCrawlerEnabled,
    author: rule.document.author ?? '',
    lastUpdate: '',
    enabled: enabled,
    safety: StreamSourceItemSafety.active,
    ruleJson: rule.ruleJson,
    ruleDigest: rule.digest,
    permissions: permissions,
  );
  return snapshot.copyWith(
    revision: snapshot.revision + 1,
    directItems: [...snapshot.directItems, item],
  );
}

StreamSourceCollectionSnapshot replaceRepository(
  StreamSourceCollectionSnapshot snapshot,
  StreamSourceRepository repository,
) {
  final repositories = <StreamSourceRepository>[
    for (final current in snapshot.repositories)
      if (current.repositoryId == repository.repositoryId)
        repository
      else
        current,
  ];
  return snapshot.copyWith(
    revision: snapshot.revision + 1,
    repositories: repositories,
  );
}

StreamSourceCollectionSnapshot setRepositoryUpdatesStopped(
  StreamSourceCollectionSnapshot snapshot,
  String repositoryId,
  bool stopped,
) {
  final repository = snapshot.repositoryOrNull(repositoryId);
  if (repository == null) {
    throw const StreamSourceCollectionException('missing_repository', '仓库不存在');
  }
  return replaceRepository(
    snapshot,
    repository.copyWith(updatesStopped: stopped),
  );
}

StreamSourceCollectionSnapshot setRepositoryEnabled(
  StreamSourceCollectionSnapshot snapshot,
  String repositoryId,
  bool enabled,
) {
  final repository = snapshot.repositoryOrNull(repositoryId);
  if (repository == null) {
    throw const StreamSourceCollectionException('missing_repository', '仓库不存在');
  }
  return replaceRepository(snapshot, repository.copyWith(enabled: enabled));
}

StreamSourceCollectionSnapshot setCollectionPaused(
  StreamSourceCollectionSnapshot snapshot,
  String repositoryId,
  String collectionId,
  bool paused,
) {
  final repository = snapshot.repositoryOrNull(repositoryId);
  final collection = repository?.collectionOrNull(collectionId);
  if (repository == null || collection == null) {
    throw const StreamSourceCollectionException('missing_collection', '集合不存在');
  }
  final updated = repository.copyWith(
    collections: <StreamSourceCollection>[
      for (final current in repository.collections)
        if (current.collectionId == collectionId)
          current.copyWith(paused: paused)
        else
          current,
    ],
  );
  return replaceRepository(snapshot, updated);
}

StreamSourceItem _requireItem(
  StreamSourceRepository repository,
  StreamSourceCollection collection,
  String itemId,
) {
  final item = collection.itemOrNull(itemId);
  if (item == null) {
    throw const StreamSourceCollectionException('unknown_item', '规则条目不存在');
  }
  return item;
}

StreamSourceCollectionSnapshot _replaceCollection(
  StreamSourceCollectionSnapshot snapshot,
  String repositoryId,
  StreamSourceCollection collection,
) {
  final repository = snapshot.repositoryOrNull(repositoryId);
  if (repository == null) {
    throw const StreamSourceCollectionException('missing_repository', '仓库不存在');
  }
  final updated = repository.copyWith(
    collections: <StreamSourceCollection>[
      for (final current in repository.collections)
        if (current.collectionId == collection.collectionId)
          collection
        else
          current,
    ],
  );
  return replaceRepository(snapshot, updated);
}

StreamSourceCollectionSnapshot setSourceItemEnabled(
  StreamSourceCollectionSnapshot snapshot,
  String repositoryId,
  String collectionId,
  String itemId,
  bool enabled,
) {
  final repository = snapshot.repositoryOrNull(repositoryId);
  final collection = repository?.collectionOrNull(collectionId);
  if (repository == null || collection == null) {
    throw const StreamSourceCollectionException('missing_collection', '集合不存在');
  }
  final item = _requireItem(repository, collection, itemId);
  final block = snapshot.blockForIdentity(
    repositoryId: repositoryId,
    upstreamId: item.upstreamId,
    itemId: item.itemId,
  );
  if (enabled && (item.isBlocked || block != null)) {
    throw const StreamSourceCollectionException(
      'blocked_item',
      '已撤权或危险项不可重新启用',
    );
  }
  final items = <StreamSourceItem>[
    for (final current in collection.items)
      if (current.itemId == itemId)
        current.copyWith(enabled: enabled)
      else
        current,
  ];
  return _replaceCollection(
    snapshot,
    repositoryId,
    collection.copyWith(items: items),
  );
}

StreamSourceCollectionSnapshot reorderSourceCollection(
  StreamSourceCollectionSnapshot snapshot,
  String repositoryId,
  String collectionId,
  List<String> orderedItemIds,
) {
  final repository = snapshot.repositoryOrNull(repositoryId);
  final collection = repository?.collectionOrNull(collectionId);
  if (repository == null || collection == null) {
    throw const StreamSourceCollectionException('missing_collection', '集合不存在');
  }
  final ids = collection.items.map((item) => item.itemId).toSet();
  final next = <String>[];
  for (final id in orderedItemIds) {
    if (!ids.contains(id)) {
      throw const StreamSourceCollectionException('unknown_item', '排序包含未知规则条目');
    }
    if (next.contains(id)) {
      throw const StreamSourceCollectionException(
        'duplicate_item',
        '排序包含重复规则条目',
      );
    }
    next.add(id);
  }
  for (final item in collection.items) {
    if (!next.contains(item.itemId)) next.add(item.itemId);
  }
  return _replaceCollection(
    snapshot,
    repositoryId,
    collection.copyWith(itemOrder: next),
  );
}

StreamSourceCollectionSnapshot setSourceItemPreferred(
  StreamSourceCollectionSnapshot snapshot,
  String repositoryId,
  String collectionId,
  String itemId,
  bool preferred,
) {
  final repository = snapshot.repositoryOrNull(repositoryId);
  final collection = repository?.collectionOrNull(collectionId);
  if (repository == null || collection == null) {
    throw const StreamSourceCollectionException('missing_collection', '集合不存在');
  }
  final item = _requireItem(repository, collection, itemId);
  final block = snapshot.blockForIdentity(
    repositoryId: repositoryId,
    upstreamId: item.upstreamId,
    itemId: item.itemId,
  );
  if (preferred && (item.isBlocked || block != null)) {
    throw const StreamSourceCollectionException(
      'blocked_item',
      '已撤权或危险项不可加入偏好',
    );
  }
  final next = <String>[...collection.preferredItemIds];
  if (preferred) {
    if (!next.contains(itemId)) next.add(itemId);
  } else {
    next.remove(itemId);
  }
  return _replaceCollection(
    snapshot,
    repositoryId,
    collection.copyWith(preferredItemIds: next),
  );
}

StreamSourceCollectionSnapshot blockSourceItem(
  StreamSourceCollectionSnapshot snapshot, {
  required String repositoryId,
  required String collectionId,
  required String itemId,
  required StreamSourceItemSafety safety,
  String reason = '',
}) {
  if (safety == StreamSourceItemSafety.active) {
    throw const StreamSourceCollectionException(
      'invalid_argument',
      '封锁状态必须为撤权或危险',
    );
  }
  final repository = snapshot.repositoryOrNull(repositoryId);
  final collection = repository?.collectionOrNull(collectionId);
  if (repository == null || collection == null) {
    throw const StreamSourceCollectionException('missing_collection', '集合不存在');
  }
  final item = _requireItem(repository, collection, itemId);
  final cleanReason = reason.trim();
  if (cleanReason.length > 128 || controlPattern.hasMatch(cleanReason)) {
    throw const StreamSourceCollectionException('invalid_argument', '封锁原因无效');
  }
  final record = StreamSourceBlockRecord(
    repositoryId: repositoryId,
    upstreamId: item.upstreamId,
    itemId: item.itemId,
    safety: safety,
    reason: cleanReason,
  );
  final blockKey = record.identityKey;
  final blocks = <StreamSourceBlockRecord>[
    for (final current in snapshot.blockRecords)
      if (current.identityKey != blockKey) current,
    record,
  ];
  final items = <StreamSourceItem>[
    for (final current in collection.items)
      if (current.itemId == itemId)
        current.copyWith(safety: safety, enabled: false)
      else
        current,
  ];
  final preferred = collection.preferredItemIds
      .where((id) => id != itemId)
      .toList(growable: false);
  final updatedCollection = collection.copyWith(
    items: items,
    preferredItemIds: preferred,
  );
  final updatedRepository = repository.copyWith(
    collections: <StreamSourceCollection>[
      for (final current in repository.collections)
        if (current.collectionId == collectionId)
          updatedCollection
        else
          current,
    ],
  );
  final repositories = <StreamSourceRepository>[
    for (final current in snapshot.repositories)
      if (current.repositoryId == repositoryId) updatedRepository else current,
  ];
  return snapshot.copyWith(
    revision: snapshot.revision + 1,
    repositories: repositories,
    blockRecords: blocks,
  );
}

List<StreamSourceItem> activeItemsInCollection(
  StreamSourceCollectionSnapshot snapshot,
  String repositoryId,
  String collectionId,
) {
  final repository = snapshot.repositoryOrNull(repositoryId);
  final collection = repository?.collectionOrNull(collectionId);
  if (repository == null ||
      collection == null ||
      !repository.enabled ||
      collection.paused) {
    return const <StreamSourceItem>[];
  }
  return List<StreamSourceItem>.unmodifiable(<StreamSourceItem>[
    for (final item in collection.orderedItems)
      if (item.enabled &&
          item.safety == StreamSourceItemSafety.active &&
          snapshot.blockForIdentity(
                repositoryId: repositoryId,
                upstreamId: item.upstreamId,
                itemId: item.itemId,
              ) ==
              null)
        item,
  ]);
}

List<StreamSourceItem> activeDirectItems(
  StreamSourceCollectionSnapshot snapshot,
) => List<StreamSourceItem>.unmodifiable(<StreamSourceItem>[
  for (final item in snapshot.directItems)
    if (item.enabled &&
        item.safety == StreamSourceItemSafety.active &&
        snapshot.blockForIdentity(
              repositoryId: null,
              upstreamId: item.upstreamId,
              itemId: item.itemId,
            ) ==
            null)
      item,
]);

bool isSourceItemActive(
  StreamSourceCollectionSnapshot snapshot,
  String repositoryId,
  String collectionId,
  String itemId,
) => activeItemsInCollection(
  snapshot,
  repositoryId,
  collectionId,
).any((item) => item.itemId == itemId);
