import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

import 'fixtures/golden_cases.dart' as golden;

void _blocked(Resolution result, [String? input]) {
  expect(result.verdict, isNot(Verdict.confirmed), reason: input);
  expect(result.subject, isNull, reason: input);
  expect(result.local, isEmpty, reason: input);
  expect(result.episodeKeys, isEmpty, reason: input);
}

void main() {
  final index = OfflineIdentity(OfflineIndex(golden.subjects));
  final engine = IdentityEngine([
    for (final s in golden.subjects)
      Subject(
        id: 'internal-${s.id}',
        ids: {'bangumi': '${s.id}'},
        series: s.series,
        title: s.title,
        aliases: s.aliases,
        year: s.year,
        season: s.season,
        cour: s.part,
        kind: Kind.values.byName(s.feature.name),
        count: s.specials.isEmpty ? s.count : s.specials.length,
        complete: true,
        trusted: true,
        chapters: [for (final n in s.specials) Chapter('${s.id}-$n', n)],
      ),
  ]);
  for (final fusion in [false, true]) {
    test('221 golden observations through V2 (fusion=$fusion)', () {
      final rows = golden.corpus();
      expect(rows.map((r) => r.input).toSet(), hasLength(221));
      var confirmed = 0;
      for (final row in rows) {
        final r = engine.resolve(
          Query(row.input),
          offline: fusion ? index.resolve(row.input) : null,
        );
        if (row.id == null) {
          _blocked(r, row.input);
        } else {
          expect(r.verdict, Verdict.confirmed, reason: row.input);
          expect(r.subject!.id, 'internal-${row.id}', reason: row.input);
          expect(r.local, [
            if (row.episode != null) row.episode,
          ], reason: row.input);
          expect(r.episodeKeys, hasLength(r.local.length));
          confirmed++;
        }
      }
      expect(confirmed, 164);
    });
  }

  test('V2 independently resolves the authored adversarial corpus', () {
    final v2 = _authoredEngine();
    final seen = <String>{};
    var positives = 0, correct = 0;
    for (final line in _probes.trim().split('\n')) {
      if (line.startsWith('@')) continue;
      final parts = line.split('|');
      final input = parts[1];
      seen.add(input);
      final expected = parts.first.split(':');
      final r = v2.resolve(Query(input));
      if (expected.first == '?' || expected.first == '-') {
        _blocked(r, input);
        continue;
      }
      positives++;
      if (r.verdict != Verdict.confirmed) {
        _blocked(r, input);
        continue;
      }
      expect(r.subject!.id, expected.first, reason: input);
      expect(
        r.local,
        expected.length == 1
            ? <num>[]
            : expected.last.split(',').map(num.parse),
        reason: input,
      );
      correct++;
    }
    expect(seen.length, greaterThanOrEqualTo(150));
    expect(correct, greaterThanOrEqualTo(positives * .98));
  });

  final q = Query('Frieren S2E1');
  final proof = index.resolve(q.input);
  test('offline conflicts veto an independently proven chapter', () {
    final good = engine.resolve(q, offline: proof);
    expect(good.local, [1]);
    expect(
      good.episodeKeys.single,
      engine.resolve(Query('Frieren S2 第29集')).episodeKeys.single,
    );
    for (final input in [
      'Frieren S3E1',
      'Frieren S2E29',
      'Frieren E1',
      'Frieren S2E2',
      'Frieren S1E1',
    ]) {
      _blocked(engine.resolve(q, offline: index.resolve(input)), input);
    }
    for (final bad in [
      Query('Frieren S2E29', absolute: 29),
      Query('Frieren S2 EP29', absolute: 29),
      Query(q.input, absolute: 30),
      Query(q.input, sourceSeason: 1),
      Query(q.input, subjectIds: {'bangumi': '1'}),
      Query(q.input, chapterId: 'unknown'),
    ]) {
      _blocked(engine.resolve(bad, offline: proof), bad.input);
    }
    for (final list in <List<Object>>[
      good.local,
      good.episodeKeys,
      good.titleRecall,
      good.reasons,
    ]) {
      expect(list.clear, throwsUnsupportedError);
    }
  });

  test(
    'offline evidence cannot supply missing IDs or select a shared version',
    () {
      Subject item(String id, String? bgm, {String? edition}) => Subject(
        id: id,
        title: 'Frieren',
        series: 'f',
        season: 2,
        year: 2026,
        edition: edition,
        trusted: true,
        complete: true,
        count: 10,
        ids: {'bangumi': ?bgm},
      );
      for (final id in [null, '02', '3']) {
        final v2 = IdentityEngine([item('2', id)]);
        expect(v2.resolve(q).verdict, Verdict.confirmed);
        _blocked(v2.resolve(q, offline: proof));
      }
      final shared = IdentityEngine([
        item('a', '2'),
        item('b', '2', edition: 'remake'),
      ]);
      _blocked(shared.resolve(Query(q.input, subjectId: 'a'), offline: proof));
      _blocked(shared.resolve(q, offline: proof));
      _blocked(IdentityEngine([]).resolve(q, offline: proof));
      final unknown = Query('Unlisted');
      _blocked(engine.resolve(unknown, offline: index.resolve(unknown.input)));
      expect(
        engine.resolve(q, offline: index.resolve(unknown.input)).subject!.id,
        'internal-2',
      );
    },
  );

  test('same ID cannot override series, season, cour, year, kind or offset', () {
    for (final row in [
      for (final label in [
        'series',
        'season',
        'cour',
        'year',
        'kind',
        'count',
        'offset',
      ])
        OfflineSubject(
          id: 2,
          series: label == 'series' ? 'other' : 'f',
          title: 'Frieren',
          year: label == 'year' ? 2025 : 2026,
          season: label == 'season' ? 1 : 2,
          part: label == 'cour' ? 1 : null,
          feature: label == 'kind' ? Feature.extra : Feature.regular,
          count: label == 'count' ? 9 : 10,
        ),
    ]) {
      final offline = OfflineIdentity(
        OfflineIndex([
          OfflineSubject(
            id: 1,
            series: 'f',
            title: 'First',
            year: 2023,
            count: row.count == 9 ? 28 : 27,
          ),
          row,
        ]),
      );
      final input =
          'Frieren S${row.season} ${row.part == null ? '' : 'Part 1'} ${row.feature == Feature.extra ? '[Extra]' : ''} E1';
      final other = offline.resolve(input);
      expect(other.status, ResolutionStatus.matched, reason: input);
      _blocked(engine.resolve(q, offline: other), input);
    }
  });

  test(
    'chapter projection validates source IDs before publishing stable keys',
    () {
      final chapters = projectRegularChapters(
        [
          for (var i = 10; i >= 1; i--)
            (externalEpisodeId: 900 + i, rawSort: 28 + i, kind: 0),
        ],
        platform: 'atlas',
        complete: true,
        absolute: true,
      );
      final v2 = IdentityEngine([
        Subject(
          id: 'local',
          series: 'f',
          title: 'Frieren',
          year: 2026,
          season: 2,
          trusted: true,
          complete: true,
          ids: {'bangumi': '2'},
          chapters: chapters,
        ),
      ]);
      Resolution resolve(String id) =>
          v2.resolve(Query(q.input, chapterIds: {'atlas': id}), offline: proof);
      expect(resolve('901').episodeKeys.single.episodeKey, contains('901'));
      _blocked(resolve('902'));
      _blocked(resolve('missing'));
      expect(chapters.clear, throwsUnsupportedError);
    },
  );
}

