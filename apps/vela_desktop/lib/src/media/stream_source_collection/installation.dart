import '../stream_repository_index.dart';

import 'snapshot.dart';
import 'update_preview.dart';
import 'validation.dart';

final class StreamSourceAuthorizationSummary {
  StreamSourceAuthorizationSummary({
    required this.repositoryId,
    required this.upstreamId,
    required this.origin,
    required this.indexDigest,
    required Set<String> allowedDomains,
    required Map<String, String> ruleDigests,
  }) : allowedDomains = Set<String>.unmodifiable(
         _normalizeAuthorizedDomains(allowedDomains),
       ),
       ruleDigests = Map<String, String>.unmodifiable(ruleDigests);

  final String repositoryId;
  final String upstreamId;
  final String origin;
  final String indexDigest;
  final Set<String> allowedDomains;
  final Map<String, String> ruleDigests;

  Map<String, Object?> toJson() => <String, Object?>{
    'repositoryId': repositoryId,
    'upstreamId': upstreamId,
    'origin': origin,
    'indexDigest': indexDigest,
    'allowedDomains': allowedDomains.toList()..sort(),
    'ruleDigests': ruleDigests,
  };

  @override
  String toString() =>
      'StreamSourceAuthorizationSummary($repositoryId, $indexDigest)';
}

StreamSourceAuthorizationSummary createSourceAuthorizationSummary({
  required String repositoryId,
  required String upstreamId,
  required String origin,
  required String indexDigest,
  required Set<String> allowedDomains,
  required Map<String, String> ruleDigests,
}) {
  final cleanRepositoryId = requireText(
    repositoryId,
    code: 'invalid_repository_id',
    message: '仓库标识无效',
  );
  if (!validLocalId(cleanRepositoryId)) {
    throw const StreamSourceCollectionException(
      'invalid_repository_id',
      '仓库标识无效',
    );
  }
  final cleanUpstreamId = requireText(
    upstreamId,
    code: 'invalid_upstream_id',
    message: '上游仓库标识无效',
  );
  final cleanOrigin = _normalizeOrigin(origin);
  final cleanIndexDigest = _requireDigest(indexDigest);
  final domains = _normalizeAuthorizedDomains(allowedDomains);
  final digests = <String, String>{};
  for (final entry in ruleDigests.entries) {
    final key = requireText(
      entry.key,
      code: 'invalid_argument',
      message: '规则摘要键无效',
      maxLength: 256,
    );
    digests[key] = _requireDigest(entry.value);
  }
  return StreamSourceAuthorizationSummary(
    repositoryId: cleanRepositoryId,
    upstreamId: cleanUpstreamId,
    origin: cleanOrigin,
    indexDigest: cleanIndexDigest,
    allowedDomains: domains,
    ruleDigests: digests,
  );
}

String _normalizeOrigin(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > 256) {
    throw const StreamSourceCollectionException(
      'invalid_source_origin',
      '仓库来源域无效',
    );
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null ||
      (uri.scheme != 'https' && uri.scheme != 'http') ||
      uri.host.isEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.userInfo.isNotEmpty ||
      (uri.path.isNotEmpty && uri.path != '/')) {
    throw const StreamSourceCollectionException(
      'invalid_source_origin',
      '仓库来源域无效',
    );
  }
  return uri.origin;
}

String _requireDigest(String raw) {
  final value = raw.trim().toLowerCase();
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(value)) {
    throw const StreamSourceCollectionException('invalid_argument', '摘要格式无效');
  }
  return value;
}

Set<String> _normalizeAuthorizedDomains(Iterable<String> domains) {
  final result = <String>{};
  for (final raw in domains) {
    final value = raw.trim().toLowerCase();
    if (value.isEmpty ||
        value.length > 253 ||
        value.startsWith('.') ||
        value.endsWith('.') ||
        value.contains('..') ||
        !RegExp(r'^(?:[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?|[0-9a-f:]+)$')
            .hasMatch(value)) {
      throw const StreamSourceCollectionException(
        'invalid_domain_set',
        '授权域集合无效',
      );
    }
    result.add(value);
  }
  return result;
}

