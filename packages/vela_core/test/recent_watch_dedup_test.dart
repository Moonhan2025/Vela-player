import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('prefers subject ID, then normalized Chinese title, then filename title', () {
    expect(
      deriveSeriesDedupKey(
        bangumiSubjectId: 42,
        bangumiChineseTitle: '葬送的芙莉莲',
        fallbackNormalizedTitle: 'Frieren',
      ),
      'bangumi:42',
    );
    expect(
      deriveSeriesDedupKey(
        bangumiChineseTitle: '  Ｖｉｖｙ：萤石眼之歌 ',
        fallbackNormalizedTitle: 'Fluorite Eye’s Song',
      ),
      deriveSeriesDedupKey(fallbackNormalizedTitle: 'Vivy 萤石眼之歌'),
    );
    expect(
      deriveSeriesDedupKey(
        bangumiChineseTitle: '  ',
        fallbackNormalizedTitle: 'Bocchi-the Rock!',
      ),
      'title:bocchitherock',
    );
  });

  test('retains latest episode and resolves unambiguous legacy aliases', () {
    final entries = [
      (episode: 2, subjectId: 42, chinese: '葬送的芙莉莲', title: 'Frieren'),
      (episode: 3, subjectId: 7, chinese: '另一部番剧', title: 'Other'),
      (episode: 1, subjectId: 42, chinese: '芙莉莲', title: 'Frieren'),
      (episode: 4, subjectId: null, chinese: null, title: 'FRIEREN'),
    ];
    final recent = deduplicateRecentWatch(
      entries,
      series: (entry) => (
        subjectId: entry.subjectId,
        chineseTitle: entry.chinese,
        fallbackTitle: entry.title,
      ),
      lastOpenedAt: (entry) => DateTime.utc(2026, 1, entry.episode),
    );
    expect(recent.map((entry) => entry.episode), [4, 3]);
    expect(entries.map((entry) => entry.episode), [2, 3, 1, 4]);
  });

  test('shares fallback spelling without conflating distinct Bangumi subjects', () {
    final recent = deduplicateRecentWatch(
      [1, 2, 3, 4],
      series: (id) => (
        subjectId: id < 3 ? id : null,
        chineseTitle: '同名番剧',
        fallbackTitle: 'Same title',
      ),
      lastOpenedAt: (id) => DateTime.utc(2026, 1, id),
    );
    expect(recent, [4, 2, 1]);
  });

  test('cache key is stable, episode-specific and path-free', () {
    const path = r'Z:\Users\example\番剧\EP01.mkv';
    final key = deriveThumbnailCacheKey(path);
    expect(key, matches(r'^[a-f0-9]{16}$'));
    expect(deriveThumbnailCacheKey(path), key);
    expect(deriveThumbnailCacheKey(path.replaceFirst('EP01', 'EP02')), isNot(key));
    expect(deriveThumbnailCacheKey('hello'), 'a430d84680aabd0b');
  });
}
