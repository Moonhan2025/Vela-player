import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  const markers = [
    'NCOP', 'NCED', 'OP', 'ED', 'PV', 'CM', 'Menu', 'Preview', 'SP', 'OVA',
    'OAD', 'Special', 'Bonus', 'Extra', 'Recap', 'Teaser', 'Trailer',
    '特典', '映像特典', '剧场版特典', '花絮', '预告', '預告', '先导', '先導',
    '菜单', '菜單', '番外', '特别篇', '特別篇', '总集篇', '總集篇',
    '无字OP', '无字ED', '無字OP', '無字ED', '小剧场', '小劇場', '访谈', '訪談',
  ];
  for (final marker in markers) {
    test('recognizes $marker and agrees with the title parser', () {
      for (final name in ['Show [$marker].mkv', 'Show - $marker 02.mp4']) {
        final result = EpisodeFeatureFilter.classify(name);
        expect(result.category, EpisodeFeatureCategory.nonMainFeature, reason: name);
        expect(result.matchedToken, marker);
        expect(EpisodeFeatureFilter.isNonMainFeature(name), isTrue);
        expect(MediaTitleSanitizer.parseFilename(name).isSpecialOrExtra, isTrue);
      }
    });
  }

  test('preserves numbered main episodes and ignores directories', () {
    const names = [
      'Spy x Family - 01.mkv',
      'One Piece - 01.mkv',
      'Special A - 01.mkv',
      'Menu of the Day - 02.mkv',
      'Restaurant Menu - 02.mkv',
      'OPM - 01.mkv',
      'The Great Pretender - S01E01.mkv',
      '[Group][Special A][01].mkv',
      'Extra Ordinary [02].mkv',
      '預告犯 - 01.mkv',
      '/library/OP/Show - 03.mkv',
      r'Z:\anime\特典\Show - 04.mkv',
      '',
    ];
    for (final name in names) {
      final result = EpisodeFeatureFilter.classify(name);
      expect(result.isMainFeature, isTrue, reason: name);
      expect(result.matchedToken, isNull, reason: name);
      expect(MediaTitleSanitizer.parseFilename(name).isSpecialOrExtra, isFalse,
          reason: name);
    }
  });

  test('normalizes fullwidth tags, case and numeric revisions', () {
    expect(EpisodeFeatureFilter.classify('作品（ＮＣＯＰ０２）.MKV').matchedToken,
        'NCOP');
    expect(EpisodeFeatureFilter.classify('作品［無字ｅｄ２］.mp4').matchedToken,
        '無字ed');
    expect(EpisodeFeatureFilter.classify('Show - ova02v2 [1080p].mkv').matchedToken,
        'ova');
  });

  test('an OP release-group tag does not hide a numbered episode', () {
    const name = '［ＯＰ］[Show][01].mkv';
    expect(EpisodeFeatureFilter.classify(name).isMainFeature, isTrue);
    expect(MediaTitleSanitizer.parseFilename(name).isSpecialOrExtra, isFalse);
    expect(MediaTitleSanitizer.parseFilename(name).cleanSeriesTitle, 'Show');
  });

  test('nested fullwidth brackets can wrap a complete feature tag', () {
    const name = '作品【（ＮＣＥＤ０２）】.mkv';
    expect(EpisodeFeatureFilter.classify(name).matchedToken, 'NCED');
    expect(MediaTitleSanitizer.parseFilename(name).isSpecialOrExtra, isTrue);
  });

  test('a final title word before a bracketed episode is not a feature tag', () {
    const name = 'Restaurant Menu [02].mkv';
    expect(EpisodeFeatureFilter.classify(name).isMainFeature, isTrue);
    expect(MediaTitleSanitizer.parseFilename(name).isSpecialOrExtra, isFalse);
  });

  test('recognizes a feature label followed by a colon and description', () {
    expect(EpisodeFeatureFilter.classify('作品 - 預告：第二弹.mkv').matchedToken,
        '預告');
    expect(EpisodeFeatureFilter.classify('Show - Trailer: Final Cut.mkv').matchedToken,
        'Trailer');
    expect(EpisodeFeatureFilter.isNonMainFeature('Special A: Show - 01.mkv'),
        isFalse);
  });

  test('traverses playable entries in both directions and honors overrides', () {
    final first = _entry('Show - 01.mkv');
    final op = _entry('Renamed opening', path: '/media/Show [NCOP].mkv');
    final side = _entry('Show - 02.mkv', override: true);
    final last = _entry('Show OVA.mkv', override: false);
    final trailer = _entry('Show [Trailer].mkv');
    final queue = PlaybackQueue(
      entries: [first, op, side, last, trailer],
      currentIndex: 0,
    );

    expect(op.isNonMainFeature, isTrue);
    expect(side.isNonMainFeature, isTrue);
    expect(last.isNonMainFeature, isFalse);
    expect(queue.hasNext, isTrue);
    expect(queue.next, same(op));
    expect(queue.nextPlayable(), same(op));
    expect(queue.nextPlayableIndex(skipNonMainFeature: true), 3);
    expect(queue.nextPlayable(skipNonMainFeature: true), same(last));
    expect(queue.previousPlayableIndex(skipNonMainFeature: true), isNull);

    final end = queue.jumpTo(3);
    expect(end.hasPrevious, isTrue);
    expect(end.previous, same(side));
    expect(end.previousPlayable(), same(side));
    expect(end.previousPlayableIndex(skipNonMainFeature: true), 0);
    expect(end.previousPlayable(skipNonMainFeature: true), same(first));
    expect(end.nextPlayable(skipNonMainFeature: true), isNull);
    expect(PlaybackEndState.completed(queue: queue).next, same(op));
    expect(
      PlaybackEndState.completed(queue: queue, skipNonMainFeature: true).next,
      same(last),
    );
    final completed = PlaybackEndState.completed(
      queue: end,
      skipNonMainFeature: true,
      message: 'completed',
    );
    expect(completed.canAutoAdvance, isFalse);
    expect(completed.next, isNull);
    expect(completed.message, 'completed');
  });

  test('inactive queues have no auto-advance target', () {
    for (final queue in [
      const PlaybackQueue.empty(),
      PlaybackQueue(entries: [_entry('Show - 01.mkv')]),
    ]) {
      expect(queue.nextPlayableIndex(), isNull);
      expect(queue.previousPlayableIndex(), isNull);
      expect(queue.nextPlayable(skipNonMainFeature: true), isNull);
      expect(queue.previousPlayable(skipNonMainFeature: true), isNull);
      expect(PlaybackEndState.completed(queue: queue).canAutoAdvance, isFalse);
    }
  });
}

PlaybackQueueEntry _entry(String title, {String? path, bool? override}) =>
    PlaybackQueueEntry(
      localPath: path,
      isNonMainFeatureOverride: override,
      item: MediaItem(
        id: title,
        providerId: 'test',
        kind: MediaSourceKind.localFile,
        displayTitle: title,
        locator: path ?? title,
      ),
    );
