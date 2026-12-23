import 'dart:convert';

import '../stream_rule_import.dart';

import 'validation.dart';

final class StreamSourcePermissions {
  StreamSourcePermissions({
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.useWebview,
    Set<String> domains = const <String>{},
  }) : domains = Set<String>.unmodifiable(
         domains.map((domain) => domain.toLowerCase()).toSet().toList()..sort(),
       );

  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final bool useWebview;
  final Set<String> domains;

  Set<StreamSourcePermission> get active => <StreamSourcePermission>{
    if (useNativePlayer) StreamSourcePermission.nativePlayer,
    if (antiCrawlerEnabled) StreamSourcePermission.antiCrawler,
    if (useWebview) StreamSourcePermission.webview,
  };

  bool expandsComparedTo(StreamSourcePermissions previous) =>
      active.any((permission) => !previous.active.contains(permission)) ||
      domains.any((domain) => !previous.domains.contains(domain));

  Map<String, Object?> toJson() => <String, Object?>{
    'useNativePlayer': useNativePlayer,
    'antiCrawlerEnabled': antiCrawlerEnabled,
    'useWebview': useWebview,
    'domains': domains.toList()..sort(),
  };

  @override
  bool operator ==(Object other) =>
      other is StreamSourcePermissions &&
      other.useNativePlayer == useNativePlayer &&
      other.antiCrawlerEnabled == antiCrawlerEnabled &&
      other.useWebview == useWebview &&
      other.domains.length == domains.length &&
      other.domains.containsAll(domains);

  @override
  int get hashCode {
    final sorted = domains.toList()..sort();
    return Object.hash(
      useNativePlayer,
      antiCrawlerEnabled,
      useWebview,
      Object.hashAll(sorted),
    );
  }
}

final class StreamSourceBlockRecord {
  const StreamSourceBlockRecord({
    required this.repositoryId,
    this.upstreamId,
    this.itemId,
    required this.safety,
    required this.reason,
  });

  final String? repositoryId;
  final String? upstreamId;
  final String? itemId;
  final StreamSourceItemSafety safety;
  final String reason;

  String get identityKey => sourceIdentityKey(repositoryId, upstreamId, itemId);

  Map<String, Object?> toJson() => <String, Object?>{
    if (repositoryId != null) 'repositoryId': repositoryId,
    if (upstreamId != null) 'upstreamId': upstreamId,
    if (itemId != null) 'itemId': itemId,
    'safety': safety.name,
    'reason': reason,
  };
}

final class StreamSourceItem {
  const StreamSourceItem({
    required this.itemId,
    this.upstreamId,
    required this.name,
    required this.version,
    required this.useNativePlayer,
    required this.antiCrawlerEnabled,
    required this.author,
    required this.lastUpdate,
    required this.enabled,
    required this.safety,
    required this.ruleJson,
    required this.ruleDigest,
    required this.permissions,
  });

  final String itemId;
  final String? upstreamId;
  final String name;
  final String version;
  final bool useNativePlayer;
  final bool antiCrawlerEnabled;
  final String author;
  final String lastUpdate;
  final bool enabled;
  final StreamSourceItemSafety safety;
  final String ruleJson;
  final String ruleDigest;
  final StreamSourcePermissions permissions;

  bool get isBlocked => safety != StreamSourceItemSafety.active;

  Map<String, Object?> toJson() => <String, Object?>{
    'itemId': itemId,
    if (upstreamId != null) 'upstreamId': upstreamId,
    'name': name,
    'version': version,
    'useNativePlayer': useNativePlayer,
    'antiCrawlerEnabled': antiCrawlerEnabled,
    'author': author,
    'lastUpdate': lastUpdate,
    'enabled': enabled,
    'safety': safety.name,
    'rule': jsonDecode(ruleJson),
    'ruleDigest': ruleDigest,
    'permissions': permissions.toJson(),
  };

