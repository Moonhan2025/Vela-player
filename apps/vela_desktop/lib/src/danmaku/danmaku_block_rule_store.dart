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

  Future<void> reload() {
    final next = _pendingUpdate.then((_) async {
      await _load;
      if (_disposed || _store == null) return;
      await (_load = _loadConfig());
    });
    _pendingUpdate = next.then<void>((_) {}, onError: (Object _) {});
    return next;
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
    DanmakuBlockRuleKind? kind,
    double similarityThreshold = DanmakuBlockRule.defaultSimilarityThreshold,
    String note = '',
  }) async {
    final outcome = await addRuleWithId(
      pattern: pattern,
      isRegex: isRegex,
      kind: kind,
      similarityThreshold: similarityThreshold,
      note: note,
    );
    return outcome.result;
  }

  /// Adds a keyword, regex, or [DanmakuBlockRuleKind.similar] rule and returns
  /// both the validation outcome and the newly created `ruleId` (or `null` when
  /// rejected or duplicated).
  Future<({DanmakuRegexValidationResult result, String? ruleId})> addRuleWithId({
    required String pattern,
    bool isRegex = false,
    DanmakuBlockRuleKind? kind,
    double similarityThreshold = DanmakuBlockRule.defaultSimilarityThreshold,
    String note = '',
  }) async {
    final effectiveKind = kind ??
        (isRegex ? DanmakuBlockRuleKind.regex : DanmakuBlockRuleKind.keyword);
    final text = _normalizePatternForKind(pattern, effectiveKind);
    var result = _validatePatternForKind(text, effectiveKind);
    if (!result.isValid) {
      return (result: result, ruleId: null);
    }

    String? createdId;
    await _update((config) {
      final key = _ruleKey(text, effectiveKind);
      if (config.rules.any(
        (rule) => _ruleKey(rule.pattern, rule.kind) == key,
      )) {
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
      final ruleId = 'rule-$serial';
      createdId = ruleId;
      return config.copyWith(rules: [
        ...config.rules,
        DanmakuBlockRule(
          id: ruleId,
          pattern: text,
          isRegex: effectiveKind == DanmakuBlockRuleKind.regex,
          kind: effectiveKind,
          similarityThreshold: similarityThreshold,
          note: note,
        ),
      ]);
    });
    return (result: result, ruleId: result.isValid ? createdId : null);
  }

  Future<void> toggleRule(String id, bool enabled) => _update((config) {
    return config.copyWith(rules: [
      for (final rule in config.rules)
        if (rule.id == id) rule.copyWith(enabled: enabled) else rule,
    ]);
  });

  /// Removes only the rule with exact [id], preserving any rules added after it.
  Future<void> removeRule(String id) =>
      _update((config) => config.removeRuleById(id));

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

  static String _normalizePatternForKind(
    String pattern,
    DanmakuBlockRuleKind kind,
  ) =>
      switch (kind) {
        DanmakuBlockRuleKind.regex => pattern,
        DanmakuBlockRuleKind.keyword => pattern.trim(),
        DanmakuBlockRuleKind.similar => stripDanmakuMergeSuffix(pattern),
      };

  static DanmakuRegexValidationResult _validatePatternForKind(
    String text,
    DanmakuBlockRuleKind kind,
  ) {
    switch (kind) {
      case DanmakuBlockRuleKind.regex:
        return validateDanmakuRegex(text);
      case DanmakuBlockRuleKind.keyword:
        return text.isEmpty
            ? const DanmakuRegexValidationResult(
                isValid: false,
                errorMessage: '请输入屏蔽关键词',
              )
            : const DanmakuRegexValidationResult(isValid: true);
      case DanmakuBlockRuleKind.similar:
        return text.isEmpty || DanmakuDeduplicator.normalizeNear(text).isEmpty
            ? const DanmakuRegexValidationResult(
                isValid: false,
                errorMessage: '请输入屏蔽关键词',
              )
            : const DanmakuRegexValidationResult(isValid: true);
    }
  }

  static (String, DanmakuBlockRuleKind) _ruleKey(
    String pattern,
    DanmakuBlockRuleKind kind,
  ) =>
      switch (kind) {
        DanmakuBlockRuleKind.regex => (pattern, DanmakuBlockRuleKind.regex),
        DanmakuBlockRuleKind.keyword =>
          (pattern.toLowerCase(), DanmakuBlockRuleKind.keyword),
        DanmakuBlockRuleKind.similar => (
          DanmakuDeduplicator.normalizeNear(stripDanmakuMergeSuffix(pattern)),
          DanmakuBlockRuleKind.similar,
        ),
      };

  static DanmakuBlockListConfig _normalize(DanmakuBlockListConfig config) {
    final seen = <(String, DanmakuBlockRuleKind)>{};
    final rules = <DanmakuBlockRule>[];
    for (final rule in config.rules) {
      final pattern = _normalizePatternForKind(rule.pattern, rule.kind);
      if (pattern.trim().isEmpty) continue;
      if (rule.kind == DanmakuBlockRuleKind.similar &&
          DanmakuDeduplicator.normalizeNear(pattern).isEmpty) {
        continue;
      }
      if (seen.add(_ruleKey(pattern, rule.kind))) {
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
