import '../stream_repository_index.dart';

import 'snapshot.dart';
import 'update_models.dart';
import 'validation.dart';

StreamSourcePermissions _permissionsForRule(
  ParsedRuleDocument rule, {
  required bool? useNativePlayer,
  required bool? antiCrawlerEnabled,
}) {
  final payload = rule.document.payload;
  return StreamSourcePermissions(
    useNativePlayer: useNativePlayer ?? payload['useNativePlayer'] == true,
    antiCrawlerEnabled:
        antiCrawlerEnabled ?? payload['antiCrawlerEnabled'] == true,
    useWebview: payload['useWebview'] == true,
    domains: extractRuleDomains(rule.document),
  );
}

StreamRepositoryCollection? resolveR1Collection(
  StreamRepositoryIndexSnapshot index,
  StreamSourceCollection collection,
) {
  final upstream = collection.upstreamId;
  if (upstream != null && upstream.isNotEmpty) {
    for (final candidate in index.collections) {
      if (candidate.name == upstream) return candidate;
    }
    return null;
  }
  if (index.collections.length == 1) return index.collections.single;
  return null;
}

StreamSourceUpdatePreview previewSourceUpdates(
  StreamSourceCollectionSnapshot snapshot, {
  required String repositoryId,
  required String collectionId,
  required StreamRepositoryIndexSnapshot index,
  required Map<String, String> ruleJsonByFile,
  Set<String>? onlyKeys,
}) {
  final repository = snapshot.repositoryOrNull(repositoryId);
  final collection = repository?.collectionOrNull(collectionId);
  if (repository == null) {
    throw const StreamSourceCollectionException('missing_repository', '仓库不存在');
  }
  if (collection == null) {
    throw const StreamSourceCollectionException('missing_collection', '集合不存在');
  }
  final indexDigest = index.indexDigest;
  if (index.recomputeIndexDigest() != indexDigest) {
    return StreamSourceUpdatePreview(
      repositoryId: repositoryId,
      collectionId: collectionId,
      localRevision: snapshot.revision,
      indexDigest: indexDigest,
      indexReachable: false,
      indexErrorCode: 'index_digest_mismatch',
      updatesStopped: false,
      collectionPaused: false,
      changes: const <StreamSourceUpdateChange>[],
    );
  }
  if (repository.sourceOrigin != null &&
      repository.sourceOrigin != index.origin) {
    return StreamSourceUpdatePreview(
      repositoryId: repositoryId,
      collectionId: collectionId,
      localRevision: snapshot.revision,
      indexDigest: indexDigest,
      indexReachable: false,
      indexErrorCode: 'origin_mismatch',
      updatesStopped: false,
      collectionPaused: false,
      changes: const <StreamSourceUpdateChange>[],
    );
  }
  final updatesStopped =
      repository.updatesStopped || repository.detached || !repository.enabled;
  final collectionPaused = collection.paused;
  if (updatesStopped || collectionPaused) {
    return StreamSourceUpdatePreview(
      repositoryId: repositoryId,
      collectionId: collectionId,
      localRevision: snapshot.revision,
      indexDigest: indexDigest,
      indexReachable: true,
      updatesStopped: updatesStopped,
      collectionPaused: collectionPaused,
      changes: const <StreamSourceUpdateChange>[],
    );
  }
  final r1Collection = resolveR1Collection(index, collection);
  if (r1Collection == null) {
    return StreamSourceUpdatePreview(
      repositoryId: repositoryId,
      collectionId: collectionId,
      localRevision: snapshot.revision,
      indexDigest: indexDigest,
      indexReachable: false,
      indexErrorCode: 'missing_upstream_collection',
      updatesStopped: false,
      collectionPaused: false,
      changes: const <StreamSourceUpdateChange>[],
    );
  }
  final entries = <StreamRepositoryEntry>[
    for (final entry in index.entries)
      if (entry.collection == r1Collection.name) entry,
  ];
  final rejectedEntries = <StreamRepositoryRejectedEntry>[
    for (final entry in index.rejectedEntries)
      if (entry.collection == r1Collection.name) entry,
  ];
  final existingByUpstream = <String, StreamSourceItem>{};
  for (final item in collection.items) {
    final upstream = item.upstreamId;
    if (upstream != null && upstream.isNotEmpty) {
      existingByUpstream.putIfAbsent(upstream, () => item);
    }
  }
  final changes = <StreamSourceUpdateChange>[];
  final incomingNames = <String>{};
  for (final entry in entries) {
    incomingNames.add(entry.name);
    final key = entry.name;
    final oldItem = existingByUpstream[key];
    final block = snapshot.blockForIdentity(
      repositoryId: repositoryId,
      upstreamId: key,
      itemId: oldItem?.itemId,
    );
    if (oldItem != null && (oldItem.isBlocked || block != null)) {
      changes.add(
        StreamSourceUpdateChange(
          kind: StreamSourceUpdateKind.blocked,
          key: key,
          upstreamId: key,
          oldItem: oldItem,
          permissionExpanded: false,
          sameVersionContentChanged: false,
          canApply: false,
          reasonCode: 'blocked_item',
          reasonMessage: '已撤权或危险项不可复活',
        ),
      );
      continue;
    }
    final body = ruleJsonByFile['${entry.name}.json'];
    if (body == null || body.trim().isEmpty) {
      changes.add(
        StreamSourceUpdateChange(
          kind: StreamSourceUpdateKind.lost,
          key: key,
          upstreamId: key,
          oldItem: oldItem,
          permissionExpanded: false,
          sameVersionContentChanged: false,
          canApply: false,
          reasonCode: 'lost_item',
          reasonMessage: '规则正文失联',
        ),
      );
      continue;
    }
    final parsed = parseRuleBody(
      body,
      entryUseNativePlayer: entry.useNativePlayer,
      entryAntiCrawlerEnabled: entry.antiCrawlerEnabled,
    );
    final rule = parsed.rule;
    if (rule == null) {
      changes.add(
        StreamSourceUpdateChange(
          kind: parsed.failedKind ?? StreamSourceUpdateKind.invalid,
          key: key,
          upstreamId: key,
          oldItem: oldItem,
          permissionExpanded: false,
          sameVersionContentChanged: false,
          canApply: false,
          reasonCode: parsed.failedCode ?? 'invalid_rule',
          reasonMessage: parsed.failedMessage ?? '规则正文无效',
        ),
      );
      continue;
    }
    if (rule.document.declaredVersion != entry.version) {
      changes.add(
        StreamSourceUpdateChange(
          kind: StreamSourceUpdateKind.invalid,
          key: key,
          upstreamId: key,
          oldItem: oldItem,
          permissionExpanded: false,
          sameVersionContentChanged: false,
          canApply: false,
          reasonCode: 'version_mismatch',
          reasonMessage: '规则版本与索引声明不一致',
        ),
      );
      continue;
    }
    final permissions = _permissionsForRule(
      rule,
      useNativePlayer: entry.useNativePlayer,
      antiCrawlerEnabled: entry.antiCrawlerEnabled,
    );
    final draft = StreamSourceItemDraft(
      name: entry.name,
      version: entry.version,
      useNativePlayer: entry.useNativePlayer,
      antiCrawlerEnabled: entry.antiCrawlerEnabled,
      author: entry.author ?? '',
      lastUpdate: entry.lastUpdate ?? '',
      ruleJson: rule.ruleJson,
      ruleDigest: rule.digest,
      permissions: permissions,
    );
    if (oldItem == null) {
      changes.add(
        StreamSourceUpdateChange(
          kind: StreamSourceUpdateKind.added,
          key: key,
          upstreamId: key,
          draft: draft,
          permissionExpanded: false,
          sameVersionContentChanged: false,
          canApply: true,
          reasonCode: 'added',
          reasonMessage: '新增规则',
        ),
      );
      continue;
    }
    final sameVersionContentChanged =
        oldItem.version == draft.version &&
        oldItem.ruleDigest != draft.ruleDigest;
    final versionChanged = oldItem.version != draft.version;
    final permissionExpanded = draft.permissions.expandsComparedTo(
      oldItem.permissions,
    );
    final permissionsChanged = draft.permissions != oldItem.permissions;
    final metadataChanged =
        oldItem.name != draft.name ||
        oldItem.useNativePlayer != draft.useNativePlayer ||
        oldItem.antiCrawlerEnabled != draft.antiCrawlerEnabled ||
        oldItem.author != draft.author ||
        oldItem.lastUpdate != draft.lastUpdate;
    final StreamSourceUpdateKind? kind;
    if (versionChanged) {
      kind = StreamSourceUpdateKind.versionChanged;
    } else if (sameVersionContentChanged) {
      kind = StreamSourceUpdateKind.contentChanged;
    } else if (permissionExpanded) {
      kind = StreamSourceUpdateKind.permissionExpanded;
    } else if (permissionsChanged || metadataChanged) {
      kind = StreamSourceUpdateKind.metadataChanged;
    } else {
      kind = null;
    }
    if (kind == null) continue;
    changes.add(
      StreamSourceUpdateChange(
        kind: kind,
        key: key,
        upstreamId: key,
        oldItem: oldItem,
        draft: draft,
        permissionExpanded: permissionExpanded,
        sameVersionContentChanged: sameVersionContentChanged,
        canApply: true,
        reasonCode: kind.name,
        reasonMessage: _changeKindMessage(kind),
      ),
    );
  }
  for (final rejected in rejectedEntries) {
    final baseKey = rejected.name ?? 'rejected-${rejected.sourceOrder}';
    final key = incomingNames.contains(baseKey)
        ? '$baseKey#rejected-${rejected.sourceOrder}'
        : baseKey;
    changes.add(
      StreamSourceUpdateChange(
        kind: StreamSourceUpdateKind.invalid,
        key: key,
        upstreamId: baseKey,
        oldItem: existingByUpstream[baseKey],
        permissionExpanded: false,
        sameVersionContentChanged: false,
        canApply: false,
        reasonCode: rejected.code,
        reasonMessage: rejected.message,
      ),
    );
  }
  for (final item in collection.items) {
    final upstream = item.upstreamId;
    if (upstream == null ||
        upstream.isEmpty ||
        incomingNames.contains(upstream)) {
      continue;
    }
    changes.add(
      StreamSourceUpdateChange(
        kind: StreamSourceUpdateKind.delisted,
        key: upstream,
        upstreamId: upstream,
        oldItem: item,
        permissionExpanded: false,
        sameVersionContentChanged: false,
        canApply: true,
        reasonCode: 'delisted',
        reasonMessage: '规则已下架',
      ),
    );
  }
  final filtered = onlyKeys == null
      ? changes
      : changes.where((change) => onlyKeys.contains(change.key)).toList();
  return StreamSourceUpdatePreview(
    repositoryId: repositoryId,
    collectionId: collectionId,
    localRevision: snapshot.revision,
    indexDigest: indexDigest,
    indexReachable: true,
    updatesStopped: false,
    collectionPaused: false,
    changes: filtered,
  );
}