/// Declared platform table. Numeric truth in each trial is supplied separately.
List<Chapter> chapters(String key, int n, {int offset = 0}) => [
  for (var i = 1; i <= n; i++)
    Chapter(
      '$key-$i',
      i,
      order: offset + i,
      durationSeconds: 1440,
      ids: {'db': '$key.$i'},
      numbers: {'stream': i, 'guide': offset + i},
    ),
];

Subject node(
  String id,
  String series,
  String title, {
  int season = 1,
  int? cour,
  int count = 12,
  int year = 2021,
  int? endYear,
  List<String> aliases = const [],
  Kind kind = Kind.regular,
  String? edition,
  bool finalSeason = false,
  bool sequel = false,
  int offset = 0,
  bool trusted = true,
  bool complete = true,
  bool stale = false,
  List<Chapter>? table,
  Map<int, num> anchors = const {},
}) => Subject(
  id: id,
  series: series,
  franchise: series.split('/').first,
  title: title,
  aliases: aliases,
  season: season,
  cour: cour,
  year: year,
  endYear: endYear,
  kind: kind,
  edition: edition,
  finalSeason: finalSeason,
  sequel: sequel,
  count: count,
  trusted: trusted,
  complete: complete,
  stale: stale,
  ids: {'db': 'node.$id'},
  chapters: table ?? chapters(id, count, offset: offset),
  anchors: anchors,
);

