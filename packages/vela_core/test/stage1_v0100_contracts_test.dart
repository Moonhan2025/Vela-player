import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

const _hash = '0123456789abcdef0123456789abcdef';

MediaEpisodeIdentity _episode({
  String? hash,
  int? subject,
  String? seriesKey,
  int? number = 1,
}) => MediaEpisodeIdentity(
  episodeKey: 'episode',
  episodeIndex: 1,
  episodeNumber: number,
  series: MediaIdentity(
    canonicalId: 'shared legacy title',
    title: 'Shared display title',
    bangumiId: subject,
    seriesKey: seriesKey,
  ),
  partialFileHash16Mb: hash,
);

PlaybackQueueEntry _entry(
  String path, {
  MediaSourceKind kind = MediaSourceKind.localFile,
}) => PlaybackQueueEntry(
  item: MediaItem(
    id: path,
    providerId: 'test',
    kind: kind,
    displayTitle: path,
    locator: path,
  ),
  localPath: path,
);

void main() {
  test(
    'launch payload preserves order, spelling and an immutable snapshot',
    () {
      final args = ['two.mkv', ' 一.mkv ', 'two.mkv', ''];
      final payload = SingleInstanceLaunchPayload(args);
      args.clear();

      expect(payload.arguments, ['two.mkv', ' 一.mkv ', 'two.mkv', '']);
      expect(() => payload.arguments.add('other.mkv'), throwsUnsupportedError);
    },
  );

  group('mergeLocalFiles', () {
    String pathKey(String path) =>
        path.trim().replaceAll('\\', '/').toLowerCase();

    test(
      'appends first occurrences and preserves active entry and metadata',
      () {
        final first = _entry('episodes/first.mkv');
        final active = _entry('episodes/playing.mkv');
        final base = PlaybackQueue(entries: [first, active], currentIndex: 1);
        final newEntry = _entry('episodes/third.mkv');
        final lastEntry = _entry('episodes/fourth.mkv');

        final merged = base.mergeLocalFiles([
          _entry(r'EPISODES\PLAYING.MKV'),
          newEntry,
          _entry(' episodes/THIRD.mkv '),
          _entry(' '),
          _entry('stream.mkv', kind: MediaSourceKind.officialStream),
          lastEntry,
        ], pathKey: pathKey);

        expect(merged.entries, [first, active, newEntry, lastEntry]);
        expect(merged.currentIndex, 1);
        expect(merged.current, same(active));
        expect(base.entries, [first, active]);
        expect(() => merged.entries.clear(), throwsUnsupportedError);
      },
    );

    test('leaves idle queues unselected and repeated launches idempotent', () {
      const base = PlaybackQueue.empty();
      final entry = _entry('episodes/first.mkv');
      final merged = base.mergeLocalFiles([entry], pathKey: pathKey);
      expect(merged.entries, [entry]);
      expect(merged.currentIndex, -1);
      expect(merged.mergeLocalFiles([entry], pathKey: pathKey), same(merged));
    });
  });

  group('exact episode identity', () {
    test('prefers a valid 16 MiB hash over either metadata key', () {
      final query = _episode(hash: _hash, subject: 21, seriesKey: 'Anime S1');
      final byHash = _episode(
        hash: _hash.toUpperCase(),
        subject: 31,
        number: 2,
      );
      final bySubject = _episode(subject: 21, seriesKey: 'Anime S1');

      final match = matchExactMediaEpisode(query, [bySubject, byHash]);
      expect(match?.episode, same(byHash));
      expect(match?.tier, MediaEpisodeMatchTier.partialHash16Mb);
    });

    test('matches only the exact Bangumi subject and confirmed episode', () {
      final query = _episode(
        hash: 'invalid',
        subject: 21,
        seriesKey: 'Anime S1',
      );
      final bySubject = _episode(subject: 21);
      final differentEpisode = _episode(subject: 21, number: 2);
      final bySeries = _episode(seriesKey: 'Anime S1');

      final match = matchExactMediaEpisode(query, [
        differentEpisode,
        bySeries,
        bySubject,
      ]);
      expect(match?.episode, same(bySubject));
      expect(match?.tier, MediaEpisodeMatchTier.bangumiEpisode);
    });

    test(
      'normalizes width, case and whitespace while preserving season scope',
      () {
        final query = _episode(seriesKey: ' Anime   Ｓ１ ');
        final bySeries = _episode(seriesKey: 'anime s1', subject: 21);
        final otherSeason = _episode(seriesKey: 'Anime S2', subject: 31);

        final match = matchExactMediaEpisode(query, [bySeries, otherSeason]);
        expect(match?.episode, same(bySeries));
        expect(match?.tier, MediaEpisodeMatchTier.seriesEpisode);
        expect(matchExactMediaEpisode(query, [otherSeason]), isNull);
        expect(
          matchExactMediaEpisode(query, [_episode(seriesKey: 'Anime-S1')]),
          isNull,
        );
      },
    );

    test('rejects a shared series key across subjects and across episodes', () {
      final query = _episode(seriesKey: 'Anime S1');
      final bySeries = _episode(seriesKey: 'Anime S1', subject: 21);
      final collision = _episode(seriesKey: 'Anime S1', subject: 31, number: 2);

      expect(matchExactMediaEpisode(query, [bySeries, collision]), isNull);
      expect(
        matchExactMediaEpisode(_episode(subject: 31, seriesKey: 'Anime S1'), [
          bySeries,
        ]),
        isNull,
      );
    });

    test('does not fall through an ambiguous stronger tier', () {
      final query = _episode(hash: _hash, subject: 21, seriesKey: 'Anime S1');
      final subjectMatch = _episode(subject: 21, seriesKey: 'Anime S1');
      expect(
        matchExactMediaEpisode(query, [
          _episode(hash: _hash, subject: 31),
          _episode(hash: _hash, subject: 41),
          subjectMatch,
        ]),
        isNull,
      );
      expect(
        matchExactMediaEpisode(query, [subjectMatch, _episode(subject: 21)]),
        isNull,
      );
      expect(
        matchExactMediaEpisode(_episode(seriesKey: 'Anime S1'), [
          subjectMatch,
          _episode(seriesKey: 'Anime S1'),
        ]),
        isNull,
      );
    });

    test('ignores legacy default indices, display titles and unscoped IDs', () {
      expect(
        matchExactMediaEpisode(
          _episode(subject: 21, seriesKey: 'Anime S1', number: null),
          [_episode(subject: 21, seriesKey: 'Anime S1')],
        ),
        isNull,
      );
      expect(matchExactMediaEpisode(_episode(), [_episode()]), isNull);
      expect(
        matchExactMediaEpisode(_episode(seriesKey: 'Anime S1', number: 0), [
          _episode(seriesKey: 'Anime S1', number: 0),
        ]),
        isNull,
      );
    });
  });

  test('runtime preferences default and round-trip independent booleans', () {
    expect(AppRuntimePreferences.fromJson(null).toJson(), {
      'allowMultiInstance': false,
      'lowMemoryMode': false,
      'lowMemoryReduceMotion': true,
      'skipStartupSplash': false,
    });
    final read = AppRuntimePreferences.fromJson({
      'allowMultiInstance': 'true',
      'lowMemoryMode': true,
    });
    expect(read.toJson(), {
      'allowMultiInstance': false,
      'lowMemoryMode': true,
      'lowMemoryReduceMotion': true,
      'skipStartupSplash': false,
    });
    expect(read.copyWith(allowMultiInstance: true).toJson(), {
      'allowMultiInstance': true,
      'lowMemoryMode': true,
      'lowMemoryReduceMotion': true,
      'skipStartupSplash': false,
    });
  });
}