String? _verifySummaryBinding({
  required StreamSourceAuthorizationSummary summary,
  required String repositoryId,
  required StreamSourceRepository repository,
  required StreamRepositoryIndexSnapshot index,
}) {
  if (summary.repositoryId != repositoryId) return 'cross_repo_takeover';
  if (repository.upstreamId == null ||
      repository.upstreamId != summary.upstreamId) {
    return 'cross_repo_takeover';
  }
  if (repository.sourceOrigin != null &&
      repository.sourceOrigin != summary.origin) {
    return 'origin_mismatch';
  }
  if (index.origin != summary.origin) return 'origin_mismatch';
  if (index.indexDigest != summary.indexDigest ||
      index.recomputeIndexDigest() != summary.indexDigest) {
    return 'digest_drift';
  }
  return null;
}

enum StreamSourceAuthorizationStatus {
  unreviewed('未核准');

  const StreamSourceAuthorizationStatus(this.label);
  final String label;
}

enum StreamSourceInstallPreviewKind {
  added,
  updated,
  removed,
  duplicate,
  conflict,
  failed,
  excluded,
}

final class StreamSourceInstallPreviewEntry {
  const StreamSourceInstallPreviewEntry({
    required this.kind,
    required this.name,
    this.version,
    this.message = '',
    this.permissionExpansion = false,
    this.retryable = false,
    this.preservesDisabled = false,
    this.domains = const <String>{},
    this.previousDomains = const <String>{},
    this.ruleDigest,
    this.reasonCode = '',
    this.selfDeclaredAuthor,
  });

  final StreamSourceInstallPreviewKind kind;
  final String name;
  final String? version;
  final String message;
  final bool permissionExpansion;
  final bool retryable;
  final bool preservesDisabled;
  final Set<String> domains;
  final Set<String> previousDomains;
  final String? ruleDigest;
  final String reasonCode;
  final String? selfDeclaredAuthor;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind.name,
    'name': name,
    if (version != null) 'version': version,
    'message': message,
    'permissionExpansion': permissionExpansion,
    'retryable': retryable,
    'preservesDisabled': preservesDisabled,
    'domains': domains.toList()..sort(),
    'previousDomains': previousDomains.toList()..sort(),
    if (ruleDigest != null) 'ruleDigest': ruleDigest,
    if (reasonCode.isNotEmpty) 'reasonCode': reasonCode,
    if (selfDeclaredAuthor != null && selfDeclaredAuthor!.isNotEmpty)
      'selfDeclaredAuthor': selfDeclaredAuthor,
  };
}

final class StreamSourceCollectionInstallPreview {
  StreamSourceCollectionInstallPreview({
    required this.repositoryId,
    required this.collectionId,
    required this.localRevision,
    required this.indexDigest,
    required this.origin,
    required this.bindingValid,
    required this.bindingCode,
    required this.bindingMessage,
    required this.permissionsConfirmedByUser,
    List<StreamSourceInstallPreviewEntry> entries =
        const <StreamSourceInstallPreviewEntry>[],
  }) : entries = List<StreamSourceInstallPreviewEntry>.unmodifiable(entries);

  final String repositoryId;
  final String collectionId;
  final int localRevision;
  final String indexDigest;
  final String origin;
  final bool bindingValid;
  final String bindingCode;
  final String bindingMessage;
  final bool permissionsConfirmedByUser;
  final List<StreamSourceInstallPreviewEntry> entries;

  StreamSourceAuthorizationStatus get authorizationStatus =>
      StreamSourceAuthorizationStatus.unreviewed;
  String get authorizationLabel => authorizationStatus.label;
  String get authorizationMessage => '来源未获 Vela 审核，作者信息为自述；请确认权限后安装';

