import 'dart:async';
import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show BindingBase;
import 'package:flutter/gestures.dart' show SamplingClock;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/stream_play/management_index.dart';
import '../../app/stream_play/management_index.dart' as rule_import;
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import 'stream_rule_snapshot_worker.dart';
import 'stream_workspace/store.dart';
import 'stream_rule_view.dart' as ui;
import 'stream_source_snapshot_binding.dart';

const String streamRuleBindingSnapshotSchema = 'vela.stream_rule_binding.v1';

// Operation-local state never enters shared cache entries or JSON.
typedef RuleEditorBase = ({Object repository, String? snapshotId, String digest});
typedef RuleEditorOperation = ({
  RuleEditorBase? base,
  void Function(RuleEditorBase) capture,
  void Function(String) reject,
});
RuleEditorOperation? get currentRuleEditor =>
    Zone.current[#velaRuleEditor] as RuleEditorOperation?;

typedef StreamRuleSnapshotReader = Future<String?> Function();
typedef StreamRuleSnapshotWriter = Future<bool> Function(String snapshotJson);

@immutable
final class StreamRuleStoredVersion {
  const StreamRuleStoredVersion({
    required this.document,
    required this.enabled,
    required this.compiled,
  });

  final StreamRuleDocument document;
  final bool enabled;
  final CompiledStreamRule compiled;
}

@immutable
final class StreamRuleStoredRule {
  StreamRuleStoredRule({
    required this.document,
    required this.enabled,
    required this.compiled,
    List<StreamRuleStoredVersion> history = const <StreamRuleStoredVersion>[],
  }) : history = List.unmodifiable(history);

  final StreamRuleDocument document;
  final bool enabled;
  final CompiledStreamRule compiled;
  final List<StreamRuleStoredVersion> history;

  String get ruleId => document.id;
  String get version => document.version;
  bool get canRollback => history.isNotEmpty;

  StreamRuleStoredRule copyWith({
    StreamRuleDocument? document,
    bool? enabled,
    CompiledStreamRule? compiled,
    List<StreamRuleStoredVersion>? history,
  }) => StreamRuleStoredRule(
    document: document ?? this.document,
    enabled: enabled ?? this.enabled,
    compiled: compiled ?? this.compiled,
    history: history ?? this.history,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'enabled': enabled,
    'document': document.toJson(),
    'history': <Object?>[
      for (final item in history)
        <String, Object?>{
          'enabled': item.enabled,
          'document': item.document.toJson(),
        },
    ],
  };
}

@immutable
final class StreamRuleEnabledSource {
  const StreamRuleEnabledSource({
    required this.ruleId,
    required this.version,
    required this.name,
    required this.document,
    required this.compiled,
  });

  final String ruleId;
  final String version;
  final String name;
  final StreamRuleDocument document;
  final CompiledStreamRule compiled;

  bool get playReady => compiled.playReady;
}

@immutable
final class StreamRuleBindingSnapshot {
  StreamRuleBindingSnapshot({
    List<StreamRuleStoredRule> rules = const <StreamRuleStoredRule>[],
    this.autoSelectSource = true,
    Map<String, Map<String, DateTime>> recentPlayback =
        const <String, Map<String, DateTime>>{},
  }) : rules = List.unmodifiable(rules),
       recentPlayback = Map<String, Map<String, DateTime>>.unmodifiable(
         <String, Map<String, DateTime>>{
           for (final entry in recentPlayback.entries)
             entry.key: Map<String, DateTime>.unmodifiable(entry.value),
         },
       );

  static StreamRuleBindingSnapshot empty() => StreamRuleBindingSnapshot();

  final List<StreamRuleStoredRule> rules;
  final bool autoSelectSource;
  final Map<String, Map<String, DateTime>> recentPlayback;

  List<StreamRuleEnabledSource> get enabledSources =>
      List<StreamRuleEnabledSource>.unmodifiable(<StreamRuleEnabledSource>[
        for (final rule in rules)
          if (rule.enabled)
            StreamRuleEnabledSource(
              ruleId: rule.document.id,
              version: rule.document.version,
              name: rule.document.name,
              document: rule.document,
              compiled: rule.compiled,
            ),
      ]);

  DateTime? recentFor(StreamRuleDocument document) =>
      recentPlayback[document.id]?[document.version];

  StreamRuleBindingSnapshot copyWith({
    List<StreamRuleStoredRule>? rules,
    bool? autoSelectSource,
    Map<String, Map<String, DateTime>>? recentPlayback,
  }) => StreamRuleBindingSnapshot(
    rules: rules ?? this.rules,
    autoSelectSource: autoSelectSource ?? this.autoSelectSource,
    recentPlayback: recentPlayback ?? this.recentPlayback,
  );

  String toJsonString() => jsonEncode(<String, Object?>{
    'schema': streamRuleBindingSnapshotSchema,
    'autoSelectSource': autoSelectSource,
    'rules': <Object?>[
      for (final rule in rules) rule.toJson(),
    ],
    'recentPlayback': <String, Object?>{
      for (final entry in recentPlayback.entries)
        entry.key: <String, Object?>{
          for (final versionEntry in entry.value.entries)
            versionEntry.key: versionEntry.value.toUtc().toIso8601String(),
        },
    },
  });

  static StreamRuleBindingSnapshot parseSnapshot(
    String? raw, {
    rule_import.StreamRuleImporter importer =
        const rule_import.StreamRuleImporter(),
  }) {
    if (raw == null || raw.trim().isEmpty) {
      return StreamRuleBindingSnapshot.empty();
    }
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return StreamRuleBindingSnapshot.empty();
    }
    if (decoded is! Map) return StreamRuleBindingSnapshot.empty();
    return parseMap(decoded, importer: importer);
  }

  static StreamRuleBindingSnapshot parseMap(
    Map<Object?, Object?> decoded, {
    rule_import.StreamRuleImporter importer =
        const rule_import.StreamRuleImporter(),
  }) {
    final schema = decoded['schema'];
    if (schema is String &&
        schema.isNotEmpty &&
        schema != streamRuleBindingSnapshotSchema) {
      return StreamRuleBindingSnapshot.empty();
    }
    final autoSelect = decoded['autoSelectSource'] is bool
        ? decoded['autoSelectSource'] as bool
        : true;
    final parsedRules = <StreamRuleStoredRule>[];
    final seenIds = <String>{};
    final rawRules = decoded['rules'];
    if (rawRules is List) {
      for (final item in rawRules) {
        final parsed = _parseStoredRule(item, importer);
        if (parsed == null) continue;
        if (!seenIds.add(parsed.document.id)) continue;
        parsedRules.add(parsed);
      }
    }
    final allowedVersions = <String, Set<String>>{};
    for (final rule in parsedRules) {
      final versions = allowedVersions.putIfAbsent(
        rule.document.id,
        () => <String>{},
      );
      versions.add(rule.document.version);
      for (final history in rule.history) {
        versions.add(history.document.version);
      }
    }
    final recent = <String, Map<String, DateTime>>{};
    final rawRecent = decoded['recentPlayback'];
    if (rawRecent is Map) {
      for (final idEntry in rawRecent.entries) {
        final id = idEntry.key;
        final versions = idEntry.value;
        if (id is! String || versions is! Map) continue;
        final allowed = allowedVersions[id];
        if (allowed == null) continue;
        for (final versionEntry in versions.entries) {
          final version = versionEntry.key;
          final rawAt = versionEntry.value;
          if (version is! String || rawAt is! String) continue;
          if (!allowed.contains(version)) continue;
          final at = DateTime.tryParse(rawAt);
          if (at == null) continue;
          recent.putIfAbsent(id, () => <String, DateTime>{})[version] = at;
        }
      }
    }
    return StreamRuleBindingSnapshot(
      rules: parsedRules,
      autoSelectSource: autoSelect,
      recentPlayback: recent,
    );
  }

  static Future<StreamRuleBindingSnapshot> load({
    required StreamRuleSnapshotReader readSnapshot,
    rule_import.StreamRuleImporter importer =
        const rule_import.StreamRuleImporter(),
  }) async {
    final raw = await readSnapshot();
    return parseSnapshot(raw, importer: importer);
  }

  static _ParsedStoredVersion? _parseStoredVersion(
    Object? raw,
    rule_import.StreamRuleImporter importer, {
    String? expectedId,
  }) {
    if (raw is! Map) return null;
    final documentRaw = raw['document'];
    if (documentRaw is! Map) return null;
    final payload = documentRaw['rule'];
    if (payload is! Map) return null;
    rule_import.StreamRuleImportBatch batch;
    try {
      batch = importSnapshotRule(payload);
    } catch (_) {
      return null;
    }
    if (batch.entries.length != 1) return null;
    final entry = batch.entries.single;
    if (entry.disposition != rule_import.StreamRuleImportDisposition.added) {
      currentRuleEditor?.reject(ruleImportFailureCode(entry));
      return null;
    }
    final document = entry.rule;
    final compiled = entry.compiled;
    if (document == null || compiled == null) return null;
    final storedId = documentRaw['id'];
    final storedVersion = documentRaw['version'];
    if (storedId is String && storedId != document.id) return null;
    if (storedVersion is String && storedVersion != document.version) return null;
    if (expectedId != null && document.id != expectedId) return null;
    final enabledRaw = raw['enabled'];
    final documentEnabledRaw = documentRaw['enabled'];
    final enabled = enabledRaw is bool
        ? enabledRaw
        : (documentEnabledRaw is bool
              ? documentEnabledRaw
              : document.enabled);
    return _ParsedStoredVersion(
      document: document,
      compiled: compiled,
      enabled: enabled,
    );
  }

  static StreamRuleStoredRule? _parseStoredRule(
    Object? raw,
    rule_import.StreamRuleImporter importer,
  ) {
    final main = _parseStoredVersion(raw, importer);
    if (main == null) return null;
    final history = <StreamRuleStoredVersion>[];
    final seenHistoryVersions = <String>{main.document.version};
    final rawHistory = raw is Map ? raw['history'] : null;
    if (rawHistory is List) {
      for (final item in rawHistory) {
        final parsed = _parseStoredVersion(
          item,
          importer,
          expectedId: main.document.id,
        );
        if (parsed == null) continue;
        if (!seenHistoryVersions.add(parsed.document.version)) continue;
        history.add(
          StreamRuleStoredVersion(
            document: parsed.document,
            enabled: parsed.enabled,
            compiled: parsed.compiled,
          ),
        );
      }
    }
    return StreamRuleStoredRule(
      document: main.document,
      enabled: main.enabled,
      compiled: main.compiled,
      history: history,
    );
  }
}

