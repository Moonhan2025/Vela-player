import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../media/stream_rule_adapter.dart';
import '../../media/stream_rule_import.dart';
import '../../media/stream_source_collection.dart';
import '../../storage/sqlite_library_repository.dart';
import 'stream_rule_binding.dart';

const String kStreamSourceSnapshotSchema = 'vela.stream_source_snapshot.v1';
const String kStreamSourceSnapshotScopeKey = 'workspace:stream_rules';

const String _sourceSnapshotKey = 'sourceSnapshot';
const String _nativeRuleBindingKey = 'nativeRuleBinding';
const String _sourceCollectionKey = 'sourceCollection';
const String _workPreferencesKey = 'workPreferences';
const String _projectedRecentKey = 'projectedRecentPlayback';
const String _projectedRulePrefix = 'srcp_';
final RegExp _projectedRulePattern = RegExp(r'^srcp_[0-9a-f]{24}$');
const Set<String> _dangerousRuleCodes = <String>{
  'secret_field',
  'dangerous_field',
  'dangerous_value',
  'forbidden_header',
  'unsafe_url',
};

final class StreamSourceSnapshotAggregate {
  StreamSourceSnapshotAggregate({
    required this.ruleBinding,
    required this.collection,
    Map<String, Object?> workPreferences = const <String, Object?>{},
    Map<String, Map<String, DateTime>> projectedRecentPlayback =
        const <String, Map<String, DateTime>>{},
  })  : workPreferences = _normalizeJsonMap(workPreferences),
        projectedRecentPlayback = _normalizeRecent(projectedRecentPlayback);

  static StreamSourceSnapshotAggregate empty() =>
      StreamSourceSnapshotAggregate(
        ruleBinding: StreamRuleBindingSnapshot.empty(),
        collection: StreamSourceCollectionSnapshot.empty(),
      );

  final StreamRuleBindingSnapshot ruleBinding;
  final StreamSourceCollectionSnapshot collection;
  final Map<String, Object?> workPreferences;
  final Map<String, Map<String, DateTime>> projectedRecentPlayback;

  StreamSourceSnapshotAggregate copyWith({
    StreamRuleBindingSnapshot? ruleBinding,
    StreamSourceCollectionSnapshot? collection,
    Map<String, Object?>? workPreferences,
    Map<String, Map<String, DateTime>>? projectedRecentPlayback,
  }) =>
      StreamSourceSnapshotAggregate(
        ruleBinding: ruleBinding ?? this.ruleBinding,
        collection: collection ?? this.collection,
        workPreferences: workPreferences ?? this.workPreferences,
        projectedRecentPlayback:
            projectedRecentPlayback ?? this.projectedRecentPlayback,
      );
}

final class StreamSourceSnapshotDocument {
  const StreamSourceSnapshotDocument({
    required this.snapshotId,
    required this.ruleVersion,
    required this.createdAt,
    required this.aggregate,
  });

  final String snapshotId;
  final String ruleVersion;
  final DateTime createdAt;
  final StreamSourceSnapshotAggregate aggregate;
}

final class StreamSourceSnapshotPreview {
  const StreamSourceSnapshotPreview({
    required this.baseSnapshotId,
    required this.aggregate,
  });

  final String? baseSnapshotId;
  final StreamSourceSnapshotAggregate aggregate;
}

final class _ProjectedRuleInfo {
  const _ProjectedRuleInfo({
    required this.ruleId,
    required this.version,
    required this.blocked,
  });

  final String ruleId;
  final String version;
  final bool blocked;
}

final class _ProjectionBuild {
  _ProjectionBuild({
    required List<Map<String, Object?>> entries,
    required Map<String, _ProjectedRuleInfo> infos,
  })  : entries = List<Map<String, Object?>>.unmodifiable(entries),
        infos = Map<String, _ProjectedRuleInfo>.unmodifiable(infos);

  final List<Map<String, Object?>> entries;
  final Map<String, _ProjectedRuleInfo> infos;
}