  bool get hasChanges => entries.any(
    (entry) =>
        entry.kind == StreamSourceInstallPreviewKind.added ||
        entry.kind == StreamSourceInstallPreviewKind.updated ||
        entry.kind == StreamSourceInstallPreviewKind.removed,
  );

  bool get hasPermissionExpansion =>
      entries.any((entry) => entry.permissionExpansion);

  List<StreamSourceInstallPreviewEntry> get permissionExpansions =>
      List<StreamSourceInstallPreviewEntry>.unmodifiable(
        entries.where((entry) => entry.permissionExpansion),
      );

  List<StreamSourceInstallPreviewEntry> get excludedEntries =>
      List<StreamSourceInstallPreviewEntry>.unmodifiable(
        entries.where(
          (entry) =>
              entry.kind == StreamSourceInstallPreviewKind.excluded ||
              entry.kind == StreamSourceInstallPreviewKind.conflict,
        ),
      );

  List<StreamSourceInstallPreviewEntry> get retryableEntries =>
      List<StreamSourceInstallPreviewEntry>.unmodifiable(
        entries.where((entry) => entry.retryable),
      );

  List<StreamSourceInstallPreviewEntry> get installableEntries =>
      List<StreamSourceInstallPreviewEntry>.unmodifiable(
        entries.where(
          (entry) =>
              entry.kind == StreamSourceInstallPreviewKind.added ||
              entry.kind == StreamSourceInstallPreviewKind.updated ||
              entry.kind == StreamSourceInstallPreviewKind.removed,
        ),
      );

  bool get requiresPermissionConfirmation => entries.any(
    (entry) =>
        entry.kind == StreamSourceInstallPreviewKind.added ||
        entry.kind == StreamSourceInstallPreviewKind.updated,
  );

  bool get requiresConfirmation =>
      bindingValid &&
      requiresPermissionConfirmation &&
      !permissionsConfirmedByUser;

  bool get canInstall =>
      bindingValid &&
      installableEntries.isNotEmpty &&
      (!requiresPermissionConfirmation || permissionsConfirmedByUser);

  String get previewDigest => sha256Hex(
    canonicalJson(<String, Object?>{
      'repositoryId': repositoryId,
      'collectionId': collectionId,
      'localRevision': localRevision,
      'indexDigest': indexDigest,
      'origin': origin,
      'bindingValid': bindingValid,
      'bindingCode': bindingCode,
      'permissionsConfirmedByUser': permissionsConfirmedByUser,
      'entries': <Object?>[for (final entry in entries) entry.toJson()],
    }),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': 'vela.stream_source_install_preview.v1',
    'repositoryId': repositoryId,
    'collectionId': collectionId,
    'localRevision': localRevision,
    'indexDigest': indexDigest,
    'origin': origin,
    'authorizationStatus': authorizationStatus.name,
    'authorizationLabel': authorizationLabel,
    'authorizationMessage': authorizationMessage,
    'bindingValid': bindingValid,
    'bindingCode': bindingCode,
    'bindingMessage': bindingMessage,
    'permissionsConfirmedByUser': permissionsConfirmedByUser,
    'previewDigest': previewDigest,
    'entries': <Object?>[for (final entry in entries) entry.toJson()],
  };
}

StreamSourceCollectionInstallPreview confirmSourceCollectionInstallPermissions(
  StreamSourceCollectionInstallPreview preview, {
  required bool confirmed,
}) => StreamSourceCollectionInstallPreview(
  repositoryId: preview.repositoryId,
  collectionId: preview.collectionId,
  localRevision: preview.localRevision,
  indexDigest: preview.indexDigest,
  origin: preview.origin,
  bindingValid: preview.bindingValid,
  bindingCode: preview.bindingCode,
  bindingMessage: preview.bindingMessage,
  permissionsConfirmedByUser: confirmed,
  entries: preview.entries,
);