final class _ParsedStoredVersion {
  const _ParsedStoredVersion({
    required this.document,
    required this.compiled,
    required this.enabled,
  });

  final StreamRuleDocument document;
  final CompiledStreamRule compiled;
  final bool enabled;
}

StreamRuleBindingSnapshot recordVerifiedStreamRulePlayback(
  StreamRuleBindingSnapshot snapshot, {
  required String ruleId,
  required String ruleVersion,
  required Uri outputUri,
  required DateTime playedAt,
}) {
  StreamRuleStoredRule? rule;
  for (final item in snapshot.rules) {
    if (item.document.id == ruleId) {
      rule = item;
      break;
    }
  }
  if (rule == null) return snapshot;
  if (!rule.enabled) return snapshot;
  if (!rule.compiled.compatible ||
      (!rule.compiled.playReady && !rule.compiled.requiresWebview)) {
    return snapshot;
  }
  if (rule.document.version != ruleVersion) return snapshot;
  if (!StreamRuleUrlGuard.isSafeUri(outputUri)) return snapshot;
  final outputText = outputUri.toString();
  if (StreamRuleSafety.containsSecretValue(outputText) ||
      StreamRuleSafety.containsDangerousValue(outputText)) {
    return snapshot;
  }

  final nextRecent = <String, Map<String, DateTime>>{};
  for (final item in snapshot.rules) {
    final allowed = <String>{
      item.document.version,
      for (final history in item.history) history.document.version,
    };
    final existing = snapshot.recentPlayback[item.document.id];
    if (existing == null) continue;
    final kept = <String, DateTime>{};
    for (final entry in existing.entries) {
      if (allowed.contains(entry.key)) kept[entry.key] = entry.value;
    }
    if (kept.isNotEmpty) nextRecent[item.document.id] = kept;
  }
  final ruleRecent = nextRecent.putIfAbsent(
    rule.document.id,
    () => <String, DateTime>{},
  );
  final existingPlayedAt = ruleRecent[rule.document.version];
  if (existingPlayedAt == null || playedAt.isAfter(existingPlayedAt)) {
    ruleRecent[rule.document.version] = playedAt;
  }
  if (_recentMapsEqual(snapshot.recentPlayback, nextRecent)) {
    return snapshot;
  }
  return snapshot.copyWith(recentPlayback: nextRecent);
}