abstract final class StreamSourceSnapshotCodec {
  static Map<String, Object?> encodeMap(StreamSourceSnapshotAggregate aggregate) {
    final nativeRulesJson = <Object?>[
      for (final rule in aggregate.ruleBinding.rules)
        _sanitizeStoredRuleForStorage(rule),
    ];
    final projection = _buildProjection(aggregate.collection);
    final topRules = <Object?>[
      ...nativeRulesJson,
      ...projection.entries,
    ];
    final mergedRecent = <String, Map<String, DateTime>>{};
    for (final entry in aggregate.ruleBinding.recentPlayback.entries) {
      mergedRecent[entry.key] = Map<String, DateTime>.from(entry.value);
    }
    for (final entry in aggregate.projectedRecentPlayback.entries) {
      final target = mergedRecent.putIfAbsent(
        entry.key,
        () => <String, DateTime>{},
      );
      for (final version in entry.value.entries) {
        final existing = target[version.key];
        if (existing == null || version.value.isAfter(existing)) {
          target[version.key] = version.value;
        }
      }
    }
    final nativeBinding = <String, Object?>{
      'schema': streamRuleBindingSnapshotSchema,
      'autoSelectSource': aggregate.ruleBinding.autoSelectSource,
      'rules': nativeRulesJson,
      'recentPlayback': _encodeRecent(aggregate.ruleBinding.recentPlayback),
    };
    return <String, Object?>{
      'schema': streamRuleBindingSnapshotSchema,
      'autoSelectSource': aggregate.ruleBinding.autoSelectSource,
      'rules': topRules,
      'recentPlayback': _encodeRecent(mergedRecent),
      _sourceSnapshotKey: <String, Object?>{
        'schema': kStreamSourceSnapshotSchema,
        _nativeRuleBindingKey: nativeBinding,
        _sourceCollectionKey: aggregate.collection.toJson(),
        _workPreferencesKey: aggregate.workPreferences,
        _projectedRecentKey: _encodeRecent(
          aggregate.projectedRecentPlayback,
        ),
      },
    };
  }

  static String encode(StreamSourceSnapshotAggregate aggregate) =>
      jsonEncode(encodeMap(aggregate));

  static StreamSourceSnapshotAggregate decodeMap(Map<String, Object?> raw) {
    final snapshotRaw = raw[_sourceSnapshotKey];
    if (snapshotRaw is Map) {
      final snapshot = _asStringMap(snapshotRaw);
      final nativeRaw = _decodeEmbeddedJson(snapshot[_nativeRuleBindingKey]);
      final StreamRuleBindingSnapshot nativeBinding;
      if (nativeRaw != null) {
        nativeBinding = StreamRuleBindingSnapshot.parseSnapshot(
          jsonEncode(nativeRaw),
        );
      } else {
        final fallback = Map<String, Object?>.from(raw)
          ..remove(_sourceSnapshotKey);
        nativeBinding = StreamRuleBindingSnapshot.parseSnapshot(
          jsonEncode(fallback),
        );
      }
      final collectionRaw = _decodeEmbeddedJson(snapshot[_sourceCollectionKey]);
      final collection = collectionRaw is Map
          ? StreamSourceCollectionSnapshot.parseSnapshot(
              jsonEncode(collectionRaw),
            )
          : StreamSourceCollectionSnapshot.empty();
      final workRaw = _decodeEmbeddedJson(snapshot[_workPreferencesKey]);
      final workPreferences = workRaw != null
          ? _normalizeJsonMap(workRaw)
          : const <String, Object?>{};
      final projectedRecent = _decodeRecent(snapshot[_projectedRecentKey]);
      return StreamSourceSnapshotAggregate(
        ruleBinding: nativeBinding,
        collection: collection,
        workPreferences: workPreferences,
        projectedRecentPlayback: projectedRecent,
      );
    }
    final binding = StreamRuleBindingSnapshot.parseSnapshot(jsonEncode(raw));
    return StreamSourceSnapshotAggregate(
      ruleBinding: binding,
      collection: StreamSourceCollectionSnapshot.empty(),
      workPreferences: const <String, Object?>{},
      projectedRecentPlayback: const <String, Map<String, DateTime>>{},
    );
  }

  static StreamSourceSnapshotAggregate decode(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return StreamSourceSnapshotAggregate.empty();
    }
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return StreamSourceSnapshotAggregate.empty();
    }
    if (decoded is! Map) return StreamSourceSnapshotAggregate.empty();
    return decodeMap(_asStringMap(decoded));
  }

  static String projectedRepositoryRuleId({
    required String repositoryId,
    required String collectionId,
    required String itemId,
  }) =>
      _projectedRuleId('repo|$repositoryId|$collectionId|$itemId');

  static String projectedDirectRuleId(String itemId) =>
      _projectedRuleId('direct|$itemId');

  static _ProjectionBuild _buildProjection(
    StreamSourceCollectionSnapshot collection,
  ) {
    final entries = <Map<String, Object?>>[];
    final infos = <String, _ProjectedRuleInfo>{};
    for (final repository in collection.repositories) {
      for (final sourceCollection in repository.collections) {
        for (final item in sourceCollection.orderedItems) {
          final block = collection.blockForIdentity(
            repositoryId: repository.repositoryId,
            upstreamId: item.upstreamId,
            itemId: item.itemId,
          );
          final blocked = item.safety != StreamSourceItemSafety.active ||
              block != null;
          final enabled = item.enabled &&
              !blocked &&
              repository.enabled &&
              !sourceCollection.paused;
          final ruleId = projectedRepositoryRuleId(
            repositoryId: repository.repositoryId,
            collectionId: sourceCollection.collectionId,
            itemId: item.itemId,
          );
          final projected = _projectItem(
            item,
            ruleId: ruleId,
            enabled: enabled,
          );
          entries.add(projected.json);
          infos[ruleId] = _ProjectedRuleInfo(
            ruleId: ruleId,
            version: projected.version,
            blocked: blocked,
          );
        }
      }
    }
    for (final item in collection.directItems) {
      final block = collection.blockForIdentity(
        repositoryId: null,
        upstreamId: item.upstreamId,
        itemId: item.itemId,
      );
      final blocked = item.safety != StreamSourceItemSafety.active ||
          block != null;
      final ruleId = projectedDirectRuleId(item.itemId);
      final projected = _projectItem(
        item,
        ruleId: ruleId,
        enabled: item.enabled && !blocked,
      );
      entries.add(projected.json);
      infos[ruleId] = _ProjectedRuleInfo(
        ruleId: ruleId,
        version: projected.version,
        blocked: blocked,
      );
    }
    return _ProjectionBuild(entries: entries, infos: infos);
  }
}