StreamSourceCollectionInstallPreview buildSourceCollectionInstallPreview(
  StreamSourceCollectionSnapshot snapshot, {
  required String repositoryId,
  required String collectionId,
  required StreamRepositoryIndexSnapshot index,
  required StreamRepositoryDownloadBatch downloads,
  required StreamSourceAuthorizationSummary authorization,
}) {
  StreamSourceCollectionInstallPreview build({
    required bool bindingValid,
    required String code,
    required String message,
    List<StreamSourceInstallPreviewEntry> entries =
        const <StreamSourceInstallPreviewEntry>[],
  }) => StreamSourceCollectionInstallPreview(
    repositoryId: repositoryId,
    collectionId: collectionId,
    localRevision: snapshot.revision,
    indexDigest: index.indexDigest,
    origin: index.origin,
    bindingValid: bindingValid,
    bindingCode: code,
    bindingMessage: message,
    permissionsConfirmedByUser: false,
    entries: entries,
  );

  final repository = snapshot.repositoryOrNull(repositoryId);
  final collection = repository?.collectionOrNull(collectionId);
  if (repository == null || collection == null) {
    return build(
      bindingValid: false,
      code: 'missing_target',
      message: '目标仓库或集合不存在',
    );
  }
  final r1Collection = resolveR1Collection(index, collection);
  if (r1Collection == null) {
    return build(
      bindingValid: false,
      code: 'missing_upstream_collection',
      message: '未找到对应的上游集合',
    );
  }
  final scopedResults = <StreamRepositoryRuleResult>[
    for (final result in downloads.results)
      if (result.entry.collection == r1Collection.name) result,
  ];
  final bindingIssue = _verifySummaryBinding(
    summary: authorization,
    repositoryId: repositoryId,
    repository: repository,
    index: index,
  );
  if (bindingIssue != null) {
    return build(
      bindingValid: false,
      code: bindingIssue,
      message: _bindingMessage(bindingIssue),
      entries: <StreamSourceInstallPreviewEntry>[
        for (final result in scopedResults)
          StreamSourceInstallPreviewEntry(
            kind: StreamSourceInstallPreviewKind.excluded,
            name: result.entry.name,
            version: result.entry.version,
            message: _bindingMessage(bindingIssue),
            reasonCode: bindingIssue,
            selfDeclaredAuthor: result.entry.author,
          ),
      ],
    );
  }

  final snapshotEntriesByName = <String, StreamRepositoryEntry>{};
  for (final entry in index.entries) {
    if (entry.collection != r1Collection.name) continue;
    snapshotEntriesByName[entry.name] = entry;
  }
  final existingByUpstream = <String, StreamSourceItem>{};
  for (final item in collection.items) {
    final upstream = item.upstreamId;
    if (upstream != null && upstream.isNotEmpty) {
      existingByUpstream.putIfAbsent(upstream, () => item);
    }
  }
  final entries = <StreamSourceInstallPreviewEntry>[];
  final incomingNames = <String>{};
  for (final result in scopedResults) {
    final entry = result.entry;
    incomingNames.add(entry.name);
    final snapshotEntry = snapshotEntriesByName[entry.name];
    if (snapshotEntry == null ||
        snapshotEntry.version != entry.version ||
        snapshotEntry.useNativePlayer != entry.useNativePlayer ||
        snapshotEntry.antiCrawlerEnabled != entry.antiCrawlerEnabled) {
      entries.add(
        StreamSourceInstallPreviewEntry(
          kind: StreamSourceInstallPreviewKind.excluded,
          name: entry.name,
          version: entry.version,
          message: '下载结果与索引快照不一致',
          reasonCode: 'stale_result',
        ),
      );
      continue;
    }
    if (result.status == StreamRepositoryRuleStatus.failed ||
        result.status == StreamRepositoryRuleStatus.notFetched) {
      entries.add(
        StreamSourceInstallPreviewEntry(
          kind: StreamSourceInstallPreviewKind.failed,
          name: entry.name,
          version: entry.version,
          message: result.message.isEmpty ? '规则下载失败' : result.message,
          retryable: true,
          reasonCode: result.code.isEmpty ? result.status.name : result.code,
        ),
      );
      continue;
    }
    if (result.status != StreamRepositoryRuleStatus.confirmed ||
        result.rule == null) {
      final retryable =
          result.status == StreamRepositoryRuleStatus.pendingConfirmation;
      final rawCode = result.code.isEmpty ? result.status.name : result.code;
      entries.add(
        StreamSourceInstallPreviewEntry(
          kind: retryable
              ? StreamSourceInstallPreviewKind.failed
              : StreamSourceInstallPreviewKind.excluded,
          name: entry.name,
          version: entry.version,
          message: result.message.isEmpty ? '规则尚未完成确认或不可用' : result.message,
          retryable: retryable,
          reasonCode: rawCode == 'digestMismatch' ? 'digest_drift' : rawCode,
        ),
      );
      continue;
    }
    final expectedDigest = authorization.ruleDigests[entry.key];
    final actualDigest = result.digest;
    if (expectedDigest == null ||
        actualDigest == null ||
        actualDigest.toLowerCase() != expectedDigest) {
      entries.add(
        StreamSourceInstallPreviewEntry(
          kind: StreamSourceInstallPreviewKind.excluded,
          name: entry.name,
          version: entry.version,
          message: '规则摘要与授权摘要不一致',
          reasonCode: 'digest_drift',
        ),
      );
      continue;
    }
    final pending = result.pending;
    if (pending != null &&
        (pending.indexDigest != index.indexDigest ||
            !pending.matchesDigest(expectedDigest) ||
            !StreamRepositoryLocation.isSameExactUri(
              index.location.ruleUriFor(entry.name),
              pending.ruleUri,
            ))) {
      entries.add(
        StreamSourceInstallPreviewEntry(
          kind: StreamSourceInstallPreviewKind.excluded,
          name: entry.name,
          version: entry.version,
          message: '规则摘要或来源与授权摘要不一致',
          reasonCode: 'digest_drift',
        ),
      );
      continue;
    }
    final document = result.rule!;
    if (document.declaredVersion != entry.version) {
      entries.add(
        StreamSourceInstallPreviewEntry(
          kind: StreamSourceInstallPreviewKind.excluded,
          name: entry.name,
          version: entry.version,
          message: '规则版本与索引声明不一致',
          reasonCode: 'version_mismatch',
        ),
      );
      continue;
    }
    final domains = extractRuleDomains(document);
    if (domains.isEmpty) {
      entries.add(
        StreamSourceInstallPreviewEntry(
          kind: StreamSourceInstallPreviewKind.excluded,
          name: entry.name,
          version: entry.version,
          message: '规则缺少可校验的域集合',
          reasonCode: 'missing_domains',
        ),
      );
      continue;
    }
    final unauthorizedDomains = domains.difference(
      authorization.allowedDomains,
    );
    if (unauthorizedDomains.isNotEmpty) {
      entries.add(
        StreamSourceInstallPreviewEntry(
          kind: StreamSourceInstallPreviewKind.excluded,
          name: entry.name,
          version: entry.version,
          message: '规则包含授权域集合之外的域名',
          domains: domains,
          reasonCode: 'domain_not_authorized',
        ),
      );
      continue;
    }
    final oldItem = existingByUpstream[entry.name];
    final block = snapshot.blockForIdentity(
      repositoryId: repositoryId,
      upstreamId: entry.name,
      itemId: oldItem?.itemId,
    );
    if (oldItem != null && (oldItem.isBlocked || block != null)) {
      entries.add(
        StreamSourceInstallPreviewEntry(
          kind: StreamSourceInstallPreviewKind.excluded,
          name: entry.name,
          version: entry.version,
          message: '已撤权或危险项不可复活',
          preservesDisabled: true,
          domains: domains,
          previousDomains: oldItem.permissions.domains,
          reasonCode: 'blocked_item',
        ),
      );
      continue;
    }
    final canonical = canonicalJson(document.toJson());
    final ruleDigest = sha256Hex(canonical);
    final permissions = StreamSourcePermissions(
      useNativePlayer: entry.useNativePlayer,
      antiCrawlerEnabled: entry.antiCrawlerEnabled,
      useWebview: document.payload['useWebview'] == true,
      domains: domains,
    );
    final permissionExpansion =
        oldItem != null && permissions.expandsComparedTo(oldItem.permissions);
    if (oldItem == null) {
      entries.add(
        StreamSourceInstallPreviewEntry(
          kind: StreamSourceInstallPreviewKind.added,
          name: entry.name,
          version: entry.version,
          message: '新增规则',
          domains: domains,
          ruleDigest: ruleDigest,
          reasonCode: 'added',
          selfDeclaredAuthor: entry.author,
        ),
      );
      continue;
    }
    final unchanged =
        oldItem.version == entry.version &&
        oldItem.ruleDigest == ruleDigest &&
        oldItem.useNativePlayer == entry.useNativePlayer &&
        oldItem.antiCrawlerEnabled == entry.antiCrawlerEnabled &&
        oldItem.author == (entry.author ?? '') &&
        oldItem.lastUpdate == (entry.lastUpdate ?? '') &&
        oldItem.permissions == permissions;
    entries.add(
      StreamSourceInstallPreviewEntry(
        kind: unchanged
            ? StreamSourceInstallPreviewKind.duplicate
            : StreamSourceInstallPreviewKind.updated,
        name: entry.name,
        version: entry.version,
        message: unchanged
            ? '已安装且内容一致'
            : (permissionExpansion ? '权限或域集合扩大，需要确认' : '规则更新'),
        permissionExpansion: permissionExpansion,
        preservesDisabled: !oldItem.enabled,
        domains: domains,
        previousDomains: oldItem.permissions.domains,
        ruleDigest: ruleDigest,
        reasonCode: unchanged ? 'duplicate' : 'updated',
        selfDeclaredAuthor: entry.author,
      ),
    );
  }
  final snapshotNames = snapshotEntriesByName.keys.toSet();
  for (final item in collection.items) {
    final upstream = item.upstreamId;
    if (upstream == null ||
        upstream.isEmpty ||
        snapshotNames.contains(upstream) ||
        incomingNames.contains(upstream)) {
      continue;
    }
    entries.add(
      StreamSourceInstallPreviewEntry(
        kind: StreamSourceInstallPreviewKind.removed,
        name: upstream,
        version: item.version,
        message: '规则已下架',
        preservesDisabled: !item.enabled,
        previousDomains: item.permissions.domains,
        ruleDigest: item.ruleDigest,
        reasonCode: 'delisted',
      ),
    );
  }
  for (final rejected in index.rejectedEntries) {
    if (rejected.collection != r1Collection.name) continue;
    entries.add(
      StreamSourceInstallPreviewEntry(
        kind: StreamSourceInstallPreviewKind.excluded,
        name: rejected.name ?? 'rejected-${rejected.sourceOrder}',
        message: rejected.message,
        reasonCode: rejected.code,
      ),
    );
  }
  return build(
    bindingValid: true,
    code: 'bound',
    message: '索引与规则摘要绑定有效；来源未获 Vela 审核，需用户确认权限',
    entries: entries,
  );
}

String _bindingMessage(String code) => switch (code) {
  'cross_repo_takeover' => '摘要不属于当前仓库',
  'origin_mismatch' => '仓库来源域与摘要不一致',
  'digest_drift' => '索引或规则摘要发生漂移',
  'missing_target' => '目标仓库或集合不存在',
  'missing_upstream_collection' => '未找到对应的上游集合',
  _ => '摘要绑定校验失败',
};
