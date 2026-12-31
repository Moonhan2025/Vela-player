import 'dart:async' show Zone;
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../app/stream_play/management_index.dart';
import '../../app/playback_orchestrator/index.dart' show WorkspaceRepositoryResolver, WorkspaceRuleSnapshots, StreamRuleSnapshot, StreamRuleSnapshotSaveOutcome, StreamRuleSnapshotSaveResult;
import 'stream_rule_binding.dart';
import 'stream_workspace/store.dart';
import 'stream_rule_snapshot_worker.dart';

const String kStreamSourceSnapshotSchema = 'vela.stream_source_snapshot.v1';
const String kStreamSourceSnapshotScopeKey = 'workspace:stream_rules';

const String _sourceSnapshotKey = 'sourceSnapshot';
const String _nativeRuleBindingKey = 'nativeRuleBinding';
const String _sourceCollectionKey = 'sourceCollection';
const String _workPreferencesKey = 'workPreferences';
const String _projectedRecentKey = 'projectedRecentPlayback';
const String _projectedRulePrefix = 'srcp_';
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
    this.top, this.owner,
    required this.aggregate,
  });

  final StreamRuleBindingSnapshot? top;
  final Object? owner;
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
    // Each native version identifies the exact imported payload, including
    // disabled flags. Only collection projections derive flags from permissions.
    final nativeRulesJson = <Object?>[
      for (final rule in aggregate.ruleBinding.rules) rule.toJson(),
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
        nativeBinding = StreamRuleBindingSnapshot.parseMap(nativeRaw);
      } else {
        final fallback = Map<String, Object?>.from(raw)
          ..remove(_sourceSnapshotKey);
        nativeBinding = StreamRuleBindingSnapshot.parseMap(fallback);
      }
      final collectionRaw = _decodeEmbeddedJson(snapshot[_sourceCollectionKey]);
      final collection = collectionRaw != null
          ? StreamSourceCollectionSnapshot.parseMap(collectionRaw)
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
    final binding = StreamRuleBindingSnapshot.parseMap(raw);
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
  if (StreamRuleSafety.snapshotRejectionCode(persistedMap) case final code?) {
    currentRuleEditor?.reject(code);
    throw const StreamSourceCollectionException('dangerous_rule', '规则包含危险或敏感内容');
  }
  final persistedBatch = importSnapshotRule(persistedMap,persisted:true);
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
  if (StreamRuleSafety.snapshotRejectionCode(payload) case final code?) {
    currentRuleEditor?.reject(code);
    throw const StreamSourceCollectionException('dangerous_rule', '规则包含危险或敏感内容');
  }
  final batch = importSnapshotRule(payload);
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

enum PreferenceIssue implements Exception {
  unavailable('偏好未保存，请检查本地存储后重试'),
  changed('规则或偏好已变更，请重新打开选源'),
  unknown('偏好保存结果未确认，请重新打开核对');

  const PreferenceIssue(this.message);
  final String message;
}

