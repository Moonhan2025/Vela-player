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
  test('cover aliases preserve season, fractions and distinct subtitles', () {
    for (final (query, season, title, alias) in [
      ('Owarimonogatari S2', 2, '终物语（下）', 'Owarimonogatari Second Season'),
      ('Ranma ½', 2, '乱马1/2 第二季', 'Ranma 1/2 (2024) 2nd Season'),
      ('向山进发 Next Summit', 4, '向山进发 Next Summit', 'Yama no Susume: Next Summit'),
    ]) {
      expect(BangumiTitleMatcher.scoreCandidate(cleanQuery: query,
        querySeasonNumber: season, candidate: BangumiSubjectCandidate(
          id: 10, name: title, nameCn: title, aliases: [alias])),
        greaterThanOrEqualTo(.78), reason: query);
    }
  });

  test('cover searches share identical requests without serializing unrelated work', () async {
    final client = _FakeBangumiClient((q) async {
      await Future<void>.delayed(const Duration(milliseconds: 45));
      return [];
    });
    final matcher = BangumiTitleMatcher(client: client, minRequestInterval: Duration.zero);
    await Future.wait([for (final q in ['Alpha', 'Alpha', 'Beta'])
      matcher.resolve(identityKey: q, rawPathOrFileName: '$q.mkv',
        coverInspection: Completer<void>())]);
    expect(client.maxConcurrent, 2);
    expect(client.queries, unorderedEquals(['Alpha', 'Beta']));
  });
  for (final (file, expected) in [
    ('Grand Blue 2025 S02E01-[1080p][BDRIP][AV1.OPUS].mkv', 515880),
    ('Code Geass 反叛的魯路修 - 01.mkv', 793),
    ('Code Geass 反叛的魯路修 R2 - 01.mkv', 8),
    ('我独自升级/第二季/我独自升级 - 01.mkv', 487630),
    ('[MWBK][Tokyo Ghoul √A][01][GB][720P][MP4].mp4', 115292),
    ('[jibaketa]Tokyo Ghoul Re - 01 (BD 1920x1080 x264 AAC).mkv', 148481),
  ]) {
    test('W4 season and edition match $file', () async {
      final client = _FakeBangumiClient((q) async => [
        const BangumiSubjectCandidate(id: 8, name: '反逆のルルーシュR2', nameCn: 'Code Geass 反叛的鲁路修R2'),
        const BangumiSubjectCandidate(id: 793, name: '反逆のルルーシュ', nameCn: 'Code Geass 反叛的鲁路修'),
        const BangumiSubjectCandidate(id: 235130, name: 'ぐらんぶる', nameCn: '碧蓝之海', aliases: ['GRAND BLUE']),
        if (q == 'Grand Blue')
          const BangumiSubjectCandidate(id: 515880, name: 'ぐらんぶる Season 2',
              nameCn: '碧蓝之海 第二季', aliases: ['Grand Blue Season 2']),
        const BangumiSubjectCandidate(id: 390353, name: '俺だけレベルアップな件', nameCn: '我独自升级'),
        const BangumiSubjectCandidate(id: 487630, name: '俺だけレベルアップな件 Season 2 -Arise from the Shadow-',
            nameCn: '我独自升级 第二季 -起于暗影-'),
        const BangumiSubjectCandidate(id: 93714, name: '東京喰種トーキョーグール',
            nameCn: '东京喰种', aliases: ['Tokyo Ghoul']),
        const BangumiSubjectCandidate(id: 115292, name: '東京喰種トーキョーグール √A',
            nameCn: '东京喰种√A', aliases: ['东京喰种 第二季', 'Tokyo Ghoul Root A']),
        if (q.contains('东京喰种'))
          const BangumiSubjectCandidate(id: 148481, name: '東京喰種トーキョーグール：re',
              nameCn: '东京喰种:re', aliases: ['Tokyo Guru']),
      ]);
      final matcher = BangumiTitleMatcher(client: client, minRequestInterval: Duration.zero);
      final result = await matcher.resolve(identityKey: file, rawPathOrFileName: file);
      expect(result.bangumiSubjectId, expected, reason: client.queries.toString());
      expect(result.confidence, greaterThanOrEqualTo(.78));
    });
  }

  test('W4 R2 cannot absorb an unmarked first season', () {
    expect(BangumiTitleMatcher.scoreCandidate(cleanQuery: 'Code Geass 反叛的鲁路修',
        candidate: const BangumiSubjectCandidate(id: 8, name: '反逆のルルーシュR2',
            nameCn: 'Code Geass 反叛的鲁路修R2')), lessThan(.78));
  });

  test('cover metadata round-trips, copies and participates in equality', () {
    const url = 'https://images.example/frieren.jpg';
    const info = MediaDisplayInfo(
      identityKey: 'episode',
      primaryTitle: 'Frieren',
      originalFileName: 'Frieren 01.mkv',
      source: DisplayTitleSource.bangumiMatched,
      bangumiSubjectId: 42,
      coverUrl: url,
      alternateTitles: ['Sousou no Frieren'],
    );
    final restored = MediaDisplayInfo.fromJson(info.toJson());
    expect(restored, info);
    expect(restored.hashCode, info.hashCode);
    expect(info.copyWith(primaryTitle: '芙莉莲').coverUrl, url);
    expect(info.copyWith(coverUrl: 'http://images.example/other.jpg'), isNot(info));
    final legacy = info.toJson()..remove('coverUrl');
    expect(MediaDisplayInfo.fromJson(legacy), info.copyWith(clearCoverUrl: true));
  });

  test('series matching carries HTTP covers without a second search', () async {
    for (final url in ['https://images.example/frieren.jpg', 'https://', 'file:///cover.jpg']) {
      final client = _FakeBangumiClient((_) async => [
        BangumiSubjectCandidate(id: 42, name: 'Frieren', nameCn: '芙莉莲', coverUrl: url),
      ]);
      final matcher = BangumiTitleMatcher(client: client);
      final info = await matcher.resolve(identityKey: '1', rawPathOrFileName: 'Frieren 01.mkv');
      final cached = matcher.resolveImmediate(identityKey: '2', rawPathOrFileName: 'Frieren 02.mkv');
      expect(info.source, DisplayTitleSource.bangumiMatched);
      expect(info.coverUrl, url.endsWith('frieren.jpg') ? url : null);
      expect(cached.coverUrl, info.coverUrl);
      expect(client.queries, ['Frieren']);
    }
  });

  group('MediaTitleSanitizer', () {
    test('parses bracket-only release names and keeps mixed names compatible', () {
      const examples = {
        '[XKsub][Yofukashi no Uta S2][10][CHS_JAP][1080P][WEBrip][MP4]':
            ('Yofukashi no Uta', 2, 10),
        '【幻樱字幕组】【夜曲第２季】【第１０话】【GB_MP4】【AAC AVC】':
            ('夜曲', 2, 10),
        '[ANi]-[Night Song Season 2]-[EP10]-[1080P HEVC]-[WEB-DL]':
            ('Night Song', 2, 10),
        '（SweetSub）（Night Song 2nd Season）（10v2）（1920x1080）（FLAC）':
            ('Night Song', 2, 10),
        '[Title][05][1080P]': ('Title', null, 5),
        '[Title][S02E10][1080P]': ('Title', 2, 10),
        '[NC-Raws] Frieren - 01 [1080p].mkv': ('Frieren', null, 1),
      };
      for (final entry in examples.entries) {
        final claims = MediaTitleSanitizer.parseFilename(entry.key);
        expect(
          (claims.cleanSeriesTitle, claims.seasonNumber, claims.episodeNumber),
          entry.value,
          reason: entry.key,
        );
      }
    });

    test('marks bracket specials and keeps title segments containing tech words', () {
      final claims = MediaTitleSanitizer.parseFilename(
        '[NC-Raws][4月新番][AAC Orchestra][SP1][10bit][BDRip]',
      );
      expect(claims.cleanSeriesTitle, 'AAC Orchestra');
      expect(claims.isSpecialOrExtra, isTrue);
      expect(claims.episodeNumber, isNull);
    });

    test('falls back to full bracket sequence after trimming a bare tag', () {
      final claims = MediaTitleSanitizer.parseFilename('[ANi][Night Song S2][10] 1080p.mkv');
      expect((claims.cleanSeriesTitle, claims.seasonNumber, claims.episodeNumber),
          ('Night Song', 2, 10));
    });

    test('parses a bracketed SxxExx followed by a bare technical tag', () {
      final claims = MediaTitleSanitizer.parseFilename(
        '[ANi][Night Song][S02E10] 1080p.mkv',
      );
      expect(
        (claims.cleanSeriesTitle, claims.seasonNumber, claims.episodeNumber),
        ('Night Song', 2, 10),
      );
    });

    test('rejects a bare bracketed year but accepts explicit four-digit episodes', () {
      final claims = MediaTitleSanitizer.parseFilename('[Sub][2024][Title][10]');
      expect((claims.cleanSeriesTitle, claims.episodeNumber), ('Title', 10));

      for (final token in ['EP2024', '第2024话', 'S02E2024']) {
        final explicit = MediaTitleSanitizer.parseFilename('[Sub][Title][$token]');
        expect(explicit.episodeNumber, 2024, reason: token);
      }
    });

    test('discards ampersand-separated technical tags without splitting titles', () {
      final claims = MediaTitleSanitizer.parseFilename(
        '[Sub][Panty & Stocking][10][CHS&JAP]',
      );
      expect((claims.cleanSeriesTitle, claims.episodeNumber), ('Panty & Stocking', 10));
    });

    test('discards a slash-separated technical tag in a standalone bracketed name', () {
      final claims = MediaTitleSanitizer.parseFilename('[Sub][Title][10][CHS/JAP]');
      expect((claims.cleanSeriesTitle, claims.episodeNumber), ('Title', 10));
    });

    test('keeps the slash in a bracketed title and strips real directory prefixes', () {
      final title = MediaTitleSanitizer.parseFilename('[Sub][Fate/stay night][10]');
      expect((title.cleanSeriesTitle, title.episodeNumber), ('Fate/stay night', 10));
      expect(
        MediaTitleSanitizer.sanitizeForNetworkQuery(title.cleanSeriesTitle),
        'Fate stay night',
      );

      final path = MediaTitleSanitizer.parseFilename(
        '/media/[private/library]/[Sub][Title][10].mkv',
      );
      expect(path.rawFileName, '[Sub][Title][10].mkv');
      expect(path.cleanSeriesTitle, 'Title');
    });

    test('discards combined technical tokens separated by plus signs', () {
      final claims = MediaTitleSanitizer.parseFilename(
        '[ANi][Night Song][10][1080P+HEVC][AAC+AVC]',
      );
      expect(claims.cleanSeriesTitle, 'Night Song');
    });

    test('release season banners do not leave the release group in the title', () {
      final claims = MediaTitleSanitizer.parseFilename(
        '【2026年 4月 新番】【幻樱字幕组】【夜曲】【第10话】',
      );
      expect(claims.cleanSeriesTitle, '夜曲');
    });

    test('consumes a bracketed NxEE episode token as a unit', () {
      final claims = MediaTitleSanitizer.parseFilename('[ANi][Night Song][2x06][1080p]');
      expect((claims.cleanSeriesTitle, claims.seasonNumber, claims.episodeNumber),
          ('Night Song', 2, 6));
    });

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

    test('parses 1x06, fullwidth digits, Chinese numerals, and preserves dash titles', () {
      final nxee = MediaTitleSanitizer.parseFilename('Show 1x06.mkv');
      expect(nxee.seasonNumber, 1);
      expect(nxee.episodeNumber, 6);
      expect(nxee.cleanSeriesTitle, 'Show');

      final nxeeTagged =
          MediaTitleSanitizer.parseFilename('[Sub] My Show - 02x12 [1080p].mkv');
      expect(nxeeTagged.seasonNumber, 2);
      expect(nxeeTagged.episodeNumber, 12);
      expect(nxeeTagged.cleanSeriesTitle, 'My Show');

      final eyes = MediaTitleSanitizer.parseFilename('3x3 Eyes - 01.mkv');
      expect(eyes.episodeNumber, 1);
      expect(eyes.cleanSeriesTitle, '3x3 Eyes');

      final res = MediaTitleSanitizer.parseFilename('Show 1920x1080 - 04.mkv');
      expect(res.episodeNumber, 4);

      final fullwidthDash = MediaTitleSanitizer.parseFilename(
        '[ANi] 葬送的芙莉莲 - ０１ [1080p].mkv',
      );
      expect(fullwidthDash.episodeNumber, 1);
      expect(fullwidthDash.cleanSeriesTitle, '葬送的芙莉莲');

      final fullwidthZh =
          MediaTitleSanitizer.parseFilename('葬送的芙莉莲 第１２话.mkv');
      expect(fullwidthZh.episodeNumber, 12);
      expect(fullwidthZh.cleanSeriesTitle, '葬送的芙莉莲');

      final chineseEp =
          MediaTitleSanitizer.parseFilename('葬送的芙莉莲 第十二话.mkv');
      expect(chineseEp.episodeNumber, 12);
      expect(chineseEp.cleanSeriesTitle, '葬送的芙莉莲');

      final mob = MediaTitleSanitizer.parseFilename('Mob Psycho 100 - 05.mkv');
      expect(mob.episodeNumber, 5);
      expect(mob.cleanSeriesTitle, 'Mob Psycho 100');

      final frieren =
          MediaTitleSanitizer.parseFilename('Sousou no Frieren - 01.mkv');
      expect(frieren.episodeNumber, 1);
      expect(frieren.cleanSeriesTitle, 'Sousou no Frieren');
    });

    test('parseEpisodeNumberFromLabel handles numerals, season-ep, fallback, and rejects specials/ranges', () {
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('S02E06'), 6);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('1x06'), 6);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('2-6'), 6);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('2-1'), 1);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('2-06'), 6);
      expect(
        MediaTitleSanitizer.parseEpisodeNumberFromLabel(
          '',
          episodeTitle: '第12话 苍月',
        ),
        12,
      );
      expect(
        MediaTitleSanitizer.parseEpisodeNumberFromLabel(
          '?',
          episodeTitle: '第十二话 苍月',
        ),
        12,
      );
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('第１２话'), 12);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('第十二话'), 12);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('第二十四集'), 24);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('第十话'), 10);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('第三话'), 3);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('第一百零一话'), 101);

      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('0'), isNull);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('00'), isNull);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('12.5'), isNull);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('第12.5话'), isNull);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('第1-2话'), isNull);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('1~2'), isNull);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('01-02'), isNull);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('1-2'), isNull);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('SP1'), isNull);
      expect(MediaTitleSanitizer.parseEpisodeNumberFromLabel('OVA02'), isNull);
    });
  });

  group('BangumiTitleMatcher', () {
    test('a retired binding triggers a fresh subtitle search despite a cached cover', () async {
      const title = "BanG Dream! It's MyGO!!!!!";
      final client = _FakeBangumiClient((_) async => const [
        BangumiSubjectCandidate(
          id: 428735,
          name: title,
          nameCn: title,
          coverUrl: 'https://covers.example/428735.jpg',
        ),
      ]);
      final matcher = BangumiTitleMatcher(client: client, minRequestInterval: Duration.zero);
      await matcher.resolve(identityKey: 'one', rawPathOrFileName: '$title - 01.mkv');
      await matcher.resolve(
        identityKey: 'two',
        rawPathOrFileName: '$title - 02.mkv',
        excludedSubjectId: 17981,
        coverInspection: Completer<void>(),
      );
      expect(client.queries, ["BanG Dream! It's MyGO!", "It's MyGO!"]);
    });

    test('binds a subject whose live name_cn is empty using its original title', () async {
      final client = _FakeBangumiClient((_) async => const [
        BangumiSubjectCandidate(
          id: 428735,
          name: "BanG Dream! It's MyGO!!!!!",
          nameCn: '',
          coverUrl: 'https://covers.example/428735.jpg',
        ),
      ]);
      final matcher = BangumiTitleMatcher(
        client: client,
        minRequestInterval: Duration.zero,
      );
      final info = await matcher.resolve(
        identityKey: 'mygo',
        rawPathOrFileName:
            "[Nekomoe kissaten&VCB-Studio] BanG Dream! It's MyGO!!!!! [Ma10p_1080p].mkv",
      );
      expect(info.source, DisplayTitleSource.bangumiMatched);
      expect(info.bangumiSubjectId, 428735);
      expect(info.primaryTitle, "BanG Dream! It's MyGO!!!!!");
      expect(info.coverUrl, 'https://covers.example/428735.jpg');
    });

    test('still matches the original Bang Dream with no subtitle', () {
      expect(
        BangumiTitleMatcher.scoreCandidate(
          cleanQuery: 'BanG Dream!',
          candidate: const BangumiSubjectCandidate(
            id: 1, name: 'BanG Dream!', nameCn: 'BanG Dream!',
          ),
        ),
        greaterThanOrEqualTo(BangumiTitleMatcher.defaultConfidenceThreshold),
      );
    });

    test('scores the Bang Dream subtitle and excludes merged primary titles', () {
      const query = 'BanG Dream! Ave Mujica';
      const single = BangumiSubjectCandidate(
        id: 454684, name: 'ＢａｎＧ Ｄｒｅａｍ！ Ave Mujica', nameCn: 'Ave Mujica',
      );
      const merged = BangumiSubjectCandidate(
        id: 548133,
        name: 'BanG Dream! MyGO!!!!! ／／ Ave Mujica',
        nameCn: 'Ave Mujica',
        aliases: [query],
      );
      for (final rejected in [
        merged,
        const BangumiSubjectCandidate(
          id: 428735, name: "BanG Dream! It's MyGO!!!!!", nameCn: 'MyGO',
        ),
        const BangumiSubjectCandidate(
          id: 1, name: 'BanG Dream!', nameCn: 'BanG Dream!',
        ),
      ]) {
        expect(
          BangumiTitleMatcher.scoreCandidate(cleanQuery: query, candidate: rejected),
          lessThan(BangumiTitleMatcher.defaultConfidenceThreshold),
        );
      }
      expect(
        BangumiTitleMatcher.scoreCandidate(cleanQuery: query, candidate: single),
        greaterThanOrEqualTo(BangumiTitleMatcher.defaultConfidenceThreshold),
      );
    });

    test('matches when the live API leaves name_cn empty', () {
      expect(
        BangumiTitleMatcher.scoreCandidate(
          cleanQuery: 'BanG Dream! It’s MyGO!!!!!',
          candidate: const BangumiSubjectCandidate(
            id: 428735,
            name: "BanG Dream! It's MyGO!!!!!",
            nameCn: '',
            aliases: ['迷途之子!!!!!', 'BanG Dream! 迷途之子!!!!!'],
          ),
        ),
        greaterThanOrEqualTo(BangumiTitleMatcher.defaultConfidenceThreshold),
      );
      expect(
        BangumiTitleMatcher.scoreCandidate(
          cleanQuery: 'BanG Dream! Ave Mujica',
          candidate: const BangumiSubjectCandidate(
            id: 454684,
            name: 'BanG Dream! Ave Mujica',
            nameCn: '',
            aliases: ['颂乐人偶', 'BanG Dream! 颂乐人偶', 'Ave Mujica - The Die is Cast -'],
          ),
        ),
        greaterThanOrEqualTo(BangumiTitleMatcher.defaultConfidenceThreshold),
      );
    });

    test('penalizes an ampersand compilation without rejecting single works', () {
      for (final title in ['Tiger & Bunny', 'Panty & Stocking', 'Tiger and Bunny']) {
        expect(
          BangumiTitleMatcher.scoreCandidate(
            cleanQuery: title,
            candidate: BangumiSubjectCandidate(id: 1, name: title, nameCn: title),
          ),
          greaterThanOrEqualTo(BangumiTitleMatcher.defaultConfidenceThreshold),
        );
      }
      expect(
        BangumiTitleMatcher.scoreCandidate(
          cleanQuery: 'Ave Mujica',
          candidate: const BangumiSubjectCandidate(
            id: 1,
            name: 'MyGO & Ave Mujica',
            nameCn: 'MyGO & Ave Mujica',
            aliases: ['Ave Mujica'],
          ),
        ),
        lessThan(BangumiTitleMatcher.defaultConfidenceThreshold),
      );
    });
    test('scores base titles and identifies seasons carried only by aliases', () {
      for (final (alias, season) in [
        ('ReZERO Season 4', 4),
        ('ReZERO 4th Season', 4),
        ('ReZERO 2nd Season', 2),
        ('ReZERO第四季', 4),
        ('ReZERO第４期', 4),
      ]) {
        final candidate = BangumiSubjectCandidate(
          id: 1, name: '原名', nameCn: '译名', aliases: [alias],
        );
        expect(BangumiTitleMatcher.scoreCandidate(
          cleanQuery: 'ReZERO', candidate: candidate, querySeasonNumber: season,
        ), greaterThanOrEqualTo(0.78), reason: alias);
        expect(BangumiTitleMatcher.scoreCandidate(
          cleanQuery: 'ReZERO', candidate: candidate, querySeasonNumber: 1,
        ), lessThan(0.78), reason: alias);
      }
      for (final part in [1, 2]) {
        final candidate = BangumiSubjectCandidate(
          id: 1, name: '原名', nameCn: '译名 第四季',
          aliases: ['ReZERO Season 4 Part $part'],
        );
        expect(BangumiTitleMatcher.scoreCandidate(
          cleanQuery: 'ReZERO', querySeasonNumber: 4, candidate: candidate,
        ), lessThan(0.78));
        expect(BangumiTitleMatcher.scoreCandidate(
          cleanQuery: 'ReZERO Season 4 Part $part', candidate: candidate,
        ), greaterThanOrEqualTo(0.78));
      }
    });

    test('keeps different seasons in the same folder out of each other’s cache', () async {
      final client = _FakeBangumiClient((_) async => const [
        BangumiSubjectCandidate(id: 1, name: 'ReZERO', nameCn: '译名'),
        BangumiSubjectCandidate(id: 4, name: 'ReZERO Season 4', nameCn: '译名 第四季'),
      ]);
      final matcher = BangumiTitleMatcher(client: client, minRequestInterval: Duration.zero);
      const first = 'ReZERO S01E01.mkv';
      const fourth = 'ReZERO S04E09.mkv';
      final results = await Future.wait([
        matcher.resolve(identityKey: 'first', rawPathOrFileName: first, seriesFolderKey: 'shared'),
        matcher.resolve(identityKey: 'fourth', rawPathOrFileName: fourth, seriesFolderKey: 'shared'),
      ]);
      expect(results.map((result) => result.bangumiSubjectId), [1, 4]);
      expect(matcher.resolveImmediate(
        identityKey: 'fourth', rawPathOrFileName: fourth, seriesFolderKey: 'shared',
      ).bangumiSubjectId, 4);
    });

    test('retries with only the direct parent and keeps the filename season', () async {
      final client = _FakeBangumiClient((keyword) async => keyword == '本地番名'
          ? const [
              BangumiSubjectCandidate(id: 1, name: 'Anime', nameCn: '本地番名'),
              BangumiSubjectCandidate(
                id: 4, name: 'Anime Season 4', nameCn: '本地番名 第四季',
                coverUrl: 'https://images.example/season4.jpg',
              ),
            ]
          : const []);
      final matcher = BangumiTitleMatcher(client: client, minRequestInterval: Duration.zero);
      final result = await matcher.resolve(
        identityKey: 'episode',
        rawPathOrFileName: r'C:\PrivateParent\本地番名\Unknown Anime S04E09.mkv',
      );
      expect(client.queries, ['Unknown Anime', '本地番名']);
      expect(result.bangumiSubjectId, 4);
      expect(result.coverUrl, 'https://images.example/season4.jpg');
      expect(result.episodeNumber, 9);
      expect(result.originalFileName, 'Unknown Anime S04E09.mkv');
    });

    test('skips generic, duplicate, and nonlocal folder queries', () async {
      final client = _FakeBangumiClient((_) async => const []);
      final matcher = BangumiTitleMatcher(client: client, minRequestInterval: Duration.zero);
      for (final file in [
        '/parent/Downloads/Anime A 01.mkv',
        '/parent/Videos/Anime B 01.mkv',
        '/parent/Anime/Anime C 01.mkv',
        '/parent/动漫/Anime D 01.mkv',
        '/parent/新番/Anime Echo 01.mkv',
        '/parent/anime-f/Anime F 01.mkv',
        'https://example.test/Other Show/Anime G 01.mkv',
        r'C:\Anime H 01.mkv',
      ]) {
        await matcher.resolve(identityKey: file, rawPathOrFileName: file);
      }
      expect(client.queries, [
        'Anime A', 'Anime B', 'Anime C', 'Anime D', 'Anime Echo', 'Anime F', 'Anime G', 'Anime H',
      ]);
    });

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
      expect(matched.originalTitle, '葬送のフリーレン');
      expect(matched.alternateTitles, <String>['Sousou no Frieren']);
      expect(matched.originalFileName,
          '[SubsPlease] Sousou no Frieren - 01 (1080p).mkv');
      expect(matched.hasDistinctSubtitle, isTrue);
      expect(matched.bangumiSubjectId, 400602);
      expect(matched.identityKey, 'md5-ep1');

      // JSON roundtrip & immediate cache hit retain originalTitle & alternateTitles.
      final roundtrip = MediaDisplayInfo.fromJson(matched.toJson());
      expect(roundtrip?.originalTitle, '葬送のフリーレン');
      expect(roundtrip?.alternateTitles, <String>['Sousou no Frieren']);

      final immediate = matcher.resolveImmediate(
        identityKey: 'md5-ep2',
        rawPathOrFileName:
            r'D:\SecretDir\Frieren\[SubsPlease] Sousou no Frieren - 02 (1080p).mkv',
        seriesFolderKey: 'folder-frieren',
      );
      expect(immediate.originalTitle, '葬送のフリーレン');
      expect(immediate.alternateTitles, <String>['Sousou no Frieren']);

      final lowConf = await matcher.resolve(
        identityKey: 'md5-other',
        rawPathOrFileName: 'SecretDir/Anime/RandomAnime - 01.mkv',
        seriesFolderKey: 'folder-other',
      );
      expect(lowConf.source, DisplayTitleSource.filenameFallback);
      expect(lowConf.primaryTitle, 'RandomAnime');
      expect(lowConf.failureReason, 'no_confident_bangumi_match');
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

