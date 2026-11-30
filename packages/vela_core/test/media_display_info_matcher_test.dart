import 'dart:async';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

class _FakeBangumiClient implements BangumiSearchClient {
  _FakeBangumiClient(this._handler);

  final Future<List<BangumiSubjectCandidate>> Function(String keyword) _handler;
  final List<String> queries = <String>[];
  int maxConcurrent = 0;
  int _inFlight = 0;

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) async {
    queries.add(cleanKeyword);
    _inFlight++;
    if (_inFlight > maxConcurrent) maxConcurrent = _inFlight;
    try {
      return await _handler(cleanKeyword);
    } finally {
      _inFlight--;
    }
  }
}

void main() {
  group('MediaTitleSanitizer', () {
    test('strips drive letters, directories, release tags, and extracts claims',
        () {
      const fullPath =
          r'H:\Users\PrivateName\Anime\[ANi] 葬送的芙莉莲 - 01 [1080P][HEVC][10bit][FLAC][BDRip][HDR10].mkv';
      final claims = MediaTitleSanitizer.parseFilename(fullPath);

      expect(claims.rawFileName,
          '[ANi] 葬送的芙莉莲 - 01 [1080P][HEVC][10bit][FLAC][BDRip][HDR10].mkv');
      expect(claims.cleanSeriesTitle, '葬送的芙莉莲');
      expect(claims.cleanSeriesTitle.contains('Users'), isFalse);
      expect(claims.cleanSeriesTitle.contains(r'\'), isFalse);
      expect(claims.cleanSeriesTitle.contains(':'), isFalse);
      expect(claims.episodeNumber, 1);
      expect(claims.isSpecialOrExtra, isFalse);
      expect(claims.claimedResolution, '1080p');
      expect(claims.claimedVideoCodec, 'HEVC');
      expect(claims.claimedBitDepth, '10bit');
      expect(claims.claimedAudioCodec, 'FLAC');
      expect(claims.claimedSource, 'BDRip');
      expect(claims.claimedHdr, 'HDR10');
    });

    test('flags SP/OVA/NCOP/NCED without false-flagging Spy or Supernova', () {
      expect(
        MediaTitleSanitizer.parseFilename('[Sub] Frieren [SP01].mkv')
            .isSpecialOrExtra,
        isTrue,
      );
      expect(
        MediaTitleSanitizer.parseFilename('Gintama OVA 02.mp4').isSpecialOrExtra,
        isTrue,
      );
      expect(
        MediaTitleSanitizer.parseFilename('Bocchi [NCOP1].mkv').isSpecialOrExtra,
        isTrue,
      );
      expect(
        MediaTitleSanitizer.parseFilename('[Sub] Spy x Family - 03.mkv')
            .isSpecialOrExtra,
        isFalse,
      );
      expect(
        MediaTitleSanitizer.parseFilename('Supernova S01E01.mkv')
            .isSpecialOrExtra,
        isFalse,
      );
    });

    test('extracts bare space separated trailing episode numbers', () {
      const samples = <String, ({int episode, String title})>{
        'Nisemonogatari 02': (episode: 2, title: 'Nisemonogatari'),
        'Nisemonogatari 02 [1080p]': (episode: 2, title: 'Nisemonogatari'),
        'Frieren 01': (episode: 1, title: 'Frieren'),
        '冰之城墙 08': (episode: 8, title: '冰之城墙'),
        'Some Anime 23': (episode: 23, title: 'Some Anime'),
        'Show 07 v2': (episode: 7, title: 'Show'),
      };
      samples.forEach((stem, expected) {
        final claims = MediaTitleSanitizer.parseFilename('$stem.mkv');
        expect(claims.episodeNumber, expected.episode, reason: stem);
        expect(claims.cleanSeriesTitle, expected.title, reason: stem);
        expect(
          claims.cleanSeriesTitle.contains(RegExp(r'[0-9]')),
          isFalse,
          reason: '$stem query must not leak the episode number',
        );
      });
    });

    test('keeps ambiguous title numbers instead of reading an episode', () {
      const samples = <String, String>{
        'Steins;Gate 0': 'Steins;Gate 0',
        'Persona 5': 'Persona 5',
        'Mob Psycho 100': 'Mob Psycho 100',
        '86': '86',
        'LOST 2024': 'LOST 2024',
        'Gundam 00': 'Gundam 00',
      };
      samples.forEach((stem, expectedTitle) {
        final claims = MediaTitleSanitizer.parseFilename('$stem.mkv');
        expect(claims.episodeNumber, isNull, reason: stem);
        expect(claims.cleanSeriesTitle, expectedTitle, reason: stem);
      });
    });

    test('keeps SxxExx, [01] and "- 23" ahead of bare numbers', () {
      final sxe = MediaTitleSanitizer.parseFilename('Show 05 S01E07.mkv');
      expect(sxe.episodeNumber, 7);
      expect(sxe.cleanSeriesTitle, 'Show 05');

      final bracketed =
          MediaTitleSanitizer.parseFilename('Frieren 04 [05][1080p].mkv');
      expect(bracketed.episodeNumber, 5);
      expect(bracketed.cleanSeriesTitle, 'Frieren 04');

      final dashed = MediaTitleSanitizer.parseFilename('Show 12 - 03.mkv');
      expect(dashed.episodeNumber, 3);
      expect(dashed.cleanSeriesTitle, 'Show 12');
    });
  });

  group('BangumiTitleMatcher', () {
    test('never leaks local path and replaces only on high confidence',
        () async {
      final client = _FakeBangumiClient((keyword) async {
        expect(keyword.contains(r'\'), isFalse);
        expect(keyword.contains('/'), isFalse);
        expect(keyword.contains('SecretDir'), isFalse);
        if (keyword == 'Sousou no Frieren') {
          return const <BangumiSubjectCandidate>[
            BangumiSubjectCandidate(
              id: 400602,
              name: '葬送のフリーレン',
              nameCn: '葬送的芙莉莲',
              aliases: <String>['Sousou no Frieren'],
            ),
          ];
        }
        return const <BangumiSubjectCandidate>[
          BangumiSubjectCandidate(
            id: 999999,
            name: 'Completely Unrelated Show',
            nameCn: '完全无关的番剧',
          ),
        ];
      });

      final matcher = BangumiTitleMatcher(
        client: client,
        minRequestInterval: Duration.zero,
      );

      final matched = await matcher.resolve(
        identityKey: 'md5-ep1',
        rawPathOrFileName:
            r'D:\SecretDir\Frieren\[SubsPlease] Sousou no Frieren - 01 (1080p).mkv',
        seriesFolderKey: 'folder-frieren',
      );
      expect(matched.source, DisplayTitleSource.bangumiMatched);
      expect(matched.primaryTitle, '葬送的芙莉莲');
      expect(matched.originalFileName,
          '[SubsPlease] Sousou no Frieren - 01 (1080p).mkv');
      expect(matched.hasDistinctSubtitle, isTrue);
      expect(matched.bangumiSubjectId, 400602);
      expect(matched.identityKey, 'md5-ep1');

      final lowConf = await matcher.resolve(
        identityKey: 'md5-other',
        rawPathOrFileName: r'D:\SecretDir\RandomAnime - 01.mkv',
        seriesFolderKey: 'folder-other',
      );
      expect(lowConf.source, DisplayTitleSource.filenameFallback);
      expect(lowConf.primaryTitle, 'RandomAnime - 01.mkv');
      expect(lowConf.hasDistinctSubtitle, isFalse);
    });

    test('SP/OVA falls back to filename without calling Bangumi', () async {
      final client = _FakeBangumiClient((_) async => const []);
      final matcher = BangumiTitleMatcher(
        client: client,
        minRequestInterval: Duration.zero,
      );

      final info = await matcher.resolve(
        identityKey: 'md5-sp1',
        rawPathOrFileName: r'H:\Anime\[Sub] Frieren [OVA01].mkv',
        seriesFolderKey: 'folder-frieren',
      );
      expect(info.source, DisplayTitleSource.filenameFallback);
      expect(info.isSpecialOrExtra, isTrue);
      expect(client.queries, isEmpty);
    });

    test('same-folder episodes deduplicate to 1 lookup; mixed folder isolates',
        () async {
      final client = _FakeBangumiClient((keyword) async {
        if (keyword == 'Ave Mujica') {
          return const <BangumiSubjectCandidate>[
            BangumiSubjectCandidate(
              id: 454684,
              name: 'BanG Dream! Ave Mujica',
              nameCn: '颂乐人偶',
              aliases: <String>['Ave Mujica'],
            ),
          ];
        }
        return const <BangumiSubjectCandidate>[
          BangumiSubjectCandidate(
            id: 428735,
            name: 'BanG Dream! It\'s MyGO!!!!!',
            nameCn: '迷途之子!!!!!',
            aliases: <String>['MyGO'],
          ),
        ];
      });

      final matcher = BangumiTitleMatcher(
        client: client,
        minRequestInterval: Duration.zero,
      );

      final results = await Future.wait<MediaDisplayInfo>(<Future<MediaDisplayInfo>>[
        matcher.resolve(
          identityKey: 'ep-1',
          rawPathOrFileName: '[Sub] Ave Mujica - 01.mkv',
          seriesFolderKey: 'folder-downloads',
        ),
        matcher.resolve(
          identityKey: 'ep-2',
          rawPathOrFileName: '[Sub] Ave Mujica - 02.mkv',
          seriesFolderKey: 'folder-downloads',
        ),
        matcher.resolve(
          identityKey: 'ep-3',
          rawPathOrFileName: '[Sub] Ave Mujica - 03.mkv',
          seriesFolderKey: 'folder-downloads',
        ),
      ]);

      expect(client.queries, <String>['Ave Mujica']);
      expect(results.every((r) => r.primaryTitle == '颂乐人偶'), isTrue);

      // Different anime inside the same Downloads folder must NOT reuse Ave Mujica.
      final otherSeries = await matcher.resolve(
        identityKey: 'ep-mygo-1',
        rawPathOrFileName: '[Sub] MyGO - 01.mkv',
        seriesFolderKey: 'folder-downloads',
      );
      expect(client.queries, <String>['Ave Mujica', 'MyGO']);
      expect(otherSeries.primaryTitle, '迷途之子!!!!!');
    });

    test('enforces serial execution and deterministic rate-limit spacing',
        () async {
      var now = DateTime.utc(2026, 11, 30, 12, 0, 0);
      final slept = <Duration>[];

      final client = _FakeBangumiClient((keyword) async {
        // Simulate 100ms network round-trip in fake clock.
        now = now.add(const Duration(milliseconds: 100));
        return <BangumiSubjectCandidate>[
          BangumiSubjectCandidate(id: 1, name: keyword, nameCn: '$keyword中文'),
        ];
      });

      final matcher = BangumiTitleMatcher(
        client: client,
        minRequestInterval: const Duration(milliseconds: 650),
        clock: () => now,
        sleeper: (d) async {
          slept.add(d);
          now = now.add(d);
        },
      );

      await Future.wait(<Future<MediaDisplayInfo>>[
        matcher.resolve(identityKey: 'a', rawPathOrFileName: 'SeriesAlpha - 01.mkv'),
        matcher.resolve(identityKey: 'b', rawPathOrFileName: 'SeriesBeta - 01.mkv'),
      ]);

      expect(client.maxConcurrent, 1);
      expect(slept, <Duration>[const Duration(milliseconds: 650)]);
    });

    test('manual override beats Bangumi and SP/OVA, and clears cleanly',
        () async {
      final store = InMemoryManualTitleOverrideStore();
      final client = _FakeBangumiClient((_) async => const <BangumiSubjectCandidate>[
            BangumiSubjectCandidate(
              id: 100,
              name: 'Bocchi the Rock',
              nameCn: '孤独摇滚！',
            ),
          ]);
      final matcher = BangumiTitleMatcher(
        client: client,
        overrideStore: store,
        minRequestInterval: Duration.zero,
      );

      final autoMatched = await matcher.resolve(
        identityKey: 'md5-bocchi-1',
        rawPathOrFileName: 'Bocchi the Rock - 01.mkv',
        seriesFolderKey: 'f-bocchi',
      );
      expect(autoMatched.primaryTitle, '孤独摇滚！');

      final overridden = await matcher.setManualTitle(
        identityKey: 'md5-bocchi-1',
        rawPathOrFileName: 'Bocchi the Rock - 01.mkv',
        customTitle: '波奇酱第一话（自定）',
        seriesFolderKey: 'f-bocchi',
      );
      expect(overridden.source, DisplayTitleSource.manualOverride);
      expect(overridden.primaryTitle, '波奇酱第一话（自定）');

      // Clearing manual override falls back to cached Bangumi title.
      final cleared = await matcher.setManualTitle(
        identityKey: 'md5-bocchi-1',
        rawPathOrFileName: 'Bocchi the Rock - 01.mkv',
        customTitle: null,
        seriesFolderKey: 'f-bocchi',
      );
      expect(cleared.source, DisplayTitleSource.bangumiMatched);
      expect(cleared.primaryTitle, '孤独摇滚！');
    });

    test('penalizes season mismatch so Season 2 does not match Season 1', () {
      final score = BangumiTitleMatcher.scoreCandidate(
        cleanQuery: 'Oshi no Ko',
        querySeasonNumber: 2,
        candidate: const BangumiSubjectCandidate(
          id: 386809,
          name: '【推しの子】',
          nameCn: '我推的孩子',
          aliases: <String>['Oshi no Ko'],
        ),
      );
      expect(score, lessThan(0.78));
    });
  });
}

