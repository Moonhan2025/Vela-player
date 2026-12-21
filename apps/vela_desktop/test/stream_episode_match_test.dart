import 'package:flutter_test/flutter_test.dart';

import 'package:vela_desktop/src/media/stream_episode_match.dart';

StreamEpisodeQuery _work({
  List<String> aliases = const <String>['群星物语', 'Star Story'],
  int? season,
  StreamEpisodeKind kind = StreamEpisodeKind.episode,
  int? episode,
  int? seasonEpisode,
  String? episodeTitle,
  List<String> episodeTitleAliases = const <String>[],
  StreamSegmentPart segmentPart = StreamSegmentPart.none,
  int? segmentNumber,
  int? year,
}) => StreamEpisodeQuery(
  aliases: aliases,
  seasonNumber: season,
  kind: kind,
  episodeNumber: episode,
  seasonEpisodeNumber: seasonEpisode,
  episodeTitle: episodeTitle,
  episodeTitleAliases: episodeTitleAliases,
  segmentPart: segmentPart,
  segmentNumber: segmentNumber,
  year: year,
);

StreamSearchMatchResult _search(
  StreamEpisodeQuery work,
  List<StreamSearchCandidate> candidates,
) => matchStreamSearchResults(work: work, candidates: candidates);

StreamSearchMatch _oneSearch(
  StreamEpisodeQuery work,
  StreamSearchCandidate candidate,
) => _search(work, <StreamSearchCandidate>[candidate]).matches.single;

StreamRoadMatchResult _oneRoad(StreamEpisodeQuery work, String rawName) =>
    matchStreamChapterRoads(
      work: work,
      roads: <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路 A',
          chapterNames: <String>[rawName],
        ),
      ],
    ).single;

StreamChapterMatch _oneChapter(StreamEpisodeQuery work, String rawName) =>
    _oneRoad(work, rawName).matches.single;

