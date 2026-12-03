import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../config/versioned_file_store.dart';

final class DanmakuBlockRuleStore {
  DanmakuBlockRuleStore({
    File? file,
    Directory? directory,
    bool persistToDisk = true,
  }) : _store = !persistToDisk ? null : VersionedFileStore(
        fileName: 'vela_danmaku_filters.json',
        schemaVersion: DanmakuBlockListConfig.currentSchemaVersion,
        file: file,
        directory: directory,
      );

  final VersionedFileStore? _store;
  final _config = ValueNotifier(DanmakuBlockListConfig.defaults);
  Future<void>? _load;
  Future<void> _pendingUpdate = Future<void>.value();
  bool _disposed = false;

  ValueListenable<DanmakuBlockListConfig> get configListenable => _config;
  DanmakuBlockListConfig get current => _config.value;

  Future<void> load() {
    if (_disposed || _store == null) return Future<void>.value();
    return _load ??= _loadConfig();
  }

  Future<void> _loadConfig() async {
    final saved = await _store?.read();
    if (!_disposed) {
      _config.value = _normalize(DanmakuBlockListConfig.fromJson(saved));
    }
  }

  Future<void> setSpoilerFirewallEnabled(bool enabled) =>
      _update((config) => config.copyWith(spoilerFirewallEnabled: enabled));

  Future<DanmakuRegexValidationResult> addRule({
    required String pattern,
    bool isRegex = false,
    String note = '',
  }) async {
    final text = isRegex ? pattern : pattern.trim();
    var result = isRegex
        ? validateDanmakuRegex(text)
        : text.isEmpty
            ? const DanmakuRegexValidationResult(
                isValid: false,
                errorMessage: '请输入屏蔽关键词',
              )
            : const DanmakuRegexValidationResult(isValid: true);
    if (!result.isValid) return result;

    await _update((config) {
      final key = _ruleKey(text, isRegex);
      if (config.rules.any((rule) => _ruleKey(rule.pattern, rule.isRegex) == key)) {
        result = const DanmakuRegexValidationResult(
          isValid: false,
          errorMessage: '已存在相同的屏蔽规则',
        );
        return config;
      }

      final ids = config.rules.map((rule) => rule.id).toSet();
      var serial = DateTime.now().microsecondsSinceEpoch;
      while (ids.contains('rule-$serial')) {
        serial++;
      }
      return config.copyWith(rules: [
        ...config.rules,
        DanmakuBlockRule(id: 'rule-$serial', pattern: text, isRegex: isRegex, note: note),
      ]);
    });
    return result;
  }

  Future<void> toggleRule(String id, bool enabled) => _update((config) {
    return config.copyWith(rules: [
      for (final rule in config.rules)
        if (rule.id == id) rule.copyWith(enabled: enabled) else rule,
    ]);
  });

  Future<void> removeRule(String id) => _update((config) {
    return config.copyWith(rules: [
      for (final rule in config.rules)
        if (rule.id != id) rule,
    ]);
  });

  Future<void> replaceConfig(DanmakuBlockListConfig config) {
    final normalized = _normalize(config);
    return _update((_) => normalized);
  }

  Future<void> _update(
    DanmakuBlockListConfig Function(DanmakuBlockListConfig) apply,
  ) {
    // Serialize the read-modify-write and notification as one operation.
    final next = _pendingUpdate.then((_) async {
      if (_disposed) return;
      await load();
      if (_disposed) return;
      final updated = apply(current);
      if (updated == current) return;
      await _store?.write(updated.toJson());
      if (!_disposed) _config.value = updated;
    });
    _pendingUpdate = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  static (String, bool) _ruleKey(String pattern, bool isRegex) =>
      (isRegex ? pattern : pattern.toLowerCase(), isRegex);

  static DanmakuBlockListConfig _normalize(DanmakuBlockListConfig config) {
    final seen = <(String, bool)>{};
    final rules = <DanmakuBlockRule>[];
    for (final rule in config.rules) {
      final trimmed = rule.pattern.trim();
      if (trimmed.isEmpty) continue;
      final pattern = rule.isRegex ? rule.pattern : trimmed;
      if (seen.add(_ruleKey(pattern, rule.isRegex))) {
        rules.add(rule.copyWith(pattern: pattern));
      }
    }
    return config.copyWith(rules: rules);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _config.dispose();
  }
}