bool _recentMapsEqual(
  Map<String, Map<String, DateTime>> a,
  Map<String, Map<String, DateTime>> b,
) {
  if (a.length != b.length) return false;
  for (final entry in a.entries) {
    final other = b[entry.key];
    if (other == null || other.length != entry.value.length) return false;
    for (final versionEntry in entry.value.entries) {
      final otherAt = other[versionEntry.key];
      if (otherAt == null ||
          otherAt.microsecondsSinceEpoch !=
              versionEntry.value.microsecondsSinceEpoch) {
        return false;
      }
    }
  }
  return true;
}

Map<String, Map<String, DateTime>> _pruneRecentPlayback(
  Map<String, Map<String, DateTime>> recent,
  List<StreamRuleStoredRule> rules,
) {
  final allowed = <String, Set<String>>{};
  for (final rule in rules) {
    final versions = allowed.putIfAbsent(
      rule.document.id,
      () => <String>{},
    );
    versions.add(rule.document.version);
    for (final history in rule.history) {
      versions.add(history.document.version);
    }
  }
  final result = <String, Map<String, DateTime>>{};
  for (final entry in recent.entries) {
    final versions = allowed[entry.key];
    if (versions == null) continue;
    final kept = <String, DateTime>{};
    for (final versionEntry in entry.value.entries) {
      if (versions.contains(versionEntry.key)) {
        kept[versionEntry.key] = versionEntry.value;
      }
    }
    if (kept.isNotEmpty) result[entry.key] = kept;
  }
  return result;
}

final class _ResolvedImportedRule {
  const _ResolvedImportedRule({
    required this.document,
    required this.compiled,
  });

  final StreamRuleDocument document;
  final CompiledStreamRule compiled;
}

final class _PendingImport {
  _PendingImport({
    required this.viewPreview,
    required this.baseSignature,
    required this.additions,
    required this.conflicts,
  });

  final ui.StreamRuleImportPreview viewPreview;
  final String baseSignature;
  final List<_ResolvedImportedRule> additions;
  final Map<String, _ResolvedImportedRule> conflicts;
}

class StreamRuleBindingController extends ChangeNotifier {
  StreamRuleBindingController({
    required this.readSnapshot,
    required this.writeSnapshot,
    this.workspaceCache,
    this.importer = const rule_import.StreamRuleImporter(),
    this.clock,
    this.onEnabledSourcesChanged,
    this.onImportResult,
  });

  static bool get usesVirtualTime {
    var virtualTime = false;
    assert(() {
      if (BindingBase.debugBindingType() != null) {
        try {
          virtualTime =
              WidgetsBinding.instance.samplingClock.runtimeType !=
              SamplingClock;
        } on AssertionError {
          // The binding exists but no widget test is running.
        }
      }
      return true;
    }());
    return virtualTime;
  }

  final snapshotCache = RuleSnapshotCache();
  final RuleSnapshotCache? workspaceCache;
  final StreamRuleSnapshotReader readSnapshot;
  final StreamRuleSnapshotWriter writeSnapshot;
  final rule_import.StreamRuleImporter importer;
  final DateTime Function()? clock;
  final ValueChanged<List<StreamRuleEnabledSource>>? onEnabledSourcesChanged;
  final ValueChanged<bool>? onImportResult;

