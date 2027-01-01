import 'dart:math' as math;

import 'package:meta/meta.dart';

import '../json_fields.dart';
import '../text/text_similarity.dart';
import 'danmaku_deduplicator.dart';

const List<String> kSpoilerFirewallPresetKeywords = <String>[
  '剧透', '死', '死了', '结局', '凶手', '真凶', '黑幕', '挂了', '刀了', '领盒饭', '内鬼',
];

enum DanmakuBlockRuleKind { keyword, regex, similar }

final RegExp _danmakuMergeSuffixRegex = RegExp(
  r'(?:\s*[×✕]\s*\d+|\s+[xX]\s*\d+|(?<=[^\x00-\x7F])[xX]\s*\d+)\s*$',
);

/// Strips display-only trailing merge count decorations (`×N` / `xN`) while
/// preserving resolution or normal alphanumeric text such as `1920x1080`.
String stripDanmakuMergeSuffix(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return '';
  final stripped = trimmed.replaceFirst(_danmakuMergeSuffixRegex, '').trimRight();
  return stripped.isEmpty ? trimmed : stripped;
}

@immutable
final class DanmakuBlockRule {
  const DanmakuBlockRule({
    required this.id,
    required this.pattern,
    bool isRegex = false,
    DanmakuBlockRuleKind? kind,
    this.enabled = true,
    this.note = '',
    double similarityThreshold = 0.80,
  }) : kind = kind ??
           (isRegex
               ? DanmakuBlockRuleKind.regex
               : DanmakuBlockRuleKind.keyword),
       isRegex =
           (kind ??
               (isRegex
                   ? DanmakuBlockRuleKind.regex
                   : DanmakuBlockRuleKind.keyword)) ==
           DanmakuBlockRuleKind.regex,
       similarityThreshold = similarityThreshold != similarityThreshold
           ? 0.80
           : similarityThreshold < minSimilarityThreshold
           ? minSimilarityThreshold
           : similarityThreshold > maxSimilarityThreshold
           ? maxSimilarityThreshold
           : similarityThreshold;

  static const double minSimilarityThreshold = 0.60;
  static const double maxSimilarityThreshold = 0.98;
  static const double defaultSimilarityThreshold = 0.80;

  final String id;
  final String pattern;
  final bool isRegex;
  final DanmakuBlockRuleKind kind;
  final bool enabled;
  final String note;
  final double similarityThreshold;

  Map<String, Object?> toJson() => {
    'id': id,
    'pattern': pattern,
    'isRegex': isRegex,
    'enabled': enabled,
    'note': note,
    if (kind == DanmakuBlockRuleKind.similar) 'kind': kind.name,
    if (kind == DanmakuBlockRuleKind.similar ||
        similarityThreshold != defaultSimilarityThreshold)
      'similarityThreshold': similarityThreshold,
  };

  static DanmakuBlockRule? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final id = jsonString(raw['id'])?.trim();
    final pattern = jsonString(raw['pattern']);
    if (id == null || id.isEmpty || pattern == null) return null;

    final rawKind = raw['kind'];
    DanmakuBlockRuleKind? parsedKind;
    if (rawKind != null) {
      parsedKind = jsonEnum(rawKind, DanmakuBlockRuleKind.values);
      if (parsedKind == null) return null;
    }
    final isRegex = jsonBool(raw['isRegex']) ?? false;
    final effectiveKind =
        parsedKind ??
        (isRegex ? DanmakuBlockRuleKind.regex : DanmakuBlockRuleKind.keyword);

    final rawThreshold = raw['similarityThreshold'];
    final threshold = rawThreshold == null
        ? defaultSimilarityThreshold
        : jsonDouble(
            rawThreshold,
            minSimilarityThreshold,
            maxSimilarityThreshold,
          );
    if (rawThreshold != null && threshold == null) return null;