/// Individually authored probes. No iteration over example values. The left
/// column is an oracle, never passed to either implementation. "?" must
/// abstain because several interpretations exist, "-" is a contradiction.
const _probes = '''
@literal
nine:3|银河 999 E03
code:2|第七号档案 #02
year:5|东京 2020 S1E05
bracket:1|风之谷 (外传) EP01
zero:4|零号 0 - 04.mkv
name:1|3月的雪 E01
roman:2|Project IV S01E02
st:3|Room S2 E03
digit:6|86 - 06.mkv
sym:3|C++! EP03
@alias
a:1|时光船 S1E1
b:2|時光船 S2E2
a:3|時の舟 第一季 第三集
b:4|Time Vessel 第二期 #04
a:5|Ｔｉｍｅ　Ｖｅｓｓｅｌ Ｓ０１Ｅ０５
b:6|時の舟 Time Vessel Ⅱ - 06
a:7|TIME-VESSEL S01E07
b:8|时光船 Season II EP08
a:9|Time.Vessel.S01E09.mkv
b:10|時光船 2nd Season E10
@tags
a:1|【海岸字幕组】時光船 S01E01 [CHS][HEVC].mkv
a:2|[Studio 9] Time Vessel S01E02 [2160p][10bit].mkv
a:3|[制作组] 时光船 S1E03 (AV1 AAC).mp4
a:4|[Web] 時の舟 S01E04 [WEB-DL][JPN].mkv
a:5|Time Vessel S1E05 [x264][FLAC][CHT].mkv
a:6|时光船 S1E06 [BDRip][简繁].mkv
a:7|Time Vessel S1E07 [1920x1080][H.265].mkv
a:8|時の舟 S01E08 [1080p][ENG][8bit].mkv
a:9|[North-Team][时光船][S01E09][720p].mkv
a:10|(Group) 时光船 S1E10v2 [AAC].mkv
@season
b:1|Time Vessel II E01
a:2|时光船 第一期 EP2
b:3|時の舟 第二季 第3话
b:4|时光船 最终季 E04
b:5|Time Vessel 续篇 EP5
b:6|时光船 S02 #06
b:7|時の舟 (2023) E7
a:8|时光船 (2020) E08
b:9|时光船 (2024) E09
b:10|時の舟 S02 第十话
@continuous
b:1|时光船 第29集
b:2|Time Vessel S2 第30集
b:3|時の舟 总第31集
b:10|时光船 第38集
-|时光船 第39集
-|Time Vessel S1 第30集
-|時光船 S02E29
-|时光船 S1 E29
?|时光船 第5集
-|时光船 S2 第39集
@split
p:5|夜潮 Part 1 E5
q:5|夜潮 Part 2 E5
p:3|夜潮 Cour I EP3
q:6|夜潮 Cour II EP06
p:4|夜潮 前篇 第4话
q:4|夜潮 後篇 #04
?|夜潮 E05
-|夜潮 S02E05
-|夜潮 Cour 3 E02
?|夜潮 Part 1 Cour 2 E05
@edition
old:5|晨星 (1988) E05
new:5|晨星 (2019) E05
new:4|晨星 重制版 E04
next:3|晨星 新作 E03
?|晨星 E01
-|晨星 (2002) E01
-|晨星 (1988) 重制版 E01
?|晨星 (2019) (1988) E02
-|晨星 S02E05
-|晨星 (2025) EP13
@special
ova:1|白鹭 OVA01
oad:1|白鹭 OAD 1
sp:1|白鹭 特別篇 01
ex:1|白鹭 EX01
ncop:1|白鹭 NCOP 01
nced:1|白鹭 NCED01
pv:1|白鹭 PV 01
cm:1|白鹭 CM01
recap:1|白鹭 总集篇 01
movie:1|白鹭 劇場版 1
@nonregular
sp:12.5|白鹭 - 12.5.mkv
sp:12.5|白鹭 SP12.5
z:0|冬庭 第0话
-|白鹭 EP00
-|白鹭 SP1.5
-|白鹭 OVA3
-|白鹭 PV09
-|白鹭 剧场版 02
?|白鹭 SP OVA 01
-|白鹭 NCOP E05
@bundle
a:1,2|时光船 S01E01-E02.mkv
a:3,4|时光船 S1E03+E04
a:4,5,6|时光船 S01E04-06
b:1,2,3|时光船 S02E01-E03
a:7,8|时光船 S1E07&E08
-|时光船 S02E09-E11
-|时光船 S01E28-E29
-|时光船 S2E07-E03
?|时光船 S1E01 S2E02
-|时光船 S2E01-E99999
@conflict
?|时光船 第二期 S1E03
?|時の舟 II Season 1 E05
?|时光船 S1E03 E04
-|时光船 S2E11
-|時光船 S0E01
-|时光船 S3E01
-|时光船 S2 (2020) E03
-|时光船 S1 (2023) E03
-|时光船 S2 SP5
?|时光船 E02
@catalog
-|缺页 S2 第29集
-|重复 S2 第29集
-|过期 S2 第29集
-|无凭 S2 第29集
-|断链 S3 第29集
-|残卷 S2 第29集
-|异序 S2 第29集
-|短缺 S2 第29集
-|错位 S2 第29集
-|空白 S2 第29集
@folder
b:1|晨星/时光船 S2E01.mkv
old:6|时光船/晨星 (1988) E06.mkv
a:3|下载/特别篇/时光船 S1E03.mkv
q:2|夜潮/Season 1/夜潮 Cour 2 E2.mkv
sp:1|剧场版/白鹭 SP1.mkv
?|时光船/晨星 E02.mkv
?|时光船/时光船 EP03.mkv
-|混放/未知标题 E01.mkv
-|时光船/晨星 (1990) E01.mkv
-|晨星/时光船 S3E02.mkv
@near
-|Time Vessal S1E01
-|Time Vessel Z S01E01
-|时光舟 S2E05
-|银何 999 EP01
-|东京 2021 EP03
-|Room S3 E03
-|银河 998 E01
-|Project V S1E1
-|白鹭外传 E01
-|时光船2 S1E09
@subject
b|时光船 第二季
a|时光船 Season 1
p|夜潮 Cour 1
q|夜潮 后篇
old|晨星 (1988)
movie|白鹭 Movie
oad|白鹭 OAD
recap|白鹭 総集編
?|时光船
?|晨星
@boundaries
a:28|Time Vessel S01E28
b:10|Time Vessel S02E10
-|时光船 S2E00
-|时光船 S1E29.mkv
-|时光船 第10000集
-|白鹭 SP2.5
-|夜潮 Part 1 E13
-|晨星 (1988) 第0集
-|冬庭 EP13
-|Time Vessel Season XI E01
''';