String _changeKindMessage(StreamSourceUpdateKind kind) => switch (kind) {
  StreamSourceUpdateKind.added => '新增规则',
  StreamSourceUpdateKind.versionChanged => '版本更新',
  StreamSourceUpdateKind.contentChanged => '同版本正文变动',
  StreamSourceUpdateKind.metadataChanged => '元数据或权限变化',
  StreamSourceUpdateKind.permissionExpanded => '权限扩大',
  StreamSourceUpdateKind.delisted => '规则已下架',
  StreamSourceUpdateKind.lost => '规则正文失联',
  StreamSourceUpdateKind.invalid => '规则正文无效',
  StreamSourceUpdateKind.dangerous => '规则包含危险内容',
  StreamSourceUpdateKind.blocked => '已撤权或危险项',
};

Map<String, Object?> _changeDigestMap(StreamSourceUpdateChange change) {
  final oldItem = change.oldItem;
  final draft = change.draft;
  return <String, Object?>{
    'kind': change.kind.name,
    'key': change.key,
    'upstreamId': change.upstreamId,
    'old': oldItem == null
        ? null
        : <String, Object?>{
            'itemId': oldItem.itemId,
            'upstreamId': oldItem.upstreamId,
            'name': oldItem.name,
            'version': oldItem.version,
            'enabled': oldItem.enabled,
            'safety': oldItem.safety.name,
            'ruleDigest': oldItem.ruleDigest,
            'permissions': oldItem.permissions.toJson(),
          },
    'draft': draft?.toJson(),
    'canApply': change.canApply,
    'permissionExpanded': change.permissionExpanded,
    'sameVersionContentChanged': change.sameVersionContentChanged,
    'reasonCode': change.reasonCode,
  };
}

