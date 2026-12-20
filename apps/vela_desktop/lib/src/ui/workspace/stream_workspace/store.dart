import 'dart:async';
import 'dart:convert';

import '../../../media/stream_rule_adapter.dart';
import '../../../media/stream_rule_import.dart';
import '../../../storage/sqlite_library_repository.dart';
import '../stream_rule_binding.dart';
import '../stream_source_snapshot_binding.dart';

const String kStreamWorkspaceRuleScopeKey = 'workspace:stream_rules';
const String kStreamHomeHintDismissedPreferenceKey = 'stream.homeHintDismissed';

Future<bool> readStreamHomeHintDismissed(
  StreamSourceSnapshotBinding binding,
) async {
  final document = await binding.read();
  if (document == null) return false;
  return document
          .aggregate
          .workPreferences[kStreamHomeHintDismissedPreferenceKey] ==
      true;
}

Future<bool> persistStreamHomeHintDismissed(
  StreamSourceSnapshotBinding binding,
) async {
  for (var attempt = 0; attempt < 4; attempt++) {
    final preview = await binding.preview((current) {
      final preferences = Map<String, Object?>.from(current.workPreferences);
      preferences[kStreamHomeHintDismissedPreferenceKey] = true;
      return current.copyWith(workPreferences: preferences);
    });
    if (preview == null) return false;
    try {
      final result = await binding.confirm(preview);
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

String? normalizeLegacyRuleSnapshotForStorage(String rawJson) {
  try {
    final decoded = jsonDecode(rawJson);
    if (decoded is! Map) return null;
    final parsed = StreamRuleBindingSnapshot.parseSnapshot(rawJson);
    final rawRules = decoded['rules'];
    if (rawRules is List && rawRules.isNotEmpty && parsed.rules.isEmpty) {
      return null;
    }
    final normalizedRules = <StreamRuleStoredRule>[];
    final versionMaps = <String, Map<String, String>>{};
    for (final rule in parsed.rules) {
      final current = _normalizeStoredVersion(rule.document, rule.enabled);
      final history = <StreamRuleStoredVersion>[];
      final seenVersions = <String>{current.document.version};
      final versionMap = versionMaps.putIfAbsent(
        rule.document.id,
        () => <String, String>{},
      );
      versionMap[rule.document.version] = current.document.version;
      for (final old in rule.history) {
        final normalized = _normalizeStoredVersion(old.document, old.enabled);
        versionMap[old.document.version] = normalized.document.version;
        if (seenVersions.add(normalized.document.version)) {
          history.add(normalized);
        }
      }
      normalizedRules.add(
        StreamRuleStoredRule(
          document: current.document,
          enabled: current.enabled,
          compiled: current.compiled,
          history: history,
        ),
      );
    }
    final remappedRecent = <String, Map<String, DateTime>>{};
    for (final entry in parsed.recentPlayback.entries) {
      final versionMap = versionMaps[entry.key];
      if (versionMap == null) continue;
      final versions = <String, DateTime>{};
      for (final versionEntry in entry.value.entries) {
        final mapped = versionMap[versionEntry.key];
        if (mapped != null) versions[mapped] = versionEntry.value;
      }
      if (versions.isNotEmpty) remappedRecent[entry.key] = versions;
    }
    return StreamRuleBindingSnapshot(
      rules: normalizedRules,
      autoSelectSource: parsed.autoSelectSource,
      recentPlayback: remappedRecent,
    ).toJsonString();
  } catch (_) {
    return null;
  }
}

StreamRuleStoredVersion _normalizeStoredVersion(
  StreamRuleDocument document,
  bool enabled,
) {
  final stripped = _stripFalseWebviewIn(
    Map<String, Object?>.from(document.payload),
  );
  if (stripped is! Map) {
    throw const StreamStorageRejected('invalid_payload', '规则内容无法保存');
  }
  final batch = const StreamRuleImporter().importPayload(
    Map<String, Object?>.from(stripped),
  );
  if (batch.entries.length != 1) {
    throw const StreamStorageRejected('invalid_payload', '规则内容无法保存');
  }
  final entry = batch.entries.single;
  if (entry.disposition != StreamRuleImportDisposition.added ||
      entry.rule == null ||
      entry.compiled == null ||
      entry.rule!.id != document.id) {
    throw const StreamStorageRejected('invalid_payload', '规则内容无法保存');
  }
  return StreamRuleStoredVersion(
    document: entry.rule!,
    enabled: enabled,
    compiled: entry.compiled!,
  );
}

Object? _stripFalseWebviewIn(Object? value) {
  if (value is Map) {
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      final key = entry.key.toString();
      if (key == 'useWebview') {
        if (entry.value == true) {
          result[key] = true;
        }
        continue;
      }
      result[key] = _stripFalseWebviewIn(entry.value);
    }
    return result;
  }
  if (value is List) {
    return <Object?>[for (final item in value) _stripFalseWebviewIn(item)];
  }
  return value;
}

String normalizeDirectRuleText(String raw) {
  try {
    final decoded = jsonDecode(raw);
    final stripped = _stripFalseWebviewIn(decoded);
    if (stripped is Map || stripped is List) return jsonEncode(stripped);
  } catch (_) {}
  return raw;
}

abstract interface class StreamWorkspaceStore {
  Future<List<StreamFavorite>> listFavorites({int limit = 500});
  Future<void> addFavorite({
    required String workId,
    required String label,
    required Map<String, Object?> payload,
  });
  Future<void> removeFavorite(String workId);
  Future<String?> readRuleSnapshot();
  Future<bool> writeRuleSnapshot(String rawJson);
}

final class SqliteStreamWorkspaceStore implements StreamWorkspaceStore {
  SqliteStreamWorkspaceStore(
    this._resolveRepository, {
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    snapshotBinding = StreamSourceSnapshotBinding(
      repositoryResolver: _resolveRepository,
      clock: _clock,
    );
  }

  final Future<SqliteLibraryRepository?> Function() _resolveRepository;
  final DateTime Function() _clock;
  late final StreamSourceSnapshotBinding snapshotBinding;
  String? _memoryRuleSnapshot;

  @override
  Future<List<StreamFavorite>> listFavorites({int limit = 500}) async {
    final repo = await _resolveRepository();
    if (repo == null) return const <StreamFavorite>[];
    return repo.listStreamFavorites(limit: limit);
  }

  @override
  Future<void> addFavorite({
    required String workId,
    required String label,
    required Map<String, Object?> payload,
  }) async {
    final repo = await _resolveRepository();
    if (repo == null) return;
    await repo.addStreamFavorite(
      workId: workId,
      label: label,
      payload: payload,
      now: _clock(),
    );
  }

  @override
  Future<void> removeFavorite(String workId) async {
    final repo = await _resolveRepository();
    if (repo == null) return;
    await repo.removeStreamFavorite(workId);
  }

  @override
  Future<String?> readRuleSnapshot() async {
    final repo = await _resolveRepository();
    if (repo == null) return _memoryRuleSnapshot;
    try {
      return await snapshotBinding.readRuleSnapshot();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> writeRuleSnapshot(String rawJson) async {
    final normalized = normalizeLegacyRuleSnapshotForStorage(rawJson);
    if (normalized == null) return false;
    final repo = await _resolveRepository();
    if (repo == null) {
      _memoryRuleSnapshot = normalized;
      return true;
    }
    try {
      return await snapshotBinding.writeRuleSnapshot(normalized);
    } catch (_) {
      return false;
    }
  }
}