  StreamSourceItem copyWith({
    String? name,
    String? version,
    bool? useNativePlayer,
    bool? antiCrawlerEnabled,
    String? author,
    String? lastUpdate,
    bool? enabled,
    StreamSourceItemSafety? safety,
    String? ruleJson,
    String? ruleDigest,
    StreamSourcePermissions? permissions,
  }) => StreamSourceItem(
    itemId: itemId,
    upstreamId: upstreamId,
    name: name ?? this.name,
    version: version ?? this.version,
    useNativePlayer: useNativePlayer ?? this.useNativePlayer,
    antiCrawlerEnabled: antiCrawlerEnabled ?? this.antiCrawlerEnabled,
    author: author ?? this.author,
    lastUpdate: lastUpdate ?? this.lastUpdate,
    enabled: enabled ?? this.enabled,
    safety: safety ?? this.safety,
    ruleJson: ruleJson ?? this.ruleJson,
    ruleDigest: ruleDigest ?? this.ruleDigest,
    permissions: permissions ?? this.permissions,
  );
}

final class StreamSourceCollection {
  StreamSourceCollection({
    required this.collectionId,
    this.upstreamId,
    required this.name,
    required this.paused,
    List<String> itemOrder = const <String>[],
    List<String> preferredItemIds = const <String>[],
    List<StreamSourceItem> items = const <StreamSourceItem>[],
  }) : itemOrder = List<String>.unmodifiable(itemOrder),
       preferredItemIds = List<String>.unmodifiable(preferredItemIds),
       items = List<StreamSourceItem>.unmodifiable(items);

  final String collectionId;
  final String? upstreamId;
  final String name;
  final bool paused;
  final List<String> itemOrder;
  final List<String> preferredItemIds;
  final List<StreamSourceItem> items;

  StreamSourceItem? itemOrNull(String itemId) {
    for (final item in items) {
      if (item.itemId == itemId) return item;
    }
    return null;
  }

  List<StreamSourceItem> get activeItems => items
      .where(
        (item) => item.enabled && item.safety == StreamSourceItemSafety.active,
      )
      .toList(growable: false);

  List<StreamSourceItem> get orderedItems {
    final byId = <String, StreamSourceItem>{
      for (final item in items) item.itemId: item,
    };
    final result = <StreamSourceItem>[];
    final seen = <String>{};
    for (final id in itemOrder) {
      final item = byId[id];
      if (item != null && seen.add(id)) result.add(item);
    }
    for (final item in items) {
      if (seen.add(item.itemId)) result.add(item);
    }
    return List<StreamSourceItem>.unmodifiable(result);
  }

  List<StreamSourceItem> get preferredItems {
    final byId = <String, StreamSourceItem>{
      for (final item in items) item.itemId: item,
    };
    return List<StreamSourceItem>.unmodifiable(<StreamSourceItem>[
      for (final id in preferredItemIds)
        if (byId[id] != null && !byId[id]!.isBlocked) byId[id]!,
    ]);
  }

  StreamSourceCollection copyWith({
    String? upstreamId,
    String? name,
    bool? paused,
    List<String>? itemOrder,
    List<String>? preferredItemIds,
    List<StreamSourceItem>? items,
  }) => StreamSourceCollection(
    collectionId: collectionId,
    upstreamId: upstreamId ?? this.upstreamId,
    name: name ?? this.name,
    paused: paused ?? this.paused,
    itemOrder: itemOrder ?? this.itemOrder,
    preferredItemIds: preferredItemIds ?? this.preferredItemIds,
    items: items ?? this.items,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'collectionId': collectionId,
    if (upstreamId != null) 'upstreamId': upstreamId,
    'name': name,
    'paused': paused,
    'itemOrder': itemOrder,
    'preferredItemIds': preferredItemIds,
    'items': <Object?>[for (final item in items) item.toJson()],
  };
}

final class StreamSourceSafeVersion {
  StreamSourceSafeVersion({
    required this.savedAtRevision,
    this.indexDigest,
    required List<StreamSourceCollection> collections,
  }) : collections = List<StreamSourceCollection>.unmodifiable(collections);

  final int savedAtRevision;
  final String? indexDigest;
  final List<StreamSourceCollection> collections;

  Map<String, Object?> toJson() => <String, Object?>{
    'savedAtRevision': savedAtRevision,
    if (indexDigest != null) 'indexDigest': indexDigest,
    'collections': <Object?>[
      for (final collection in collections) collection.toJson(),
    ],
  };
}

final class StreamSourceRepository {
  StreamSourceRepository({
    required this.repositoryId,
    this.upstreamId,
    this.sourceOrigin,
    required this.name,
    required this.kind,
    required this.enabled,
    required this.updatesStopped,
    required this.detached,
    List<StreamSourceCollection> collections = const <StreamSourceCollection>[],
    this.lastIndexDigest,
    this.safeVersion,
  }) : collections = List<StreamSourceCollection>.unmodifiable(collections);

