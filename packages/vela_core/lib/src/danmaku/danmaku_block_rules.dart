import 'package:meta/meta.dart';

import '../json_fields.dart';

const List<String> kSpoilerFirewallPresetKeywords = <String>[
  '剧透', '死', '死了', '结局', '凶手', '真凶', '黑幕', '挂了', '刀了', '领盒饭', '内鬼',
];

@immutable
final class DanmakuBlockRule {
  const DanmakuBlockRule({
    required this.id,
    required this.pattern,
    this.isRegex = false,
    this.enabled = true,
    this.note = '',
  });

  final String id;
  final String pattern;
  final bool isRegex;
  final bool enabled;
  final String note;

  Map<String, Object?> toJson() => {
    'id': id,
    'pattern': pattern,
    'isRegex': isRegex,
    'enabled': enabled,
    'note': note,
  };

  static DanmakuBlockRule? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final id = jsonString(raw['id'])?.trim();
    final pattern = jsonString(raw['pattern']);
    if (id == null || id.isEmpty || pattern == null) return null;
    return DanmakuBlockRule(
      id: id,
      pattern: pattern,
      isRegex: jsonBool(raw['isRegex']) ?? false,
      enabled: jsonBool(raw['enabled']) ?? true,
      note: jsonString(raw['note']) ?? '',
    );
  }

  DanmakuBlockRule copyWith({
    String? id,
    String? pattern,
    bool? isRegex,
    bool? enabled,
    String? note,
  }) => DanmakuBlockRule(
    id: id ?? this.id,
    pattern: pattern ?? this.pattern,
    isRegex: isRegex ?? this.isRegex,
    enabled: enabled ?? this.enabled,
    note: note ?? this.note,
  );

  @override
  bool operator ==(Object other) =>
      other is DanmakuBlockRule &&
      id == other.id &&
      pattern == other.pattern &&
      isRegex == other.isRegex &&
      enabled == other.enabled &&
      note == other.note;

  @override
  int get hashCode => Object.hash(id, pattern, isRegex, enabled, note);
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

final class DanmakuBlockMatcher {
  DanmakuBlockMatcher._(this._keywords, this._regexes, this.invalidRegexCount);

  factory DanmakuBlockMatcher.compile({
    required DanmakuBlockListConfig config,
    Iterable<String> legacyBlockedKeywords = const <String>[],
  }) {
    final keywords = <String>{
      if (config.spoilerFirewallEnabled) ...kSpoilerFirewallPresetKeywords,
      for (final keyword in legacyBlockedKeywords) keyword.trim().toLowerCase(),
    };
    final regexes = <RegExp>[];
    var invalidRegexCount = 0;
    for (final rule in config.rules) {
      if (!rule.enabled) continue;
      if (!rule.isRegex) {
        keywords.add(rule.pattern.trim().toLowerCase());
        continue;
      }
      try {
        regexes.add(_compileRegex(rule.pattern));
      } on FormatException {
        invalidRegexCount++;
      }
    }
    keywords.remove('');
    return DanmakuBlockMatcher._(keywords, regexes, invalidRegexCount);
  }

  final Set<String> _keywords;
  final List<RegExp> _regexes;
  final int invalidRegexCount;

  bool isBlocked(String rawText, {String? convertedText}) =>
      _matches(rawText) ||
      (convertedText != null && convertedText != rawText &&
          convertedText.trim().isNotEmpty && _matches(convertedText));

  bool _matches(String text) {
    final lowerText = text.toLowerCase();
    return _keywords.any(lowerText.contains) ||
        _regexes.any((regex) => regex.hasMatch(text));
  }
}
