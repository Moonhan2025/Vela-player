import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('90% of a two-hour movie still has twelve minutes left', () {
    expect(
      EffectiveWatchPolicy.completed(positionMs: 6480000, durationMs: 7200000),
      isFalse,
    );
    expect(
      EffectiveWatchPolicy.completed(
        positionMs: 6480000,
        durationMs: 7200000,
        inCredits: true,
      ),
      isFalse,
    );
    expect(
      EffectiveWatchPolicy.completed(
        positionMs: 6480000,
        durationMs: 7200000,
        eof: true,
      ),
      isTrue,
    );
  });
  test('rewind is a single opening adjustment with a five minute boundary', () {
    final now = DateTime.utc(2026, 12, 16);
    final yesterday = now.subtract(const Duration(days: 1));
    final prefs = PlaybackPreferences.fromJson(const {});
    expect(prefs.resumeRewindSeconds, 5);
    expect(prefs.preferQualitySource, isFalse);
    expect(prefs.resumeTargetMs(936000, yesterday, now), 931000);
    expect(prefs.resumeTargetMs(4999, yesterday, now), 0);
    expect(prefs.resumeTargetMs(5000, yesterday, now), 0);
    expect(prefs.resumeTargetMs(5001, yesterday, now), 1);
    expect(
      prefs.resumeTargetMs(
        936000,
        now.subtract(const Duration(milliseconds: 299999)),
        now,
      ),
      936000,
    );
    expect(
      prefs.resumeTargetMs(
        936000,
        now.subtract(const Duration(minutes: 5)),
        now,
      ),
      931000,
    );
    expect(
      prefs
          .copyWith(autoResumeLastPosition: false)
          .resumeTargetMs(936000, yesterday, now),
      0,
    );
    for (final seconds in [0, 3, 5, 10, 33, 120]) {
      final p = prefs.copyWith(
        resumeRewindSeconds: seconds,
        preferQualitySource: true,
      );
      expect(PlaybackPreferences.fromJson(p.toJson()), p);
      expect(p.resumeTargetMs(936000, yesterday, now), 936000 - seconds * 1000);
    }
    for (final bad in [-1, 121, true, 'five', null]) {
      expect(
        PlaybackPreferences.fromJson({'resumeRewindSeconds': bad})
            .resumeRewindSeconds,
        5,
      );
    }
  });

  test('only a terminal ED can recommend next, never a post-credit scene', () {
    const ed = MediaChapter(
      index: 1,
      title: 'ED',
      start: Duration(seconds: 1350),
      kind: ChapterSegmentKind.ending,
    );
    const story = MediaChapter(
      index: 2,
      title: 'Part C',
      start: Duration(seconds: 1430),
    );
    bool next(List<MediaChapter> chapters, int ms) =>
        EffectiveWatchPolicy.recommendNext(
          chapters: chapters,
          positionMs: ms,
          durationMs: 1440000,
        );
    expect(next([ed], 1350000), isTrue);
    expect(next([ed], 1349999), isFalse);
    expect(next([ed, story], 1351000), isFalse);
    expect(next([], 1430000), isFalse);
  });
}
