import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'stream_repository_index.dart';
import 'stream_rule_adapter.dart';
import 'stream_rule_import.dart';

const String streamSourceCollectionSchema = 'vela.stream_source_collection.v1';

final RegExp _localIdPattern = RegExp(r'^[A-Za-z0-9._-]{1,80}$');
final RegExp _controlPattern = RegExp(r'[\x00-\x1f\x7f]');

final class StreamSourceCollectionException implements FormatException {
  const StreamSourceCollectionException(this.code, this.message);

  final String code;

  @override
  final String message;

  @override
  dynamic get source => null;

  @override
  int? get offset => null;

  @override
  String toString() => 'StreamSourceCollectionException($code)';
}

enum StreamSourceRepositoryKind { k1Index, local }

enum StreamSourceItemSafety { active, revoked, dangerous }

enum StreamSourceRemovalChoice { keep, disable, removeInstalled }

enum StreamSourcePermission { nativePlayer, antiCrawler, webview }

enum StreamSourceUpdateKind {
  added,
  versionChanged,
  contentChanged,
  metadataChanged,
  permissionExpanded,
  delisted,
  lost,
  invalid,
  dangerous,
  blocked,
}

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
    return Object.hash(useNativePlayer, antiCrawlerEnabled, useWebview, Object.hashAll(sorted));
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

  String get identityKey => _sourceIdentityKey(repositoryId, upstreamId, itemId);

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
      .where((item) => item.enabled && item.safety == StreamSourceItemSafety.active)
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
    'collections': <Object?>[for (final collection in collections) collection.toJson()],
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
    List<StreamSourceRepository> repositories = const <StreamSourceRepository>[],
    List<StreamSourceItem> directItems = const <StreamSourceItem>[],
    List<StreamSourceBlockRecord> blockRecords = const <StreamSourceBlockRecord>[],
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
    final key = _sourceIdentityKey(repositoryId, upstreamId, itemId);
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

String _sha256Hex(String text) => sha256.convert(utf8.encode(text)).toString();

String _canonicalJson(Object? value) {
  final buffer = StringBuffer();
  void write(Object? current) {
    if (current == null || current is bool || current is num || current is String) {
      buffer.write(jsonEncode(current));
      return;
    }
    if (current is List) {
      buffer.write('[');
      for (var i = 0; i < current.length; i++) {
        if (i > 0) buffer.write(',');
        write(current[i]);
      }
      buffer.write(']');
      return;
    }
    if (current is Map) {
      final entries = current.entries.toList()
        ..sort((a, b) => a.key.toString().compareTo(b.key.toString()));
      buffer.write('{');
      for (var i = 0; i < entries.length; i++) {
        if (i > 0) buffer.write(',');
        buffer.write(jsonEncode(entries[i].key.toString()));
        buffer.write(':');
        write(entries[i].value);
      }
      buffer.write('}');
      return;
    }
    buffer.write(jsonEncode(current.toString()));
  }
  write(value);
  return buffer.toString();
}

String _sourceIdentityKey(String? repositoryId, String? upstreamId, String? itemId) {
  if (upstreamId != null && upstreamId.isNotEmpty) {
    return '${repositoryId ?? ''}|upstream|$upstreamId';
  }
  return '${repositoryId ?? ''}|local|${itemId ?? ''}';
}

bool _validLocalId(String value) => _localIdPattern.hasMatch(value);

String _allocateLocalId(Iterable<String> existing, String prefix) {
  var max = 0;
  final pattern = RegExp('^${RegExp.escape(prefix)}-([0-9]+)\$');
  for (final id in existing) {
    final match = pattern.firstMatch(id);
    if (match == null) continue;
    final value = int.tryParse(match.group(1)!);
    if (value != null && value > max) max = value;
  }
  return '$prefix-${max + 1}';
}

String _requireText(
  Object? value, {
  required String code,
  required String message,
  int maxLength = 128,
  bool allowEmpty = false,
}) {
  if (value is! String || _controlPattern.hasMatch(value)) {
    throw StreamSourceCollectionException(code, message);
  }
  final text = value.trim();
  if ((!allowEmpty && text.isEmpty) || text.length > maxLength) {
    throw StreamSourceCollectionException(code, message);
  }
  return text;
}