String computePreviewDigest(
  StreamSourceUpdatePreview preview,
  Iterable<String> selectedKeys,
) {
  final selected = selectedKeys.toSet();
  final changes =
      preview.changes.where((change) => selected.contains(change.key)).toList()
        ..sort((a, b) => a.key.compareTo(b.key));
  return sha256Hex(
    canonicalJson(<String, Object?>{
      'repositoryId': preview.repositoryId,
      'collectionId': preview.collectionId,
      'localRevision': preview.localRevision,
      'indexDigest': preview.indexDigest,
      'changes': <Object?>[
        for (final change in changes) _changeDigestMap(change),
      ],
    }),
  );
}

StreamSourceUpdateTicket createSourceUpdateTicket(
  StreamSourceUpdatePreview preview, {
  required Set<String> selectedKeys,
  required DateTime now,
  required Duration ttl,
}) {
  if (!preview.canCreateTicket) {
    throw const StreamSourceCollectionException(
      'preview_not_applicable',
      '当前更新预览不可确认',
    );
  }
  if (selectedKeys.isEmpty) {
    throw const StreamSourceCollectionException(
      'empty_selection',
      '请选择至少一个更新项',
    );
  }
  if (ttl <= Duration.zero) {
    throw const StreamSourceCollectionException(
      'invalid_ticket_ttl',
      '确认票据有效期无效',
    );
  }
  final byKey = <String, StreamSourceUpdateChange>{
    for (final change in preview.changes) change.key: change,
  };
  final bodyDigests = <String, String>{};
  final permissions = <String, StreamSourcePermissions>{};
  for (final key in selectedKeys) {
    final change = byKey[key];
    if (change == null || !change.canApply) {
      throw const StreamSourceCollectionException(
        'invalid_selection',
        '确认选择包含不可应用项',
      );
    }
    final draft = change.draft;
    if (draft != null) {
      bodyDigests[key] = draft.ruleDigest;
      permissions[key] = draft.permissions;
    }
  }
  final previewDigest = computePreviewDigest(preview, selectedKeys);
  final sortedKeys = selectedKeys.toList()..sort();
  final expiresAt = now.add(ttl);
  final ticketId = sha256Hex(
    '${preview.repositoryId}|${preview.collectionId}|${preview.localRevision}|'
    '${preview.indexDigest}|$previewDigest|${sortedKeys.join(',')}|'
    '${now.toUtc().microsecondsSinceEpoch}|${ttl.inMicroseconds}',
  );
  return StreamSourceUpdateTicket(
    ticketId: ticketId,
    repositoryId: preview.repositoryId,
    collectionId: preview.collectionId,
    localRevision: preview.localRevision,
    indexDigest: preview.indexDigest,
    issuedAt: now,
    expiresAt: expiresAt,
    selectedKeys: Set<String>.unmodifiable(selectedKeys),
    bodyDigests: Map<String, String>.unmodifiable(bodyDigests),
    permissions: Map<String, StreamSourcePermissions>.unmodifiable(permissions),
    previewDigest: previewDigest,
  );
}
