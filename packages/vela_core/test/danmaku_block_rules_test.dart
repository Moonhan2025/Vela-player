import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('matches active legacy, custom and spoiler rules case-insensitively', () {
    const config = DanmakuBlockListConfig(
      spoilerFirewallEnabled: true,
      rules: [
        DanmakuBlockRule(id: 'word', pattern: ' Spoiler '),
        DanmakuBlockRule(id: 'regex', pattern: r'^Case\d+$', isRegex: true),
        DanmakuBlockRule(id: 'off', pattern: 'irrelevant', enabled: false),
        DanmakuBlockRule(id: 'empty', pattern: ' '),
      ],
    );
    final matcher = DanmakuBlockMatcher.compile(
      config: config,
      legacyBlockedKeywords: [' Legacy ', ''],
    );
    expect(matcher.isBlocked('Any SPOILER here'), isTrue);
    expect(matcher.isBlocked('case42'), isTrue);
    expect(matcher.isBlocked('foo case42'), isFalse);
    expect(matcher.isBlocked('LEGACY comment'), isTrue);
    expect(matcher.isBlocked('凶手就是他'), isTrue);
    expect(matcher.isBlocked('irrelevant'), isFalse);
    expect(DanmakuBlockMatcher.compile(config: config.copyWith(
      spoilerFirewallEnabled: false,
    )).isBlocked('凶手就是他'), isFalse);
    expect(matcher.invalidRegexCount, 0);
  });

  test('uses both original and converted text and ignores missing conversion', () {
    final matcher = DanmakuBlockMatcher.compile(
      config: const DanmakuBlockListConfig(rules: [
        DanmakuBlockRule(id: 'raw', pattern: '劇透'),
        DanmakuBlockRule(id: 'converted', pattern: r'^结局$', isRegex: true),
        DanmakuBlockRule(id: 'empty', pattern: r'^$', isRegex: true),
      ]),
    );
    expect(matcher.isBlocked('劇透', convertedText: '剧透'), isTrue);
    expect(matcher.isBlocked('結局', convertedText: '结局'), isTrue);
    expect(matcher.isBlocked('normal', convertedText: ''), isFalse);
    expect(matcher.isBlocked('normal'), isFalse);
  });

  test('reports invalid expressions and compiles the remaining rules', () {
    for (final pattern in ['   ', '[unclosed']) {
      final result = validateDanmakuRegex(pattern);
      expect(result.isValid, isFalse);
      expect(result.errorMessage, isNotEmpty);
      expect(result, validateDanmakuRegex(pattern));
      expect(result.hashCode, validateDanmakuRegex(pattern).hashCode);
    }
    expect(validateDanmakuRegex('valid?').isValid, isTrue);
    final matcher = DanmakuBlockMatcher.compile(
      config: const DanmakuBlockListConfig(rules: [
        DanmakuBlockRule(id: 'malformed', pattern: '[unclosed', isRegex: true),
        DanmakuBlockRule(id: 'blank', pattern: ' ', isRegex: true),
        DanmakuBlockRule(id: 'disabled', pattern: '[', isRegex: true, enabled: false),
        DanmakuBlockRule(id: 'valid', pattern: 'word'),
      ]),
    );
    expect(matcher.invalidRegexCount, 2);
    expect(matcher.isBlocked('a word'), isTrue);
    expect(matcher.isBlocked('[unclosed'), isFalse);
  });

  test('a whitespace-only conversion cannot trigger a blank-text regex', () {
    final matcher = DanmakuBlockMatcher.compile(
      config: const DanmakuBlockListConfig(rules: [
        DanmakuBlockRule(id: 'blank', pattern: r'^\s*$', isRegex: true),
      ]),
    );
    expect(matcher.isBlocked('normal', convertedText: ' \t'), isFalse);
  });

  test('round-trips values and snapshots decoded or copied rule lists', () {
    const rule = DanmakuBlockRule(id: 'x', pattern: ' x ', isRegex: true, note: 'note');
    final input = [rule.copyWith(enabled: false)];
    final config = DanmakuBlockListConfig.defaults.copyWith(
      spoilerFirewallEnabled: true, rules: input,
    );
    input.clear();
    final json = config.toJson();
    final restored = DanmakuBlockListConfig.fromJson(json);
    expect(restored, config);
    expect(restored.hashCode, config.hashCode);
    expect(restored.rules.single, rule.copyWith(enabled: false));
    expect(restored.rules.single.hashCode, config.rules.single.hashCode);
    expect(() => config.rules.clear(), throwsUnsupportedError);
    expect(() => restored.rules.clear(), throwsUnsupportedError);
    expect(DanmakuBlockListConfig.fromJson({
      'rules': [1, <String, Object?>{}, {'id': 'invalid', 'pattern': 12}, rule.toJson()],
    }).rules, [rule]);
    expect(DanmakuBlockListConfig.fromJson('bad'), DanmakuBlockListConfig.defaults);
  });
}