IdentityEngine _authoredEngine() {
  final catalog = <Subject>[
    node(
      'a',
      't',
      '时光船',
      aliases: ['時光船', '時の舟', 'Time Vessel', '時の舟 Time Vessel'],
      year: 2020,
      count: 28,
    ),
    node(
      'b',
      't',
      '时光船',
      aliases: ['時光船', '時の舟', 'Time Vessel', '時の舟 Time Vessel'],
      year: 2023,
      endYear: 2024,
      count: 10,
      season: 2,
      offset: 28,
      sequel: true,
      finalSeason: true,
    ),
    node('p', 'c', '夜潮', cour: 1),
    node('q', 'c', '夜潮', cour: 2),
    node('old', 'star/old', '晨星', year: 1988, edition: 'original'),
    node('new', 'star/new', '晨星', year: 2019, edition: 'remake'),
    node('next', 'star/next', '晨星', year: 2025, edition: 'new'),
    node('bird', 'egret', '白鹭'),
    for (final kind in Kind.values.where(
      (k) => k != Kind.regular && k != Kind.extra,
    ))
      node(
        kind.name,
        'egret',
        '白鹭',
        kind: kind,
        count: kind == Kind.sp ? 2 : 1,
        table: kind == Kind.sp
            ? [Chapter('sp-1', 1), Chapter('sp-half', 12.5)]
            : null,
      ),
    node(
      'z',
      'garden',
      '冬庭',
      count: 3,
      table: [Chapter('z0', 0), ...chapters('z', 2)],
    ),
    for (final e in const {
      'nine': '银河 999',
      'code': '第七号档案',
      'year': '东京 2020',
      'bracket': '风之谷 (外传)',
      'zero': '零号 0',
      'name': '3月的雪',
      'roman': 'Project IV',
      'st': 'Room S2',
      'digit': '86',
      'sym': 'C++!',
    }.entries)
      node(e.key, e.key, e.value),
  ];
  for (final title in [
    '缺页',
    '重复',
    '过期',
    '无凭',
    '断链',
    '残卷',
    '异序',
    '短缺',
    '错位',
    '空白',
  ]) {
    final prefix = chapters('$title-a', 28),
        tail = chapters('$title-b', 10, offset: 28);
    if (title == '缺页') tail.removeAt(4);
    if (title == '重复') tail[5] = tail[4];
    if (title == '残卷') prefix.removeAt(0);
    if (title == '异序') tail[0] = Chapter('start', 1, absolute: 31);
    if (title == '短缺') tail.removeLast();
    if (title == '错位') tail[2] = Chapter('wrong', 51);
    catalog.addAll([
      node(
        '$title-a',
        title,
        title,
        count: 28,
        table: prefix,
        trusted: title != '无凭',
      ),
      node(
        '$title-b',
        title,
        title,
        count: 10,
        season: title == '断链' ? 3 : 2,
        stale: title == '过期',
        complete: title != '空白',
        table: tail,
      ),
    ]);
  }
  return IdentityEngine(catalog);
}