  StreamRuleBindingSnapshot _snapshot = StreamRuleBindingSnapshot.empty();
  _PendingImport? _pendingImport;
  bool _isLoading = false;
  String? _loadingStageLabel;
  double? _loadingProgress;
  String? _errorMessage;
  // Native rules, each repository collection and projected direct items
  // are distinct ranges in the persisted snapshot.
  Map<String, (String, String)> _orderGroups = {};
  bool _saving = false;
  bool _disposed = false;
  int _loadToken = 0;
  RuleEditorBase? _editorBase;
  bool matchesSavedSnapshot(StreamSourceSnapshotDocument? doc) => doc != null &&
      identical(doc.owner, _editorBase?.repository) && doc.snapshotId == _editorBase?.snapshotId;

  StreamRuleBindingSnapshot get snapshot => _snapshot;
  String? get errorMessage => _errorMessage;
  bool get isLoading => _isLoading;
  bool get isSaving => _saving;
  int get pendingConflictCount => _pendingImport?.conflicts.length ?? 0;

  ui.StreamRuleManagerViewModel get viewModel => ui.StreamRuleManagerViewModel(
    rules: <ui.StreamRuleEntryViewData>[
      for (final rule in _snapshot.rules)
        ui.StreamRuleEntryViewData(
          ruleId: rule.document.id,
          name: rule.document.name,
          versionLabel: _versionLabel(rule.document),
          imported: true,
          compatible: rule.compiled.compatible,
          enabled: rule.enabled,
          lastPlayedAt: _snapshot.recentFor(rule.document),
          canRollback: rule.history.isNotEmpty,
          orderGroup: _orderGroups[rule.ruleId],
        ),
    ],
    autoSelectSource: _snapshot.autoSelectSource,
    preview: _pendingImport?.viewPreview,
    isLoading: _isLoading,
    loadingStageLabel: _loadingStageLabel,
    loadingProgress: _loadingProgress,
    errorMessage: _errorMessage,
  );

  static Future<StreamRuleBindingController> load({
    required StreamRuleSnapshotReader readSnapshot,
    required StreamRuleSnapshotWriter writeSnapshot,
    rule_import.StreamRuleImporter importer =
        const rule_import.StreamRuleImporter(),
    DateTime Function()? clock,
    ValueChanged<List<StreamRuleEnabledSource>>? onEnabledSourcesChanged,
    ValueChanged<bool>? onImportResult,
  }) async {
    final controller = StreamRuleBindingController(
      readSnapshot: readSnapshot,
      writeSnapshot: writeSnapshot,
      importer: importer,
      clock: clock,
      onEnabledSourcesChanged: onEnabledSourcesChanged,
      onImportResult: onImportResult,
    );
    await controller.initialize();
    return controller;
  }