  final String repositoryId;
  final String? upstreamId;
  final String? sourceOrigin;
  final String name;
  final StreamSourceRepositoryKind kind;
  final bool enabled;
  final bool updatesStopped;
  final bool detached;
  final List<StreamSourceCollection> collections;
  final String? lastIndexDigest;
  final StreamSourceSafeVersion? safeVersion;

  StreamSourceCollection? collectionOrNull(String collectionId) {
    for (final collection in collections) {
      if (collection.collectionId == collectionId) return collection;
    }
    return null;
  }

  StreamSourceRepository copyWith({
    String? upstreamId,
    bool clearUpstreamId = false,
    String? sourceOrigin,
    bool clearSourceOrigin = false,
    String? name,
    StreamSourceRepositoryKind? kind,
    bool? enabled,
    bool? updatesStopped,
    bool? detached,
    List<StreamSourceCollection>? collections,
    String? lastIndexDigest,
    bool clearLastIndexDigest = false,
    StreamSourceSafeVersion? safeVersion,
    bool clearSafeVersion = false,
  }) => StreamSourceRepository(
    repositoryId: repositoryId,
    upstreamId: clearUpstreamId ? null : (upstreamId ?? this.upstreamId),
    sourceOrigin: clearSourceOrigin
        ? null
        : (sourceOrigin ?? this.sourceOrigin),
    name: name ?? this.name,
    kind: kind ?? this.kind,
    enabled: enabled ?? this.enabled,
    updatesStopped: updatesStopped ?? this.updatesStopped,
    detached: detached ?? this.detached,
    collections: collections ?? this.collections,
    lastIndexDigest: clearLastIndexDigest
        ? null
        : (lastIndexDigest ?? this.lastIndexDigest),
    safeVersion: clearSafeVersion ? null : (safeVersion ?? this.safeVersion),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'repositoryId': repositoryId,
    if (upstreamId != null) 'upstreamId': upstreamId,
    if (sourceOrigin != null) 'sourceOrigin': sourceOrigin,
    'name': name,
    'kind': kind.name,
    'enabled': enabled,
    'updatesStopped': updatesStopped,
    'detached': detached,
    'collections': <Object?>[
      for (final collection in collections) collection.toJson(),
    ],
    if (lastIndexDigest != null) 'lastIndexDigest': lastIndexDigest,
    if (safeVersion != null) 'safeVersion': safeVersion!.toJson(),
  };
}

final class StreamSourceCollectionSnapshot {
  StreamSourceCollectionSnapshot({
    this.revision = 0,
    List<StreamSourceRepository> repositories =
        const <StreamSourceRepository>[],
    List<StreamSourceItem> directItems = const <StreamSourceItem>[],
    List<StreamSourceBlockRecord> blockRecords =
        const <StreamSourceBlockRecord>[],
  }) : repositories = List<StreamSourceRepository>.unmodifiable(repositories),
       directItems = List<StreamSourceItem>.unmodifiable(directItems),
       blockRecords = List<StreamSourceBlockRecord>.unmodifiable(blockRecords);

  static StreamSourceCollectionSnapshot empty() =>
      StreamSourceCollectionSnapshot();

  final int revision;
  final List<StreamSourceRepository> repositories;
  final List<StreamSourceItem> directItems;
  final List<StreamSourceBlockRecord> blockRecords;

  StreamSourceRepository? repositoryOrNull(String repositoryId) {
    for (final repository in repositories) {
      if (repository.repositoryId == repositoryId) return repository;
    }
    return null;
  }

  StreamSourceCollection? collectionOrNull(
    String repositoryId,
    String collectionId,
  ) => repositoryOrNull(repositoryId)?.collectionOrNull(collectionId);

  StreamSourceBlockRecord? blockForIdentity({
    String? repositoryId,
    String? upstreamId,
    String? itemId,
  }) {
    final key = sourceIdentityKey(repositoryId, upstreamId, itemId);
    for (final record in blockRecords) {
      if (record.identityKey == key) return record;
    }
    return null;
  }

