import 'dart:async';
import 'dart:convert';

import '../../../app/stream_play/management_index.dart';
import '../../../app/playback_orchestrator/index.dart'
    show
        WorkspaceStreamStorage,
        StreamFavorite,
        StreamRuleSnapshotSaveOutcome,
        StreamStorageRejected;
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

String ruleImportFailureCode(StreamRuleImportEntry entry) {
  for (final diagnostic in entry.diagnostics) {
    if (!diagnostic.isError) continue;
    final code = diagnostic.code;
    if (code == 'invalid_base_url') return 'unsafe_url';
    if (_knownRuleSaveMessage(code) != null) return code;
  }
  return 'invalid_rule';
}

String firstRuleSaveFailure(String? previous, String next) {
  if (previous != null && previous != 'save_failed') return previous;
  return _knownRuleSaveMessage(next) == null ? 'save_failed' : next;
}

String ruleSaveFailureCode(Object error) => switch (error) {
  StreamStorageRejected(:final code) => code,
  StreamSourceCollectionException(:final code) => code,
  FormatException() => 'invalid_payload',
  _ => 'save_failed',
};

String ruleSaveMessage(String? code) =>
    _knownRuleSaveMessage(code) ?? '保存播放来源配置失败，已保留原配置。';

String? _knownRuleSaveMessage(String? code) => switch (code) {
  'snapshot_conflict' => '播放来源配置已被其他操作更新，已保留原配置，请刷新后重试。',
  'snapshot_unavailable' => '尚未读取有效的播放来源配置，请重新加载后再保存。',
  'secret_field' => '规则包含凭据或敏感参数，已拒绝保存。',
  'auth_required' => '此规则需要登录授权，当前无法保存。',
  'forbidden_header' || 'header_not_allowed' => '规则包含不允许保存的请求头，请检查请求配置。',
  'invalid_header' => '请求头格式或内容无效，请检查后重试。',
  'too_many_headers' => '请求头数量超过 24 项，请精简后重试。',
  'unsafe_referer' => '来源页地址不安全或与规则站点不一致，请检查 Referer。',
  'dangerous_field' ||
  'dangerous_value' ||
  'dangerous_rule' => '规则包含脚本或危险内容，已拒绝保存。',
  'unsafe_url' || 'sensitive_url' => '规则包含不安全地址或敏感链接，已拒绝保存。',
  'invalid_payload' || 'invalid_field' => '规则格式无效或缺少必要字段，已保留原配置。',
  'invalid_rule' => '规则未通过校验，已保留原配置。',
  'payload_too_large' || 'payload_too_deep' => '规则内容过大或嵌套过深，无法保存。',
  'repository_unavailable' => '播放来源存储暂不可用，请稍后重试。',
  'snapshot_duplicate' => '当前配置未发生变化。',
  'authorization_changed' => '来源授权状态已变化，请刷新后重试。',
  _ => null,
};

bool rejectRuleSave(String code) {
  currentRuleEditor?.reject(code);
  return false;
}

// Read paths tolerate damaged entries. Writes must never silently drop them.
StreamRuleBindingSnapshot parseRuleSave(String rawJson) {
  final decoded = jsonDecode(rawJson);
  if (decoded is! Map) throw const FormatException();
  final code = StreamRuleSafety.snapshotRejectionCode(decoded);
  if (code != null) throw StreamStorageRejected(code, '规则内容未通过安全检查');
  final rows = decoded['rules'];
  if (rows is! List ||
      decoded.containsKey('schema') &&
          decoded['schema'] != streamRuleBindingSnapshotSchema ||
      decoded.containsKey('autoSelectSource') &&
          decoded['autoSelectSource'] is! bool) {
    throw const FormatException();
  }
  final parsed = StreamRuleBindingSnapshot.parseMap(decoded);
  if (rows.length != parsed.rules.length) {
    throw const StreamStorageRejected('invalid_rule', '规则未通过校验');
  }
  for (var i = 0; i < rows.length; i++) {
    final history = (rows[i] as Map)['history'];
    if (history != null &&
        (history is! List ||
            history.length != parsed.rules[i].history.length)) {
      throw const StreamStorageRejected('invalid_rule', '历史规则未通过校验');
    }
  }
  return parsed;
}

String? normalizeLegacyRuleSnapshotForStorage(String rawJson) {
  try {
    final parsed = parseRuleSave(rawJson);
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
  } catch (error) {
    rejectRuleSave(ruleSaveFailureCode(error));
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
    throw StreamStorageRejected(ruleImportFailureCode(entry), '规则内容无法保存');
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

final class SqliteStreamWorkspaceStore
    extends WorkspaceStreamStorage<StreamSourceSnapshotBinding>
    implements StreamWorkspaceStore {
  SqliteStreamWorkspaceStore(super.resolveRepository, {super.clock})
    : super(
        bindSnapshot: (resolve, now) => StreamSourceSnapshotBinding(
          repositoryResolver: resolve,
          clock: now,
        ),
      );

  @override
  Future<String?> readRuleSnapshot() =>
      readSnapshot(snapshotBinding.readRuleSnapshot);

  @override
  Future<bool> writeRuleSnapshot(String rawJson) => writeSnapshot(
    normalizeLegacyRuleSnapshotForStorage(rawJson),
    snapshotBinding.writeRuleSnapshot,
  );
}