final class StreamSourceSnapshotBinding {
  StreamSourceSnapshotBinding({
    required this.repositoryResolver,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final WorkspaceRepositoryResolver repositoryResolver;
  final DateTime Function() _clock;
  final cache = RuleSnapshotCache();
  int _readToken = 0;
  WorkspaceRuleSnapshots? _repository;
  Future<RuleSnapshotResult> _load(StreamRuleSnapshot latest) => cache.load(
    null,
    stored: latest.rules,
    scope: latest.scopeKey,
    id: latest.snapshotId,
    version: latest.ruleVersion,
  );
  int _sequence = 0;
  // Unscoped legacy callers may pin their first read, never a passive refresh.
  RuleEditorBase? _legacyBase;

  Future<StreamSourceSnapshotDocument?> read() async {
    final repo = await _resolveRepository();
    if (repo == null) return null;
    try {
      final latest =
          await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
      if (latest == null) return null;
      final loaded = await _load(latest);
      return StreamSourceSnapshotDocument(
        snapshotId: latest.snapshotId,
        ruleVersion: latest.ruleVersion,
        createdAt: latest.createdAt,
        aggregate: loaded.aggregate,
        top: loaded.top, owner: repo,
      );
    } catch (_) {
      return null;
    }
  }

  Future<StreamSourceSnapshotDocument> savePreference(String workId, String id, String version, {
    required bool Function() current, required StreamSourceSnapshotDocument base, String? revision,
  }) async {
    final key = 'workPreferredRule:$workId';
    bool accepts(StreamSourceSnapshotDocument doc) {
      final rule = doc.top?.enabledSources.where((r) => r.ruleId == id).singleOrNull;
      return rule != null && rule.version == version && rule.compiled.compatible &&
          (rule.compiled.playReady || rule.compiled.requiresWebview) &&
          (revision == null || revision == catalogRuleRevision(rule.compiled));
    }
    var expired = false;
    var submitted = false;
    Future<StreamSourceSnapshotDocument> commit() async {
      final repo = await _resolveRepository();
      if (repo == null) throw PreferenceIssue.unavailable;
      if (!identical(repo, base.owner)) throw PreferenceIssue.changed;
      bool live() => !expired && current() && identical(repo, _repository);
      if (!live() || !accepts(base)) throw PreferenceIssue.changed;
      final prefs = base.aggregate.workPreferences;
      if (prefs[key] == id) {
        final same = await read();
        if (same == null || same.snapshotId != base.snapshotId || !live() || !accepts(same)) throw PreferenceIssue.changed;
        return same;
      }
      final preview = previewFrom(base, base.aggregate.copyWith(workPreferences: {...prefs, key: id}));
      final saved = await _confirm(repo, preview, beforeCommit: () {
        if (!live()) throw PreferenceIssue.changed;
        submitted = true;
      });
      if (saved.outcome == StreamRuleSnapshotSaveOutcome.conflict) throw PreferenceIssue.changed;
      final receipt = saved.snapshot;
      if (receipt == null || !live()) throw PreferenceIssue.unknown;
      final actual = await read();
      if (actual == null || !live() || actual.snapshotId != receipt.snapshotId ||
          actual.ruleVersion != receipt.ruleVersion || actual.aggregate.workPreferences[key] != id ||
          !accepts(actual)) {
        throw PreferenceIssue.unknown;
      }
      return actual;
    }
    try {
      return await commit().timeout(const Duration(seconds: 15));
    } on PreferenceIssue {
      rethrow;
    } catch (_) {
      throw submitted ? PreferenceIssue.unknown : PreferenceIssue.unavailable;
    } finally {
      expired = true;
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
    return _confirm(repo, preview);
  }

  Future<StreamRuleSnapshotSaveResult> _confirm(
    WorkspaceRuleSnapshots repo,
    StreamSourceSnapshotPreview preview, {
    StreamRuleBindingSnapshot? expected,
    void Function()? beforeCommit,
  }) async {
    final encoded = StreamSourceSnapshotCodec.encodeMap(preview.aggregate);
    if (expected != null && (currentRuleEditor != null ||
        expected.rules.length > preview.aggregate.ruleBinding.rules.length)) {
      // Verify the exact projection that will be committed, including effective
      // state. Legacy saves may interleave owners; editors preserve group order.
      final rows = encoded['rules'] as List;
      final byId = {for (final row in expected.rules) row.ruleId: row};
      if (rows.length != byId.length) throw _manageOwner;
      for (var i = preview.aggregate.ruleBinding.rules.length; i < rows.length; i++) {
        final row = rows[i] as Map;
        final document = row['document'] as Map;
        final requested = byId[document['id']];
        if (requested == null || requested.version != document['version'] ||
            requested.enabled != row['enabled'] ||
            currentRuleEditor != null && expected.rules[i] != requested) {
          throw _manageOwner;
        }
      }
    }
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
        currentRuleEditor?.reject('authorization_changed');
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
    beforeCommit?.call();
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
    final editor = currentRuleEditor;
    final token = ++_readToken;
    try {
      final repo = await _resolveRepository();
      if (repo == null) throw StateError('Repository unavailable');
      var current = token;
      StreamRuleSnapshot? latest;
      RuleSnapshotResult? loaded;
      for (var retries = 0; ; retries++) {
        latest = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
        loaded = latest == null ? null : await _load(latest);
        if (!identical(repo, _repository)) throw StateError('Repository changed');
        if (current == _readToken) break;
        if (retries >= 2) throw StateError('Superseded snapshot read');
        // Re-read without invalidating the newer reader. Never publish the
        // superseded parse or advance its base to a different version.
        current = _readToken;
      }
      final RuleEditorBase base = (
        repository: repo,
        snapshotId: latest?.snapshotId,
        digest: loaded?.structureDigest ?? ruleStructureDigest(StreamRuleBindingSnapshot.empty()),
      );
      if (editor != null) {
        editor.capture(base);
      } else {
        _legacyBase ??= base;
      }
      return loaded?.encoded;
    } catch (_) {
      if (editor != null) rethrow;
      return null;
    }
  }

  Future<bool> writeRuleSnapshot(String rawJson) async {
    final editor = currentRuleEditor;
    final base = editor == null ? _legacyBase : editor.base;
    if (editor != null && base == null) return rejectRuleSave('snapshot_unavailable');
    try {
      final incoming = parseRuleSave(rawJson);
      final repo = await _resolveRepository();
      if (repo == null) return rejectRuleSave('repository_unavailable');
      final latest =
          await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
      if (!identical(repo, _repository) ||
          (base != null && !identical(base.repository, repo))) {
        return rejectRuleSave('snapshot_conflict');
      }
      if (base?.snapshotId != latest?.snapshotId) {
        // Only the legacy playback path may merge timestamps onto newer data.
        if (editor != null || base == null ||
            ruleStructureDigest(incoming) != base.digest) {
          return rejectRuleSave('snapshot_conflict');
        }
        return await _writePlaybackOnly(repo, incoming);
      }
      final latestAggregate = latest == null
          ? StreamSourceSnapshotAggregate.empty()
          : StreamSourceSnapshotCodec.decodeMap(latest.rules);
      final candidate = _mergeLegacyU2Update(latestAggregate, incoming);
      final result = await _confirm(
        repo,
        StreamSourceSnapshotPreview(
          baseSnapshotId: base?.snapshotId,
          aggregate: candidate,
        ),
        expected: incoming,
      );
      if (result.outcome == StreamRuleSnapshotSaveOutcome.added) {
        _readToken++;
        final RuleEditorBase committed = (
          repository: repo,
          snapshotId: result.snapshot!.snapshotId,
          digest: ruleStructureDigest(incoming),
        );
        if (editor != null) {
          editor.capture(committed);
        } else {
          _legacyBase = committed;
        }
        return true;
      }
      return rejectRuleSave(result.outcome == StreamRuleSnapshotSaveOutcome.duplicate
          ? 'snapshot_duplicate' : 'snapshot_conflict');
    } catch (error) {
      return rejectRuleSave(ruleSaveFailureCode(error));
    }
  }

  Future<bool> _writePlaybackOnly(
    WorkspaceRuleSnapshots repo,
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
        result = await _confirm(
          repo,
          StreamSourceSnapshotPreview(
            baseSnapshotId: latest.snapshotId,
            aggregate: candidate,
          ),
        );
      } catch (_) {
        return false;
      }
      if (result.outcome == StreamRuleSnapshotSaveOutcome.added) {
        _readToken++;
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
    // Classify by the owner's full identity. Native IDs can also start with srcp_.
    final remaining = {for (final row in incoming.rules) row.ruleId: row};
    final orderedCollection = _applyProjectedChanges(
      latest.collection,
      remaining,
      latest.ruleBinding.rules.map((row) => row.ruleId).toSet(),
    );
    final nativeRules = remaining.values.toList();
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
    var candidate = latest.copyWith(
      ruleBinding: nativeBinding,
      collection: orderedCollection,
      projectedRecentPlayback: Map.of(latest.projectedRecentPlayback)
        ..remove(Zone.current[#velaDeleteDirectRule]),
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

  StreamSourceCollectionSnapshot _applyProjectedChanges(
    StreamSourceCollectionSnapshot collection,
    Map<String, StreamRuleStoredRule> remaining,
    Set<String> nativeIds,
  ) {
    final rank = {for (final (i, id) in remaining.keys.indexed) id: i};
    var omitted = false;
    var updated = collection;
    for (final repo in collection.repositories) {
      for (final group in repo.collections) {
        final current = group.orderedItems;
        final order = <String, int>{};
        for (final item in current) {
          final id = StreamSourceSnapshotCodec.projectedRepositoryRuleId(
            repositoryId: repo.repositoryId,
            collectionId: group.collectionId,
            itemId: item.itemId,
          );
          if (nativeIds.contains(id)) throw _manageOwner;
          final row = remaining.remove(id);
          if (row == null) {
            omitted = true;
            continue;
          }
          if (row.history.isNotEmpty) throw _manageOwner;
          order[item.itemId] = rank[id]!;
          // A parent switch masks the item. An unrelated save must not write
          // that effective false back over the item's own preference.
          if (!repo.enabled || group.paused || item.isBlocked ||
              collection.blockForIdentity(repositoryId: repo.repositoryId,
                  upstreamId: item.upstreamId, itemId: item.itemId) != null) {
            if (row.enabled) throw _manageOwner;
          } else if (row.enabled != item.enabled) {
            updated = setSourceItemEnabled(updated, repo.repositoryId,
                group.collectionId, item.itemId, row.enabled);
          }
        }
        final desired = order.keys.toList()
          ..sort((a, b) => order[a]!.compareTo(order[b]!));
        if (!_sameOrder(desired, current.map((item) => item.itemId))) {
          updated = reorderSourceCollection(
            updated, repo.repositoryId, group.collectionId, desired,
          );
        }
      }
    }
    final direct = <StreamSourceItem>[];
    final priority = <String, int>{};
    var changed = false;
    for (final item in collection.directItems) {
      final id = StreamSourceSnapshotCodec.projectedDirectRuleId(item.itemId);
      if (nativeIds.contains(id)) throw _manageOwner;
      final row = remaining.remove(id);
      if (row == null) {
        if (Zone.current[#velaDeleteDirectRule] == id) {
          changed = true;
        } else {
          omitted = true;
        }
        continue;
      }
      if (row.history.isNotEmpty) throw _manageOwner;
      priority[item.itemId] = rank[id]!;
      final blocked = item.isBlocked || collection.blockForIdentity(
        repositoryId: null, upstreamId: item.upstreamId, itemId: item.itemId,
      ) != null;
      if (blocked && row.enabled) throw _manageOwner;
      if (!blocked && row.enabled != item.enabled) {
        direct.add(item.copyWith(enabled: row.enabled));
        changed = true;
      } else {
        direct.add(item);
      }
    }
    if (omitted) {
      // U2 clients can submit native rules alone, without a projection list.
      // Preserve every owner. Editors and partial projection lists must fail.
      if (currentRuleEditor == null && rank.length == remaining.length) {
        return collection;
      }
      throw _manageOwner;
    }
    direct.sort((a, b) => priority[a.itemId]!.compareTo(priority[b.itemId]!));
    if (changed || !_sameOrder(direct.map((item) => item.itemId), priority.keys)) {
      updated = updated.copyWith(
        revision: updated.revision + 1,
        directItems: direct,
      );
    }
    return updated;
  }

  static const _manageOwner = StreamSourceCollectionException(
    'manage_owner', '请前往所属仓库管理安装项，检查集合状态和授权。',
  );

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

  Future<WorkspaceRuleSnapshots?> _resolveRepository() async {
    try {
      final repo = WorkspaceRuleSnapshots.from(await repositoryResolver());
      if (!identical(repo, _repository)) {
        cache.clear();
        _legacyBase = null;
        _repository = repo;
      }
      return repo;
    } catch (_) {
      return null;
    }
  }
}

String _projectedRuleId(String namespace) =>
    '$_projectedRulePrefix${_sha256Hex(namespace).substring(0, 24)}';

String ruleStructureDigest(StreamRuleBindingSnapshot binding) =>
    _sha256Hex(_canonicalJson(<String, Object?>{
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
    }));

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

Map<String, Object?> _normalizeJsonMap(Map<String, Object?> raw) {
  return Map<String, Object?>.unmodifiable(_freezeJsonMap(raw));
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
    return List<Object?>.unmodifiable(<Object?>[
      for (final item in value) _freezeJsonValue(item),
    ]);
  }
  if (value == null ||
      value is String ||
      value is bool ||
      (value is num && value.isFinite)) {
    return value;
  }
  throw ArgumentError('Invalid JSON value');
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
