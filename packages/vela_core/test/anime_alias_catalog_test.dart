import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('distinctive sequel titles carry the season across languages', () {
    for (final name in ['CLANNAD 〜AFTER STORY〜', 'clannad ～After Story～', '团子大家族 AFTER STORY']) {
      expect(AnimeAliasCatalog.seasonNumberFor(name), 2);
      expect(
        AnimeAliasCatalog.aliasesFor(name),
        containsAll(['团子大家族 第二季', 'CLANNAD 第二季', 'CLANNAD AFTER STORY', '团子大家族 2']),
      );
    }
    expect(AnimeAliasCatalog.aliasesFor('团子大家族 第二季'), contains('CLANNAD AFTER STORY'));
    expect(AnimeAliasCatalog.aliasesFor('CLANNAD', seasonNumber: 2), contains('团子大家族 第二季'));
    expect(AnimeAliasCatalog.aliasesFor('CLANNAD'), isNot(contains('团子大家族 第二季')));
    expect(AnimeAliasCatalog.seasonNumberFor('别的作品 After Story'), isNull);
    expect(AnimeAliasCatalog.aliasesFor('CLANNADish'), isEmpty);
  });

  test('substitution keeps installment subtitles and does not invent bare titles', () {
    final aliases = AnimeAliasCatalog.aliasesFor('剧场版 链锯人 蕾塞篇');
    expect(aliases, containsAll(['链锯人 蕾塞篇', '电锯人 蕾塞篇']));
    expect(aliases, isNot(contains('电锯人')));
    expect(AnimeAliasCatalog.aliasesFor('电锯人 劇場版：蕾塞篇'), contains('链锯人 蕾塞篇'));
    expect(AnimeAliasCatalog.aliasesFor('青春猪头少年不会梦到怀梦美少女'), contains('青猪不会梦到怀梦美少女'));
    expect(AnimeAliasCatalog.aliasesFor('无关作品'), isEmpty);
    expect(AnimeAliasCatalog.aliasesFor('转生史莱姆', seasonNumber: 3), contains('关于我转生变成史莱姆这档事 第三季'));
  });

  test('franchise aliases expand in both directions', () {
    for (final (a, b) in const [
      ('CLANNAD', '团子大家族'),
      ('链锯人', '电锯人'),
      ('进击的巨人', '進擊的巨人'),
      ('鬼灭之刃', '鬼滅之刃'),
      ('咒术回战', '咒術迴戰'),
      ('为美好的世界献上祝福', '美好世界'),
      ('Re:从零开始的异世界生活', '从零开始'),
      ('青春猪头少年', '青猪'),
      ('无职转生', '無職轉生'),
      ('辉夜大小姐想让我告白', '辉夜大小姐'),
      ('葬送的芙莉莲', '葬送的芙莉蓮'),
      ('败犬女主太多了', '敗犬女主太多了'),
      ('胆大党', '超自然武装当哒当'),
    ]) {
      expect(AnimeAliasCatalog.aliasesFor(a), contains(b), reason: a);
      expect(AnimeAliasCatalog.aliasesFor(b), contains(a), reason: b);
    }
  });

  test('catalogue groups specific titles, never a generic suffix', () {
    for (final name in [
      '化物语',
      '伤物语',
      '伪物语',
      '猫物语（黑）',
      '倾物语',
      '恋物语',
      '花物语',
      '凭物语',
      '终物语',
      '历物语',
      '续·终物语',
      '续终物语',
      '愚物语',
      '抚物语',
      '业物语',
      '忍物语',
      '物语系列 第二季',
      '物语系列 外传季&怪物季',
      '猫物語（黒）',
    ]) {
      expect(AnimeAliasCatalog.franchiseLabelFor(name), '物语系列', reason: name);
    }
    for (final name in ['五星物语', '安徒生物语', '奇蛋物语', '化物语录', '物语', '']) {
      expect(AnimeAliasCatalog.franchiseLabelFor(name), isNull, reason: name);
    }
  });
}