  StreamSourceCollectionSnapshot copyWith({
    int? revision,
    List<StreamSourceRepository>? repositories,
    List<StreamSourceItem>? directItems,
    List<StreamSourceBlockRecord>? blockRecords,
  }) => StreamSourceCollectionSnapshot(
    revision: revision ?? this.revision,
    repositories: repositories ?? this.repositories,
    directItems: directItems ?? this.directItems,
    blockRecords: blockRecords ?? this.blockRecords,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': streamSourceCollectionSchema,
    'revision': revision,
    'repositories': <Object?>[
      for (final repository in repositories) repository.toJson(),
    ],
    'directItems': <Object?>[for (final item in directItems) item.toJson()],
    'blockRecords': <Object?>[
      for (final record in blockRecords) record.toJson(),
    ],
  };

  String toJsonString() => jsonEncode(toJson());

  static StreamSourceCollectionSnapshot parseSnapshot(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return StreamSourceCollectionSnapshot.empty();
    }
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return StreamSourceCollectionSnapshot.empty();
    }
    if (decoded is! Map) return StreamSourceCollectionSnapshot.empty();
    return parseMap(decoded);
  }

  static StreamSourceCollectionSnapshot parseMap(
    Map<Object?, Object?> decoded,
  ) {
    final schema = decoded['schema'];
    if (schema is String &&
        schema.isNotEmpty &&
        schema != streamSourceCollectionSchema) {
      return StreamSourceCollectionSnapshot.empty();
    }
    final revisionRaw = decoded['revision'];
    final revision = revisionRaw is int && revisionRaw >= 0 ? revisionRaw : 0;
    final blocks = <StreamSourceBlockRecord>[];
    final rawBlocks = decoded['blockRecords'];
    if (rawBlocks is List) {
      for (final raw in rawBlocks) {
        final record = _parseBlockRecord(raw);
        if (record != null) blocks.add(record);
      }
    }
    final blockByKey = <String, StreamSourceBlockRecord>{
      for (final record in blocks) record.identityKey: record,
    };
    final repositories = <StreamSourceRepository>[];
    final seenRepos = <String>{};
    final rawRepos = decoded['repositories'];
    if (rawRepos is List) {
      for (final raw in rawRepos) {
        final repository = _parseRepository(raw, blockByKey);
        if (repository == null) continue;
        if (!seenRepos.add(repository.repositoryId)) continue;
        repositories.add(repository);
      }
    }
    final directItems = <StreamSourceItem>[];
    final seenDirect = <String>{};
    final rawDirect = decoded['directItems'];
    if (rawDirect is List) {
      for (final raw in rawDirect) {
        final item = _parseItem(raw, null, blockByKey);
        if (item == null) continue;
        if (!seenDirect.add(item.itemId)) continue;
        directItems.add(item);
      }
    }
    return StreamSourceCollectionSnapshot(
      revision: revision,
      repositories: repositories,
      directItems: directItems,
      blockRecords: blocks,
    );
  }
}

StreamSourceItemSafety? _parseSafety(Object? raw, {bool allowActive = true}) {
  if (raw is! String) return null;
  for (final value in StreamSourceItemSafety.values) {
    if (value.name == raw) {
      if (!allowActive && value == StreamSourceItemSafety.active) return null;
      return value;
    }
  }
  return null;
}

StreamSourceBlockRecord? _parseBlockRecord(Object? raw) {
  if (raw is! Map) return null;
  final repositoryRaw = raw['repositoryId'];
  final upstreamRaw = raw['upstreamId'];
  final itemRaw = raw['itemId'];
  if ((repositoryRaw != null && repositoryRaw is! String) ||
      (upstreamRaw != null && upstreamRaw is! String) ||
      (itemRaw != null && itemRaw is! String)) {
    return null;
  }
  final repositoryId = repositoryRaw as String?;
  final upstreamId = upstreamRaw as String?;
  final itemId = itemRaw as String?;
  if ((upstreamId == null || upstreamId.isEmpty) &&
      (itemId == null || itemId.isEmpty)) {
    return null;
  }
  final safety = _parseSafety(raw['safety'], allowActive: false);
  if (safety == null) return null;
  final reasonRaw = raw['reason'];
  final reason =
      reasonRaw is String &&
          reasonRaw.length <= 128 &&
          !controlPattern.hasMatch(reasonRaw)
      ? reasonRaw.trim()
      : '';
  return StreamSourceBlockRecord(
    repositoryId: repositoryId,
    upstreamId: upstreamId,
    itemId: itemId,
    safety: safety,
    reason: reason,
  );
}