String? _optionalText(Object? value, {int maxLength = 128}) {
  if (value == null) return null;
  if (value is! String || _controlPattern.hasMatch(value)) return null;
  final text = value.trim();
  if (text.isEmpty || text.length > maxLength) return null;
  return text;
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
  final reason = reasonRaw is String && reasonRaw.length <= 128 &&
          !_controlPattern.hasMatch(reasonRaw)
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
  if (collectionId is! String || !_validLocalId(collectionId)) return null;
  if (nameValue is! String) return null;
  final name = nameValue.trim();
  if (name.isEmpty || name.length > 128 || _controlPattern.hasMatch(name)) {
    return null;
  }
  final upstreamId = _optionalText(raw['upstreamId']);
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
  if (itemId is! String || !_validLocalId(itemId)) return null;
  final upstreamId = _optionalText(raw['upstreamId']);
  final name = _optionalText(raw['name'], maxLength: 128);
  final version = _optionalText(raw['version'], maxLength: 64);
  if (name == null || version == null) return null;
  final useNative = raw['useNativePlayer'];
  final antiCrawler = raw['antiCrawlerEnabled'];
  if (useNative is! bool || antiCrawler is! bool) return null;
  final author = raw['author'] is String ? raw['author'] as String : '';
  final lastUpdate = raw['lastUpdate'] is String ? raw['lastUpdate'] as String : '';
  if (_controlPattern.hasMatch(author) || _controlPattern.hasMatch(lastUpdate)) {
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
    domains: _extractRuleDomains(parsed.document),
  );
  final storedSafety = _parseSafety(raw['safety']);
  var safety = storedSafety ?? StreamSourceItemSafety.active;
  var enabled = raw['enabled'] is bool ? raw['enabled'] as bool : true;
  final block = blockByKey[_sourceIdentityKey(repositoryId, upstreamId, itemId)];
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
  if (repositoryId is! String || !_validLocalId(repositoryId)) return null;
  final name = _optionalText(raw['name'], maxLength: 128);
  if (name == null) return null;
  final upstreamId = _optionalText(raw['upstreamId']);
  final sourceOrigin = _optionalText(raw['sourceOrigin'], maxLength: 256);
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
      final collection = _parseCollection(collectionRaw, repositoryId, blockByKey);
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
    if (savedRevision is int && savedRevision >= 0 && rawSavedCollections is List) {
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

final class _ParsedRuleDocument {
  const _ParsedRuleDocument({
    required this.document,
    required this.ruleJson,
    required this.digest,
  });

  final StreamRuleDocument document;
  final String ruleJson;
  final String digest;
}

_ParsedRuleDocument? _parsePersistedRuleDocument(Object? ruleRaw, Object? storedDigest) {
  if (ruleRaw is! Map) return null;
  StreamRuleImportBatch batch;
  try {
    batch = const StreamRuleImporter().importPersisted(ruleRaw);
  } catch (_) {
    return null;
  }
  if (batch.entries.length != 1) return null;
  final entry = batch.entries.single;
  if (entry.disposition != StreamRuleImportDisposition.added || entry.rule == null) {
    return null;
  }
  final document = entry.rule!;
  final canonical = _canonicalJson(document.toJson());
  final digest = _sha256Hex(canonical);
  if (storedDigest is String && storedDigest != digest) return null;
  return _ParsedRuleDocument(
    document: document,
    ruleJson: canonical,
    digest: digest,
  );
}

final class _RuleBodyResult {
  const _RuleBodyResult.ok(this.rule)
    : failedKind = null,
      failedCode = null,
      failedMessage = null;

  const _RuleBodyResult.failed(
    StreamSourceUpdateKind kind,
    String code,
    String message,
  ) : rule = null,
      failedKind = kind,
      failedCode = code,
      failedMessage = message;

  final _ParsedRuleDocument? rule;
  final StreamSourceUpdateKind? failedKind;
  final String? failedCode;
  final String? failedMessage;
}

_RuleBodyResult _parseRuleBody(
  String body, {
  required bool? entryUseNativePlayer,
  required bool? entryAntiCrawlerEnabled,
}) {
  final trimmed = body.trim();
  if (trimmed.isEmpty) {
    return const _RuleBodyResult.failed(
      StreamSourceUpdateKind.lost,
      'empty_rule_body',
      '规则正文为空，视为失联',
    );
  }
  if (utf8.encode(trimmed).length > 256 * 1024) {
    return const _RuleBodyResult.failed(
      StreamSourceUpdateKind.invalid,
      'rule_too_large',
      '规则正文超过大小限制',
    );
  }
  StreamRuleImportBatch batch;
  try {
    batch = const StreamRuleImporter().importJson(trimmed);
  } catch (_) {
    return const _RuleBodyResult.failed(
      StreamSourceUpdateKind.invalid,
      'invalid_rule',
      '规则正文无效',
    );
  }
  if (batch.entries.length != 1) {
    return const _RuleBodyResult.failed(
      StreamSourceUpdateKind.invalid,
      'invalid_rule',
      '规则文件必须且只能包含一条规则',
    );
  }
  final entry = batch.entries.single;
  if (entry.disposition == StreamRuleImportDisposition.added &&
      entry.rule != null) {
    final document = entry.rule!;
    final canonical = _canonicalJson(document.toJson());
    return _RuleBodyResult.ok(
      _ParsedRuleDocument(
        document: document,
        ruleJson: canonical,
        digest: _sha256Hex(canonical),
      ),
    );
  }
  final codes = <String>{for (final diagnostic in entry.diagnostics) diagnostic.code};
  if (codes.any(
    (code) =>
        code == 'secret_field' ||
        code == 'dangerous_field' ||
        code == 'dangerous_value' ||
        code == 'forbidden_header',
  )) {
    return const _RuleBodyResult.failed(
      StreamSourceUpdateKind.dangerous,
      'dangerous_rule',
      '规则包含危险或敏感内容',
    );
  }
  return _RuleBodyResult.failed(
    StreamSourceUpdateKind.invalid,
    codes.isEmpty ? 'invalid_rule' : codes.first,
    '规则正文无效',
  );
}

StreamSourceCollectionSnapshot addSourceRepository(
  StreamSourceCollectionSnapshot snapshot, {
  String? repositoryId,
  String? upstreamId,
  String? sourceOrigin,
  required String name,
  StreamSourceRepositoryKind kind = StreamSourceRepositoryKind.k1Index,
}) {
  final cleanName = _requireText(
    name,
    code: 'invalid_repository_name',
    message: '仓库名称无效',
  );
  final existingIds = snapshot.repositories.map((r) => r.repositoryId).toSet();
  final id = repositoryId == null
      ? _allocateLocalId(existingIds, 'repo')
      : _requireText(
          repositoryId,
          code: 'invalid_repository_id',
          message: '仓库标识无效',
        );
  if (!_validLocalId(id)) {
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
      : _requireText(
          upstreamId,
          code: 'invalid_upstream_id',
          message: '上游仓库标识无效',
        );
  final repository = StreamSourceRepository(
    repositoryId: id,
    upstreamId: upstream,
    sourceOrigin: sourceOrigin == null
        ? null
        : _requireText(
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
    throw const StreamSourceCollectionException(
      'missing_repository',
      '仓库不存在',
    );
  }
  final cleanName = _requireText(
    name,
    code: 'invalid_collection_name',
    message: '集合名称无效',
  );
  final existingIds = repository.collections.map((c) => c.collectionId).toSet();
  final id = collectionId == null
      ? _allocateLocalId(existingIds, 'collection')
      : _requireText(
          collectionId,
          code: 'invalid_collection_id',
          message: '集合标识无效',
        );
  if (!_validLocalId(id)) {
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
      : _requireText(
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
  return _replaceRepository(snapshot, updatedRepository);
}

StreamSourceCollectionSnapshot importDirectSourceRule(
  StreamSourceCollectionSnapshot snapshot, {
  required String ruleJson,
  String? itemId,
  bool enabled = true,
}) {
  final result = _parseRuleBody(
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
      ? _allocateLocalId(existingIds, 'direct')
      : _requireText(
          itemId,
          code: 'invalid_item_id',
          message: '规则标识无效',
        );
  if (!_validLocalId(id)) {
    throw const StreamSourceCollectionException(
      'invalid_item_id',
      '规则标识无效',
    );
  }
  if (existingIds.contains(id)) {
    throw const StreamSourceCollectionException(
      'duplicate_item',
      '规则标识已存在',
    );
  }
  final payload = rule.document.payload;
  final permissions = StreamSourcePermissions(
    useNativePlayer: payload['useNativePlayer'] == true,
    antiCrawlerEnabled: payload['antiCrawlerEnabled'] == true,
    useWebview: payload['useWebview'] == true,
    domains: _extractRuleDomains(rule.document),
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

StreamSourceCollectionSnapshot _replaceRepository(
  StreamSourceCollectionSnapshot snapshot,
  StreamSourceRepository repository,
) {
  final repositories = <StreamSourceRepository>[
    for (final current in snapshot.repositories)
      if (current.repositoryId == repository.repositoryId) repository else current,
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
    throw const StreamSourceCollectionException(
      'missing_repository',
      '仓库不存在',
    );
  }
  return _replaceRepository(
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
    throw const StreamSourceCollectionException(
      'missing_repository',
      '仓库不存在',
    );
  }
  return _replaceRepository(
    snapshot,
    repository.copyWith(enabled: enabled),
  );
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
    throw const StreamSourceCollectionException(
      'missing_collection',
      '集合不存在',
    );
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
  return _replaceRepository(snapshot, updated);
}

StreamSourceItem _requireItem(
  StreamSourceRepository repository,
  StreamSourceCollection collection,
  String itemId,
) {
  final item = collection.itemOrNull(itemId);
  if (item == null) {
    throw const StreamSourceCollectionException(
      'unknown_item',
      '规则条目不存在',
    );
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
    throw const StreamSourceCollectionException(
      'missing_repository',
      '仓库不存在',
    );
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
  return _replaceRepository(snapshot, updated);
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
    throw const StreamSourceCollectionException(
      'missing_collection',
      '集合不存在',
    );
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
      if (current.itemId == itemId) current.copyWith(enabled: enabled) else current,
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
    throw const StreamSourceCollectionException(
      'missing_collection',
      '集合不存在',
    );
  }
  final ids = collection.items.map((item) => item.itemId).toSet();
  final next = <String>[];
  for (final id in orderedItemIds) {
    if (!ids.contains(id)) {
      throw const StreamSourceCollectionException(
        'unknown_item',
        '排序包含未知规则条目',
      );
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
    throw const StreamSourceCollectionException(
      'missing_collection',
      '集合不存在',
    );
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
    throw const StreamSourceCollectionException(
      'missing_collection',
      '集合不存在',
    );
  }
  final item = _requireItem(repository, collection, itemId);
  final cleanReason = reason.trim();
  if (cleanReason.length > 128 || _controlPattern.hasMatch(cleanReason)) {
    throw const StreamSourceCollectionException(
      'invalid_argument',
      '封锁原因无效',
    );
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
        current.copyWith(
          safety: safety,
          enabled: false,
        )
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
        if (current.collectionId == collectionId) updatedCollection else current,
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

StreamSourcePermissions _permissionsForRule(
  _ParsedRuleDocument rule, {
  required bool? useNativePlayer,
  required bool? antiCrawlerEnabled,
}) {
  final payload = rule.document.payload;
  return StreamSourcePermissions(
    useNativePlayer: useNativePlayer ?? payload['useNativePlayer'] == true,
    antiCrawlerEnabled:
        antiCrawlerEnabled ?? payload['antiCrawlerEnabled'] == true,
    useWebview: payload['useWebview'] == true,
    domains: _extractRuleDomains(rule.document),
  );
}

Set<String> _extractRuleDomains(StreamRuleDocument document) {
  final domains = <String>{};
  final urlPattern = RegExp("https?://[^\\s\"'<>]+", caseSensitive: false);
  void walk(Object? value) {
    if (value is String) {
      for (final match in urlPattern.allMatches(value)) {
        final raw = match.group(0)!;
        final cleaned = raw.replaceFirst(RegExp(r'[),.;\]]+$'), '');
        final uri = Uri.tryParse(cleaned);
        if (uri != null && uri.host.isNotEmpty) {
          domains.add(uri.host.toLowerCase());
        }
      }
      return;
    }
    if (value is List) {
      for (final item in value) {
        walk(item);
      }
      return;
    }
    if (value is Map) {
      for (final entry in value.entries) {
        walk(entry.value);
      }
    }
  }

  walk(document.payload);
  return domains;
}

StreamRepositoryCollection? _resolveR1Collection(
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
    throw const StreamSourceCollectionException(
      'missing_repository',
      '仓库不存在',
    );
  }
  if (collection == null) {
    throw const StreamSourceCollectionException(
      'missing_collection',
      '集合不存在',
    );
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
  final r1Collection = _resolveR1Collection(index, collection);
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
      changes.add(StreamSourceUpdateChange(
        kind: StreamSourceUpdateKind.blocked,
        key: key,
        upstreamId: key,
        oldItem: oldItem,
        permissionExpanded: false,
        sameVersionContentChanged: false,
        canApply: false,
        reasonCode: 'blocked_item',
        reasonMessage: '已撤权或危险项不可复活',
      ));
      continue;
    }
    final body = ruleJsonByFile['${entry.name}.json'];
    if (body == null || body.trim().isEmpty) {
      changes.add(StreamSourceUpdateChange(
        kind: StreamSourceUpdateKind.lost,
        key: key,
        upstreamId: key,
        oldItem: oldItem,
        permissionExpanded: false,
        sameVersionContentChanged: false,
        canApply: false,
        reasonCode: 'lost_item',
        reasonMessage: '规则正文失联',
      ));
      continue;
    }
    final parsed = _parseRuleBody(
      body,
      entryUseNativePlayer: entry.useNativePlayer,
      entryAntiCrawlerEnabled: entry.antiCrawlerEnabled,
    );
    final rule = parsed.rule;
    if (rule == null) {
      changes.add(StreamSourceUpdateChange(
        kind: parsed.failedKind ?? StreamSourceUpdateKind.invalid,
        key: key,
        upstreamId: key,
        oldItem: oldItem,
        permissionExpanded: false,
        sameVersionContentChanged: false,
        canApply: false,
        reasonCode: parsed.failedCode ?? 'invalid_rule',
        reasonMessage: parsed.failedMessage ?? '规则正文无效',
      ));
      continue;
    }
    if (rule.document.declaredVersion != entry.version) {
      changes.add(StreamSourceUpdateChange(
        kind: StreamSourceUpdateKind.invalid,
        key: key,
        upstreamId: key,
        oldItem: oldItem,
        permissionExpanded: false,
        sameVersionContentChanged: false,
        canApply: false,
        reasonCode: 'version_mismatch',
        reasonMessage: '规则版本与索引声明不一致',
      ));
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
      changes.add(StreamSourceUpdateChange(
        kind: StreamSourceUpdateKind.added,
        key: key,
        upstreamId: key,
        draft: draft,
        permissionExpanded: false,
        sameVersionContentChanged: false,
        canApply: true,
        reasonCode: 'added',
        reasonMessage: '新增规则',
      ));
      continue;
    }
    final sameVersionContentChanged =
        oldItem.version == draft.version && oldItem.ruleDigest != draft.ruleDigest;
    final versionChanged = oldItem.version != draft.version;
    final permissionExpanded =
        draft.permissions.expandsComparedTo(oldItem.permissions);
    final permissionsChanged = draft.permissions != oldItem.permissions;
    final metadataChanged = oldItem.name != draft.name ||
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
    changes.add(StreamSourceUpdateChange(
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
    ));
  }
  for (final rejected in rejectedEntries) {
    final baseKey = rejected.name ?? 'rejected-${rejected.sourceOrder}';
    final key = incomingNames.contains(baseKey)
        ? '$baseKey#rejected-${rejected.sourceOrder}'
        : baseKey;
    changes.add(StreamSourceUpdateChange(
      kind: StreamSourceUpdateKind.invalid,
      key: key,
      upstreamId: baseKey,
      oldItem: existingByUpstream[baseKey],
      permissionExpanded: false,
      sameVersionContentChanged: false,
      canApply: false,
      reasonCode: rejected.code,
      reasonMessage: rejected.message,
    ));
  }
  for (final item in collection.items) {
    final upstream = item.upstreamId;
    if (upstream == null || upstream.isEmpty || incomingNames.contains(upstream)) {
      continue;
    }
    changes.add(StreamSourceUpdateChange(
      kind: StreamSourceUpdateKind.delisted,
      key: upstream,
      upstreamId: upstream,
      oldItem: item,
      permissionExpanded: false,
      sameVersionContentChanged: false,
      canApply: true,
      reasonCode: 'delisted',
      reasonMessage: '规则已下架',
    ));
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

String _previewDigest(
  StreamSourceUpdatePreview preview,
  Iterable<String> selectedKeys,
) {
  final selected = selectedKeys.toSet();
  final changes = preview.changes
      .where((change) => selected.contains(change.key))
      .toList()
    ..sort((a, b) => a.key.compareTo(b.key));
  return _sha256Hex(_canonicalJson(<String, Object?>{
    'repositoryId': preview.repositoryId,
    'collectionId': preview.collectionId,
    'localRevision': preview.localRevision,
    'indexDigest': preview.indexDigest,
    'changes': <Object?>[
      for (final change in changes) _changeDigestMap(change),
    ],
  }));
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
  final previewDigest = _previewDigest(preview, selectedKeys);
  final sortedKeys = selectedKeys.toList()..sort();
  final expiresAt = now.add(ttl);
  final ticketId = _sha256Hex(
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
    return reject('collection_paused', _applyRejectionMessage('collection_paused'));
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
    return reject('collection_paused', _applyRejectionMessage('collection_paused'));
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
    return reject(
      code,
      _applyRejectionMessage(code),
      failedKeys: failedKeys,
    );
  }
  final freshDigest = _previewDigest(fresh, ticket.selectedKeys);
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
      final newId = _allocateLocalId(
        items.map((item) => item.itemId).toSet(),
        'item',
      );
      items.add(StreamSourceItem(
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
      ));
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
    if (!normalizedOrder.contains(item.itemId)) normalizedOrder.add(item.itemId);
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
      items.add(item.copyWith(
        safety: safety,
        enabled: safety == StreamSourceItemSafety.active ? item.enabled : false,
      ));
    }
    final activeIds = <String>{
      for (final item in items)
        if (item.safety == StreamSourceItemSafety.active) item.itemId,
    };
    final preferred = collection.preferredItemIds
        .where(activeIds.contains)
        .toList(growable: false);
    restoredCollections.add(collection.copyWith(
      items: items,
      preferredItemIds: preferred,
    ));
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
        if (current.repositoryId == repositoryId) updatedRepository else current,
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
    throw const StreamSourceCollectionException(
      'missing_repository',
      '仓库不存在',
    );
  }
  switch (choice) {
    case StreamSourceRemovalChoice.keep:
      final kept = repository.copyWith(
        detached: true,
        updatesStopped: true,
        clearUpstreamId: true,
      );
      return _replaceRepository(snapshot, kept);
    case StreamSourceRemovalChoice.disable:
      final disabled = repository.copyWith(
        enabled: false,
        updatesStopped: true,
      );
      return _replaceRepository(snapshot, disabled);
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
  String toString() => 'StreamSourceAuthorizationSummary($repositoryId, $indexDigest)';
}

StreamSourceAuthorizationSummary createSourceAuthorizationSummary({
  required String repositoryId,
  required String upstreamId,
  required String origin,
  required String indexDigest,
  required Set<String> allowedDomains,
  required Map<String, String> ruleDigests,
}) {
  final cleanRepositoryId = _requireText(
    repositoryId,
    code: 'invalid_repository_id',
    message: '仓库标识无效',
  );
  if (!_validLocalId(cleanRepositoryId)) {
    throw const StreamSourceCollectionException(
      'invalid_repository_id',
      '仓库标识无效',
    );
  }
  final cleanUpstreamId = _requireText(
    upstreamId,
    code: 'invalid_upstream_id',
    message: '上游仓库标识无效',
  );
  final cleanOrigin = _normalizeOrigin(origin);
  final cleanIndexDigest = _requireDigest(indexDigest);
  final domains = _normalizeAuthorizedDomains(allowedDomains);
  final digests = <String, String>{};
  for (final entry in ruleDigests.entries) {
    final key = _requireText(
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
    throw const StreamSourceCollectionException(
      'invalid_argument',
      '摘要格式无效',
    );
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
  String get authorizationMessage =>
      '来源未获 Vela 审核，作者信息为自述；请确认权限后安装';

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

  String get previewDigest => _sha256Hex(_canonicalJson(<String, Object?>{
    'repositoryId': repositoryId,
    'collectionId': collectionId,
    'localRevision': localRevision,
    'indexDigest': indexDigest,
    'origin': origin,
    'bindingValid': bindingValid,
    'bindingCode': bindingCode,
    'permissionsConfirmedByUser': permissionsConfirmedByUser,
    'entries': <Object?>[
      for (final entry in entries) entry.toJson(),
    ],
  }));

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
    'entries': <Object?>[
      for (final entry in entries) entry.toJson(),
    ],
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
  final r1Collection = _resolveR1Collection(index, collection);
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
      entries.add(StreamSourceInstallPreviewEntry(
        kind: StreamSourceInstallPreviewKind.excluded,
        name: entry.name,
        version: entry.version,
        message: '下载结果与索引快照不一致',
        reasonCode: 'stale_result',
      ));
      continue;
    }
    if (result.status == StreamRepositoryRuleStatus.failed ||
        result.status == StreamRepositoryRuleStatus.notFetched) {
      entries.add(StreamSourceInstallPreviewEntry(
        kind: StreamSourceInstallPreviewKind.failed,
        name: entry.name,
        version: entry.version,
        message: result.message.isEmpty ? '规则下载失败' : result.message,
        retryable: true,
        reasonCode: result.code.isEmpty ? result.status.name : result.code,
      ));
      continue;
    }
    if (result.status != StreamRepositoryRuleStatus.confirmed ||
        result.rule == null) {
      final retryable = result.status == StreamRepositoryRuleStatus.pendingConfirmation;
      final rawCode = result.code.isEmpty ? result.status.name : result.code;
      entries.add(StreamSourceInstallPreviewEntry(
        kind: retryable
            ? StreamSourceInstallPreviewKind.failed
            : StreamSourceInstallPreviewKind.excluded,
        name: entry.name,
        version: entry.version,
        message: result.message.isEmpty ? '规则尚未完成确认或不可用' : result.message,
        retryable: retryable,
        reasonCode: rawCode == 'digestMismatch' ? 'digest_drift' : rawCode,
      ));
      continue;
    }
    final expectedDigest = authorization.ruleDigests[entry.key];
    final actualDigest = result.digest;
    if (expectedDigest == null ||
        actualDigest == null ||
        actualDigest.toLowerCase() != expectedDigest) {
      entries.add(StreamSourceInstallPreviewEntry(
        kind: StreamSourceInstallPreviewKind.excluded,
        name: entry.name,
        version: entry.version,
        message: '规则摘要与授权摘要不一致',
        reasonCode: 'digest_drift',
      ));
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
      entries.add(StreamSourceInstallPreviewEntry(
        kind: StreamSourceInstallPreviewKind.excluded,
        name: entry.name,
        version: entry.version,
        message: '规则摘要或来源与授权摘要不一致',
        reasonCode: 'digest_drift',
      ));
      continue;
    }
    final document = result.rule!;
    if (document.declaredVersion != entry.version) {
      entries.add(StreamSourceInstallPreviewEntry(
        kind: StreamSourceInstallPreviewKind.excluded,
        name: entry.name,
        version: entry.version,
        message: '规则版本与索引声明不一致',
        reasonCode: 'version_mismatch',
      ));
      continue;
    }
    final domains = _extractRuleDomains(document);
    if (domains.isEmpty) {
      entries.add(StreamSourceInstallPreviewEntry(
        kind: StreamSourceInstallPreviewKind.excluded,
        name: entry.name,
        version: entry.version,
        message: '规则缺少可校验的域集合',
        reasonCode: 'missing_domains',
      ));
      continue;
    }
    final unauthorizedDomains =
        domains.difference(authorization.allowedDomains);
    if (unauthorizedDomains.isNotEmpty) {
      entries.add(StreamSourceInstallPreviewEntry(
        kind: StreamSourceInstallPreviewKind.excluded,
        name: entry.name,
        version: entry.version,
        message: '规则包含授权域集合之外的域名',
        domains: domains,
        reasonCode: 'domain_not_authorized',
      ));
      continue;
    }
    final oldItem = existingByUpstream[entry.name];
    final block = snapshot.blockForIdentity(
      repositoryId: repositoryId,
      upstreamId: entry.name,
      itemId: oldItem?.itemId,
    );
    if (oldItem != null && (oldItem.isBlocked || block != null)) {
      entries.add(StreamSourceInstallPreviewEntry(
        kind: StreamSourceInstallPreviewKind.excluded,
        name: entry.name,
        version: entry.version,
        message: '已撤权或危险项不可复活',
        preservesDisabled: true,
        domains: domains,
        previousDomains: oldItem.permissions.domains,
        reasonCode: 'blocked_item',
      ));
      continue;
    }
    final canonical = _canonicalJson(document.toJson());
    final ruleDigest = _sha256Hex(canonical);
    final permissions = StreamSourcePermissions(
      useNativePlayer: entry.useNativePlayer,
      antiCrawlerEnabled: entry.antiCrawlerEnabled,
      useWebview: document.payload['useWebview'] == true,
      domains: domains,
    );
    final permissionExpansion = oldItem != null &&
        permissions.expandsComparedTo(oldItem.permissions);
    if (oldItem == null) {
      entries.add(StreamSourceInstallPreviewEntry(
        kind: StreamSourceInstallPreviewKind.added,
        name: entry.name,
        version: entry.version,
        message: '新增规则',
        domains: domains,
        ruleDigest: ruleDigest,
        reasonCode: 'added',
        selfDeclaredAuthor: entry.author,
      ));
      continue;
    }
    final unchanged = oldItem.version == entry.version &&
        oldItem.ruleDigest == ruleDigest &&
        oldItem.useNativePlayer == entry.useNativePlayer &&
        oldItem.antiCrawlerEnabled == entry.antiCrawlerEnabled &&
        oldItem.author == (entry.author ?? '') &&
        oldItem.lastUpdate == (entry.lastUpdate ?? '') &&
        oldItem.permissions == permissions;
    entries.add(StreamSourceInstallPreviewEntry(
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
    ));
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
    entries.add(StreamSourceInstallPreviewEntry(
      kind: StreamSourceInstallPreviewKind.removed,
      name: upstream,
      version: item.version,
      message: '规则已下架',
      preservesDisabled: !item.enabled,
      previousDomains: item.permissions.domains,
      ruleDigest: item.ruleDigest,
      reasonCode: 'delisted',
    ));
  }
  for (final rejected in index.rejectedEntries) {
    if (rejected.collection != r1Collection.name) continue;
    entries.add(StreamSourceInstallPreviewEntry(
      kind: StreamSourceInstallPreviewKind.excluded,
      name: rejected.name ?? 'rejected-${rejected.sourceOrder}',
      message: rejected.message,
      reasonCode: rejected.code,
    ));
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