final class _ProjectedJsonRule {
  const _ProjectedJsonRule({
    required this.json,
    required this.version,
  });

  final Map<String, Object?> json;
  final String version;
}

_ProjectedJsonRule _projectItem(
  StreamSourceItem item, {
  required String ruleId,
  required bool enabled,
}) {
  Object? persisted;
  try {
    persisted = jsonDecode(item.ruleJson);
  } catch (_) {
    throw const StreamSourceCollectionException(
      'invalid_rule',
      '规则声明无法读取',
    );
  }
  final persistedMap = persisted is Map ? _asStringMap(persisted) : null;
  if (persistedMap == null) {
    throw const StreamSourceCollectionException(
      'invalid_rule',
      '规则声明必须为对象',
    );
  }
  final persistedBatch = const StreamRuleImporter().importPersisted(persistedMap);
  if (persistedBatch.entries.length != 1) {
    throw const StreamSourceCollectionException('invalid_rule', '规则声明无效');
  }
  final persistedEntry = persistedBatch.entries.single;
  if (persistedEntry.rule == null || persistedEntry.compiled == null) {
    if (_hasDangerousDiagnostic(persistedEntry.diagnostics)) {
      throw const StreamSourceCollectionException(
        'dangerous_rule',
        '规则包含危险或敏感内容',
      );
    }
    throw const StreamSourceCollectionException('invalid_rule', '规则声明无效');
  }
  final payload = _asStringMap(persistedEntry.rule!.payload);
  payload['id'] = ruleId;
  if (payload.containsKey('ruleId')) payload['ruleId'] = ruleId;
  payload['useNativePlayer'] = item.useNativePlayer;
  payload['antiCrawlerEnabled'] = item.antiCrawlerEnabled;
  if (item.permissions.useWebview) {
    payload['useWebview'] = true;
  } else {
    payload.remove('useWebview');
  }
  if (_containsUnsafeContent(payload)) {
    throw const StreamSourceCollectionException(
      'dangerous_rule',
      '规则包含危险或敏感内容',
    );
  }
  final batch = const StreamRuleImporter().importPayload(payload);
  if (batch.entries.length != 1) {
    throw const StreamSourceCollectionException('invalid_rule', '规则声明无效');
  }
  final entry = batch.entries.single;
  if (entry.disposition != StreamRuleImportDisposition.added ||
      entry.rule == null ||
      entry.compiled == null) {
    if (_hasDangerousDiagnostic(entry.diagnostics)) {
      throw const StreamSourceCollectionException(
        'dangerous_rule',
        '规则包含危险或敏感内容',
      );
    }
    throw const StreamSourceCollectionException('invalid_rule', '规则声明无效');
  }
  final document = entry.rule!;
  return _ProjectedJsonRule(
    json: <String, Object?>{
      'enabled': enabled,
      'document': document.toJson(),
      'history': const <Object?>[],
    },
    version: document.version,
  );
}

bool _hasDangerousDiagnostic(List<StreamRuleDiagnostic> diagnostics) =>
    diagnostics.any((diagnostic) => _dangerousRuleCodes.contains(diagnostic.code));