  Future<void> initialize() async {
    if (_disposed || _saving) return;
    final token = ++_loadToken;
    _isLoading = true;
    _loadingStageLabel = '正在读取播放来源配置…';
    _loadingProgress = null;
    _errorMessage = null;
    _notify();
    try {
      RuleEditorBase? captured;
      final RuleEditorOperation operation = (
        base: null,
        reject: (_) {},
        capture: (base) => captured = base,
      );
      final raw = await runZoned(readSnapshot, zoneValues: {#velaRuleEditor: operation});
      if (_disposed || token != _loadToken) return;
      final cache = workspaceCache ?? snapshotCache;
      final loaded = raw == null || raw.trim().isEmpty
          ? null
          : cache.lookup(raw) ??
                await cache.load(raw, virtualTime: usesVirtualTime);
      if (_disposed || token != _loadToken) return;
      if (captured case final base?) {
        final digest = loaded?.structureDigest ??
            ruleStructureDigest(StreamRuleBindingSnapshot.empty());
        if (base.digest != digest) throw StateError('Editor snapshot changed');
      }
      final collection =
          (loaded?.aggregate ?? StreamSourceSnapshotAggregate.empty())
              .collection;
      _orderGroups = {
        for (final repo in collection.repositories)
          for (final group in repo.collections)
            for (final item in group.items)
              StreamSourceSnapshotCodec.projectedRepositoryRuleId(
                repositoryId: repo.repositoryId,
                collectionId: group.collectionId,
                itemId: item.itemId,
              ): (
                repo.repositoryId,
                group.collectionId,
              ),
        for (final item in collection.directItems)
          StreamSourceSnapshotCodec.projectedDirectRuleId(item.itemId): ('', ''),
      };
      _editorBase = captured;
      _snapshot = loaded?.top ?? StreamRuleBindingSnapshot.empty();
      _pendingImport = null;
      _isLoading = false;
      _loadingStageLabel = null;
      _loadingProgress = null;
      _notify();
    } catch (_) {
      if (_disposed || token != _loadToken) return;
      _isLoading = false;
      _loadingStageLabel = null;
      _loadingProgress = null;
      _errorMessage = '读取播放来源配置失败，请重试。';
      _notify();
    }
  }

  void cancelLoading() {
    if (!_isLoading) return;
    _loadToken += 1;
    _isLoading = false;
    _loadingStageLabel = null;
    _loadingProgress = null;
    _notify();
  }

  void previewImport(List<String> payloads) {
    if (payloads.isEmpty) return;
    try {
      final existing = <StreamRuleDocument>[
        for (final rule in _snapshot.rules) rule.document,
      ];
      final batch = importer.importFiles(payloads, existing: existing);
      final additions = <_ResolvedImportedRule>[];
      final conflicts = <String, _ResolvedImportedRule>{};
      final viewEntries = <ui.StreamRuleImportPreviewEntry>[];

      for (final entry in batch.entries) {
        var disposition = _mapDisposition(entry.disposition);
        var message = _diagnosticMessage(entry.diagnostics);
        if (entry.disposition ==
            rule_import.StreamRuleImportDisposition.added) {
          final document = entry.rule;
          final compiled = entry.compiled;
          if (document != null && compiled != null) {
            additions.add(
              _ResolvedImportedRule(
                document: document,
                compiled: compiled,
              ),
            );
          } else {
            disposition = ui.StreamRuleImportDisposition.invalid;
            message = '规则无法验证，已忽略';
          }
        } else if (entry.disposition ==
            rule_import.StreamRuleImportDisposition.conflict) {
          final resolved = _resolveConflictEntry(payloads, entry);
          if (resolved != null) {
            conflicts[resolved.document.id] = resolved;
          } else {
            disposition = ui.StreamRuleImportDisposition.invalid;
            message = '冲突规则内容无法验证，已忽略';
          }
        }
        final preview = entry.preview;
        viewEntries.add(
          ui.StreamRuleImportPreviewEntry(
            disposition: disposition,
            name: preview?.name,
            ruleId: preview?.id,
            versionLabel: preview?.version,
            message: message,
            compatible: preview?.compatible ?? false,
          ),
        );
      }

      _pendingImport = _PendingImport(
        viewPreview: ui.StreamRuleImportPreview(entries: viewEntries),
        baseSignature: _ruleSignature(_snapshot),
        additions: List<_ResolvedImportedRule>.unmodifiable(additions),
        conflicts: Map<String, _ResolvedImportedRule>.unmodifiable(conflicts),
      );
      _errorMessage = null;
      _notify();
    } catch (_) {
      _pendingImport = null;
      _errorMessage = '解析规则失败，请检查 JSON 内容。';
      _notify();
    }
  }

  bool cancelPreview() {
    if (_pendingImport == null) return false;
    _pendingImport = null;
    _errorMessage = null;
    _notify();
    return true;
  }

  Future<bool> confirmImport({bool conflictUpdateConfirmed = false}) async {
    if (_saving || _disposed) return false;
    final pending = _pendingImport;
    if (pending == null) return false;
    if (pending.conflicts.isNotEmpty && !conflictUpdateConfirmed) {
      _errorMessage = '存在冲突更新，需要二次确认后才能保存。';
      _notify();
      return false;
    }
    if (_ruleSignature(_snapshot) != pending.baseSignature) {
      _errorMessage = '配置已变化，请重新预览后再导入。';
      _notify();
      return false;
    }

    final rules = List<StreamRuleStoredRule>.from(_snapshot.rules);
    final indexById = <String, int>{
      for (var i = 0; i < rules.length; i++) rules[i].document.id: i,
    };
    var changed = false;

    for (final addition in pending.additions) {
      final existingIndex = indexById[addition.document.id];
      if (existingIndex != null) {
        final existing = rules[existingIndex];
        if (existing.document.version == addition.document.version) {
          continue;
        }
        _errorMessage = '配置已变化，请重新预览后再导入。';
        _notify();
        return false;
      }
      indexById[addition.document.id] = rules.length;
      rules.add(
        StreamRuleStoredRule(
          document: addition.document,
          enabled: addition.document.enabled,
          compiled: addition.compiled,
        ),
      );
      changed = true;
    }

    for (final conflict in pending.conflicts.values) {
      if (_orderGroups.containsKey(conflict.document.id)) return _manageOwner();
      final existingIndex = indexById[conflict.document.id];
      if (existingIndex == null) continue;
      final existing = rules[existingIndex];
      if (existing.document.version == conflict.document.version) continue;
      final nextHistory = <StreamRuleStoredVersion>[];
      final seenVersions = <String>{conflict.document.version};
      void addHistory(StreamRuleStoredVersion item) {
        if (seenVersions.add(item.document.version)) {
          nextHistory.add(item);
        }
      }

      addHistory(
        StreamRuleStoredVersion(
          document: existing.document,
          enabled: existing.enabled,
          compiled: existing.compiled,
        ),
      );
      for (final item in existing.history) {
        addHistory(item);
      }
      rules[existingIndex] = StreamRuleStoredRule(
        document: conflict.document,
        enabled: existing.enabled,
        compiled: conflict.compiled,
        history: nextHistory,
      );
      changed = true;
    }

    if (!changed) {
      _pendingImport = null;
      _errorMessage = null;
      _notify();
      return false;
    }

    final next = _snapshot.copyWith(
      rules: [
        ...rules.where((rule) => !_orderGroups.containsKey(rule.ruleId)),
        ...rules.where((rule) => _orderGroups.containsKey(rule.ruleId)),
      ],
      recentPlayback: _pruneRecentPlayback(_snapshot.recentPlayback, rules),
    );
    return _persist(next, importResult: true);
  }

  Future<bool> setRuleEnabled(String ruleId, bool enabled) async {
    final rules = List<StreamRuleStoredRule>.from(_snapshot.rules);
    final index = rules.indexWhere((rule) => rule.document.id == ruleId);
    if (index < 0) return false;
    final existing = rules[index];
    if (existing.enabled == enabled) return false;
    rules[index] = existing.copyWith(enabled: enabled);
    return _persist(_snapshot.copyWith(rules: rules));
  }

  Future<bool> moveRule(int fromIndex, int toIndex) async {
    final length = _snapshot.rules.length;
    if (fromIndex < 0 ||
        fromIndex >= length ||
        toIndex < 0 ||
        toIndex >= length ||
        fromIndex == toIndex ||
        _orderGroups[_snapshot.rules[fromIndex].ruleId] !=
            _orderGroups[_snapshot.rules[toIndex].ruleId]) {
      return false;
    }
    final rules = List<StreamRuleStoredRule>.from(_snapshot.rules);
    final item = rules.removeAt(fromIndex);
    rules.insert(toIndex, item);
    return _persist(_snapshot.copyWith(rules: rules));
  }

  bool _manageOwner() {
    _errorMessage = '请前往所属仓库管理安装项，检查集合状态和授权。';
    _notify();
    return false;
  }

  Future<bool> deleteRule(String ruleId) async {
    final owner = _orderGroups[ruleId];
    if (owner != null && owner.$1.isNotEmpty) return _manageOwner();
    final rules = List<StreamRuleStoredRule>.from(_snapshot.rules);
    final index = rules.indexWhere((rule) => rule.document.id == ruleId);
    if (index < 0) return false;
    rules.removeAt(index);
    return _persist(
      _snapshot.copyWith(
        rules: rules,
        recentPlayback: _pruneRecentPlayback(_snapshot.recentPlayback, rules),
      ),
      deleteDirectId: owner == null ? null : ruleId,
    );
  }

  Future<bool> rollbackRule(String ruleId) async {
    final rules = List<StreamRuleStoredRule>.from(_snapshot.rules);
    final index = rules.indexWhere((rule) => rule.document.id == ruleId);
    if (index < 0) return false;
    final current = rules[index];
    if (current.history.isEmpty) return false;
    final previous = current.history.first;
    rules[index] = StreamRuleStoredRule(
      document: previous.document,
      enabled: previous.enabled,
      compiled: previous.compiled,
      history: current.history.sublist(1),
    );
    return _persist(
      _snapshot.copyWith(
        rules: rules,
        recentPlayback: _pruneRecentPlayback(_snapshot.recentPlayback, rules),
      ),
    );
  }

  Future<bool> setAutoSelectSource(bool value) async {
    if (_snapshot.autoSelectSource == value) return false;
    return _persist(
      _snapshot.copyWith(autoSelectSource: value),
      clearPreview: false,
    );
  }

  Future<bool> recordPlaybackOutput({
    required String ruleId,
    required String ruleVersion,
    required Uri outputUri,
  }) async {
    final playedAt = (clock ?? DateTime.now)();
    final next = recordVerifiedStreamRulePlayback(
      _snapshot,
      ruleId: ruleId,
      ruleVersion: ruleVersion,
      outputUri: outputUri,
      playedAt: playedAt,
    );
    if (identical(next, _snapshot)) return false;
    return _persist(next, clearPreview: false);
  }

  Future<bool> _persist(
    StreamRuleBindingSnapshot next, {
    bool importResult = false,
    bool clearPreview = true,
    String? deleteDirectId,
  }) async {
    if (_saving || _disposed || _isLoading) return false;
    _saving = true;
    _notify();
    final previousSignature = _enabledSnapshotSignature(_snapshot);
    final token = _loadToken;
    String? failureCode;
    RuleEditorBase? committed;
    final RuleEditorOperation operation = (
      base: _editorBase,
      capture: (base) => committed = base,
      reject: (code) => failureCode = code == 'manage_owner'
          ? code : firstRuleSaveFailure(failureCode, code),
    );
    var ok = false;
    try {
      ok = await runZoned(() => writeSnapshot(next.toJsonString()),
          zoneValues: {#velaRuleEditor: operation, #velaDeleteDirectRule: deleteDirectId});
    } catch (error) {
      operation.reject(ruleSaveFailureCode(error));
    } finally {
      _saving = false;
    }
    if (_disposed || token != _loadToken) return false;
    if (!ok) {
      if (failureCode == 'manage_owner') return _manageOwner();
      _errorMessage = ruleSaveMessage(failureCode);
      _notify();
      return false;
    }
    if (committed != null) _editorBase = committed;
    if (deleteDirectId != null) _orderGroups.remove(deleteDirectId);
    _snapshot = next;
    if (clearPreview) _pendingImport = null;
    _errorMessage = null;
    _notify();
    if (previousSignature != _enabledSnapshotSignature(next)) {
      onEnabledSourcesChanged?.call(next.enabledSources);
    }
    if (importResult) onImportResult?.call(true);
    return true;
  }

  _ResolvedImportedRule? _resolveConflictEntry(
    List<String> payloads,
    rule_import.StreamRuleImportEntry entry,
  ) {
    final rawItem = _rawItemFor(payloads, entry);
    if (rawItem == null) return null;
    rule_import.StreamRuleImportBatch resolvedBatch;
    try {
      resolvedBatch = importer.importPayload(rawItem);
    } catch (_) {
      return null;
    }
    if (resolvedBatch.entries.length != 1) return null;
    final resolved = resolvedBatch.entries.single;
    if (resolved.disposition != rule_import.StreamRuleImportDisposition.added) {
      return null;
    }
    final document = resolved.rule;
    final compiled = resolved.compiled;
    if (document == null || compiled == null) return null;
    final preview = entry.preview;
    if (preview == null ||
        preview.id != document.id ||
        preview.version != document.version) {
      return null;
    }
    return _ResolvedImportedRule(document: document, compiled: compiled);
  }

  Object? _rawItemFor(
    List<String> payloads,
    rule_import.StreamRuleImportEntry entry,
  ) {
    final sourceIndex = entry.sourceIndex;
    if (sourceIndex == null ||
        sourceIndex < 0 ||
        sourceIndex >= payloads.length) {
      return null;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(payloads[sourceIndex]);
    } catch (_) {
      return null;
    }
    if (decoded is Map) return decoded;
    if (decoded is List) {
      final ruleIndex = entry.ruleIndex;
      if (ruleIndex == null || ruleIndex < 0 || ruleIndex >= decoded.length) {
        return null;
      }
      return decoded[ruleIndex];
    }
    return null;
  }

  ui.StreamRuleImportDisposition _mapDisposition(
    rule_import.StreamRuleImportDisposition disposition,
  ) => switch (disposition) {
    rule_import.StreamRuleImportDisposition.added =>
      ui.StreamRuleImportDisposition.added,
    rule_import.StreamRuleImportDisposition.duplicate =>
      ui.StreamRuleImportDisposition.duplicate,
    rule_import.StreamRuleImportDisposition.conflict =>
      ui.StreamRuleImportDisposition.conflict,
    rule_import.StreamRuleImportDisposition.invalid =>
      ui.StreamRuleImportDisposition.invalid,
    rule_import.StreamRuleImportDisposition.unsupported =>
      ui.StreamRuleImportDisposition.unsupported,
  };

  String? _diagnosticMessage(List<StreamRuleDiagnostic> diagnostics) {
    if (diagnostics.isEmpty) return null;
    final messages = <String>[
      for (final diagnostic in diagnostics)
        if (diagnostic.message.trim().isNotEmpty) diagnostic.message.trim(),
    ];
    return messages.isEmpty ? null : messages.join('；');
  }

  String _versionLabel(StreamRuleDocument document) {
    final declared = document.declaredVersion?.trim();
    if (declared != null &&
        declared.isNotEmpty &&
        declared != document.version) {
      return '$declared · ${document.version}';
    }
    return document.version;
  }

  String _ruleSignature(StreamRuleBindingSnapshot snapshot) => snapshot.rules
      .map((rule) => '${rule.document.id}@${rule.document.version}')
      .join('|');

  String _enabledSnapshotSignature(StreamRuleBindingSnapshot snapshot) =>
      snapshot.enabledSources
          .map((source) => '${source.ruleId}@${source.version}')
          .join(',');

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    snapshotCache.dispose();
    _disposed = true;
    _loadToken += 1;
    super.dispose();
  }
}

class StreamRuleBindingView extends StatefulWidget {
  const StreamRuleBindingView({
    super.key,
    required this.readSnapshot,
    required this.writeSnapshot,
    this.onEnabledSourcesChanged,
    this.onPickJsonFiles,
    this.onImportResult,
    this.onRunRuleDiagnostic,
    this.workspaceCache,
    this.importer = const rule_import.StreamRuleImporter(),
    this.clock,
  });

  final RuleSnapshotCache? workspaceCache;
  final StreamRuleSnapshotReader readSnapshot;
  final StreamRuleSnapshotWriter writeSnapshot;
  final ValueChanged<List<StreamRuleEnabledSource>>? onEnabledSourcesChanged;
  final Future<List<String>?> Function()? onPickJsonFiles;
  final ValueChanged<bool>? onImportResult;
  final Future<void> Function(
    StreamRuleStoredRule rule,
    StreamRuleDiagnosticInput input,
    StreamRuleDiagnosticProgress onProgress,
  )?
  onRunRuleDiagnostic;
  final rule_import.StreamRuleImporter importer;
  final DateTime Function()? clock;

  static Future<StreamRuleBindingSnapshot> load({
    required StreamRuleSnapshotReader readSnapshot,
    rule_import.StreamRuleImporter importer =
        const rule_import.StreamRuleImporter(),
  }) => StreamRuleBindingSnapshot.load(
    readSnapshot: readSnapshot,
    importer: importer,
  );

  static Future<List<StreamRuleEnabledSource>> loadEnabledSources({
    required StreamRuleSnapshotReader readSnapshot,
    rule_import.StreamRuleImporter importer =
        const rule_import.StreamRuleImporter(),
  }) async => (await load(readSnapshot: readSnapshot, importer: importer))
      .enabledSources;

  static Future<bool> open(
    BuildContext context, {
    required StreamRuleSnapshotReader readSnapshot,
    required StreamRuleSnapshotWriter writeSnapshot,
    ValueChanged<List<StreamRuleEnabledSource>>? onEnabledSourcesChanged,
    Future<List<String>?> Function()? onPickJsonFiles,
    rule_import.StreamRuleImporter importer =
        const rule_import.StreamRuleImporter(),
    DateTime Function()? clock,
  }) async {
    final result = await showControlCenterDialog<bool>(
      context: context,
      builder: (dialogContext) => Dialog(
        insetPadding: const EdgeInsets.all(24),
        backgroundColor: VelaAppearanceScope.of(dialogContext).surfaceColor,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1040, maxHeight: 780),
          child: ClipRRect(
            borderRadius: VelaVisualTokensFlutterX.dialogRadius,
            child: StreamRuleBindingView(
              readSnapshot: readSnapshot,
              writeSnapshot: writeSnapshot,
              onEnabledSourcesChanged: onEnabledSourcesChanged,
              onPickJsonFiles: onPickJsonFiles,
              importer: importer,
              clock: clock,
              onImportResult: (saved) {
                if (saved && dialogContext.mounted) {
                  Navigator.of(dialogContext).pop(true);
                }
              },
            ),
          ),
        ),
      ),
    );
    return result ?? false;
  }

  @override
  State<StreamRuleBindingView> createState() => _StreamRuleBindingViewState();
}

class _StreamRuleBindingViewState extends State<StreamRuleBindingView> {
  Widget? _last;
  bool _active = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = TickerMode.valuesOf(context).enabled;
    if (active == _active) return;
    _active = active;
    if (active) {
      _controller.addListener(_changed);
    } else {
      _controller.removeListener(_changed);
    }
  }

