import 'dart:async';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

class _FakeBangumiClient implements BangumiSearchClient {
  _FakeBangumiClient(this._handler);

  final Future<List<BangumiSubjectCandidate>> Function(String keyword) _handler;
  final List<String> queries = <String>[];

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) async {
    queries.add(cleanKeyword);
    return _handler(cleanKeyword);
  }
}

void main() {
  group('MediaTitleSanitizer release/version tag filtering', () {
    test('strips bracketed and parenthesized month & version tags', () {
      const cases = <String, ({String title, int episode})>{
        '【7月】NUKITASHI住在拔作岛上的我该如何是好？ 03【青蓝岛 ver.】.mp4': (
          title: 'NUKITASHI住在拔作岛上的我该如何是好？',
          episode: 3,
        ),
        '[SubGroup][7月][NUKITASHI住在拔作岛上的我该如何是好？][03][AT-X ver.].mkv': (
          title: 'NUKITASHI住在拔作岛上的我该如何是好？',
          episode: 3,
        ),
        '【2025年7月】【NUKITASHI住在拔作岛上的我该如何是好？】【03】【无修版】.mp4': (
          title: 'NUKITASHI住在拔作岛上的我该如何是好？',
          episode: 3,
        ),
        '[7月新番][MyGO!!!!!迷途之子][03][BD ver.].mkv': (
          title: 'MyGO!!!!!迷途之子',
          episode: 3,
        ),
        '（10月）Frieren葬送的芙莉莲（完整版） - 03 (TV ver.).mkv': (
          title: 'Frieren葬送的芙莉莲',
          episode: 3,
        ),
        '(2025年7月) NUKITASHI住在拔作岛上的我该如何是好？ (未删减版) - 03.mkv': (
          title: 'NUKITASHI住在拔作岛上的我该如何是好？',
          episode: 3,
        ),
        '[Sub][Title][03][無修版].mkv': (
          title: 'Title',
          episode: 3,
        ),
      };

      for (final entry in cases.entries) {
        final claims = MediaTitleSanitizer.parseFilename(entry.key);
        expect(claims.cleanSeriesTitle, entry.value.title, reason: entry.key);
        expect(claims.episodeNumber, entry.value.episode, reason: entry.key);
      }
    });

    test('protects normal titles containing Chinese month or numeric words', () {
      const protected = <String, String>{
        '[Sub][四月是你的谎言][01].mkv': '四月是你的谎言',
        '[Sub][七月与安生][01].mkv': '七月与安生',
        '[Sub][五等分的新娘][01].mkv': '五等分的新娘',
        '[Sub] Overlord - 01.mkv': 'Overlord',
      };
      for (final entry in protected.entries) {
        final claims = MediaTitleSanitizer.parseFilename(entry.key);
        expect(claims.cleanSeriesTitle, entry.value, reason: entry.key);
        expect(claims.episodeNumber, 1, reason: entry.key);
      }
    });
  });

  group('MediaTitleSanitizer.splitMixedScriptTitle & buildSearchCandidates', () {
    test('splits mixed Latin+CJK titles at script boundaries', () {
      final nukitashi = MediaTitleSanitizer.splitMixedScriptTitle(
        'NUKITASHI住在拔作岛上的我该如何是好？',
      );
      expect(nukitashi, isNotNull);
      expect(nukitashi!.cjkSegment, '住在拔作岛上的我该如何是好');
      expect(nukitashi.latinSegment, 'NUKITASHI');
      expect(nukitashi.spacedFullTitle, 'NUKITASHI 住在拔作岛上的我该如何是好');

      final mygo = MediaTitleSanitizer.splitMixedScriptTitle(
        'MyGO!!!!!迷途之子',
      );
      expect(mygo, isNotNull);
      expect(mygo!.cjkSegment, '迷途之子');
      expect(mygo.latinSegment, 'MyGO');
      expect(mygo.spacedFullTitle, 'MyGO!!!!! 迷途之子');

      final frieren = MediaTitleSanitizer.splitMixedScriptTitle(
        'Frieren葬送的芙莉莲',
      );
      expect(frieren, isNotNull);
      expect(frieren!.cjkSegment, '葬送的芙莉莲');
      expect(frieren.latinSegment, 'Frieren');
      expect(frieren.spacedFullTitle, 'Frieren 葬送的芙莉莲');
    });

    test('does not split single-script, short-ASCII, numeric, or season-only tails', () {
      const nonMixed = <String>[
        '葬送的芙莉莲',
        "Frieren Beyond Journey's End",
        'Re:从零开始的异世界生活',
        '86-不存在的战区-',
        'C3魔方少女',
        '葬送的芙莉莲 Season 2',
        '欢迎来到实力至上主义的教室 2nd Season',
        '葬送的芙莉莲 Season II',
      ];
      for (final title in nonMixed) {
        expect(
          MediaTitleSanitizer.splitMixedScriptTitle(title),
          isNull,
          reason: 'Expected null for $title',
        );
      }
    });

    test('buildSearchCandidates orders mixed-script candidates, deduplicates, and sanitizes', () {
      expect(
        MediaTitleSanitizer.buildSearchCandidates(
          'NUKITASHI住在拔作岛上的我该如何是好？',
        ),
        const <String>[
          '住在拔作岛上的我该如何是好',
          'NUKITASHI 住在拔作岛上的我该如何是好',
          'NUKITASHI',
          'NUKITASHI住在拔作岛上的我该如何是好？',
        ],
      );

      expect(
        MediaTitleSanitizer.buildSearchCandidates('MyGO!!!!!迷途之子'),
        const <String>[
          '迷途之子',
          'MyGO!!!!! 迷途之子',
          'MyGO',
          'MyGO!!!!!迷途之子',
        ],
      );

      expect(
        MediaTitleSanitizer.buildSearchCandidates(
          'Frieren葬送的芙莉莲',
          maxCandidates: 2,
        ),
        const <String>[
          '葬送的芙莉莲',
          'Frieren 葬送的芙莉莲',
        ],
      );

      expect(
        MediaTitleSanitizer.buildSearchCandidates('孤独摇滚！'),
        const <String>['孤独摇滚！', '孤独摇滚'],
      );
      expect(
        MediaTitleSanitizer.buildSearchCandidates("BanG Dream! It's MyGO!"),
        const <String>["BanG Dream! It's MyGO!"],
      );

      final fromRawPath = MediaTitleSanitizer.buildSearchCandidates(
        r'D:\SecretFolder\【7月】NUKITASHI住在拔作岛上的我该如何是好？ 03【青蓝岛 ver.】.mp4',
      );
      expect(fromRawPath.first, '住在拔作岛上的我该如何是好');
      for (final candidate in fromRawPath) {
        expect(candidate, isNot(contains('SecretFolder')));
        expect(candidate, isNot(contains(r'\')));
        expect(candidate, isNot(contains('D:')));
      }
    });
  });

  group('BangumiTitleMatcher mixed-script scoring & lookup', () {
    test('scores mixed-script NUKITASHI query against Chinese Bangumi subject >= 0.90', () {
      final score = BangumiTitleMatcher.scoreCandidate(
        cleanQuery: 'NUKITASHI住在拔作岛上的我该如何是好？',
        candidate: const BangumiSubjectCandidate(
          id: 478123,
          name: 'ぬきたし THE ANIMATION',
          nameCn: '住在拔作岛上的我该如何是好',
        ),
      );
      expect(score, greaterThanOrEqualTo(0.90));
    });

    test('preserves season conflict penalty and short 3-char Latin anti-false-match', () {
      final seasonMismatch = BangumiTitleMatcher.scoreCandidate(
        cleanQuery: 'NUKITASHI住在拔作岛上的我该如何是好？ Season 2',
        candidate: const BangumiSubjectCandidate(
          id: 478123,
          name: 'ぬきたし THE ANIMATION',
          nameCn: '住在拔作岛上的我该如何是好',
        ),
      );
      expect(
        seasonMismatch,
        lessThan(BangumiTitleMatcher.defaultConfidenceThreshold),
      );

      final shortLatinFalse = BangumiTitleMatcher.scoreCandidate(
        cleanQuery: 'EVA新世纪福音战士',
        candidate: const BangumiSubjectCandidate(
          id: 999,
          name: 'Eval Chronicles',
          nameCn: '完全不同的标题',
        ),
      );
      expect(
        shortLatinFalse,
        lessThan(BangumiTitleMatcher.defaultConfidenceThreshold),
      );

      final shortLatinExact = BangumiTitleMatcher.scoreCandidate(
        cleanQuery: 'EVA新世纪福音战士',
        candidate: const BangumiSubjectCandidate(
          id: 265,
          name: 'EVA',
          nameCn: '新世纪福音战士',
        ),
      );
      expect(shortLatinExact, greaterThanOrEqualTo(0.90));
    });

    test('short-circuits on first confident candidate hit and bounds total queries <= 4', () async {
      final hitClient = _FakeBangumiClient((keyword) async {
        if (keyword == '住在拔作岛上的我该如何是好') {
          return const <BangumiSubjectCandidate>[
            BangumiSubjectCandidate(
              id: 478123,
              name: 'ぬきたし THE ANIMATION',
              nameCn: '住在拔作岛上的我该如何是好',
            ),
          ];
        }
        return const <BangumiSubjectCandidate>[];
      });
      final hitMatcher = BangumiTitleMatcher(
        client: hitClient,
        minRequestInterval: Duration.zero,
      );
      final hitInfo = await hitMatcher.resolve(
        identityKey: 'ep-3',
        rawPathOrFileName:
            '【7月】NUKITASHI住在拔作岛上的我该如何是好？ 03【青蓝岛 ver.】.mp4',
      );
      expect(hitInfo.source, DisplayTitleSource.bangumiMatched);
      expect(hitInfo.primaryTitle, '住在拔作岛上的我该如何是好');
      expect(hitInfo.episodeNumber, 3);
      expect(hitClient.queries, const <String>['住在拔作岛上的我该如何是好']);

      final missClient = _FakeBangumiClient((_) async => const []);
      final missMatcher = BangumiTitleMatcher(
        client: missClient,
        minRequestInterval: Duration.zero,
      );
      await missMatcher.resolve(
        identityKey: 'miss-1',
        rawPathOrFileName:
            r'D:\Anime\CustomFolder\NUKITASHI住在拔作岛上的我该如何是好？ - 03.mkv',
      );
      expect(missClient.queries.length, lessThanOrEqualTo(4));
      expect(missClient.queries.first, '住在拔作岛上的我该如何是好');
    });
  });

  group('DanmakuMatchScorer mixed-script & queryAliases', () {
    test('queryAliases round-trips cleanly and remains backward-compatible', () {
      const input = DanmakuMatchScoreInput(
        queryTitle: 'NUKITASHI住在拔作岛上的我该如何是好？',
        candidateTitle: 'ぬきたし THE ANIMATION',
        queryAliases: <String>['住在拔作岛上的我该如何是好', 'ぬきたし'],
        queryEpisode: 3,
        candidateEpisode: 3,
      );
      final restored = DanmakuMatchScoreInput.fromJson(input.toJson());
      expect(restored.queryAliases, input.queryAliases);

      final legacy = DanmakuMatchScoreInput.fromJson(<String, Object?>{
        'queryTitle': 'Frieren',
        'candidateTitle': 'Frieren',
      });
      expect(legacy.queryAliases, isEmpty);
      expect(legacy.toJson().containsKey('queryAliases'), isFalse);

      final copied = legacy.copyWith(queryAliases: <String>['葬送的芙莉莲']);
      expect(copied.queryAliases, const <String>['葬送的芙莉莲']);
    });

    test('matches mixed-script titles via segments or queryAliases while enforcing conflict caps', () {
      final segmentMatch = DanmakuMatchScorer.score(
        const DanmakuMatchScoreInput(
          queryTitle: 'NUKITASHI住在拔作岛上的我该如何是好？',
          candidateTitle: '住在拔作岛上的我该如何是好',
          queryEpisode: 3,
          candidateEpisode: 3,
          mediaDurationMs: 1440000,
          candidateDurationMs: 1440000,
        ),
      );
      expect(segmentMatch.titleScore, 1.0);
      expect(segmentMatch.isHighConfidence, isTrue);

      final aliasMatch = DanmakuMatchScorer.score(
        const DanmakuMatchScoreInput(
          queryTitle: 'NUKITASHI住在拔作岛上的我该如何是好？',
          candidateTitle: 'ぬきたし THE ANIMATION',
          queryAliases: <String>['ぬきたし THE ANIMATION'],
          queryEpisode: 3,
          candidateEpisode: 3,
          mediaDurationMs: 1440000,
          candidateDurationMs: 1440000,
        ),
      );
      expect(aliasMatch.titleScore, 1.0);
      expect(aliasMatch.isHighConfidence, isTrue);

      // Short Latin segment (< 4) must not false-match non-exact title.
      final shortLatinGuard = DanmakuMatchScorer.score(
        const DanmakuMatchScoreInput(
          queryTitle: 'EVA新世纪福音战士',
          candidateTitle: 'Evan',
          queryEpisode: 1,
          candidateEpisode: 1,
        ),
      );
      expect(shortLatinGuard.titleScore, lessThanOrEqualTo(0.45));
      expect(shortLatinGuard.isHighConfidence, isFalse);

      // Season & episode conflicts remain strictly capped <= 0.69.
      final seasonConflict = DanmakuMatchScorer.score(
        const DanmakuMatchScoreInput(
          queryTitle: 'Frieren葬送的芙莉莲 Season 2',
          candidateTitle: '葬送的芙莉莲 第三季',
          queryAliases: <String>['葬送的芙莉莲'],
          queryEpisode: 3,
          candidateEpisode: 3,
          hasHashMatch: true,
        ),
      );
      expect(seasonConflict.totalScore, lessThanOrEqualTo(0.69));
      expect(seasonConflict.isHighConfidence, isFalse);
      expect(seasonConflict.explanation, contains('season=conflict'));

      final episodeConflict = DanmakuMatchScorer.score(
        const DanmakuMatchScoreInput(
          queryTitle: 'MyGO!!!!!迷途之子',
          candidateTitle: '迷途之子',
          queryEpisode: 3,
          candidateEpisode: 4,
          hasHashMatch: true,
        ),
      );
      expect(episodeConflict.totalScore, lessThanOrEqualTo(0.69));
      expect(episodeConflict.isHighConfidence, isFalse);
      expect(episodeConflict.explanation, contains('episode=conflict'));
    });
  });

  group('Real Bangumi subject 477825 compound & traditional aliases (B2)', () {
    test('matches live subject 477825 with 、-joined aliases and Traditional Chinese', () async {
      const subject477825 = BangumiSubjectCandidate(
        id: 477825,
        name: 'ぬきたし THE ANIMATION',
        nameCn: '拔作岛',
        aliases: <String>[
          'NUKITASHI 住在拔作島上的我該如何是好？、NUKITASHI 住在拔作岛上的我该如何是好？',
          'Nukitashi THE ANIMATION',
        ],
        coverUrl: 'https://lain.bgm.tv/r/400/pic/cover/l/ee/a3/477825_5H55M.jpg',
      );
      final score = BangumiTitleMatcher.scoreCandidate(
        cleanQuery: 'NUKITASHI住在拔作岛上的我该如何是好？',
        candidate: subject477825,
      );
      expect(score, greaterThanOrEqualTo(0.95));

      final traditionalOnly = BangumiTitleMatcher.scoreCandidate(
        cleanQuery: 'NUKITASHI住在拔作岛上的我该如何是好？',
        candidate: const BangumiSubjectCandidate(
          id: 477825,
          name: 'ぬきたし THE ANIMATION',
          nameCn: '拔作岛',
          aliases: <String>['NUKITASHI 住在拔作島上的我該如何是好？'],
        ),
      );
      expect(
        traditionalOnly,
        greaterThanOrEqualTo(BangumiTitleMatcher.defaultConfidenceThreshold),
      );

      final shortTraditionalOnly = BangumiTitleMatcher.scoreCandidate(
        cleanQuery: '进击的巨人',
        candidate: const BangumiSubjectCandidate(
          id: 55770,
          name: '進撃の巨人',
          nameCn: '進擊的巨人',
        ),
      );
      expect(shortTraditionalOnly, greaterThanOrEqualTo(0.95));

      final client = _FakeBangumiClient((keyword) async {
        if (keyword == '住在拔作岛上的我该如何是好') {
          return const <BangumiSubjectCandidate>[subject477825];
        }
        return const <BangumiSubjectCandidate>[];
      });
      final matcher = BangumiTitleMatcher(
        client: client,
        minRequestInterval: Duration.zero,
      );
      final info = await matcher.resolve(
        identityKey: 'ep:nukitashi:477825',
        rawPathOrFileName: '【7月】NUKITASHI住在拔作岛上的我该如何是好？ 03【青蓝岛 ver.】.mp4',
      );
      expect(info.source, DisplayTitleSource.bangumiMatched);
      expect(info.bangumiSubjectId, 477825);
      expect(info.primaryTitle, '拔作岛');
      expect(info.coverUrl, subject477825.coverUrl);
      expect(client.queries, const <String>['住在拔作岛上的我该如何是好']);
    });
  });
}