final class StreamSourceSnapshotBinding {
  StreamSourceSnapshotBinding({
    required this.repositoryResolver,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Future<SqliteLibraryRepository?> Function() repositoryResolver;
  final DateTime Function() _clock;
  int _sequence = 0;
  String? _legacyBaseSnapshotId;
  String? _legacyBaseStructure;

  Future<StreamSourceSnapshotDocument?> read() async {
    final repo = await _resolveRepository();
    if (repo == null) return null;
    try {
      final latest =
          await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
      if (latest == null) return null;
      return StreamSourceSnapshotDocument(
        snapshotId: latest.snapshotId,
        ruleVersion: latest.ruleVersion,
        createdAt: latest.createdAt,
        aggregate: StreamSourceSnapshotCodec.decodeMap(latest.rules),
      );
    } catch (_) {
      return null;
    }
  }

  Future<StreamSourceSnapshotPreview?> preview(
    StreamSourceSnapshotAggregate Function(StreamSourceSnapshotAggregate current)
        mutate,
  ) async {
    final repo = await _resolveRepository();
    if (repo == null) return null;
    StreamSourceSnapshotDocument? document;
    try {
      final latest =
          await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
      if (latest != null) {
        document = StreamSourceSnapshotDocument(
          snapshotId: latest.snapshotId,
          ruleVersion: latest.ruleVersion,
          createdAt: latest.createdAt,
          aggregate: StreamSourceSnapshotCodec.decodeMap(latest.rules),
        );
      }
    } catch (_) {
      return null;
    }
    final current = document?.aggregate ?? StreamSourceSnapshotAggregate.empty();
    return StreamSourceSnapshotPreview(
      baseSnapshotId: document?.snapshotId,
      aggregate: mutate(current),
    );
  }

  StreamSourceSnapshotPreview previewFrom(
    StreamSourceSnapshotDocument? base,
    StreamSourceSnapshotAggregate candidate,
  ) =>
      StreamSourceSnapshotPreview(
        baseSnapshotId: base?.snapshotId,
        aggregate: candidate,
      );

  Future<StreamRuleSnapshotSaveResult> confirm(
    StreamSourceSnapshotPreview preview,
  ) async {
    final repo = await _resolveRepository();
    if (repo == null) {
      throw StateError('Source snapshot repository unavailable');
    }
    final encoded = StreamSourceSnapshotCodec.encodeMap(preview.aggregate);
    final canonical = _canonicalJson(encoded);
    final digest = _sha256Hex(canonical);
    final latest =
        await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
    if (latest != null) {
      final latestAggregate = StreamSourceSnapshotCodec.decodeMap(latest.rules);
      if (_crossesRevocation(
        latestAggregate.collection,
        preview.aggregate.collection,
      )) {
        return const StreamRuleSnapshotSaveResult(
          StreamRuleSnapshotSaveOutcome.conflict,
        );
      }
    }
    final stamp = _nextStamp(latest?.createdAt);
    final sequence = ++_sequence;
    final seed =
        '$digest|${preview.baseSnapshotId ?? 'empty'}|${stamp.microsecondsSinceEpoch}|$sequence';
    final snapshot = StreamRuleSnapshot(
      snapshotId: 'srcsnap_${_sha256Hex(seed).substring(0, 32)}',
      scopeKey: kStreamSourceSnapshotScopeKey,
      ruleVersion: 'srcv_${_sha256Hex('v|$seed').substring(0, 24)}',
      digest: digest,
      rules: encoded,
      sourceLabel: 'stream_source_snapshot',
      observedAt: stamp,
      createdAt: stamp,
    );
    return repo.compareAndSaveStreamRuleSnapshot(
      snapshot,
      expectedSnapshotId: preview.baseSnapshotId,
    );
  }

  Future<bool> recordVerifiedPlayback({
    required String ruleId,
    required String ruleVersion,
    required DateTime playedAt,
  }) async {
    final id = ruleId.trim();
    final version = ruleVersion.trim();
    if (id.isEmpty || version.isEmpty) return false;
    for (var attempt = 0; attempt < 4; attempt++) {
      final repo = await _resolveRepository();
      if (repo == null) return false;
      final StreamRuleSnapshot? latest;
      try {
        latest = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
      } catch (_) {
        return false;
      }
      if (latest == null) return false;
      final aggregate = StreamSourceSnapshotCodec.decodeMap(latest.rules);
      final candidate = _applyPlayback(
        aggregate,
        ruleId: id,
        ruleVersion: version,
        playedAt: playedAt,
      );
      if (candidate == null) return false;
      try {
        final result = await confirm(
          StreamSourceSnapshotPreview(
            baseSnapshotId: latest.snapshotId,
            aggregate: candidate,
          ),
        );
        if (result.outcome == StreamRuleSnapshotSaveOutcome.added) return true;
        if (result.outcome != StreamRuleSnapshotSaveOutcome.conflict) {
          return false;
        }
      } catch (_) {
        return false;
      }
    }
    return false;
  }

  Future<String?> readRuleSnapshot() async {
    final repo = await _resolveRepository();
    if (repo == null) return null;
    try {
      final latest =
          await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
      if (latest == null) return null;
      final aggregate = StreamSourceSnapshotCodec.decodeMap(latest.rules);
      final encoded = StreamSourceSnapshotCodec.encode(aggregate);
      _legacyBaseSnapshotId = latest.snapshotId;
      _legacyBaseStructure = _structureSignature(
        StreamRuleBindingSnapshot.parseSnapshot(encoded),
      );
      return encoded;
    } catch (_) {
      return null;
    }
  }

  Future<bool> writeRuleSnapshot(String rawJson) async {
    Object? raw;
    try {
      raw = jsonDecode(rawJson);
    } catch (_) {
      return false;
    }
    if (raw is! Map) return false;
    final decodedRaw = _asStringMap(raw);
    if (_containsUnsafeContent(decodedRaw)) return false;
    final rawRules = decodedRaw['rules'];
    final incoming = StreamRuleBindingSnapshot.parseSnapshot(rawJson);
    if (rawRules is List && rawRules.isNotEmpty && incoming.rules.isEmpty) {
      return false;
    }
    final repo = await _resolveRepository();
    if (repo == null) return false;
    try {
      final latest =
          await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
      final latestId = latest?.snapshotId;
      final latestAggregate = latest == null
          ? StreamSourceSnapshotAggregate.empty()
          : StreamSourceSnapshotCodec.decodeMap(latest.rules);
      final baseId = _legacyBaseSnapshotId;
      final stale = baseId != null && baseId != latestId;
      if (stale) {
        final baseStructure = _legacyBaseStructure;
        if (baseStructure == null ||
            _structureSignature(incoming) != baseStructure) {
          return false;
        }
        return await _writePlaybackOnly(repo, incoming);
      }
      final candidate = _mergeLegacyU2Update(latestAggregate, incoming);
      final result = await confirm(
        StreamSourceSnapshotPreview(
          baseSnapshotId: latestId,
          aggregate: candidate,
        ),
      );
      if (result.outcome == StreamRuleSnapshotSaveOutcome.added) {
        _legacyBaseSnapshotId = result.snapshot!.snapshotId;
        _legacyBaseStructure = _structureSignature(incoming);
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _writePlaybackOnly(
    SqliteLibraryRepository repo,
    StreamRuleBindingSnapshot incoming,
  ) async {
    for (var attempt = 0; attempt < 4; attempt++) {
      final StreamRuleSnapshot? latest;
      try {
        latest = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
      } catch (_) {
        return false;
      }
      if (latest == null) return false;
      final aggregate = StreamSourceSnapshotCodec.decodeMap(latest.rules);
      var candidate = aggregate;
      var changed = false;
      for (final idEntry in incoming.recentPlayback.entries) {
        for (final versionEntry in idEntry.value.entries) {
          final updated = _applyPlayback(
            candidate,
            ruleId: idEntry.key,
            ruleVersion: versionEntry.key,
            playedAt: versionEntry.value,
          );
          if (updated != null) {
            candidate = updated;
            changed = true;
          }
        }
      }
      if (!changed) return false;
      final StreamRuleSnapshotSaveResult result;
      try {
        result = await confirm(
          StreamSourceSnapshotPreview(
            baseSnapshotId: latest.snapshotId,
            aggregate: candidate,
          ),
        );
      } catch (_) {
        return false;
      }
      if (result.outcome == StreamRuleSnapshotSaveOutcome.added) {
        _legacyBaseSnapshotId = result.snapshot!.snapshotId;
        _legacyBaseStructure = _structureSignature(incoming);
        return true;
      }
      if (result.outcome != StreamRuleSnapshotSaveOutcome.conflict) {
        return false;
      }
    }
    return false;
  }

  StreamSourceSnapshotAggregate _mergeLegacyU2Update(
    StreamSourceSnapshotAggregate latest,
    StreamRuleBindingSnapshot incoming,
  ) {
    final nativeRules = <StreamRuleStoredRule>[
      for (final rule in incoming.rules)
        if (!_projectedRulePattern.hasMatch(rule.document.id)) rule,
    ];
    final allowedVersions = <String, Set<String>>{};
    for (final rule in nativeRules) {
      final versions = allowedVersions.putIfAbsent(
        rule.document.id,
        () => <String>{},
      );
      versions.add(rule.document.version);
      for (final history in rule.history) {
        versions.add(history.document.version);
      }
    }
    final nativeRecent = <String, Map<String, DateTime>>{};
    for (final idEntry in incoming.recentPlayback.entries) {
      final allowed = allowedVersions[idEntry.key];
      if (allowed == null) continue;
      final kept = <String, DateTime>{};
      for (final versionEntry in idEntry.value.entries) {
        if (allowed.contains(versionEntry.key)) {
          kept[versionEntry.key] = versionEntry.value;
        }
      }
      if (kept.isNotEmpty) nativeRecent[idEntry.key] = kept;
    }
    final nativeBinding = StreamRuleBindingSnapshot(
      rules: nativeRules,
      autoSelectSource: incoming.autoSelectSource,
      recentPlayback: nativeRecent,
    );
    final projectedOrder = <String>[
      for (final rule in incoming.rules)
        if (_projectedRulePattern.hasMatch(rule.document.id)) rule.document.id,
    ];
    final orderedCollection = _applyProjectedRuleOrder(
      latest.collection,
      projectedOrder,
    );
    var candidate = latest.copyWith(
      ruleBinding: nativeBinding,
      collection: orderedCollection,
    );
    for (final idEntry in incoming.recentPlayback.entries) {
      if (allowedVersions.containsKey(idEntry.key)) continue;
      for (final versionEntry in idEntry.value.entries) {
        final updated = _applyPlayback(
          candidate,
          ruleId: idEntry.key,
          ruleVersion: versionEntry.key,
          playedAt: versionEntry.value,
        );
        if (updated != null) candidate = updated;
      }
    }
    return candidate;
  }

  StreamSourceCollectionSnapshot _applyProjectedRuleOrder(
    StreamSourceCollectionSnapshot collection,
    List<String> orderedRuleIds,
  ) {
    if (orderedRuleIds.isEmpty) return collection;
    final rank = <String, int>{
      for (var i = 0; i < orderedRuleIds.length; i++)
        orderedRuleIds[i]: i,
    };
    var updated = collection;
    for (final repository in collection.repositories) {
      for (final sourceCollection in repository.collections) {
        final current = sourceCollection.orderedItems;
        if (current.length < 2) continue;
        final ruleIdByItemId = <String, String>{
          for (final item in current)
            item.itemId: StreamSourceSnapshotCodec.projectedRepositoryRuleId(
              repositoryId: repository.repositoryId,
              collectionId: sourceCollection.collectionId,
              itemId: item.itemId,
            ),
        };
        final rows = <({String itemId, int? rank, int order})>[
          for (var i = 0; i < current.length; i++)
            (
              itemId: current[i].itemId,
              rank: rank[ruleIdByItemId[current[i].itemId]],
              order: i,
            ),
        ];
        rows.sort((a, b) {
          if (a.rank != null && b.rank != null) {
            final byRank = a.rank!.compareTo(b.rank!);
            if (byRank != 0) return byRank;
          } else if (a.rank != null) {
            return -1;
          } else if (b.rank != null) {
            return 1;
          }
          return a.order.compareTo(b.order);
        });
        final desired = rows.map((row) => row.itemId).toList(growable: false);
        if (_sameOrder(desired, current.map((item) => item.itemId))) continue;
        updated = reorderSourceCollection(
          updated,
          repository.repositoryId,
          sourceCollection.collectionId,
          desired,
        );
      }
    }
    final direct = collection.directItems;
    if (direct.length >= 2) {
      final rows = <({StreamSourceItem item, int? rank, int order})>[
        for (var i = 0; i < direct.length; i++)
          (
            item: direct[i],
            rank: rank[
              StreamSourceSnapshotCodec.projectedDirectRuleId(direct[i].itemId)
            ],
            order: i,
          ),
      ];
      rows.sort((a, b) {
        if (a.rank != null && b.rank != null) {
          final byRank = a.rank!.compareTo(b.rank!);
          if (byRank != 0) return byRank;
        } else if (a.rank != null) {
          return -1;
        } else if (b.rank != null) {
          return 1;
        }
        return a.order.compareTo(b.order);
      });
      final desired = rows.map((row) => row.item).toList(growable: false);
      if (!_sameOrder(
        desired.map((item) => item.itemId),
        direct.map((item) => item.itemId),
      )) {
        updated = updated.copyWith(directItems: desired);
      }
    }
    return updated;
  }

  bool _sameOrder(Iterable<String> a, Iterable<String> b) {
    final left = a.iterator;
    final right = b.iterator;
    while (true) {
      final hasLeft = left.moveNext();
      final hasRight = right.moveNext();
      if (hasLeft != hasRight) return false;
      if (!hasLeft) return true;
      if (left.current != right.current) return false;
    }
  }

  StreamSourceSnapshotAggregate? _applyPlayback(
    StreamSourceSnapshotAggregate aggregate, {
    required String ruleId,
    required String ruleVersion,
    required DateTime playedAt,
  }) {
    final nativeRules = aggregate.ruleBinding.rules;
    for (final rule in nativeRules) {
      if (rule.document.id != ruleId) continue;
      if (rule.document.version != ruleVersion) return null;
      final existing = aggregate.ruleBinding.recentPlayback[ruleId]?[ruleVersion];
      if (existing != null && !playedAt.isAfter(existing)) return null;
      final recent = _copyRecent(aggregate.ruleBinding.recentPlayback);
      recent.putIfAbsent(ruleId, () => <String, DateTime>{})[ruleVersion] =
          playedAt;
      return aggregate.copyWith(
        ruleBinding: aggregate.ruleBinding.copyWith(recentPlayback: recent),
      );
    }
    final projection =
        StreamSourceSnapshotCodec._buildProjection(aggregate.collection);
    final info = projection.infos[ruleId];
    if (info == null || info.version != ruleVersion || info.blocked) {
      return null;
    }
    final existing = aggregate.projectedRecentPlayback[ruleId]?[ruleVersion];
    if (existing != null && !playedAt.isAfter(existing)) return null;
    final recent = _copyRecent(aggregate.projectedRecentPlayback);
    recent.putIfAbsent(ruleId, () => <String, DateTime>{})[ruleVersion] =
        playedAt;
    return aggregate.copyWith(projectedRecentPlayback: recent);
  }

  DateTime _nextStamp(DateTime? latestCreated) {
    var stamp = _clock().toUtc();
    if (latestCreated != null && !stamp.isAfter(latestCreated)) {
      stamp = latestCreated.add(const Duration(microseconds: 1));
    }
    return stamp;
  }

  Future<SqliteLibraryRepository?> _resolveRepository() async {
    try {
      return await repositoryResolver();
    } catch (_) {
      return null;
    }
  }
}

String _projectedRuleId(String namespace) =>
    '$_projectedRulePrefix${_sha256Hex(namespace).substring(0, 24)}';

String _structureSignature(StreamRuleBindingSnapshot binding) =>
    _canonicalJson(<String, Object?>{
      'autoSelectSource': binding.autoSelectSource,
      'rules': <Object?>[
        for (final rule in binding.rules)
          <String, Object?>{
            'enabled': rule.enabled,
            'document': rule.document.toJson(),
            'history': <Object?>[
              for (final history in rule.history)
                <String, Object?>{
                  'enabled': history.enabled,
                  'document': history.document.toJson(),
                },
            ],
          },
      ],
    });

bool _crossesRevocation(
  StreamSourceCollectionSnapshot latest,
  StreamSourceCollectionSnapshot candidate,
) {
  for (final block in latest.blockRecords) {
    final next = candidate.blockForIdentity(
      repositoryId: block.repositoryId,
      upstreamId: block.upstreamId,
      itemId: block.itemId,
    );
    if (next == null || next.safety == StreamSourceItemSafety.active) {
      return true;
    }
  }
  return false;
}

Map<String, Object?> _asStringMap(Map<Object?, Object?> raw) {
  final result = <String, Object?>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) {
      throw const FormatException('Invalid map key');
    }
    result[key] = entry.value;
  }
  return result;
}

Map<String, Object?>? _decodeEmbeddedJson(Object? raw) {
  Object? decoded = raw;
  if (raw is String) {
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }
  if (decoded is Map) return _asStringMap(decoded);
  return null;
}

Map<String, Object?> _sanitizeStoredRuleForStorage(StreamRuleStoredRule rule) {
  Map<String, Object?> sanitizeVersion(Map<String, Object?> raw) {
    final documentRaw = raw['document'];
    if (documentRaw is Map) {
      final document = _asStringMap(documentRaw);
      final ruleRaw = document['rule'];
      if (ruleRaw is Map) {
        document['rule'] = _stripWebviewForStorage(ruleRaw);
      }
      raw['document'] = document;
    }
    return raw;
  }

  final raw = Map<String, Object?>.from(rule.toJson());
  sanitizeVersion(raw);
  final historyRaw = raw['history'];
  if (historyRaw is List) {
    raw['history'] = <Object?>[
      for (final item in historyRaw)
        if (item is Map) sanitizeVersion(_asStringMap(item)) else item,
    ];
  }
  return raw;
}

Object? _stripWebviewForStorage(Object? value) {
  if (value is Map) {
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) {
        throw const FormatException('Invalid map key');
      }
      final lower = key.toLowerCase();
      if (lower == 'usewebview' || lower == 'webview') {
        if (entry.value == true) {
          result[key] = true;
        }
        continue;
      }
      result[key] = _stripWebviewForStorage(entry.value);
    }
    return result;
  }
  if (value is List) {
    return <Object?>[for (final item in value) _stripWebviewForStorage(item)];
  }
  return value;
}

Map<String, Object?> _normalizeJsonMap(Map<String, Object?> raw) {
  final encoded = jsonEncode(raw);
  final decoded = jsonDecode(encoded);
  if (decoded is! Map) {
    throw ArgumentError('Work preferences must be a JSON object');
  }
  return Map<String, Object?>.unmodifiable(_freezeJsonMap(decoded));
}

Map<String, Object?> _freezeJsonMap(Map<Object?, Object?> raw) {
  final result = <String, Object?>{};
  for (final entry in raw.entries) {
    final key = entry.key;
    if (key is! String) {
      throw ArgumentError('JSON object keys must be strings');
    }
    result[key] = _freezeJsonValue(entry.value);
  }
  return result;
}

Object? _freezeJsonValue(Object? value) {
  if (value is Map) {
    return Map<String, Object?>.unmodifiable(_freezeJsonMap(value));
  }
  if (value is List) {
    return List<Object?>.unmodifiable(
      <Object?>[for (final item in value) _freezeJsonValue(item)],
    );
  }
  return value;
}

Map<String, Map<String, DateTime>> _normalizeRecent(
  Map<String, Map<String, DateTime>> raw,
) =>
    Map<String, Map<String, DateTime>>.unmodifiable(<String, Map<String, DateTime>>{
      for (final entry in raw.entries)
        entry.key: Map<String, DateTime>.unmodifiable(
          <String, DateTime>{
            for (final version in entry.value.entries)
              version.key: version.value,
          },
        ),
    });

Map<String, Map<String, DateTime>> _copyRecent(
  Map<String, Map<String, DateTime>> raw,
) =>
    <String, Map<String, DateTime>>{
      for (final entry in raw.entries)
        entry.key: Map<String, DateTime>.from(entry.value),
    };

Map<String, Object?> _encodeRecent(
  Map<String, Map<String, DateTime>> recent,
) =>
    <String, Object?>{
      for (final entry in recent.entries)
        if (entry.value.isNotEmpty)
          entry.key: <String, Object?>{
            for (final version in entry.value.entries)
              version.key: version.value.toUtc().toIso8601String(),
          },
    };

Map<String, Map<String, DateTime>> _decodeRecent(Object? raw) {
  if (raw is! Map) return const <String, Map<String, DateTime>>{};
  final result = <String, Map<String, DateTime>>{};
  for (final idEntry in raw.entries) {
    final id = idEntry.key;
    final versionsRaw = idEntry.value;
    if (id is! String || versionsRaw is! Map) continue;
    final versions = <String, DateTime>{};
    for (final versionEntry in versionsRaw.entries) {
      final version = versionEntry.key;
      final rawAt = versionEntry.value;
      if (version is! String || rawAt is! String) continue;
      final parsed = DateTime.tryParse(rawAt);
      if (parsed != null) versions[version] = parsed;
    }
    if (versions.isNotEmpty) result[id] = versions;
  }
  return _normalizeRecent(result);
}

bool _containsUnsafeContent(
  Object? value, {
  bool headerContext = false,
  bool antiCrawlerConfig = false,
}) {
  if (value is String) {
    if (StreamRuleSafety.containsSecretValue(
          value,
          headerContext: headerContext,
        ) ||
        StreamRuleSafety.containsDangerousValue(value)) {
      return true;
    }
    return false;
  }
  if (value is List) {
    return value.any(
      (item) => _containsUnsafeContent(
        item,
        headerContext: headerContext,
        antiCrawlerConfig: antiCrawlerConfig,
      ),
    );
  }
  if (value is Map) {
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) return true;
      final lower = key.toLowerCase();
      final isHeaderMap = lower == 'headers' || lower == 'header';
      if (isHeaderMap && !_isSafeDeclarativeHeaderMap(entry.value)) return true;
      if (StreamRuleSafety.isSensitiveKey(key)) return true;
      final allowAntiCrawler = antiCrawlerConfig &&
          StreamRuleSafety.isAntiCrawlerDeclarativeKey(key);
      if (StreamRuleSafety.isDangerousKey(key) && !allowAntiCrawler) {
        return true;
      }
      if (_containsUnsafeContent(
        entry.value,
        headerContext: headerContext || isHeaderMap,
        antiCrawlerConfig: lower == 'anticrawlerconfig',
      )) {
        return true;
      }
    }
    return false;
  }
  return false;
}

const Set<String> _safeDeclarativeHeaderNames = <String>{
  'accept',
  'accept-language',
  'content-type',
};

bool _isSafeDeclarativeHeaderMap(Object? value) {
  if (value is! Map) return false;
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) return false;
    if (!_safeDeclarativeHeaderNames.contains(key.trim().toLowerCase())) {
      return false;
    }
    if (entry.value is! String) return false;
  }
  return true;
}

String _canonicalJson(Object? value) {
  Object? normalize(Object? current) {
    if (current is Map) {
      final keys = current.keys.map((key) => key.toString()).toList()..sort();
      return <String, Object?>{
        for (final key in keys) key: normalize(current[key]),
      };
    }
    if (current is List) {
      return current.map(normalize).toList(growable: false);
    }
    return current;
  }

  return jsonEncode(normalize(value));
}

String _sha256Hex(String text) =>
    sha256.convert(utf8.encode(text)).toString();
