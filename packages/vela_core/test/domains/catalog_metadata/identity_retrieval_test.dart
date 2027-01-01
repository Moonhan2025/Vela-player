import 'package:test/test.dart';
import 'package:vela_core/src/media/identity/model.dart';
import 'package:vela_core/src/media/identity/retrieval/retrieval.dart';

Subject row(String title, {String? id, List<String> aliases = const []}) =>
    Subject(id: id ?? title, series: title, title: title, aliases: aliases);

void main() {
  final index = Retrieval([
    row('流星', aliases: ['Meteor', 'りゅうせい']),
    row('进击的巨人'),
  ]);
  Parsed check(String input) {
    final parsed = index.parse(input);
    expect(parsed.raw, input);
    expect(parsed.conflicts, isEmpty, reason: input);
    expect(
      index.lookup(parsed).where((h) => h.exact).singleOrNull?.subject.id,
      '流星',
      reason: '$input => ${parsed.title}',
    );
    var current = input;
    for (final step in parsed.changes) {
      expect(step.reason, isNotEmpty);
      expect(step.before, current);
      current = step.after;
    }
    expect(current, parsed.title);
    return parsed;
  }

  test('release noise never erases embedded episode or season evidence', () {
    for (final label in [
      '[Group] 流星 [03] [1080p][CHS].mkv',
      '[字幕组] Meteor - 03v2 (HEVC 10bit) [CHT].mp4',
      'りゅうせい - 03 END [720p].mkv',
      '【字幕组】流星 第03话 (x265 AAC).mkv',
      'Meteor_S01E03_[BDRip][1080p].mkv',
      '(Group) Meteor [03v2] [简繁].mkv',
      '[Mirai-Raws] [流星] [03] [WEB-DL 2160p H.265 10-bit FLAC JPN CHS].mkv',
      '【星星制作组】流星.ＥＰ０３.BluRay.AVC.DDP5.1.ENG.ass.mkv',
      'ＭＥＴＥＯＲ　＃０３',
      '流星 第三集',
      '流星第3話',
      '流星 - 03 [CHS&CHT] [AAC 2.0ch + FLAC 5.1ch] [简繁日内封].mkv',
      'Meteor.03.1080p.WEB-DL.x264.AAC.mkv',
    ]) {
      expect(check(label).episodes, [3], reason: label);
    }
    for (final tag in ['[S2 1080p] E02', '[S2E02 HEVC]', '[第二季 CHS] [02]']) {
      final parsed = check('流星 $tag');
      expect(parsed.season, 2);
      expect(parsed.episodes, [2]);
    }
  });
  test('bilingual titles require a shared subject for the two names', () {
    for (final label in ['流星 / Meteor', '流星 [りゅうせい]', 'Meteor りゅうせい']) {
      expect(check('$label S2E5').episodes, [5]);
    }
    expect(
      index.lookup(index.parse('流星 / 进击的巨人 E1')).where((h) => h.exact),
      isEmpty,
    );
  });
  test('ordinal and edition markers are independent', () {
    for (final s in ['S2', 'Ⅱ', 'II', '第二期', '第二季', '2nd Season', 'Season 2']) {
      final p = check('Meteor $s Part II (2023) #2');
      expect(
        (p.season, p.cour, p.year, p.episodes.single),
        (2, 2, 2023, 2),
        reason: s,
      );
    }
    for (final part in ['Cour 2', '后篇', '後篇', '後編']) {
      expect(check('流星 $part').cour, 2);
    }
    expect(check('流星 前篇').cour, 1);
    expect(check('流星 最終季').finalSeason, isTrue);
    expect(check('流星 續篇').sequel, isTrue);
    expect(check('流星 新作').edition, 'new');
    expect(check('流星 重製版').edition, 'remake');
  });
  test('digit strings and place values agree on all ordinals 1 to 99', () {
    const glyphs = '〇一二三四五六七八九';
    const tens = ['', '十', '二十', '三十', '四十', '五十', '六十', '七十', '八十', '九十'];
    for (var n = 1; n <= 99; n++) {
      final digits = n
          .toString()
          .split('')
          .map((c) => glyphs[int.parse(c)])
          .join();
      final units = tens[n ~/ 10] + (n % 10 == 0 ? '' : glyphs[n % 10]);
      for (final token in [digits, units]) {
        final p = check('流星 第$token季 第$token部 第$token集');
        expect((p.season, p.cour, p.episodes.single), (n, n, n), reason: token);
      }
    }
  });

  test('zero, padded labels, hundreds and fractional specials survive', () {
    for (final entry in {
      '零': 0,
      '〇': 0,
      '零〇两': 2,
      '一〇': 10,
      '一百零二': 102,
      '两百〇三': 203,
      '九百九十九': 999,
      '２３': 23,
      '2147483647': 2147483647,
    }.entries) {
      final p = check('流星 Ⅱ Part XII 第${entry.key}话');
      expect((p.season, p.cour, p.episodes.single), (2, 12, entry.value));
    }
    final half = check('流星 第0.5话');
    expect((half.kind, half.episodes.single), (Kind.sp, 0.5));
    expect(check('流星 第二三集 第二十三集').episodes, [23]);
  });

  test('invalid ordinals leave conflicts instead of a partial number', () {
    for (final tag in [
      '第十十集',
      '第百百集',
      '第十百话',
      '第零十集',
      '第一百二集',
      '第一二十集',
      '第一千集',
      '第二3集',
      '第2三季',
      '第二3部',
      '第零季',
      '第〇部',
      '第2147483648季',
      '第2147483648部',
      '第2147483648集',
      '第二一四七四八三六四八集',
      '第十十季',
      '第百百部',
      '第二三集 第三集',
      'SIIII',
    ]) {
      expect(index.parse('流星 $tag').conflicts, isNotEmpty, reason: tag);
    }
  });

  test('episode labels cannot leave an unparsed numeric fragment', () {
    for (final label in [
      '第三十一至三十二集',
      '第三十一至第三十二集',
      '第三一至32集',
      '第二十九点五集',
      '第九话半',
      '第9集半',
      '第二九.5集',
      '第2九.5集',
      '第二 九集',
      '第二 9集',
      '第貳玖集',
      '第二三、二四集',
      '第3 1集',
      'E3一',
      'Ｅ３壹',
      'EP3至四',
      '#3.五',
      'E3.5一',
      'E3-4一',
      'E3E4一',
    ]) {
      final parsed = index.parse('流星 S2 $label.mkv');
      expect(parsed.conflicts, isNotEmpty, reason: label);
      expect(parsed.episodes, isEmpty, reason: label);
    }
  });

  test('valid numeric labels remain distinct from their neighbours', () {
    expect(check('流星 第二季 第31至32集').episodes, [31, 32]);
    expect(check('流星 S二E3').episodes, [3]);
    expect(check('流星 S2E3 第二季').episodes, [3]);
    expect(check('流星 第 29.5 话').kind, Kind.sp);
    expect(check('流星 第零话').episodes, [0]);
    final literal = Retrieval([row('第三十一至三十二集')]);
    final parsed = literal.parse('第三十一至三十二集 E3');
    expect(parsed.conflicts, isEmpty);
    expect(parsed.episodes, [3]);
  });

  test('spacing must not hide part of a range, ordinal or half episode', () {
    for (final gap in ['', ' ', '　', '\t', '_']) {
      for (final tag in [
        '第三十一至第$gap三十二集',
        '第三十一至第${gap}32集',
        '第$gap三○$gap集',
        '第$gap三○$gap季',
        '第三十二集$gap半',
        'E4$gap半',
      ]) {
        final p = index.parse('流星 $tag.mkv');
        expect(p.conflicts, isNotEmpty, reason: tag);
        expect(p.episodes, isEmpty, reason: tag);
        expect(p.season, isNull, reason: tag);
      }
    }
  });

  test('valid spacing preserves single episodes, packs and specials', () {
    for (final gap in ['', ' ', '　', '\t', '_']) {
      final p = check('流星 第$gap二季 第$gap三〇$gap集');
      expect((p.season, p.episodes.single), (2, 30));
      for (final tag in ['第31至第${gap}32集', 'EP31-EP${gap}32']) {
        expect(check('流星 $tag').episodes, [31, 32], reason: tag);
      }
      final half = check('流星 第${gap}12.5$gap话');
      expect((half.kind, half.episodes.single), (Kind.sp, 12.5));
    }
  });

  test('only the basename supplies title and labels', () {
    for (final label in [
      '进击的巨人/流星 S1E3.mkv',
      '剧场版/流星 S1E3.mkv',
      r'OVA\前篇\流星 S1E3.mkv',
      '/SP/Season 4/流星 S1E3.mkv',
      '剧场版/流星/Meteor S1E3.mkv',
      'SP/流星 S1E3 [CHS/CHT].mkv',
    ]) {
      final p = check(label);
      expect(
        (p.kind, p.season, p.cour, p.episodes.single),
        (Kind.regular, 1, null, 3),
        reason: label,
      );
    }
    expect(check('season 4/流星 - 03/04.mkv').episodes, [3, 4]);
    expect(check('剧场版/流星 SP01.mkv').kind, Kind.sp);
    final numeric = Retrieval([row('86'), row('2024')]);
    for (final path in ['Season 2/86 E03', '2024/86 E03', '2/86 E03']) {
      final p = numeric.parse(path);
      expect(
        (p.title, p.season, p.year, p.episodes.single),
        ('86', null, null, 3),
        reason: path,
      );
    }
  });
  test('no silent loss of contradicting claims', () {
    for (final label in [
      'S2 S1',
      'S1E1 E2',
      '(2020) (2021)',
      'OVA SP 1',
      'Part 1 后篇',
      '总第3集 E03',
      '第1集 第2集',
      '新作 重制版',
      '[S2 1080p] S1',
      'S2E5-2',
      '[字幕组 OVA] SP 01',
    ]) {
      expect(index.parse('流星 $label').conflicts, isNotEmpty, reason: label);
    }
  });
  test('local, absolute, ambiguous, zero and multi-episode semantics', () {
    for (final label in ['S2E29', 'E29', 'EP29', '#29', '第29话']) {
      final p = check('流星 $label');
      expect((p.numbering, p.episodes.single), (Numbering.local, 29));
    }
    expect(check('流星 第29集').numbering, Numbering.either);
    expect(check('流星 總第29集').numbering, Numbering.absolute);
    expect(check('流星 E00').episodes, [0]);
    expect(check('流星 S2E03E04').episodes, [3, 4]);
    expect(check('流星 [03+04]').episodes, [3, 4]);
    expect(check('流星 [03/04]').episodes, [3, 4]);
    expect(check('流星 E1-E4').episodes, [1, 2, 3, 4]);
    expect(check('流星 第3、5、7集').episodes, [3, 5, 7]);
    expect(check('流星 12.5.mkv').kind, Kind.sp);
  });
  test('special kinds remain distinct', () {
    for (final entry in {
      'Movie': Kind.movie,
      '劇場版': Kind.movie,
      '総集編': Kind.recap,
      '总集篇': Kind.recap,
      '特别篇': Kind.sp,
      '特典': Kind.sp,
      for (final k in [
        Kind.ova,
        Kind.oad,
        Kind.sp,
        Kind.ex,
        Kind.ncop,
        Kind.nced,
        Kind.pv,
        Kind.cm,
      ])
        k.name: k,
    }.entries) {
      final p = check('Meteor ${entry.key} 01');
      expect(p.kind, entry.value, reason: entry.key);
      expect(p.episodes, [1]);
    }
  });
  test(
    'catalog protects literal numbers, bracket content, symbols and chapters',
    () {
      const names = [
        '86',
        '2014',
        'Project 2020',
        'Route 66',
        'Chapter #03',
        '第3集',
        '第三○集',
        '第三十一至第 三十二集',
        '[零]',
        '!!!',
        'Sky (Blue)',
        'Re:Zero',
        'Fate/Zero',
        '100%',
        '100',
        'C++',
        'C#',
        'C',
        'K!',
        'K!!',
        'K?',
        'Flight S2',
        'New World',
        'Lost II',
        'S01E03',
      ];
      final lookup = Retrieval(names.map((n) => row(n)));
      for (final name in names) {
        final p = lookup.parse('[Group] $name - 04 [1080p].mkv');
        expect(p.episodes, [4], reason: name);
        expect(p.year, isNull, reason: name);
        expect(p.season, isNull, reason: name);
        expect(
          lookup.lookup(p).where((h) => h.exact).singleOrNull?.subject.title,
          name,
          reason: p.title,
        );
      }
    },
  );
  test(
    'a misspelled prefix does not drown distinctive suffixes in common bigrams',
    () {
      final dense = Retrieval([
        for (var i = 1; i <= 9; i++)
          row('The Summer Festival ${10000 * i + 3901}'),
        for (var i = 0; i < 8000; i++)
          row('The Summer Festival ${i.toString().padLeft(5, '0')}', id: '$i'),
        row('The Summer Festival of Moonlight', id: 'moon'),
      ]);
      for (final id in [3901, 6382, 7361, 7829, 7998]) {
        final number = id.toString().padLeft(5, '0');
        for (final query in [
          'The Sumner Festival$number',
          'The Summer Festval $number',
          'The Summmer Festival$number',
        ]) {
          final hits = dense.lookup(Parsed(raw: query, title: query));
          expect(
            hits.map((h) => h.subject.id).take(5),
            contains('$id'),
            reason: query,
          );
          expect(hits.every((h) => !h.exact && h.similarity < 1), isTrue);
          expect(hits.length, lessThanOrEqualTo(10));
        }
      }
      final hits = dense.lookup(
        dense.parse('The Sumner Festival of Moonlight'),
      );
      expect(hits.first.subject.id, 'moon');
      expect(hits.first.exact, isFalse);
      final typoAtEnd = dense.lookup(
        dense.parse('The Summer Festival of Moonlighx'),
      );
      expect(typoAtEnd.first.subject.id, 'moon');
      expect(typoAtEnd.first.exact, isFalse);
    },
  );
  test(
    'all exact homonyms and alias collisions survive contrary query labels',
    () {
      final lookup = Retrieval([
        for (var i = 0; i < 64; i++)
          Subject(
            id: '$i',
            title: 'Light',
            series: 'book$i',
            aliases: ['Spark', 'Light'],
            season: i + 1,
            year: 1990 + i,
          ),
        row('Spark'),
      ]);
      final hits = lookup.lookup(lookup.parse('Spark S1E03 (2024)'));
      expect(hits, hasLength(65));
      expect(hits.where((h) => h.alias), hasLength(64));
      expect(hits.every((h) => h.exact), isTrue);
      expect(index.lookup(index.parse('進撃の巨人')).single.alias, isTrue);
      expect(index.lookup(index.parse('Meteorr')).single.exact, isFalse);
      expect(() => Retrieval([row('A'), row('A')]), throwsArgumentError);
    },
  );
}