StreamSourceCollection? _parseCollection(
  Object? raw,
  String repositoryId,
  Map<String, StreamSourceBlockRecord> blockByKey,
) {
  if (raw is! Map) return null;
  final collectionId = raw['collectionId'];
  final nameValue = raw['name'];
  if (collectionId is! String || !validLocalId(collectionId)) return null;
  if (nameValue is! String) return null;
  final name = nameValue.trim();
  if (name.isEmpty || name.length > 128 || controlPattern.hasMatch(name)) {
    return null;
  }
  final upstreamId = optionalText(raw['upstreamId']);
  final paused = raw['paused'] is bool ? raw['paused'] as bool : false;
  final items = <StreamSourceItem>[];
  final seen = <String>{};
  final rawItems = raw['items'];
  if (rawItems is List) {
    for (final itemRaw in rawItems) {
      final item = _parseItem(itemRaw, repositoryId, blockByKey);
      if (item == null) continue;
      if (!seen.add(item.itemId)) continue;
      items.add(item);
    }
  }
  final ids = items.map((item) => item.itemId).toSet();
  final order = <String>[];
  final rawOrder = raw['itemOrder'];
  if (rawOrder is List) {
    for (final id in rawOrder) {
      if (id is String && ids.contains(id) && !order.contains(id)) {
        order.add(id);
      }
    }
  }
  for (final item in items) {
    if (!order.contains(item.itemId)) order.add(item.itemId);
  }
  final preferred = <String>[];
  final rawPreferred = raw['preferredItemIds'];
  if (rawPreferred is List) {
    for (final id in rawPreferred) {
      if (id is String &&
          ids.contains(id) &&
          !preferred.contains(id) &&
          items.firstWhere((item) => item.itemId == id).safety ==
              StreamSourceItemSafety.active) {
        preferred.add(id);
      }
    }
  }
  return StreamSourceCollection(
    collectionId: collectionId,
    upstreamId: upstreamId,
    name: name,
    paused: paused,
    itemOrder: order,
    preferredItemIds: preferred,
    items: items,
  );
}

StreamSourceItem? _parseItem(
  Object? raw,
  String? repositoryId,
  Map<String, StreamSourceBlockRecord> blockByKey,
) {
  if (raw is! Map) return null;
  final itemId = raw['itemId'];
  if (itemId is! String || !validLocalId(itemId)) return null;
  final upstreamId = optionalText(raw['upstreamId']);
  final name = optionalText(raw['name'], maxLength: 128);
  final version = optionalText(raw['version'], maxLength: 64);
  if (name == null || version == null) return null;
  final useNative = raw['useNativePlayer'];
  final antiCrawler = raw['antiCrawlerEnabled'];
  if (useNative is! bool || antiCrawler is! bool) return null;
  final author = raw['author'] is String ? raw['author'] as String : '';
  final lastUpdate = raw['lastUpdate'] is String
      ? raw['lastUpdate'] as String
      : '';
  if (controlPattern.hasMatch(author) || controlPattern.hasMatch(lastUpdate)) {
    return null;
  }
  if (author.length > 128 || lastUpdate.length > 64) return null;
  final ruleRaw = raw['rule'];
  if (ruleRaw is! Map) return null;
  final parsed = _parsePersistedRuleDocument(ruleRaw, raw['ruleDigest']);
  if (parsed == null) return null;
  final webview = parsed.document.payload['useWebview'] == true;
  final permissions = StreamSourcePermissions(
    useNativePlayer: useNative,
    antiCrawlerEnabled: antiCrawler,
    useWebview: webview,
    domains: extractRuleDomains(parsed.document),
  );
  final storedSafety = _parseSafety(raw['safety']);
  var safety = storedSafety ?? StreamSourceItemSafety.active;
  var enabled = raw['enabled'] is bool ? raw['enabled'] as bool : true;
  final block = blockByKey[sourceIdentityKey(repositoryId, upstreamId, itemId)];
  if (block != null) {
    safety = block.safety;
    enabled = false;
  }
  if (safety != StreamSourceItemSafety.active) enabled = false;
  return StreamSourceItem(
    itemId: itemId,
    upstreamId: upstreamId,
    name: name,
    version: version,
    useNativePlayer: useNative,
    antiCrawlerEnabled: antiCrawler,
    author: author,
    lastUpdate: lastUpdate,
    enabled: enabled,
    safety: safety,
    ruleJson: parsed.ruleJson,
    ruleDigest: parsed.digest,
    permissions: permissions,
  );
}