void main() {
  test('unique exact search match is allowed with original index and alias', () {
    final result = _search(_work(), const <StreamSearchCandidate>[
      StreamSearchCandidate(title: 'Other Show'),
      StreamSearchCandidate(title: 'Star Story'),
      StreamSearchCandidate(title: 'Different Show'),
    ]);
    expect(result.tier, StreamMatchTier.exactAllowed);
    expect(result.uniqueAllowedIndex, 1);
    expect(result.matches, hasLength(3));
    expect(result.matches[0].index, 0);
    expect(result.matches[0].tier, StreamMatchTier.rejected);
    expect(result.matches[0].reason, StreamMatchReason.titleMismatch);
    expect(result.matches[1].index, 1);
    expect(result.matches[1].tier, StreamMatchTier.exactAllowed);
    expect(result.matches[1].reason, StreamMatchReason.exactMatch);
    expect(result.matches[1].matchedAlias, 'Star Story');
    expect(result.matches[1].matchedTitleIndex, 0);
    expect(result.matches[2].tier, StreamMatchTier.rejected);
  });

  test('multiple exact matches and duplicates prefer the first exact result', () {
    final result = _search(_work(), const <StreamSearchCandidate>[
      StreamSearchCandidate(title: 'Other Show'),
      StreamSearchCandidate(title: 'Star Story'),
      StreamSearchCandidate(title: 'Star Story'),
    ]);
    expect(result.tier, StreamMatchTier.exactAllowed);
    expect(result.uniqueAllowedIndex, 1);
    expect(result.allowedIndexes, <int>[1, 2]);
    expect(result.matches.map((match) => match.index), <int>[0, 1, 2]);
    expect(result.matches[1].tier, StreamMatchTier.exactAllowed);
    expect(result.matches[2].tier, StreamMatchTier.exactAllowed);
  });

  test('search allows full work base containment and rejects reverse containment', () {
    final extended = _oneSearch(
      _work(aliases: const <String>['Star Story']),
      const StreamSearchCandidate(title: 'Star Story Extended'),
    );
    expect(extended.tier, StreamMatchTier.exactAllowed);
    expect(extended.matchedAlias, 'Star Story');

    final shortened = _oneSearch(
      _work(aliases: const <String>['Star Story Extended']),
      const StreamSearchCandidate(title: 'Star Story'),
    );
    expect(shortened.tier, StreamMatchTier.rejected);
    expect(shortened.reason, StreamMatchReason.titleContainsOnly);

    final result = _search(
      _work(aliases: const <String>['Star Story']),
      const <StreamSearchCandidate>[
        StreamSearchCandidate(title: 'Star Story Extended'),
        StreamSearchCandidate(title: 'Star Story'),
      ],
    );
    expect(result.tier, StreamMatchTier.exactAllowed);
    expect(result.uniqueAllowedIndex, 1);
  });

  test('search strips status words and keeps bracketed titles', () {
    final work = _work(aliases: const <String>['群星物语']);
    for (final title in <String>[
      '群星物语 更新至第12集 中字',
      '群星物语 全24话 简中',
      '群星物语 连载中 日语中字',
      '群星物语 抢先版 先导',
    ]) {
      final match = _oneSearch(work, StreamSearchCandidate(title: title));
      expect(match.tier, StreamMatchTier.exactAllowed, reason: title);
    }
    final bracketed = _oneSearch(
      _work(aliases: const <String>['【我推的孩子】']),
      const StreamSearchCandidate(title: '《【我推的孩子】》'),
    );
    expect(bracketed.tier, StreamMatchTier.exactAllowed);
  });

  test('search accepts slash or bar separated dual titles and checks season', () {
    final work = _work(aliases: const <String>['群星物语', 'Star Story']);
    for (final title in <String>[
      '群星物语/Star Story',
      'Star Story｜群星物语',
    ]) {
      final match = _oneSearch(work, StreamSearchCandidate(title: title));
      expect(match.tier, StreamMatchTier.exactAllowed, reason: title);
    }
    final sequel = _oneSearch(
      _work(
        aliases: const <String>['群星物语', 'Star Story'],
        season: 2,
      ),
      const StreamSearchCandidate(title: '群星物语/Star Story 第二季'),
    );
    expect(sequel.tier, StreamMatchTier.exactAllowed);
    expect(sequel.parsedSeasonNumber, 2);
    final wrongSeason = _oneSearch(
      _work(
        aliases: const <String>['群星物语', 'Star Story'],
        season: 2,
      ),
      const StreamSearchCandidate(title: '群星物语/Star Story 第一季'),
    );
    expect(wrongSeason.tier, StreamMatchTier.rejected);
    expect(wrongSeason.reason, StreamMatchReason.seasonMismatch);
  });

  test('search enforces season and rejects sequel fallback', () {
    final sequel = _work(season: 2);
    final missingSeason = _oneSearch(
      sequel,
      const StreamSearchCandidate(title: 'Star Story'),
    );
    expect(missingSeason.tier, StreamMatchTier.ambiguousConfirm);
    expect(missingSeason.reason, StreamMatchReason.seasonUnconfirmed);

    final wrongSeason = _oneSearch(
      sequel,
      const StreamSearchCandidate(title: 'Star Story Season 1'),
    );
    expect(wrongSeason.tier, StreamMatchTier.rejected);
    expect(wrongSeason.reason, StreamMatchReason.seasonMismatch);

    final exactSeason = _oneSearch(
      sequel,
      const StreamSearchCandidate(title: '群星物语 第二季'),
    );
    expect(exactSeason.tier, StreamMatchTier.exactAllowed);
    expect(exactSeason.parsedSeasonNumber, 2);

    final wrongOnFirst = _oneSearch(
      _work(),
      const StreamSearchCandidate(title: 'Star Story 第2季'),
    );
    expect(wrongOnFirst.tier, StreamMatchTier.rejected);
    expect(wrongOnFirst.reason, StreamMatchReason.seasonMismatch);
  });

  test('search parses arabic and chinese season forms', () {
    final work = _work(season: 12);
    for (final title in <String>[
      '群星物语 第十二季',
      '群星物语 第12季',
      '群星物语 S12',
      '群星物语 Season 12',
      '群星物语 12th Season',
    ]) {
      final match = _oneSearch(work, StreamSearchCandidate(title: title));
      expect(match.tier, StreamMatchTier.exactAllowed, reason: title);
      expect(match.parsedSeasonNumber, 12, reason: title);
    }
  });

  test('search kinds distinguish movie special ova recap and reject mismatch', () {
    final movieWork = _work(
      aliases: const <String>['星海剧场版', 'Star Ocean'],
      kind: StreamEpisodeKind.movie,
    );
    expect(
      _oneSearch(movieWork, const StreamSearchCandidate(title: '星海剧场版')).tier,
      StreamMatchTier.exactAllowed,
    );
    final movieParsed = _oneSearch(
      movieWork,
      const StreamSearchCandidate(title: 'Star Ocean Movie'),
    );
    expect(movieParsed.tier, StreamMatchTier.exactAllowed);
    expect(movieParsed.parsedKind, StreamEpisodeKind.movie);

    final unconfirmedMovie = _oneSearch(
      movieWork,
      const StreamSearchCandidate(title: 'Star Ocean'),
    );
    expect(unconfirmedMovie.tier, StreamMatchTier.ambiguousConfirm);
    expect(unconfirmedMovie.reason, StreamMatchReason.kindUnconfirmed);

    final tvAgainstMovie = _oneSearch(
      _work(),
      const StreamSearchCandidate(title: 'Star Story 剧场版'),
    );
    expect(tvAgainstMovie.tier, StreamMatchTier.rejected);
    expect(tvAgainstMovie.reason, StreamMatchReason.kindMismatch);

    final ova = _oneSearch(
      _work(
        aliases: const <String>['Star Ocean OVA', 'Star Ocean'],
        kind: StreamEpisodeKind.ova,
      ),
      const StreamSearchCandidate(title: 'Star Ocean OVA'),
    );
    expect(ova.tier, StreamMatchTier.exactAllowed);
    expect(ova.parsedKind, StreamEpisodeKind.ova);

    final special = _oneSearch(
      _work(
        aliases: const <String>['Star Ocean SP', 'Star Ocean'],
        kind: StreamEpisodeKind.special,
      ),
      const StreamSearchCandidate(title: 'Star Ocean SP'),
    );
    expect(special.tier, StreamMatchTier.exactAllowed);
    expect(special.parsedKind, StreamEpisodeKind.special);

    final recap = _oneSearch(
      _work(
        aliases: const <String>['Star Ocean 总集篇', 'Star Ocean'],
        kind: StreamEpisodeKind.recap,
      ),
      const StreamSearchCandidate(title: 'Star Ocean 总集篇'),
    );
    expect(recap.tier, StreamMatchTier.exactAllowed);
    expect(recap.parsedKind, StreamEpisodeKind.recap);
  });

  test('search ignores self-reported fingerprint and supports alternate title', () {
    final fingerprintOnly = _oneSearch(
      _work(aliases: const <String>['Star Story', 'star-story-fp']),
      const StreamSearchCandidate(
        title: 'Other Show',
        selfReportedFingerprint: 'star-story-fp',
      ),
    );
    expect(fingerprintOnly.tier, StreamMatchTier.rejected);
    expect(fingerprintOnly.reason, StreamMatchReason.titleMismatch);

    final alternate = _oneSearch(
      _work(),
      const StreamSearchCandidate(
        title: '错误标题',
        alternateTitles: <String>['Star Story'],
      ),
    );
    expect(alternate.tier, StreamMatchTier.exactAllowed);
    expect(alternate.matchedTitleIndex, 1);
    expect(alternate.matchedAlias, 'Star Story');
  });

  test('search rejects year mismatch and allows unknown candidate year', () {
    final work = _work(year: 2024);
    final mismatch = _oneSearch(
      work,
      const StreamSearchCandidate(title: 'Star Story', year: 2022),
    );
    expect(mismatch.tier, StreamMatchTier.rejected);
    expect(mismatch.reason, StreamMatchReason.yearMismatch);

    expect(
      _oneSearch(
        work,
        const StreamSearchCandidate(title: 'Star Story', year: 2024),
      ).tier,
      StreamMatchTier.exactAllowed,
    );
    expect(
      _oneSearch(work, const StreamSearchCandidate(title: 'Star Story')).tier,
      StreamMatchTier.exactAllowed,
    );
  });

  test('chapter parses arabic and chinese episode forms', () {
    final work = _work(episode: 12);
    for (final raw in <String>['第12话', '第十二集', 'EP12', '12', '第012話']) {
      final match = _oneChapter(work, raw);
      expect(match.tier, StreamMatchTier.exactAllowed, reason: raw);
      expect(match.parsedEpisodeNumber, 12, reason: raw);
      expect(match.roadIndex, 0);
      expect(match.chapterIndex, 0);
      expect(match.rawName, raw);
    }
    expect(_oneChapter(_work(episode: 1), '第一话').tier, StreamMatchTier.exactAllowed);
    expect(
      _oneChapter(_work(episode: 23), '第二十三话').parsedEpisodeNumber,
      23,
    );
    expect(_oneChapter(_work(episode: 10), '第十话').tier, StreamMatchTier.exactAllowed);
  });

  test('chapter never uses bare index and rejects wrong episode', () {
    final road = matchStreamChapterRoads(
      work: _work(episode: 1),
      roads: <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路 A',
          chapterNames: const <String>['第2话', '第1话'],
        ),
      ],
    ).single;
    expect(road.matches, hasLength(2));
    expect(road.matches[0].chapterIndex, 0);
    expect(road.matches[0].tier, StreamMatchTier.rejected);
    expect(road.matches[0].reason, StreamMatchReason.episodeNumberMismatch);
    expect(road.matches[1].chapterIndex, 1);
    expect(road.matches[1].tier, StreamMatchTier.exactAllowed);
    expect(road.tier, StreamMatchTier.exactAllowed);
    expect(road.uniqueAllowedChapterIndex, 1);

    final indexZero = _oneChapter(_work(episode: 2), '第1话');
    expect(indexZero.tier, StreamMatchTier.rejected);
    expect(indexZero.reason, StreamMatchReason.episodeNumberMismatch);
  });

  test('chapter season mismatch and sequel missing season are layered', () {
    final sequel = _work(season: 2, episode: 1);
    final missing = _oneChapter(sequel, '第1话');
    expect(missing.tier, StreamMatchTier.ambiguousConfirm);
    expect(missing.reason, StreamMatchReason.seasonUnconfirmed);

    final wrong = _oneChapter(sequel, 'S1 第1话');
    expect(wrong.tier, StreamMatchTier.rejected);
    expect(wrong.reason, StreamMatchReason.seasonMismatch);

    final exact = _oneChapter(sequel, '第二季 第1话');
    expect(exact.tier, StreamMatchTier.exactAllowed);
    expect(exact.parsedSeasonNumber, 2);

    final firstSeason = _oneChapter(_work(season: 1, episode: 1), '第二季 第1话');
    expect(firstSeason.tier, StreamMatchTier.rejected);
    expect(firstSeason.reason, StreamMatchReason.seasonMismatch);
  });

  test('chapter movie special ova recap kinds are strict', () {
    final movie = _work(
      aliases: const <String>['星海剧场版', 'Star Ocean'],
      kind: StreamEpisodeKind.movie,
    );
    expect(_oneChapter(movie, '星海剧场版').tier, StreamMatchTier.exactAllowed);
    expect(_oneChapter(movie, '星海剧场版').parsedKind, StreamEpisodeKind.movie);
    expect(_oneChapter(movie, '正片').tier, StreamMatchTier.exactAllowed);
    final wrongMovie = _oneChapter(movie, 'Other Movie');
    expect(wrongMovie.tier, StreamMatchTier.rejected);
    expect(wrongMovie.reason, StreamMatchReason.titleMismatch);

    final special = _oneChapter(
      _work(kind: StreamEpisodeKind.special, episode: 1),
      'SP01',
    );
    expect(special.tier, StreamMatchTier.exactAllowed);
    expect(special.parsedKind, StreamEpisodeKind.special);
    expect(special.parsedEpisodeNumber, 1);
    final specialAsNormal = _oneChapter(_work(episode: 1), 'SP01');
    expect(specialAsNormal.tier, StreamMatchTier.rejected);
    expect(specialAsNormal.reason, StreamMatchReason.kindMismatch);

    final ova = _oneChapter(
      _work(kind: StreamEpisodeKind.ova, episode: 2),
      'OVA 02',
    );
    expect(ova.tier, StreamMatchTier.exactAllowed);
    expect(ova.parsedKind, StreamEpisodeKind.ova);
    expect(ova.parsedEpisodeNumber, 2);

    final recap = _oneChapter(
      _work(
        kind: StreamEpisodeKind.recap,
        segmentPart: StreamSegmentPart.first,
      ),
      '总集篇 上',
    );
    expect(recap.tier, StreamMatchTier.exactAllowed);
    expect(recap.parsedKind, StreamEpisodeKind.recap);
    expect(recap.parsedSegmentPart, StreamSegmentPart.first);

    final recapAmbiguous = _oneChapter(
      _work(kind: StreamEpisodeKind.recap),
      '总集篇 下',
    );
    expect(recapAmbiguous.tier, StreamMatchTier.ambiguousConfirm);
    expect(recapAmbiguous.reason, StreamMatchReason.segmentUnconfirmed);
  });

  test('chapter segment markers require exact part and forbid implicit first', () {
    final first = _work(
      episode: 5,
      kind: StreamEpisodeKind.segment,
      segmentPart: StreamSegmentPart.first,
    );
    final exact = _oneChapter(first, '第5话 前篇');
    expect(exact.tier, StreamMatchTier.exactAllowed);
    expect(exact.parsedSegmentPart, StreamSegmentPart.first);

    final wrongPart = _oneChapter(first, '第5话 后篇');
    expect(wrongPart.tier, StreamMatchTier.rejected);
    expect(wrongPart.reason, StreamMatchReason.segmentMismatch);

    final last = _oneChapter(
      _work(
        episode: 5,
        kind: StreamEpisodeKind.segment,
        segmentPart: StreamSegmentPart.last,
      ),
      '第5话 下',
    );
    expect(last.tier, StreamMatchTier.exactAllowed);
    expect(last.parsedSegmentPart, StreamSegmentPart.last);

    final numeric = _oneChapter(
      _work(
        episode: 5,
        kind: StreamEpisodeKind.segment,
        segmentNumber: 2,
      ),
      '第5话 第2段',
    );
    expect(numeric.tier, StreamMatchTier.exactAllowed);
    expect(numeric.parsedSegmentNumber, 2);

    final implicit = _oneChapter(_work(episode: 5), '第5话 前篇');
    expect(implicit.tier, StreamMatchTier.ambiguousConfirm);
    expect(implicit.reason, StreamMatchReason.segmentUnconfirmed);

    final invalid = _oneChapter(
      _work(episode: 5, kind: StreamEpisodeKind.segment),
      '第5话 前篇',
    );
    expect(invalid.tier, StreamMatchTier.rejected);
    expect(invalid.reason, StreamMatchReason.queryInvalid);
  });

  test('chapter episode title is checked only when episode number is not exact', () {
    final work = _work(
      episode: 1,
      episodeTitle: '启程',
      episodeTitleAliases: const <String>['Departure'],
    );
    final exact = _oneChapter(work, '第1话 启程');
    expect(exact.tier, StreamMatchTier.exactAllowed);
    expect(_oneChapter(work, '第1话 Departure').tier, StreamMatchTier.exactAllowed);

    final differentSubtitle = _oneChapter(work, '第1话 回声');
    expect(differentSubtitle.tier, StreamMatchTier.exactAllowed);
    expect(_oneChapter(work, '第1话 启程篇').tier, StreamMatchTier.exactAllowed);
    expect(_oneChapter(work, '第1话').tier, StreamMatchTier.exactAllowed);

    final noNumberWithTitle = _oneChapter(work, '启程');
    expect(noNumberWithTitle.tier, StreamMatchTier.ambiguousConfirm);
    expect(noNumberWithTitle.reason, StreamMatchReason.episodeNumberMissing);

    final noNumberWrongTitle = _oneChapter(work, '回声');
    expect(noNumberWrongTitle.tier, StreamMatchTier.rejected);
    expect(noNumberWrongTitle.reason, StreamMatchReason.episodeTitleMismatch);

    final otherWork = _oneChapter(
      _work(aliases: const <String>['Other Show'], episode: 1),
      'Star Story 第1话',
    );
    expect(otherWork.tier, StreamMatchTier.rejected);
    expect(otherWork.reason, StreamMatchReason.titleMismatch);
  });

  test('bare numeric chapter names match by episode number without title mismatch', () {
    final work = _work(
      episode: 1,
      episodeTitle: '启程',
      episodeTitleAliases: const <String>['Departure'],
    );
    for (final raw in <String>['1', '01', '001']) {
      final match = _oneChapter(work, raw);
      expect(match.tier, StreamMatchTier.exactAllowed, reason: raw);
      expect(match.reason, StreamMatchReason.exactMatch, reason: raw);
      expect(match.parsedEpisodeNumber, 1, reason: raw);
    }
    final wrong = _oneChapter(_work(episode: 2, episodeTitle: '回声'), '01');
    expect(wrong.tier, StreamMatchTier.rejected);
    expect(wrong.reason, StreamMatchReason.episodeNumberMismatch);
    final titledMismatch = _oneChapter(work, '01 回声');
    expect(titledMismatch.tier, StreamMatchTier.exactAllowed);
    expect(titledMismatch.parsedEpisodeNumber, 1);
    final nonEpisodeKind = _oneChapter(
      _work(kind: StreamEpisodeKind.special, episode: 1),
      '01',
    );
    expect(nonEpisodeKind.tier, StreamMatchTier.rejected);
    expect(nonEpisodeKind.reason, StreamMatchReason.kindMismatch);
    final road = matchStreamChapterRoads(
      work: work,
      roads: const <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路 A',
          chapterNames: <String>['1', '2', '3'],
        ),
      ],
    ).single;
    expect(road.tier, StreamMatchTier.exactAllowed);
    expect(road.uniqueAllowedChapterIndex, 0);
    expect(road.matches[1].reason, StreamMatchReason.episodeNumberMismatch);
  });

  test('chapter range and conflicting episode numbers are ambiguous', () {
    final range = _oneChapter(_work(episode: 1), '第1-2话');
    expect(range.tier, StreamMatchTier.ambiguousConfirm);
    expect(range.reason, StreamMatchReason.episodeRange);

    final bareRange = _oneChapter(_work(episode: 1), '01-02');
    expect(bareRange.tier, StreamMatchTier.ambiguousConfirm);
    expect(bareRange.reason, StreamMatchReason.episodeRange);

    final conflict = _oneChapter(_work(episode: 1), '第1话 第2话');
    expect(conflict.tier, StreamMatchTier.ambiguousConfirm);
    expect(conflict.reason, StreamMatchReason.episodeNumberConflict);
  });

  test('roads preserve original order duplicates and indices', () {
    final roads = matchStreamChapterRoads(
      work: _work(episode: 1),
      roads: <StreamChapterRoad>[
        const StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路 A',
          chapterNames: <String>['第1话', '第1话', '第2话'],
          selfReportedFingerprint: '群星物语',
        ),
        const StreamChapterRoad(
          roadIndex: 1,
          roadNumber: 2,
          roadName: '线路 B',
          chapterNames: <String>['SP01', 'Star Story 第1话'],
        ),
      ],
    );
    expect(roads, hasLength(2));
    expect(roads[0].roadIndex, 0);
    expect(roads[0].roadNumber, 1);
    expect(roads[0].roadName, '线路 A');
    expect(roads[0].matches, hasLength(3));
    expect(
      roads[0].matches.map((match) => match.chapterIndex),
      <int>[0, 1, 2],
    );
    expect(roads[0].matches[0].tier, StreamMatchTier.exactAllowed);
    expect(roads[0].matches[1].tier, StreamMatchTier.exactAllowed);
    expect(roads[0].matches[2].tier, StreamMatchTier.rejected);
    expect(roads[0].tier, StreamMatchTier.exactAllowed);
    expect(roads[0].uniqueAllowedChapterIndex, 0);

    expect(roads[1].roadIndex, 1);
    expect(roads[1].roadNumber, 2);
    expect(roads[1].roadName, '线路 B');
    expect(roads[1].matches, hasLength(2));
    expect(roads[1].matches[0].tier, StreamMatchTier.rejected);
    expect(roads[1].matches[0].reason, StreamMatchReason.kindMismatch);
    expect(roads[1].matches[1].chapterIndex, 1);
    expect(roads[1].matches[1].tier, StreamMatchTier.exactAllowed);
    expect(roads[1].tier, StreamMatchTier.exactAllowed);
    expect(roads[1].uniqueAllowedChapterIndex, 1);
  });

  test('invalid query and empty names are rejected', () {
    final invalidWork = _oneSearch(
      _work(aliases: const <String>[]),
      const StreamSearchCandidate(title: 'Star Story'),
    );
    expect(invalidWork.tier, StreamMatchTier.rejected);
    expect(invalidWork.reason, StreamMatchReason.queryInvalid);

    final invalidChapter = _oneChapter(
      _work(aliases: const <String>['   '], episode: 1),
      '第1话',
    );
    expect(invalidChapter.tier, StreamMatchTier.rejected);
    expect(invalidChapter.reason, StreamMatchReason.queryInvalid);

    final emptyTitle = _oneSearch(
      _work(),
      const StreamSearchCandidate(title: '   '),
    );
    expect(emptyTitle.tier, StreamMatchTier.rejected);
    expect(emptyTitle.reason, StreamMatchReason.titleMismatch);

    final emptyChapter = _oneChapter(_work(episode: 1), '   ');
    expect(emptyChapter.tier, StreamMatchTier.rejected);
    expect(emptyChapter.reason, StreamMatchReason.titleMismatch);
  });

  test('chapter ignores self-reported fingerprint', () {
    final road = matchStreamChapterRoads(
      work: _work(episode: 1),
      roads: const <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路 A',
          chapterNames: <String>['第2话'],
          selfReportedFingerprint: '群星物语',
        ),
      ],
    ).single;
    expect(road.tier, StreamMatchTier.rejected);
    expect(road.matches.single.reason, StreamMatchReason.episodeNumberMismatch);
  });

  test('complex chinese season and episode numerals match', () {
    final match = _oneChapter(
      _work(aliases: const <String>['群星物语'], season: 12, episode: 23),
      '第十二季 第二十三话',
    );
    expect(match.tier, StreamMatchTier.exactAllowed);
    expect(match.parsedSeasonNumber, 12);
    expect(match.parsedEpisodeNumber, 23);

    final second = _oneChapter(
      _work(aliases: const <String>['群星物语'], season: 2, episode: 10),
      '第二季 第十话',
    );
    expect(second.tier, StreamMatchTier.exactAllowed);
    expect(second.parsedSeasonNumber, 2);
    expect(second.parsedEpisodeNumber, 10);
  });

  test('confirmed season binds plain chapters without loosening bare numbers', () {
    final work = _work(season: 2, episode: 2);
    const roads = <StreamChapterRoad>[
      StreamChapterRoad(
        roadIndex: 0,
        roadNumber: 1,
        roadName: '线路一',
        chapterNames: <String>['第1集', '第2集', '第3集'],
      ),
    ];

    final unbound = matchStreamChapterRoads(work: work, roads: roads).single;
    expect(unbound.tier, StreamMatchTier.ambiguousConfirm);
    expect(unbound.uniqueAllowedChapterIndex, isNull);
    expect(unbound.matches[1].tier, StreamMatchTier.ambiguousConfirm);
    expect(unbound.matches[1].reason, StreamMatchReason.seasonUnconfirmed);

    final wrongBound = matchStreamChapterRoads(
      work: work,
      roads: roads,
      confirmedSeasonNumber: 1,
    ).single;
    expect(wrongBound.tier, StreamMatchTier.ambiguousConfirm);
    expect(wrongBound.uniqueAllowedChapterIndex, isNull);

    final bound = matchStreamChapterRoads(
      work: work,
      roads: roads,
      confirmedSeasonNumber: 2,
    ).single;
    expect(bound.tier, StreamMatchTier.exactAllowed);
    expect(bound.uniqueAllowedChapterIndex, 1);
    expect(bound.matches[1].tier, StreamMatchTier.exactAllowed);
    expect(bound.matches[1].parsedSeasonNumber, 2);
    expect(bound.matches[1].parsedEpisodeNumber, 2);
  });

  test('bound season still rejects other mixed and cross-work chapters', () {
    final work = _work(
      aliases: const <String>['Star Story'],
      season: 2,
      episode: 2,
    );
    StreamRoadMatchResult roadOf(String rawName) => matchStreamChapterRoads(
      work: work,
      roads: <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路一',
          chapterNames: <String>[rawName],
        ),
      ],
      confirmedSeasonNumber: 2,
    ).single;

    final explicitOther = roadOf('S1 第2集');
    expect(explicitOther.tier, StreamMatchTier.rejected);
    expect(explicitOther.matches.single.reason, StreamMatchReason.seasonMismatch);

    final mixedMarker = roadOf('S1 S2 第2集');
    expect(mixedMarker.tier, StreamMatchTier.ambiguousConfirm);
    expect(mixedMarker.matches.single.reason, StreamMatchReason.seasonConflict);

    final crossWork = roadOf('Other Show 第2集');
    expect(crossWork.tier, StreamMatchTier.rejected);
    expect(crossWork.matches.single.reason, StreamMatchReason.titleMismatch);

    final crossWorkExplicit = roadOf('Other Show S2 第2集');
    expect(crossWorkExplicit.tier, StreamMatchTier.rejected);
    expect(crossWorkExplicit.matches.single.reason,
        StreamMatchReason.titleMismatch);

    final aliasedWork = roadOf('Star Story 第2集');
    expect(aliasedWork.tier, StreamMatchTier.exactAllowed);
    expect(aliasedWork.uniqueAllowedChapterIndex, 0);

    final mixedRoads = matchStreamChapterRoads(
      work: work,
      roads: const <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路一',
          chapterNames: <String>['S1 第2集', '第2集'],
        ),
        StreamChapterRoad(
          roadIndex: 1,
          roadNumber: 2,
          roadName: '线路二',
          chapterNames: <String>['S1 第2集', 'S2 第2集'],
        ),
      ],
      confirmedSeasonNumber: 2,
    );
    expect(mixedRoads[0].tier, StreamMatchTier.ambiguousConfirm);
    expect(mixedRoads[0].uniqueAllowedChapterIndex, isNull);
    expect(mixedRoads[0].matches[0].reason, StreamMatchReason.seasonMismatch);
    expect(mixedRoads[0].matches[1].reason, StreamMatchReason.seasonConflict);
    expect(mixedRoads[1].tier, StreamMatchTier.ambiguousConfirm);
    expect(mixedRoads[1].uniqueAllowedChapterIndex, isNull);
    expect(mixedRoads[1].matches[0].reason, StreamMatchReason.seasonMismatch);
    expect(mixedRoads[1].matches[1].reason, StreamMatchReason.seasonConflict);
  });

  test('search allows unique confirmed sequel despite unseasoned original candidate', () {
    final work = _work(
      aliases: const <String>['群星物语', '群星物语 第二季'],
      season: 2,
      episode: 1,
    );
    final result = _search(work, const <StreamSearchCandidate>[
      StreamSearchCandidate(title: '群星物语'),
      StreamSearchCandidate(title: '群星物语 第二季'),
    ]);
    expect(result.tier, StreamMatchTier.exactAllowed);
    expect(result.uniqueAllowedIndex, 1);
    expect(result.matches[0].tier, StreamMatchTier.ambiguousConfirm);
    expect(result.matches[0].reason, StreamMatchReason.seasonUnconfirmed);
    expect(result.matches[1].parsedSeasonNumber, 2);
  });

  test('road allows unique exact episode when non-target PV or collection is ambiguous', () {
    final work = _work(episode: 1);
    final road = matchStreamChapterRoads(
      work: work,
      roads: const <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路一',
          chapterNames: <String>['第1集', 'PV', '预告', '第1-12集'],
        ),
      ],
    ).single;
    expect(road.tier, StreamMatchTier.exactAllowed);
    expect(road.uniqueAllowedChapterIndex, 0);
    expect(road.matches[1].reason, StreamMatchReason.episodeNumberMissing);
    expect(road.matches[2].reason, StreamMatchReason.episodeNumberMissing);
    expect(road.matches[3].reason, StreamMatchReason.episodeRange);

    final conflict = matchStreamChapterRoads(
      work: work,
      roads: const <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路一',
          chapterNames: <String>['第1集', '第1话 第2话'],
        ),
      ],
    ).single;
    expect(conflict.tier, StreamMatchTier.ambiguousConfirm);
    expect(conflict.uniqueAllowedChapterIndex, isNull);
  });

  test('search strips harmless release markers and parses alternate season forms', () {
    final work = _work(
      aliases: const <String>['群星物语', '群星物语 第二季'],
      season: 2,
      episode: 1,
    );
    for (final raw in <String>[
      '群星物语 2期 无修版 国语 2026',
      '群星物语 第二季 无修 未删减 粤语 日配 中配 完结 TV版 2025',
      '群星物语 II',
      '群星物语Ⅱ',
      '群星物语 Part 2',
    ]) {
      final match = _oneSearch(work, StreamSearchCandidate(title: raw));
      expect(match.tier, StreamMatchTier.exactAllowed, reason: raw);
      expect(match.parsedSeasonNumber, 2, reason: raw);
    }
  });

  test('exact episode number is not vetoed by subtitle or release suffix', () {
    final work = _work(
      aliases: const <String>['群星物语'],
      season: 1,
      episode: 1,
      episodeTitle: '启程',
      episodeTitleAliases: const <String>['Departure'],
    );
    for (final raw in <String>[
      '第1话 回声',
      '第1话 启程篇',
      '第1话 另一个译名 无修版 国语',
      '群星物语 第1话 副标题 2026 无修版',
    ]) {
      final match = _oneChapter(work, raw);
      expect(match.tier, StreamMatchTier.exactAllowed, reason: raw);
      expect(match.parsedEpisodeNumber, 1, reason: raw);
    }
  });

  test('frieren season two search and chapters match absolute and relative numbers', () {
    final work = _work(
      aliases: const <String>['葬送的芙莉莲', '葬送的芙莉莲 第二季'],
      season: 2,
      episode: 29,
      seasonEpisode: 1,
    );
    final search = _oneSearch(
      work,
      const StreamSearchCandidate(title: '葬送的芙莉莲第二季'),
    );
    expect(search.tier, StreamMatchTier.exactAllowed);
    expect(search.parsedSeasonNumber, 2);

    for (final raw in <String>[
      '第01集',
      '第1集',
      '1',
      '01',
      '第29集',
      '29',
      '葬送的芙莉莲 第01集',
      '葬送的芙莉莲第二季 第01集',
      '葬送的芙莉莲 第二季 第01集',
      '葬送的芙莉莲 第29集',
      '葬送的芙莉莲第二季 第29集',
    ]) {
      final road = matchStreamChapterRoads(
        work: work,
        roads: <StreamChapterRoad>[
          StreamChapterRoad(
            roadIndex: 0,
            roadNumber: 1,
            roadName: '线路一',
            chapterNames: <String>[raw],
          ),
        ],
        confirmedSeasonNumber: 2,
      ).single;
      expect(road.tier, StreamMatchTier.exactAllowed, reason: raw);
      expect(road.uniqueAllowedChapterIndex, 0, reason: raw);
    }

    final relativeRoad = matchStreamChapterRoads(
      work: work,
      roads: const <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路一',
          chapterNames: <String>['第01集', '第02集', '第03集'],
        ),
      ],
      confirmedSeasonNumber: 2,
    ).single;
    expect(relativeRoad.tier, StreamMatchTier.exactAllowed);
    expect(relativeRoad.uniqueAllowedChapterIndex, 0);

    final absoluteRoad = matchStreamChapterRoads(
      work: work,
      roads: const <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路一',
          chapterNames: <String>['第29集', '第30集', '第31集'],
        ),
      ],
      confirmedSeasonNumber: 2,
    ).single;
    expect(absoluteRoad.tier, StreamMatchTier.exactAllowed);
    expect(absoluteRoad.uniqueAllowedChapterIndex, 0);

    final secondEpisode = _work(
      aliases: const <String>['葬送的芙莉莲', '葬送的芙莉莲 第二季'],
      season: 2,
      episode: 30,
      seasonEpisode: 2,
    );
    for (final raw in <String>[
      '第02集',
      '2',
      '第30集',
      '30',
      '葬送的芙莉莲第二季 第02集',
    ]) {
      final road = matchStreamChapterRoads(
        work: secondEpisode,
        roads: <StreamChapterRoad>[
          StreamChapterRoad(
            roadIndex: 0,
            roadNumber: 1,
            roadName: '线路一',
            chapterNames: <String>[raw],
          ),
        ],
        confirmedSeasonNumber: 2,
      ).single;
      expect(road.tier, StreamMatchTier.exactAllowed, reason: raw);
      expect(road.uniqueAllowedChapterIndex, 0, reason: raw);
    }
  });

  test('season-relative episode number matches confirmed sequel plain chapters', () {
    final work = _work(season: 2, episode: 29, seasonEpisode: 1);
    const road = StreamChapterRoad(
      roadIndex: 0,
      roadNumber: 1,
      roadName: '线路一',
      chapterNames: <String>['1', '2', '10'],
    );
    final bound = matchStreamChapterRoads(
      work: work,
      roads: const <StreamChapterRoad>[road],
      confirmedSeasonNumber: 2,
    ).single;
    expect(bound.tier, StreamMatchTier.exactAllowed);
    expect(bound.uniqueAllowedChapterIndex, 0);
    expect(bound.matches[0].parsedEpisodeNumber, 1);
    expect(bound.matches[1].reason, StreamMatchReason.episodeNumberMismatch);

    final unbound = matchStreamChapterRoads(
      work: work,
      roads: const <StreamChapterRoad>[road],
    ).single;
    expect(unbound.tier, StreamMatchTier.ambiguousConfirm);
    expect(unbound.matches[0].reason, StreamMatchReason.seasonUnconfirmed);

    final absolute = matchStreamChapterRoads(
      work: work,
      roads: const <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路一',
          chapterNames: <String>['第29集', '第30集'],
        ),
      ],
      confirmedSeasonNumber: 2,
    ).single;
    expect(absolute.tier, StreamMatchTier.exactAllowed);
    expect(absolute.uniqueAllowedChapterIndex, 0);

    final both = matchStreamChapterRoads(
      work: work,
      roads: const <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路一',
          chapterNames: <String>['第1集', '第29集'],
        ),
      ],
      confirmedSeasonNumber: 2,
    ).single;
    expect(both.tier, StreamMatchTier.ambiguousConfirm);
    expect(both.uniqueAllowedChapterIndex, isNull);
    expect(both.matches[0].parsedEpisodeNumber, 1);
    expect(both.matches[1].parsedEpisodeNumber, 29);
  });

  test('season episode ordinals sort main episodes and ignore non-episodes', () {
    final ordinals = buildSeasonEpisodeOrdinals(<({
      String key,
      int? episodeNumber,
      StreamEpisodeKind kind,
    })>[
      (key: 'b', episodeNumber: 30, kind: StreamEpisodeKind.episode),
      (key: 'special', episodeNumber: 1, kind: StreamEpisodeKind.special),
      (key: 'a', episodeNumber: 29, kind: StreamEpisodeKind.episode),
      (key: 'missing', episodeNumber: null, kind: StreamEpisodeKind.episode),
      (key: 'c', episodeNumber: 31, kind: StreamEpisodeKind.episode),
    ]);
    expect(ordinals, <String, int>{'a': 1, 'b': 2, 'c': 3});
  });

  test('movie and ova accept single-feature chapter labels while keeping ova vs movie and tv strict', () {
    const labels = <String>[
      'HD',
      'BD',
      '正片',
      '全集',
      '1080P',
      'BD1080P',
      '超清',
      '蓝光',
    ];
    for (final label in labels) {
      final movieWithEp = matchStreamChapterRoads(
        work: const StreamEpisodeQuery(
          aliases: <String>['剧场版测试'],
          kind: StreamEpisodeKind.movie,
          episodeNumber: 1,
        ),
        roads: <StreamChapterRoad>[
          StreamChapterRoad(
            roadIndex: 0,
            roadNumber: 1,
            roadName: '线路1',
            chapterNames: <String>[label],
          ),
        ],
      ).single;
      expect(
        movieWithEp.tier,
        StreamMatchTier.exactAllowed,
        reason: 'movie ep=1 should accept $label',
      );
      expect(movieWithEp.uniqueAllowedChapterIndex, 0);

      final movieNullEp = matchStreamChapterRoads(
        work: const StreamEpisodeQuery(
          aliases: <String>['剧场版测试'],
          kind: StreamEpisodeKind.movie,
        ),
        roads: <StreamChapterRoad>[
          StreamChapterRoad(
            roadIndex: 0,
            roadNumber: 1,
            roadName: '线路1',
            chapterNames: <String>[label],
          ),
        ],
      ).single;
      expect(
        movieNullEp.tier,
        StreamMatchTier.exactAllowed,
        reason: 'movie ep=null should accept $label',
      );

      final ovaMatch = matchStreamChapterRoads(
        work: const StreamEpisodeQuery(
          aliases: <String>['OVA测试'],
          kind: StreamEpisodeKind.ova,
          episodeNumber: 1,
        ),
        roads: <StreamChapterRoad>[
          StreamChapterRoad(
            roadIndex: 0,
            roadNumber: 1,
            roadName: '线路1',
            chapterNames: <String>[label],
          ),
        ],
      ).single;
      expect(
        ovaMatch.tier,
        StreamMatchTier.exactAllowed,
        reason: 'ova ep=1 should accept $label',
      );
    }

    final ovaRejectsMovie = matchStreamChapterRoads(
      work: const StreamEpisodeQuery(
        aliases: <String>['OVA测试'],
        kind: StreamEpisodeKind.ova,
        episodeNumber: 1,
      ),
      roads: const <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路1',
          chapterNames: <String>['剧场版'],
        ),
      ],
    ).single;
    expect(ovaRejectsMovie.tier, StreamMatchTier.rejected);

    final tvRejectsFeatureLabels = matchStreamChapterRoads(
      work: const StreamEpisodeQuery(
        aliases: <String>['番剧测试'],
        kind: StreamEpisodeKind.episode,
        episodeNumber: 1,
      ),
      roads: const <StreamChapterRoad>[
        StreamChapterRoad(
          roadIndex: 0,
          roadNumber: 1,
          roadName: '线路1',
          chapterNames: <String>['HD', '正片', '全集', '1080P'],
        ),
      ],
    ).single;
    expect(tvRejectsFeatureLabels.tier, isNot(StreamMatchTier.exactAllowed));
    expect(tvRejectsFeatureLabels.uniqueAllowedChapterIndex, isNull);
    expect(tvRejectsFeatureLabels.matches[0].tier, StreamMatchTier.ambiguousConfirm);
    expect(
      tvRejectsFeatureLabels.matches[0].reason,
      StreamMatchReason.episodeNumberMissing,
    );
    expect(tvRejectsFeatureLabels.matches[1].tier, StreamMatchTier.rejected);
    expect(
      tvRejectsFeatureLabels.matches[1].reason,
      StreamMatchReason.kindMismatch,
    );
  });

  test('extractExplicitStreamSeasonNumbers parses Arabic and Chinese season markers', () {
    expect(extractExplicitStreamSeasonNumbers('葬送的芙莉莲 第二季'), <int>{2});
    expect(extractExplicitStreamSeasonNumbers('Frieren S2'), <int>{2});
    expect(extractExplicitStreamSeasonNumbers('Frieren Season 3'), <int>{3});
    expect(extractExplicitStreamSeasonNumbers('Frieren 第1季'), <int>{1});
    expect(extractExplicitStreamSeasonNumbers('葬送的芙莉莲'), isEmpty);
  });
}
