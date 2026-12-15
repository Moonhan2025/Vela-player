import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

import 'm2_playback_test.dart' show episode, resolve;

LibraryEpisodeRecord local(String key, {int? season, int position = 0,
    bool done = false, String title = 'Feature', int duration = 100000}) =>
    LibraryEpisodeRecord(seriesCanonicalId: 'B', episodeKey: key, title: title,
      updatedAt: DateTime.utc(2026), seasonNumber: season, completed: done,
      lastPositionMs: position, durationMs: duration);

double score(String query, String name, {List<String> aliases = const []}) =>
    BangumiTitleMatcher.scoreCandidate(cleanQuery: query,
      candidate: BangumiSubjectCandidate(id: 93714, name: name,
        nameCn: '', aliases: aliases));

void main() {
  test('codes and packaging cannot match even exact subject aliases or folder fallbacks', () async {
    final client = _ShortCodeClient();
    final matcher = BangumiTitleMatcher(client: client, minRequestInterval: Duration.zero);
    for (final code in ['R-1', 'R1', 'R2', 'S1', 'SP', 'EX', 'BD', 'OVA', '01', 'PV',
        '1932', 'R+1', 'OVA#2', 'S01E02', 'NCOP', 'EX01', 'Season 2', '第二部分', '剧场版', '1080P', 'HEVC']) {
      await matcher.resolve(identityKey: code, rawPathOrFileName: 'Series/$code.mkv');
    }
    expect(client.requests, isEmpty);
    expect(score('R-1', 'Formspiel', aliases: ['R-1']), 0);
    expect(score('花物语', '花物语'), greaterThan(.9));
    expect(score('mono', 'mono'), greaterThan(.9));
  });

  test('direct titles outrank unrelated franchise-season aliases, never another part', () {
    expect(score('花物语', '花物语', aliases: ['某系列 第二季 +α']), greaterThan(.9));
    expect(score('Show', 'Show', aliases: ['Show Season 2']), lessThan(.78));
    expect(score('Show', 'Show 第2部分', aliases: ['Show']), lessThan(.78));
    expect(score('Show', 'Show OVA', aliases: ['Show']), lessThan(.78));
    expect(score('Show Part 2', 'Show 第2部分', aliases: ['Show Part 2']), greaterThan(.9));
  });

  test('movie and TV titles must not exchange covers via a plain alias', () {
    expect(score('Show Movie', 'Show OVA', aliases: ['Show Movie']), lessThan(.78));
    expect(score('某部作品', '某部作品 特别篇', aliases: ['某部作品']), lessThan(.78));
  });
  final parse = MediaTitleSanitizer.parseFilename;

  test('W4 R1 fractional recaps with bracketed subtitles cannot lead the card', () {
    for (final recap in ['08.5[假面的軌跡]', '17.5[假面的真實]']) {
      final claims = parse('Code Geass 反叛的魯路修 (YYDM-11FANS) -$recap.mp4');
      expect(claims.isSpecialOrExtra, isTrue);
      expect(claims.cleanSeriesTitle, 'Code Geass 反叛的魯路修');
    }
  });

  test('W4 specials alone play in catalog order and retain progress', () {
    final next = local('sp-second');
    expect(resolve([local('sp_first'), next]).episode?.episodeKey, 'sp_first');
    expect(resolve([local('sp_first', done: true), next]).episode, next);
    expect(resolve([local('sp_resume', position: 29000)]).startPositionMs, 29000);
    expect(resolve([next, episode(3)]).episode?.episodeNumber, 3);
  });

  test('available local card and distinct unnumbered keys', () {
    final titan = local('ep_924416f76f9e082d', season: 2);
    expect(resolve([titan]).episode, titan);
    expect(resolve([local('ep_a', done: true), local('ep_b')]).label, '待看下一集');
    expect(resolve([local('ep_a', position: 29000)]).label, '已看 29%');
    expect(resolve([local('ep_a', position: 1, duration: 0)]).label, '继续观看');
    expect(resolve([titan, titan]).reason, PlaybackUnavailableReason.ambiguousEpisode);
    expect(resolve([episode(1), episode(1, key: 'other')]).reason,
        PlaybackUnavailableReason.ambiguousEpisode);
    expect(resolve([local('sp_bonus'), episode(0), episode(1, key: 'sp_1')]).reason,
        PlaybackUnavailableReason.missingEpisode);
  });

  test('late starts from the library and absolute season transition', () {
    for (final n in [4, 13, 20, 25, 2, 15, 10, 9]) {
      expect(resolve([episode(n + 1), episode(n)]).episode?.episodeNumber, n);
    }
    expect(resolve([episode(24, done: true), episode(25, season: 2)]).label,
        '待看第 2 季 · 第 25 集');
    expect(resolve([episode(1, position: 29000), episode(2, season: 2)]).label,
        '第 1 季 · 第 1 集 · 29%');
    expect(resolve([episode(1, position: 29000, season: 2)]).label,
        '第 2 季 · 第 1 集 · 29%');
  });

  test('ReZERO and other discontinuities advance and complete', () {
    for (final (s, a, b) in [(4,10,19), (4,9,12), (4,11,13), (1,11,20),
        (1,60,66), (1,12,25), (2,19,21), (1,12,14), (1,1,3), (2,1,3)]) {
      final first = episode(a, season: s, done: true);
      expect(resolve([first, episode(b, season: s)]).state, SeriesPlaybackState.upNext);
      expect(resolve([first, episode(b, season: s, done: true)]).state,
          SeriesPlaybackState.completed);
    }
    expect(resolve([episode(1, done: true), episode(1, season: 3)]).label,
        '待看第 3 季 · 第 1 集');
  });

  for (final (name, title, n) in [
    ('进击的巨人第一季BD第10集', '进击的巨人', 10),
    ('进击的巨人第二季BD第12集', '进击的巨人', 12),
    ('ガンゲイル・オンライン 第01話「スクワッド・ジャム」 (DABEE342)', 'ガンゲイル・オンライン', 1),
    ('Tokyo Ghoul 12 END', 'Tokyo Ghoul', 12),
    ('Bakemonogatari 15 END', 'Bakemonogatari', 15),
    ('Fate strange Fake [11 苍白骑士]', 'Fate strange Fake', 11),
    ('命运-奇异赝品 Fate strange Fake 11 苍白骑士 简日双语内嵌', '命运-奇异赝品 Fate strange Fake', 11),
    ('(YYDM-11FANS) Show JPSC JPTC CHS CHT BIG5 GB FLACx2 v2 (LoliHouse)', 'Show', null),
    ('spice and wolf LWC 3D8EBFEC', 'spice and wolf LWC', null),
    ('Show (DABEE342)', 'Show', null),
    ('Show REMUX BluRay Blu-Ray BDRip WEB-DL WEBRip HDTV H265 H.265 H264 H.264 '
        'x265 x264 HEVC AVC Atmos DoVi Dolby Vision TrueHD DTS-HD DDP FLAC AAC MA10p 10bit', 'Show', null),
  ]) {
    test('clean $name', () {
      final c = parse('$name.mkv');
      expect((c.cleanSeriesTitle, c.episodeNumber, c.isSpecialOrExtra), (title, n, false));
    });
  }

  for (final token in ['08.5', '17.5', '第05.5話「ルフラン」 (E0348348)', 'Recap',
      'EX01', 'EX99', 'NCOP', 'NCED', 'Tokuten', 'Menu', 'PV', 'CM']) {
    test('feature $token', () {
      final name = 'Overlord - $token.mkv';
      expect(EpisodeFeatureFilter.isNonMainFeature(name), isTrue);
      expect(parse(name).cleanSeriesTitle, 'Overlord');
      expect(parse(name).isSpecialOrExtra, isTrue);
    });
  }

  for (final suffix in ['√A', 'Root A', 'Re', ':re', 'S2', 'Season 3', 'IV', 'Ⅱ',
      '剧场版', '劇場版', 'Movie', 'Gekijouban', 'OVA', 'OAD', 'SP', 'Part 2', 'Cour 2']) {
    test('version $suffix cannot match TV in either direction', () {
      expect(score('Tokyo Ghoul $suffix', '東京喰種', aliases: ['Tokyo Ghoul']), lessThan(.65));
      expect(score('Tokyo Ghoul', 'Tokyo Ghoul $suffix'), lessThan(.65));
    });
  }

  test('524707, 515759 and short partial title collisions', () {
    for (final title in ['Tsukimonogatari', 'Kabukimonogatari', 'Otorimonogatari',
        'Koimonogatari', 'Nekomonogatari (Shiro)', 'Onimonogatari', 'Hanamonogatari']) {
      expect(score(title, 'Watashi ga Koibito ni Nareru Wake Nai jan, Muri Muri'), lessThan(.78));
    }
    expect(score('Ore dake Level Up na Ken Season 2', '葬送的芙莉莲 第二季'), lessThan(.78));
    expect(score('KonoSuba Movie', 'KonoSuba'), lessThan(.65));
    expect(score('Fate', 'FateX'), lessThan(.78));
  });

  test('bracket-only subtitles and fractional extras keep the release title', () {
    expect(parse('[Group][Fate][11 苍白骑士][3D8EBFEC]').cleanSeriesTitle, 'Fate');
    expect(parse('[Group][Fate][08.5][1080p]').cleanSeriesTitle, 'Fate');
    expect(parse('Show [08.5]').cleanSeriesTitle, 'Show');
  });

  test('episode subtitle heuristics preserve numeric titles and season markers', () {
    expect(parse('Mob Psycho 100 灵能百分百').episodeNumber, isNull);
    expect(parse('Show Season 02 第二季').episodeNumber, isNull);
    expect(parse('Show 12 END [1080p]').episodeNumber, 12);
    expect(parse('Show [12 END]').episodeNumber, 12);
  });

  test('versions disambiguate aliases, common prefixes and matching seasons', () {
    expect(score('Tokyo Ghoul √A', 'Tokyo Ghoul Root A'), greaterThanOrEqualTo(.78));
    expect(score('Tokyo Ghoul √A', 'Tokyo Ghoul Re'), lessThan(.65));
    expect(score('Tokyo Ghoul S2', 'Tokyo Ghoul S9'), lessThan(.65));
    expect(score('Tokyo Ghoul II', 'Tokyo Ghoul Ⅱ'), greaterThanOrEqualTo(.78));
    expect(score('Tokyo Ghoul', 'Tokyo Ghoul A'), lessThan(.78));
    expect(score('Tokyo Ghoul', 'Tokyo Ghoul:re', aliases: ['Tokyo Ghoul']), lessThan(.65));
    expect(
      BangumiTitleMatcher.scoreCandidate(
        cleanQuery: 'ReZERO Starting Life in Another World',
        querySeasonNumber: 4,
        candidate: const BangumiSubjectCandidate(
          id: 547888,
          name: 'Re:ゼロから始める異世界生活 4th season 喪失編',
          nameCn: 'Re：从零开始的异世界生活 第四季 丧失篇',
          aliases: ['Re:ZERO -Starting Life in Another World- Season 4'],
        ),
      ),
      greaterThanOrEqualTo(.78),
    );
    expect(score('Tokyo Ghoul OAD', 'Tokyo Ghoul OVA'), lessThan(.65));
    expect(score('Tokyo Ghoul Part 2', 'Tokyo Ghoul Cour 1'), lessThan(.65));
  });

  test('sampled Titan seasons and Fate subtitles collapse to their own titles', () {
    for (final (season, seasonText) in [(1, '一'), (2, '二'), (3, '三')]) {
      for (var n = 1; n <= 17; n++) {
        final c = parse('进击的巨人第$seasonText季BD第$n集');
        expect((c.cleanSeriesTitle, c.seasonNumber, c.episodeNumber),
            ('进击的巨人', season, n));
      }
    }
    for (final (n, subtitle) in [(11, '苍白骑士'), (12, '逃避的尽头'), (13, '梦幻成现实')]) {
      final c = parse('命运-奇异赝品 Fate strange Fake $n $subtitle 简日双语内嵌');
      expect((c.cleanSeriesTitle, c.episodeNumber), ('命运-奇异赝品 Fate strange Fake', n));
    }
  });

  test('Overlord movie extras and release metadata stay out of group titles', () {
    const title = 'Gekijouban Overlord Sei Oukoku Hen';
    for (var n = 1; n <= 99; n++) {
      final c = parse('$title - EX${n.toString().padLeft(2, '0')}');
      expect((c.cleanSeriesTitle, c.isSpecialOrExtra, c.isMovieHint), (title, true, true));
    }
    for (final hash in ['3D8EBFEC', 'BE41B2AD', '2E812C02', '25E9AA0A',
        '883CE2D4', '66FB663E', '7502D816', 'E80C0362']) {
      expect(parse('spice and wolf LWC $hash').cleanSeriesTitle, 'spice and wolf LWC');
    }
    expect(parse('Hibi wa Sugiredo Meshi Umashi JPSC v2').cleanSeriesTitle,
        'Hibi wa Sugiredo Meshi Umashi');
    expect(parse('Panty & Stocking with Garterbelt (Tokuten)').cleanSeriesTitle,
        'Panty & Stocking with Garterbelt');
  });

  test('remote special cannot become the first unnumbered feature', () {
    final rows = [local('sp-bonus'), local('movie-film')];
    expect(resolve(rows).episode?.episodeKey, 'movie-film');
    expect(SeriesPlaybackActionResolver.inferIsMovie(episodes: rows), isTrue);
  });

  test('relative season with missing opening episodes reports the local range', () {
    final next = resolve([episode(24, done: true), episode(3, season: 2)]);
    expect((next.skippedGapCount, next.skippedGapFromEpisode, next.skippedGapToEpisode),
        (2, 1, 2));
  });

  test('numeric-only titles do not collapse and explicit Roman seasons match', () {
    final key = MediaTitleSanitizer.normalizeSeriesGroupKey;
    expect(key('1984'), isNotEmpty);
    expect(key('1984'), isNot(key('2012')));
    expect(BangumiTitleMatcher.scoreCandidate(cleanQuery: 'Overlord', querySeasonNumber: 4,
      candidate: const BangumiSubjectCandidate(id: 112146, name: 'OVERLORD Ⅳ', nameCn: '')),
      greaterThanOrEqualTo(.78));
  });

  test('exclusive feature inference ignores bonus rows', () {
    final infer = SeriesPlaybackActionResolver.inferIsMovie;
    expect(infer(episodes: [local('movie-id', season: 1)]), isTrue);
    expect(infer(episodes: [local('ep_a'), local('sp_b')]), isTrue);
    expect(infer(episodes: [local('ep_a', season: 2)]), isFalse);
    expect(infer(episodes: [local('ep_a', season: 1, title: 'Gekijouban Overlord')]), isTrue);
    expect(infer(episodes: [local('ep_a', season: 1)], seriesTitle: 'Chainsaw Man MOVIE'), isTrue);
    expect(infer(episodes: [local('ep_a'), local('ep_b')]), isFalse);
    expect(infer(episodes: [episode(1)]), isFalse);
  });

  test('gap range is inclusive and absent on continuous transitions', () {
    final gap = resolve([episode(10, season: 4, done: true), episode(19, season: 4)]);
    expect((gap.skippedGapCount, gap.skippedGapFromEpisode, gap.skippedGapToEpisode),
        (8, 11, 18));
    for (final n in [1, 25]) {
      expect(resolve([episode(24, done: true), episode(n, season: 2)]).hasUnwatchedGap, isFalse);
    }
  });

  test('season, year, special and movie claims survive cleanup', () {
    final c = parse('Grand Blue (2025) S02E01 [3D8EBFEC].mkv');
    expect((c.claimedYear, c.seasonNumber, c.episodeNumber), (2025, 2, 1));
    expect(parse('进击的巨人第三季BD第17集').seasonNumber, 3);
    expect(parse('Show 第05.5話').fractionalEpisodeNumber, 5.5);
    expect(parse('Show 08.5').fractionalEpisodeNumber, 8.5);
    expect(parse('劇場版 Show').isMovieHint, isTrue);
    final key = MediaTitleSanitizer.normalizeSeriesGroupKey;
    for (final suffix in ['S01', 'Season 1', '第一季', 'IV', 'Ⅳ', '(2024)', '2024 S02']) {
      expect(key('ＯＶＥＲＬＯＲＤ $suffix'), key('Overlord'));
    }
    expect(key('進擊的巨人'), key('进击的巨人'));
    expect(score('Overlord Ⅳ', 'Overlord IV'), greaterThanOrEqualTo(.78));
  });

  test('logical queue identity and optional repository extensions are exported', () {
    final key = LogicalEpisodeKey('B', 's02e25');
    final entry = PlaybackQueueEntry(
      item: MediaItem(id: '25', providerId: 'local', kind: MediaSourceKind.localFile,
        displayTitle: '25', locator: '25.mkv'),
      logicalEpisodeKey: key, seasonNumber: 2, episodeNumber: 25,
      seriesDisplayTitle: 'Kusuriya', episodeDisplayTitle: 'Episode 25',
    );
    expect(PlaybackQueue(entries: [entry], currentIndex: 0).current?.logicalEpisodeKey, key);
    expect(PlaybackQueueEntry(item: entry.item).logicalEpisodeKey, isNull);
    expect(<Type>{LibraryM4Snapshot, LibraryM4Transaction, LibraryM4Repository}, hasLength(3));
  });

  test('Hero rejects Grand Blue warning pattern, near black and flat colors', () {
    FrameQualityAssessment assess(List<int> Function(int) rgb) =>
        evaluateHeroFrameRgba([for (var i = 0; i < 100; i++) ...[...rgb(i), 255]],
          width: 10, height: 10, sampleStep: 1)!;
    final warning = assess((i) => i < 10 ? [255,255,255] : [0,0,0]);
    expect(warning.isLikelyTextWarning, isTrue);
    expect(warning.isSuitableForHero, isFalse);
    expect(assess((_) => [5,5,5]).isSuitableForHero, isFalse);
    expect(assess((_) => [220,80,30]).isSuitableForHero, isFalse);
    expect(assess((i) => [i * 2, i, 180]).isSuitableForHero, isTrue);
    expect(evaluateHeroFrameRgba([], width: 1, height: 1), isNull);
  });
}

class _ShortCodeClient implements BangumiSearchClient {
  final requests = <String>[];

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) async {
    requests.add(cleanKeyword);
    return [BangumiSubjectCandidate(id: 42, name: cleanKeyword, nameCn: '')];
  }
}
