import 'danmaku_character_pairs.dart';

enum DanmakuScriptMode { toSimplified, original, toTraditional }

/// Offline Chinese script conversion for danmaku display text.
abstract final class DanmakuTextConverter {
  static final _simplified = _decodePairs(traditionalToSimplifiedPairs);
  static final _traditional = _decodePairs(simplifiedToTraditionalPairs);
  static final _traditionalPhrases = _indexPhrases({
    for (final phrase in _phrasePairs.values) phrase: phrase,
    ..._phrasePairs,
  });
  static final _simplifiedPhrases = _indexPhrases({
    for (final entry in _phrasePairs.entries) entry.value: entry.key,
    '裏面': '里面',
    '裏頭': '里头',
    '家裏': '家里',
    '臺灣': '台湾',
  });

  /// Returns [input] directly in original mode. In the other modes, the
  /// longest matching phrase takes precedence over single-character defaults.
  static String convert(String input, DanmakuScriptMode mode) {
    if (input.isEmpty || mode == DanmakuScriptMode.original) return input;

    final toSimplified = mode == DanmakuScriptMode.toSimplified;
    final characters = toSimplified ? _simplified : _traditional;
    final phrases = toSimplified ? _simplifiedPhrases : _traditionalPhrases;
    StringBuffer? output;
    var unchangedStart = 0;
    var index = 0;
    while (index < input.length) {
      final first = input.codeUnitAt(index);
      MapEntry<String, String>? phrase;
      for (final entry in phrases[first] ?? const <MapEntry<String, String>>[]) {
        if (input.startsWith(entry.key, index)) {
          phrase = entry;
          break;
        }
      }
      if (phrase != null) {
        if (phrase.key != phrase.value) {
          (output ??= StringBuffer())
            ..write(input.substring(unchangedStart, index))
            ..write(phrase.value);
          unchangedStart = index + phrase.key.length;
        }
        index += phrase.key.length;
        continue;
      }

      var rune = first;
      var width = 1;
      if (first >= 0xd800 && first <= 0xdbff && index + 1 < input.length) {
        final second = input.codeUnitAt(index + 1);
        if (second >= 0xdc00 && second <= 0xdfff) {
          rune = 0x10000 + ((first - 0xd800) << 10) + second - 0xdc00;
          width = 2;
        }
      }
      final replacement = characters[rune];
      if (replacement != null) {
        (output ??= StringBuffer())
          ..write(input.substring(unchangedStart, index))
          ..writeCharCode(replacement);
        unchangedStart = index + width;
      }
      index += width;
    }
    if (output == null) return input;
    output.write(input.substring(unchangedStart));
    return output.toString();
  }

  static Map<int, int> _decodePairs(String pairs) {
    final runes = pairs.runes.iterator;
    final map = <int, int>{};
    while (runes.moveNext()) {
      final key = runes.current;
      runes.moveNext();
      map[key] = runes.current;
    }
    return map;
  }

  static Map<int, List<MapEntry<String, String>>> _indexPhrases(
    Map<String, String> entries,
  ) {
    final index = <int, List<MapEntry<String, String>>>{};
    for (final entry in entries.entries) {
      index.putIfAbsent(entry.key.codeUnitAt(0), () => []).add(entry);
    }
    for (final bucket in index.values) {
      bucket.sort((a, b) => b.key.length.compareTo(a.key.length));
    }
    return index;
  }

  // Context that changes or preserves an otherwise ambiguous character.
  static const _phrasePairs = {
    '皇后': '皇后', '王后': '王后', '太后': '太后',
    '以后': '以後', '之后': '之後', '后面': '後面', '最后': '最後',
    '头发': '頭髮', '理发': '理髮', '发型': '髮型', '发丝': '髮絲',
    '白发': '白髮', '长发': '長髮', '短发': '短髮', '发带': '髮帶',
    '发卡': '髮卡', '发送': '發送', '发现': '發現', '发展': '發展',
    '干杯': '乾杯', '干燥': '乾燥', '干净': '乾淨', '饼干': '餅乾',
    '干粮': '乾糧', '干货': '乾貨', '干脆': '乾脆', '干爹': '乾爹',
    '干扰': '干擾', '干预': '干預', '干涉': '干涉', '干部': '幹部',
    '干活': '幹活', '干掉': '幹掉', '干什么': '幹什麼',
    '乾坤': '乾坤', '乾隆': '乾隆',
    '面条': '麵條', '面包': '麵包', '方便面': '方便麵', '拉面': '拉麵',
    '泡面': '泡麵', '面粉': '麵粉', '面食': '麵食', '面团': '麵團',
    '煮面': '煮麵', '吃面': '吃麵', '牛肉面': '牛肉麵',
    '里面': '裡面', '里头': '裡頭', '家里': '家裡', '这里': '這裡',
    '那里': '那裡', '哪里': '哪裡', '心里': '心裡', '手里': '手裡',
    '公里': '公里', '里程': '里程', '故里': '故里', '万里': '萬里',
    '台北': '臺北', '台湾': '台灣', '台风': '颱風', '柜台': '櫃檯',
    '复仇': '復仇', '恢复': '恢復', '复活': '復活', '复习': '複習',
    '回复': '回覆', '重复': '重複', '复制': '複製', '复杂': '複雜',
    '反复': '反覆', '答复': '答覆', '覆盖': '覆蓋',
    '松软': '鬆軟', '放松': '放鬆', '轻松': '輕鬆', '松树': '松樹',
    '云彩': '雲彩', '白云': '白雲', '云端': '雲端', '子曰诗云': '子曰詩云',
    '钟表': '鐘錶', '手表': '手錶', '钟爱': '鍾愛', '钟情': '鍾情',
    '时钟': '時鐘', '分钟': '分鐘', '闹钟': '鬧鐘', '秒钟': '秒鐘',
    '余额': '餘額', '剩余': '剩餘', '多余': '多餘', '业余': '業餘',
    '纪念': '紀念', '联系': '聯繫', '关系': '關係', '系列': '系列',
    '制造': '製造', '制作': '製作', '制服': '制服', '制度': '制度',
    '战斗': '戰鬥', '北斗': '北斗', '奋斗': '奮鬥', '斗篷': '斗篷',
  };
}
