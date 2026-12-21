import 'media_display_info.dart';

/// Title metadata only. A shared franchise label is never a playback alias.
abstract final class AnimeAliasCatalog {
  static const _clannad = ['团子大家族', 'CLANNAD'];
  static const _families = [
    _clannad,
    ['链锯人', '电锯人', '鏈鋸人', '電鋸人'],
    ['进击的巨人', '進擊的巨人', '進撃の巨人'],
    ['鬼灭之刃', '鬼滅之刃', '鬼滅の刃'],
    ['咒术回战', '咒術迴戰', '呪術廻戦'],
    ['关于我转生变成史莱姆这档事', '转生史莱姆'],
    ['为美好的世界献上祝福', '美好世界'],
    ['青春猪头少年', '青猪'],
    ['Re:从零开始的异世界生活', '从零开始'],
    ['无职转生', '無職轉生'],
    ['辉夜大小姐想让我告白', '辉夜大小姐'],
    ['葬送的芙莉莲', '葬送的芙莉蓮', '葬送のフリーレン'],
    ['败犬女主太多了', '敗犬女主太多了'],
    ['胆大党', '超自然武装当哒当'],
  ];

  static final _movie = RegExp(r'剧场版|劇場版|电影版|電影版|(?<![a-z])(?:the\s+)?movie(?![a-z])', caseSensitive: false);
  static final _boundary = RegExp(
    r'^(?:[^a-zA-Z\u3400-\u9fff]|第|不会梦到|最终季|最終季|season\s*\d|s\d)',
    caseSensitive: false,
  );
  static final _second = RegExp(
    r'^(?:第\s*[二2]\s*[季期]|2|s(?:eason)?\s*0?2|ii|Ⅱ|2nd season)$',
    caseSensitive: false,
  );

  /// Named sequels that have no numeric season token.
  static int? seasonNumberFor(String title) {
    final clean = MediaTitleSanitizer.stripSearchDecorations(title).toLowerCase();
    return _clannad.any((name) => clean == '${name.toLowerCase()} after story') ? 2 : null;
  }

  static String seasonTitle(String base, int season) {
    final number = season > 0 && season <= 10 ? '零一二三四五六七八九十'[season] : '$season';
    return '$base 第$number季';
  }

  /// Additional search and comparison forms. Substitute only the leading
  /// franchise name, retaining the specific installment or arc.
  static List<String> aliasesFor(String title, {int? seasonNumber}) {
    final raw = title.trim();
    final result = <String>{};
    var base = raw;
    if (_movie.hasMatch(raw)) {
      base = MediaTitleSanitizer.stripSearchDecorations(raw.replaceAll(_movie, ' '));
      if (base.isNotEmpty) result.add(base);
    }
    final normalized = base.toLowerCase();
    for (final family in _families) {
      for (final name in family) {
        if (!normalized.startsWith(name.toLowerCase())) continue;
        final suffix = base.substring(name.length);
        if (suffix.isNotEmpty && !_boundary.hasMatch(suffix)) continue;
        final after = family == _clannad && (seasonNumberFor(base) == 2 || _second.hasMatch(suffix.trim()));
        if (after || (suffix.isEmpty && seasonNumber != null && seasonNumber > 1)) {
          final season = after ? 2 : seasonNumber!;
          for (final alias in family) {
            result.add(seasonTitle(alias, season));
          }
          if (family == _clannad && season == 2) {
            result.addAll(family.map((a) => '$a AFTER STORY'));
          }
          result.addAll(family.map((a) => '$a $season'));
        } else {
          result.addAll(family.map((a) => '$a$suffix'));
        }
        result.remove(raw);
        return result.toList(growable: false);
      }
    }
    return result.toList(growable: false);
  }

  static final _monogatari = RegExp(
    r'^(?:[化伤傷伪偽猫貓倾傾恋戀花凭憑终終历曆暦愚抚撫业業忍]|[续續続][·・]?[终終])物[语語]'
    r'(?=$|[\s（(【「:：]|第|[ⅠⅡⅢ])|^物[语語]系列(?=$|[\s（(【「:：]|第|外传季|外傳季)',
  );

  static String? franchiseLabelFor(String title) => _monogatari.hasMatch(title.trim()) ? '物语系列' : null;
}
