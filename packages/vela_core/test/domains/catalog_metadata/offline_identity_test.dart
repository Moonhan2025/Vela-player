import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  OfflineSubject row(int s, int? n, {int? part, int? id}) => OfflineSubject(
    id: id ?? s,
    series: 'a',
    title: 'Moon',
    year: 2020 + s,
    season: s,
    count: n,
    part: part,
  );
  test('absolute ordinals require complete and unique preceding seasons', () {
    final table = SeasonTable([row(3, 12), row(1, 28), row(2, 10)]);
    for (var n = 1; n <= 50; n++) {
      final pos = table.relative(n)!;
      expect(table.absolute(pos.season, pos.relative), n);
    }
    expect(table.relative(29), (season: 2, relative: 1));
    expect(table.relative(0), isNull);
    expect(table.relative(51), isNull);
    expect(table.absolute(2, 11), isNull);
    for (final gap in [
      <OfflineSubject>[],
      [row(2, null)],
      [row(2, 5, part: 1)],
      [row(2, 10), row(2, 11, id: 4)],
    ]) {
      expect(
        SeasonTable([row(1, 28), ...gap, row(3, 12)]).absolute(3, 1),
        isNull,
      );
    }
  });
  test(
    'raw offline metadata supplies multilingual names, never invented counts',
    () {
      final data = {
        'items': [
          {
            'title': '星の海',
            'titleTranslate': {
              'zh-Hans': ['星之海'],
              'en': ['Star Sea'],
            },
            'aliases': ['星海'],
            'begin': '2024-01-01T00:00:00Z',
            'sites': [
              {'site': 'bangumi', 'id': '42'},
            ],
          },
          {
            'sites': [
              {'site': 'unrelated', 'id': '1'},
            ],
            'title': 'Other',
          },
        ],
      };
      final index = OfflineIndex.fromBangumiData(data);
      for (final q in ['星の海', 'Star Sea', '星之海', '星海']) {
        expect(index.lookup(q, year: 2024).single.id, 42);
      }
      expect(index.lookup('星海', year: 2023), isEmpty);
      expect(index.lookup('Other'), isEmpty);
      expect(
        OfflineIdentity(index).resolve('星海 E02').status,
        ResolutionStatus.ambiguous,
      );
      final proven = OfflineIndex.fromBangumiData(
        data,
        verified: {42: row(1, 12, id: 42)},
      );
      expect(OfflineIdentity(proven).resolve('星海 E02').episode, 2);
      expect(() => OfflineIndex.fromBangumiData({}), throwsFormatException);
      expect(() => OfflineIndex([row(1, 12), row(1, 13)]), throwsArgumentError);
    },
  );
  test(
    'do not infer one season from a relative ordinal or conflicting labels',
    () {
      final engine = OfflineIdentity(OfflineIndex([row(1, 28), row(2, 10)]));
      for (final input in [
        'Moon E01',
        'Moon S1E1 E02',
        'Moon S2 S1',
        'Moon (2021) (2022)',
      ]) {
        expect(
          engine.resolve(input).status,
          ResolutionStatus.ambiguous,
          reason: input,
        );
      }
      expect(
        engine.resolve('Moon S2E29').status,
        ResolutionStatus.wrongEpisode,
      );
      expect(
        engine.resolve('Moon S1 第29集').status,
        ResolutionStatus.wrongEpisode,
      );
      expect(engine.resolve('Moon 第29集').absoluteEpisode, 29);
      expect(
        engine.resolve('Moon (2021) S2').status,
        ResolutionStatus.wrongSeason,
      );
    },
  );
  test('overlapping local and continuous numbering is not decisive', () {
    final engine = OfflineIdentity(OfflineIndex([row(1, 12), row(2, 24)]));
    expect(engine.resolve('Moon S2 第13集').status, ResolutionStatus.ambiguous);
    expect(engine.resolve('Moon S2E13').episode, 13);
    expect(engine.resolve('Moon S2 第25集').episode, 13);
    expect(engine.resolve('Moon 第13集').status, ResolutionStatus.ambiguous);
  });
  test('discarded release tags cannot erase explicit season evidence', () {
    final engine = OfflineIdentity(OfflineIndex([row(1, 12)]));
    for (final text in [
      'Moon [S2 1080p] E02',
      'Moon [S2E02 HEVC]',
      'Moon [第二季 CHS] [02]',
    ]) {
      expect(
        engine.resolve(text).status,
        ResolutionStatus.wrongSeason,
        reason: text,
      );
    }
  });

  test('mixed relative and continuous labels cannot rewrite E', () {
    final engine = OfflineIdentity(OfflineIndex([row(1, 28), row(2, 10)]));
    expect(engine.resolve('Moon S2EP29').status, ResolutionStatus.wrongEpisode);
    expect(engine.resolve('Moon S2EP1').absoluteEpisode, 29);
    expect(
      engine.resolve('Moon S2E29 第29集').status,
      isNot(ResolutionStatus.matched),
    );
    expect(engine.resolve('Moon S2E01').absoluteEpisode, 29);
  });
  test('raw series keys cannot join a verified series by coincidence', () {
    final index = OfflineIndex.fromBangumiData(
      {
        'items': [
          for (final id in [1, 2])
            {
              'title': 'Moon S$id',
              'sites': [
                {'site': 'bangumi', 'id': id},
              ],
            },
        ],
      },
      verified: {
        1: OfflineSubject(
          id: 1,
          series: 'bgm:2',
          title: 'Moon',
          year: 2021,
          count: 12,
        ),
      },
    );
    expect(index.lookup('Moon').map((s) => s.series).toSet(), hasLength(2));
  });
  test('only canonical positive Bangumi IDs provide proof', () {
    final data = {
      'items': [
        for (final id in [0, -1, '01', 1.5, 'x', 42])
          {
            'title': 'Moon',
            'sites': [
              {'site': 'bangumi', 'id': id},
            ],
          },
      ],
    };
    expect(OfflineIndex.fromBangumiData(data).lookup('Moon').single.id, 42);
    expect(
      () => OfflineIndex.fromBangumiData(data, verified: {42: row(1, 12)}),
      throwsArgumentError,
    );
    expect(() => row(1, 1, id: 0), throwsArgumentError);
  });
}