  void _changed() {
    if (mounted && _active) setState(() {});
  }

  late final StreamRuleBindingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = StreamRuleBindingController(
      workspaceCache: widget.workspaceCache,
      readSnapshot: widget.readSnapshot,
      writeSnapshot: widget.writeSnapshot,
      importer: widget.importer,
      clock: widget.clock,
      onEnabledSourcesChanged: widget.onEnabledSourcesChanged,
      onImportResult: widget.onImportResult,
    );
    unawaited(_controller.initialize());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<List<String>?> _pickJsonFiles() {
    final callback = widget.onPickJsonFiles;
    if (callback != null) return callback();
    return _pickJsonFilesFromDisk();
  }

  Future<List<String>?> _pickJsonFilesFromDisk() async {
    final files = await openFiles(
      acceptedTypeGroups: const <XTypeGroup>[
        XTypeGroup(
          label: '播放来源规则 JSON',
          extensions: <String>['json'],
        ),
      ],
    );
    if (files.isEmpty) return null;
    return <String>[
      for (final file in files) await file.readAsString(),
    ];
  }

  Future<void> _confirmImport() async {
    if (_controller.pendingConflictCount > 0) {
      final tokens = VelaAppearanceScope.of(context);
      final confirmed = await showControlCenterDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: tokens.surfaceColor,
          shape: RoundedRectangleBorder(
            borderRadius: VelaVisualTokensFlutterX.dialogRadius,
            side: BorderSide(color: tokens.hairlineBorderColor),
          ),
          title: Text(
            '确认更新冲突规则',
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.display,
              fontWeight: FontWeight.w700,
            ),
          ),
          content: Text(
            '检测到 ${_controller.pendingConflictCount} 条冲突更新。'
            '确认后将用新版本覆盖现有规则，旧版本会保留并可逐条回滚。',
            style: TextStyle(
              color: tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.body,
              height: 1.5,
            ),
          ),
          actions: <Widget>[
            TextButton(
              key: const ValueKey<String>('stream-rule-cancel-conflict-update'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            OutlinedButton(
              key: const ValueKey<String>('stream-rule-confirm-conflict-update'),
              style: OutlinedButton.styleFrom(
                foregroundColor: tokens.focusRingColor,
                side: BorderSide(color: tokens.accentColor),
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('确认更新'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
      await _controller.confirmImport(conflictUpdateConfirmed: true);
      return;
    }
    await _controller.confirmImport();
  }

  @override
  Widget build(BuildContext context) {
    if (!_active && _last != null) return _last!;
    return _last = ui.StreamRuleView(
      model: _controller.viewModel,
      onPickJsonFiles: _pickJsonFiles,
      onPreviewImport: _controller.previewImport,
      onCancelPreview: () {
        _controller.cancelPreview();
      },
      onConfirmImport: () => unawaited(_confirmImport()),
      onCancelLoading: _controller.cancelLoading,
      onRetryLoading: () => unawaited(_controller.initialize()),
      onToggleRule: (ruleId, enabled) =>
          unawaited(_controller.setRuleEnabled(ruleId, enabled)),
      onDeleteRule: (ruleId) => unawaited(_controller.deleteRule(ruleId)),
      onDiagnoseRule: widget.onRunRuleDiagnostic == null
          ? null
          : (rule, input, progress) async {
              StreamRuleStoredRule? stored;
              for (final item in _controller.snapshot.rules) {
                if (item.document.id == rule.ruleId) {
                  stored = item;
                  break;
                }
              }
              if (stored == null) {
                progress(
                  const StreamRuleDiagnosticStep(
                    index: 1,
                    title: '搜索',
                    detail: '失败：当前规则配置中未找到该规则',
                  ),
                );
                return;
              }
              await widget.onRunRuleDiagnostic!(stored, input, progress);
            },
      onMoveRule: _controller.isSaving
          ? null
          : (fromIndex, toIndex) =>
                unawaited(_controller.moveRule(fromIndex, toIndex)),
      onRollbackRule: (ruleId) => unawaited(_controller.rollbackRule(ruleId)),
      onAutoSelectSourceChanged: (value) =>
          unawaited(_controller.setAutoSelectSource(value)),
    );
  }
}
