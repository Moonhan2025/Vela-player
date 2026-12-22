import 'media_display_info.dart';

/// Title metadata only. A shared franchise label is never a playback alias.
abstract final class AnimeAliasCatalog {
  static const _clannad = ['团子大家族', 'CLANNAD'];
  static const _edgerunners = ['赛博朋克：边缘行者', '赛博朋克：边缘跑者'];
  static const _families = [
    _clannad,
    ['链锯人', '电锯人', '鏈鋸人', '電鋸人'],
    ['进击的巨人', '進擊的巨人', '進撃の巨人', 'Attack on Titan'],
    ['鬼灭之刃', '鬼滅之刃', '鬼滅の刃'],
    ['咒术回战', '咒術迴戰', '呪術廻戦'],
    ['关于我转生变成史莱姆这档事', '转生史莱姆', '關於我轉生變成史萊姆這檔事'],
    ['为美好的世界献上祝福', '美好世界'],
    ['青春猪头少年', '青猪'],
    ['Re:从零开始的异世界生活', '从零开始', 'Re：从零开始的异世界生活', 'Re:從零開始的異世界生活'],
    ['无职转生', '無職轉生'],
    ['辉夜大小姐想让我告白', '辉夜大小姐'],
    ['葬送的芙莉莲', '葬送的芙莉蓮', '葬送のフリーレン'],
    ['败犬女主太多了', '敗犬女主太多了'],
    ['胆大党', '超自然武装当哒当', '膽大黨', 'ダンダダン'],
    ['我推的孩子', '【我推的孩子】', '【推しの子】', '推しの子', 'Oshi no Ko'],
    ['药屋少女的呢喃', '药师少女的独语', '藥師少女的獨語', '薬屋のひとりごと'],
    ['吹响！悠风号', '吹响吧！上低音号', '吹響吧！上低音號', '響け！ユーフォニアム'],
    ['我的青春恋爱物语果然有问题', '果然我的青春恋爱喜剧搞错了', '果然我的青春戀愛喜劇搞錯了'],
    ['某科学的超电磁炮', '某科学的超电磁砲', '科學超電磁砲', 'とある科学の超電磁砲'],
    ['反叛的鲁路修', '叛逆的鲁路修', 'Code Geass 反叛的鲁路修', 'Code Geass 反叛的魯路修'],
    ['轻音少女', '轻音', '輕音少女', 'K-ON', 'けいおん'],
    ['Fate/Zero', '命运之夜前传', '命運之夜前傳'],
    ['Fate/stay night', '命运之夜', '命運之夜'],
    ['Fate/Apocrypha', '命运外典', '命運外典'],
    ['化物语', '化物語', 'Bakemonogatari'],
    ['伤物语', '傷物語', 'Kizumonogatari'],
    ['伪物语', '偽物語', 'Nisemonogatari'],
    ['猫物语', '貓物語', '猫物語'],
    ['终物语', '終物語', 'Owarimonogatari'],
    ['JOJO的奇妙冒险', 'JoJo的奇妙冒險', 'ジョジョの奇妙な冒険', "JoJo's Bizarre Adventure"],
    ['刀剑神域', '刀劍神域', 'Sword Art Online'],
    ['迷宫饭', '迷宮飯', 'ダンジョン飯', 'Delicious in Dungeon'],
    ['孤独摇滚', '孤獨搖滾', 'ぼっち・ざ・ろっく', 'Bocchi the Rock'],
    ['莉可丽丝', '莉可麗絲', 'Lycoris Recoil', 'リコリス・リコイル'],
    ['间谍过家家', '間諜家家酒', '间谍家家酒', 'SPY×FAMILY', 'Spy x Family'],
    ['钢之炼金术师', '鋼之鍊金術師', '鋼の錬金術師', 'Fullmetal Alchemist'],
    ['命运石之门', '命運石之門', 'STEINS;GATE'],
    ['排球少年', 'ハイキュー', 'Haikyu'],
    ['灵能百分百', '路人超能100', 'モブサイコ100', 'Mob Psycho 100'],
    ['一拳超人', '一擊超人', 'ワンパンマン', 'One Punch Man'],
    ['紫罗兰永恒花园', '紫羅蘭永恆花園', '薇尔莉特·伊芙加登', 'Violet Evergarden'],
    ['凉宫春日的忧郁', '涼宮春日的憂鬱', '涼宮ハルヒの憂鬱'],
    ['魔法少女小圆', '魔法少女小圓', '魔法少女まどか☆マギカ'],
    ['新世纪福音战士', '新世紀福音戰士', '新世紀エヴァンゲリオン', 'Neon Genesis Evangelion'],
    ['银魂', '銀魂', 'Gintama'],
    ['夏目友人帐', '夏目友人帳'],
    ['冰菓', '氷菓', 'Hyouka'],
    ['日常', 'Nichijou'],
    ['玉子市场', '玉子市場', 'たまこまーけっと', 'Tamako Market'],
    ['中二病也要谈恋爱', '中二病也想谈恋爱', '中二病也想談戀愛', '中二病でも恋がしたい'],
    ['来自深渊', '來自深淵', 'メイドインアビス', 'Made in Abyss'],
    ['86-不存在的战区-', '86－不存在的戰區－', '86 -不存在的战区-', '86 Eighty-Six'],
    [..._edgerunners, '赛博浪客', '電馭叛客：邊緣行者', 'Cyberpunk: Edgerunners'],
    ['别当欧尼酱了！', '别当哥哥了！', '不當哥哥了！', 'お兄ちゃんはおしまい！'],
    ['莉兹与青鸟', '莉茲與青鳥', 'リズと青い鳥', 'Liz and the Blue Bird'],
    ['声之形', '聲之形', '聲の形', 'A Silent Voice'],
    ['你的名字。', '你的名字', '君の名は。', 'Your Name.'],
    ['天气之子', '天氣之子', '天気の子', 'Weathering with You'],
    ['铃芽之旅', '鈴芽之旅', '铃芽户缔', 'すずめの戸締まり', 'Suzume'],
    ['我独自升级', '我獨自升級', 'Solo Leveling'],
    ['名侦探柯南', '名偵探柯南', '名探偵コナン', 'Detective Conan'],
    ['海贼王', '航海王', '海賊王', 'ONE PIECE'],
    ['火影忍者', 'NARUTO'],
    ['死神', 'BLEACH', '境·界'],
    ['全职猎人', '獵人', '猎人×猎人', 'HUNTER×HUNTER', 'Hunter x Hunter'],
    ['幽游白书', '幽遊白書', 'Yu Yu Hakusho'],
    ['犬夜叉', 'Inuyasha'],
    ['百变小樱', '魔卡少女樱', '庫洛魔法使', '百变小樱魔术卡', 'カードキャプターさくら', 'Cardcaptor Sakura'],
  ];