    return DanmakuBlockRule(
      id: id,
      pattern: pattern,
      isRegex: effectiveKind == DanmakuBlockRuleKind.regex,
      kind: effectiveKind,
      enabled: jsonBool(raw['enabled']) ?? true,
      note: jsonString(raw['note']) ?? '',
      similarityThreshold: threshold ?? defaultSimilarityThreshold,
    );
  }

  DanmakuBlockRule copyWith({
    String? id,
    String? pattern,
    bool? isRegex,
    DanmakuBlockRuleKind? kind,
    bool? enabled,
    String? note,
    double? similarityThreshold,
  }) {
    final nextKind =
        kind ??
        (isRegex == null
            ? this.kind
            : (isRegex
                  ? DanmakuBlockRuleKind.regex
                  : (this.kind == DanmakuBlockRuleKind.similar
                        ? DanmakuBlockRuleKind.similar
                        : DanmakuBlockRuleKind.keyword)));
    return DanmakuBlockRule(
      id: id ?? this.id,
      pattern: pattern ?? this.pattern,
      isRegex: nextKind == DanmakuBlockRuleKind.regex,
      kind: nextKind,
      enabled: enabled ?? this.enabled,
      note: note ?? this.note,
      similarityThreshold: similarityThreshold ?? this.similarityThreshold,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is DanmakuBlockRule &&
      id == other.id &&
      pattern == other.pattern &&
      isRegex == other.isRegex &&
      kind == other.kind &&
      enabled == other.enabled &&
      note == other.note &&
      similarityThreshold == other.similarityThreshold;

  @override
  int get hashCode => Object.hash(
    id,
    pattern,
    isRegex,
    kind,
    enabled,
    note,
    similarityThreshold,
  );
}

@immutable
final class DanmakuRegexValidationResult {
  const DanmakuRegexValidationResult({required this.isValid, this.errorMessage});

  final bool isValid;
  final String? errorMessage;

  @override
  bool operator ==(Object other) =>
      other is DanmakuRegexValidationResult &&
      isValid == other.isValid &&
      errorMessage == other.errorMessage;

  @override
  int get hashCode => Object.hash(isValid, errorMessage);
}

RegExp _compileRegex(String pattern) {
  if (pattern.trim().isEmpty) throw const FormatException('请输入正则表达式');
  return RegExp(pattern, caseSensitive: false);
}

DanmakuRegexValidationResult validateDanmakuRegex(String pattern) {
  try {
    _compileRegex(pattern);
    return const DanmakuRegexValidationResult(isValid: true);
  } on FormatException catch (error) {
    return DanmakuRegexValidationResult(
      isValid: false,
      errorMessage: error.message,
    );
  }
}

@immutable
final class DanmakuBlockListConfig {
  /// Pass an immutable rule list when constructing directly.
  const DanmakuBlockListConfig({
    this.spoilerFirewallEnabled = false,
    this.rules = const <DanmakuBlockRule>[],
  });

  static const int currentSchemaVersion = 1;
  static const DanmakuBlockListConfig defaults = DanmakuBlockListConfig();

  final bool spoilerFirewallEnabled;
  final List<DanmakuBlockRule> rules;

  Map<String, Object?> toJson() => {
    'spoilerFirewallEnabled': spoilerFirewallEnabled,
    'rules': [for (final rule in rules) rule.toJson()],
  };

  factory DanmakuBlockListConfig.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    final rules = raw['rules'];
    return DanmakuBlockListConfig(
      spoilerFirewallEnabled: jsonBool(raw['spoilerFirewallEnabled']) ?? false,
      rules: rules is List<Object?>
          ? List<DanmakuBlockRule>.unmodifiable(
              rules.map(DanmakuBlockRule.fromJson).whereType<DanmakuBlockRule>(),
            )
          : const [],
    );
  }

  DanmakuBlockListConfig copyWith({
    bool? spoilerFirewallEnabled,
    List<DanmakuBlockRule>? rules,
  }) => DanmakuBlockListConfig(
    spoilerFirewallEnabled: spoilerFirewallEnabled ?? this.spoilerFirewallEnabled,
    rules: List<DanmakuBlockRule>.unmodifiable(rules ?? this.rules),
  );

  /// Removes only rules matching [ruleId] without altering later rules.
  DanmakuBlockListConfig removeRuleById(String ruleId) {
    if (ruleId.isEmpty || rules.every((rule) => rule.id != ruleId)) {
      return this;
    }
    return copyWith(
      rules: rules.where((rule) => rule.id != ruleId).toList(growable: false),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is DanmakuBlockListConfig &&
      spoilerFirewallEnabled == other.spoilerFirewallEnabled &&
      rules.length == other.rules.length &&
      Iterable<int>.generate(rules.length).every(
        (index) => rules[index] == other.rules[index],
      );

  @override
  int get hashCode => Object.hash(spoilerFirewallEnabled, Object.hashAll(rules));
}

final class _CompiledSimilarRule {
  const _CompiledSimilarRule({
    required this.normalizedPattern,
    required this.bigrams,
    required this.threshold,
  });

  final String normalizedPattern;
  final Map<String, int> bigrams;
  final double threshold;
}

final class DanmakuBlockMatcher {
  DanmakuBlockMatcher._(
    this._keywords,
    this._regexes,
    this._similarRules,
    this.invalidRegexCount,
  );

  static const int _minFuzzyLength = 4;
  static const double _minLengthRatio = 0.65;

  factory DanmakuBlockMatcher.compile({
    required DanmakuBlockListConfig config,
    Iterable<String> legacyBlockedKeywords = const <String>[],
  }) {
    final keywords = <String>{
      if (config.spoilerFirewallEnabled) ...kSpoilerFirewallPresetKeywords,
      for (final keyword in legacyBlockedKeywords) keyword.trim().toLowerCase(),
    };
    final regexes = <RegExp>[];
    final similarRules = <_CompiledSimilarRule>[];
    var invalidRegexCount = 0;
    for (final rule in config.rules) {
      if (!rule.enabled) continue;
      switch (rule.kind) {
        case DanmakuBlockRuleKind.keyword:
          keywords.add(rule.pattern.trim().toLowerCase());
        case DanmakuBlockRuleKind.regex:
          try {
            regexes.add(_compileRegex(rule.pattern));
          } on FormatException {
            invalidRegexCount++;
          }
        case DanmakuBlockRuleKind.similar:
          final normalized = DanmakuDeduplicator.normalizeNear(
            stripDanmakuMergeSuffix(rule.pattern),
          );
          if (normalized.isEmpty) continue;
          similarRules.add(
            _CompiledSimilarRule(
              normalizedPattern: normalized,
              bigrams: normalized.length >= _minFuzzyLength
                  ? textBigrams(normalized)
                  : const <String, int>{},
              threshold: rule.similarityThreshold,
            ),
          );
      }
    }
    keywords.remove('');
    return DanmakuBlockMatcher._(
      keywords,
      regexes,
      similarRules,
      invalidRegexCount,
    );
  }

  final Set<String> _keywords;
  final List<RegExp> _regexes;
  final List<_CompiledSimilarRule> _similarRules;
  final int invalidRegexCount;

  bool isBlocked(String rawText, {String? convertedText}) =>
      _matches(rawText) ||
      (convertedText != null &&
          convertedText != rawText &&
          convertedText.trim().isNotEmpty &&
          _matches(convertedText));

  bool _matches(String text) {
    final lowerText = text.toLowerCase();
    if (_keywords.any(lowerText.contains) ||
        _regexes.any((regex) => regex.hasMatch(text))) {
      return true;
    }
    if (_similarRules.isEmpty) return false;
    return _matchesSimilar(text);
  }

  bool _matchesSimilar(String text) {
    final normalized = DanmakuDeduplicator.normalizeNear(
      stripDanmakuMergeSuffix(text),
    );
    if (normalized.isEmpty) return false;

    Map<String, int>? candidateBigrams;
    final textLen = normalized.length;
    for (final rule in _similarRules) {
      final patternLen = rule.normalizedPattern.length;
      if (patternLen < _minFuzzyLength || textLen < _minFuzzyLength) {
        if (normalized == rule.normalizedPattern) return true;
        continue;
      }
      final minLen = math.min(textLen, patternLen);
      final maxLen = math.max(textLen, patternLen);
      if (maxLen == 0 || (minLen / maxLen) < _minLengthRatio) {
        continue;
      }
      candidateBigrams ??= textBigrams(normalized);
      final score = bigramDice(
        candidateBigrams,
        textLen - 1,
        rule.bigrams,
        patternLen - 1,
      );
      if (score >= rule.threshold) return true;
    }
    return false;
  }
}
