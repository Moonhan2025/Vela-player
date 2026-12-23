import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  for (final entry in <String, double?>{
    'EP01-EP12': null,
    'ep01 ～ ep12': null,
    'EP07.5v2': 7.5,
    'EP07.5V12': 7.5,
  }.entries) {
    test('RT2-15 enclosed ${entry.key} is not an integer episode', () {
      final claims = MediaTitleSanitizer.parseFilename(
        '【番名 ${entry.key}】[1080p].mkv',
      );
      expect(claims.episodeNumber, isNull);
      expect(claims.fractionalEpisodeNumber, entry.value);
      expect(claims.cleanSeriesTitle, contains('番名'));
    });
  }

  test('RT-19 ambiguous fraction before an explicit episode', () {
    const name = '[Lilith-Raws]【番名 7.5 EP07】.mkv';
    final claims = MediaTitleSanitizer.parseFilename(name);
    expect(claims.rawFileName, name);
    expect(claims.cleanSeriesTitle, contains('番名'));
    expect(claims.episodeNumber, isNull);
    expect(claims.fractionalEpisodeNumber, 7.5);
  });
  for (final suffix in ['EP07.5', 'EP01-12', 'SP07']) {
    for (final prefix in ['', '[Sub]', '【字幕组】']) {
      test('RT-20 $prefix $suffix', () {
        final claims = MediaTitleSanitizer.parseFilename(
          '$prefix【番名 $suffix】[1080p].mkv',
        );
        expect(claims.episodeNumber, isNull);
        expect(claims.cleanSeriesTitle, contains('番名'));
        if (suffix == 'EP07.5') expect(claims.fractionalEpisodeNumber, 7.5);
        if (suffix == 'SP07') expect(claims.isSpecialOrExtra, isTrue);
      });
    }
  }

  const cases = <String, (String, int?, int?)>{
    '【我推的孩子 第三季 EP07】.mkv': ('我推的孩子', 3, 7),
    '【我推的孩子 EP07】.mkv': ('我推的孩子', null, 7),
    '【字幕组】【我推的孩子 第三季 EP07】[1080p].mkv': ('我推的孩子', 3, 7),
    '【我推的孩子 第三季 EP07】[DTS5.1].mkv': ('我推的孩子', 3, 7),
    '【86】 [07].mkv': ('86', null, 7),
    '【86】[07][1080p].mkv': ('86', null, 7),
    '【字幕组】【86】 [07].mkv': ('86', null, 7),
    '【86】 [EP07].mkv': ('86', null, 7),
    '【我推的孩子】 第三季': ('我推的孩子 第三季', 3, null),
    '【我推的孩子 第三季】 [07] 回顾 S05E09': ('我推的孩子', 3, 7),
    '【我推的孩子】 [第三季] [EP07] 生日': ('我推的孩子', 3, 7),
    '【字幕组】番名 [07]': ('番名', null, 7),
    '【EP07】': ('', null, 7),
    '【番名 EP07】 [08]': ('【番名', null, 7),
    '【番名 EP07.5】': ('番名 EP07.5', null, null),
    '【番名 EP01-12】': ('番名 EP01-12', null, null),
    '【番名 SP07】': ('番名 SP07', null, null),
    '【番名 EP07': ('【番名', null, 7),
    '[Lilith-Raws] [86]': ('', null, 86),
    '[86] [07]': ('', null, 86),
    '【86】': ('', null, 86),
    '【01】 [07]': ('', null, 1),
    '【2024】 [07]': ('', null, 7),
    '【1080】 [07]': ('', null, 7),
    '【86】 [07.5]': ('', null, 86),
    '【86】 [07-08]': ('07-08', null, 86),
    '【86】 番名 [07]': ('番名', null, 7),
    '[Sub][2024][Title][10]': ('Title', null, 10),
  };
  for (final entry in cases.entries) {
    test(entry.key, () {
      final c = MediaTitleSanitizer.parseFilename(entry.key);
      expect((
        c.cleanSeriesTitle,
        c.seasonNumber,
        c.episodeNumber,
      ), entry.value);
    });
  }

  test('numeric search title', () {
    const name = '【86】 [07].mkv';
    expect(MediaTitleSanitizer.buildSearchCandidates(name), contains('86'));
    expect(MediaTitleSanitizer.stripSearchDecorations(name), '86');
  });
  test('retain special and fractional evidence', () {
    expect(
      MediaTitleSanitizer.parseFilename('【番名 SP07】').isSpecialOrExtra,
      isTrue,
    );
    expect(
      MediaTitleSanitizer.parseFilename('【番名 EP07.5】').fractionalEpisodeNumber,
      7.5,
    );
  });

  test('search and release metadata share the title decision', () {
    const name = '【我推的孩子 第三季 EP07】[DTS5.1].mkv';
    final claims = MediaTitleSanitizer.parseFilename(name);
    expect(claims.rawFileName, name);
    expect(claims.claimedAudioCodec, 'DTS');
    expect(MediaTitleSanitizer.stripSearchDecorations(name), '我推的孩子');
  });
}