  /// Only exact, dated title pairs qualify. Discovery aliases can be shorter.
  static String? alternateFullTitle(String title, int? year) {
    if (year != 2022 || !_edgerunners.contains(title)) return null;
    return _edgerunners.firstWhere((name) => name != title);
  }

  static final _movie = RegExp(r'剧场版|劇場版|电影版|電影版|(?<![a-z])(?:the\s+)?movie(?![a-z])', caseSensitive: false);
  static final _boundary = RegExp(
    r'^(?:[^a-zA-Z\u3400-\u9fff]|第\s*[\d零〇一二三四五六七八九十百]+\s*[季期部话話集]|不会梦到|最终季|最終季|season\s*\d|s\d)',
    caseSensitive: false,
  );
  static final _second = RegExp(
    r'^(?:第\s*[二2]\s*[季期]|2|s(?:eason)?\s*0?2|ii|Ⅱ|2nd season)$',
    caseSensitive: false,
  );
  static final _third = RegExp(
    r'^(?:第\s*[三3]\s*[季期]|3|s(?:eason)?\s*0?3|iii|Ⅲ|3rd season)$',
    caseSensitive: false,
  );
  static final _kana = RegExp(r'^[\u3040-\u30ff]');

  // Suffixes are scoped to one family. Punctuation can distinguish seasons.
  static const _sequels = <String, Map<int, List<String>>>{
    '团子大家族': {2: [' AFTER STORY', ' ～AFTER STORY～']},
    '我的青春恋爱物语果然有问题': {2: [' 续', ' 續'], 3: [' 完']},
    '某科学的超电磁炮': {2: [' S'], 3: [' T']},
    '反叛的鲁路修': {2: [' R2']},
    '轻音少女': {2: ['!!', '！！']},
    '辉夜大小姐想让我告白': {
      2: ['？', '?'],
      3: [' Ultra Romantic', ' -Ultra Romantic-'],
    },
  };

  static int? _namedSeason(List<String> family, String suffix) {
    final seasons = _sequels[family.first];
    if (seasons == null || suffix.isEmpty) return null;
    if (family == _clannad && !_boundary.hasMatch(suffix)) return null;
    final clean = suffix.trim().toLowerCase();
    if (family == _clannad &&
        MediaTitleSanitizer.stripSearchDecorations(clean) == 'after story') {
      return 2;
    }
    for (final entry in seasons.entries) {
      if (entry.value.any((s) => s.trim().toLowerCase() == clean)) return entry.key;
    }
    return null;
  }

  /// Named sequels that have no numeric season token.
  static int? seasonNumberFor(String title) {
    final raw = title.trim().toLowerCase();
    for (final family in _families) {
      if (!_sequels.containsKey(family.first)) continue;
      for (final name in family) {
        if (raw.startsWith(name.toLowerCase())) {
          final season = _namedSeason(family, raw.substring(name.length));
          if (season != null) return season;
        }
      }
    }
    return null;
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
      base = MediaTitleSanitizer.stripSearchDecorations(
        raw.replaceAll(_movie, ' ').replaceAll('【 】', ' '),
      );
      if (base.isNotEmpty) result.add(base);
    }
    final normalized = base.toLowerCase();
    for (final family in _families) {
      for (final name in family) {
        if (!normalized.startsWith(name.toLowerCase())) continue;
        final suffix = base.substring(name.length);
        if (_kana.hasMatch(suffix)) continue;
        final named = _namedSeason(family, suffix);
        if (suffix.isNotEmpty && named == null && !_boundary.hasMatch(suffix)) {
          continue;
        }
        final sequels = _sequels[family.first];
        final token = suffix.trim();
        var season = suffix.isEmpty ? seasonNumber : named;
        if (sequels != null && named == null && suffix.isNotEmpty) {
          if (_second.hasMatch(token)) season = 2;
          if (sequels.containsKey(3) && _third.hasMatch(token)) season = 3;
        }
        if (season != null && season > 1) {
          for (final alias in family) {
            result.add(seasonTitle(alias, season));
          }
          for (final ending in sequels?[season] ?? const <String>[]) {
            result.addAll(family.map((a) => '$a$ending'));
          }
          result.addAll(family.map((a) => '$a $season'));
          if (suffix.isNotEmpty) {
            result.addAll(family.map((a) => '$a$suffix'));
          }
        } else {
          result.addAll(family.map((a) => '$a$suffix'));
        }
        if (base != raw) {
          final index = raw.toLowerCase().indexOf(name.toLowerCase());
          if (index >= 0) {
            for (final alias in family) {
              result.add(raw.replaceRange(index, index + name.length, alias));
            }
          }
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