StreamSourceRepository? _parseRepository(
  Object? raw,
  Map<String, StreamSourceBlockRecord> blockByKey,
) {
  if (raw is! Map) return null;
  final repositoryId = raw['repositoryId'];
  if (repositoryId is! String || !validLocalId(repositoryId)) return null;
  final name = optionalText(raw['name'], maxLength: 128);
  if (name == null) return null;
  final upstreamId = optionalText(raw['upstreamId']);
  final sourceOrigin = optionalText(raw['sourceOrigin'], maxLength: 256);
  final kindName = raw['kind'];
  StreamSourceRepositoryKind kind = StreamSourceRepositoryKind.k1Index;
  if (kindName is String) {
    for (final value in StreamSourceRepositoryKind.values) {
      if (value.name == kindName) kind = value;
    }
  }
  final enabled = raw['enabled'] is bool ? raw['enabled'] as bool : true;
  final updatesStopped = raw['updatesStopped'] is bool
      ? raw['updatesStopped'] as bool
      : false;
  final detached = raw['detached'] is bool ? raw['detached'] as bool : false;
  final collections = <StreamSourceCollection>[];
  final seenCollections = <String>{};
  final rawCollections = raw['collections'];
  if (rawCollections is List) {
    for (final collectionRaw in rawCollections) {
      final collection = _parseCollection(
        collectionRaw,
        repositoryId,
        blockByKey,
      );
      if (collection == null) continue;
      if (!seenCollections.add(collection.collectionId)) continue;
      collections.add(collection);
    }
  }
  StreamSourceSafeVersion? safeVersion;
  final rawSafe = raw['safeVersion'];
  if (rawSafe is Map) {
    final savedRevision = rawSafe['savedAtRevision'];
    final rawSavedCollections = rawSafe['collections'];
    if (savedRevision is int &&
        savedRevision >= 0 &&
        rawSavedCollections is List) {
      final saved = <StreamSourceCollection>[];
      final seenSaved = <String>{};
      for (final collectionRaw in rawSavedCollections) {
        final collection = _parseCollection(
          collectionRaw,
          repositoryId,
          const <String, StreamSourceBlockRecord>{},
        );
        if (collection == null) continue;
        if (!seenSaved.add(collection.collectionId)) continue;
        saved.add(collection);
      }
      final digestRaw = rawSafe['indexDigest'];
      safeVersion = StreamSourceSafeVersion(
        savedAtRevision: savedRevision,
        indexDigest: digestRaw is String && digestRaw.length == 64
            ? digestRaw
            : null,
        collections: saved,
      );
    }
  }
  final lastDigestRaw = raw['lastIndexDigest'];
  return StreamSourceRepository(
    repositoryId: repositoryId,
    upstreamId: upstreamId,
    sourceOrigin: sourceOrigin,
    name: name,
    kind: kind,
    enabled: enabled,
    updatesStopped: updatesStopped,
    detached: detached,
    collections: collections,
    lastIndexDigest: lastDigestRaw is String && lastDigestRaw.length == 64
        ? lastDigestRaw
        : null,
    safeVersion: safeVersion,
  );
}

ParsedRuleDocument? _parsePersistedRuleDocument(
  Object? ruleRaw,
  Object? storedDigest,
) {
  if (ruleRaw is! Map) return null;
  StreamRuleImportBatch batch;
  try {
    batch = const StreamRuleImporter().importPersisted(ruleRaw);
  } catch (_) {
    return null;
  }
  if (batch.entries.length != 1) return null;
  final entry = batch.entries.single;
  if (entry.disposition != StreamRuleImportDisposition.added ||
      entry.rule == null) {
    return null;
  }
  final document = entry.rule!;
  final canonical = canonicalJson(document.toJson());
  final digest = sha256Hex(canonical);
  if (storedDigest is String && storedDigest != digest) return null;
  return ParsedRuleDocument(
    document: document,
    ruleJson: canonical,
    digest: digest,
  );
}
