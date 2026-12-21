import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('season and part coexist, manual range starts on the selected clock', () async {
    final store = InMemoryDanmakuBindingCacheStore();
    for (final (season, part) in [(1, 1), (2, 1), (2, 2)]) {
      final binding = DanmakuSeriesBinding(
        seriesKey: 'Orbit', seasonNumber: season, partNumber: part,
        numberingMode: 'season', startEpisode: 3, episodeOffset: -2,
        labelOffset: 28, bangumiId: season * 10 + part, bangumiTitle: 'Orbit',
        isManual: true, serverUrl: '', serverLabel: '', updatedAt: DateTime.now(),
      );
      await store.putSeries(DanmakuSeriesBinding.fromJson(binding.toJson())!);
    }
    expect(store.seriesLength, 3);
    final selected = store.getSeries(DanmakuSeriesBinding.scopedKey('orbit', 2, 1))!;
    expect(selected.bangumiId, 21);
    expect(selected.labelOffset, 28);
    expect(selected.startEpisode, 3);
    expect(selected.mapEpisode(30, season: 2, part: 1, seasonEpisode: 2), isNull);
    expect(selected.mapEpisode(32, season: 2, part: 1, seasonEpisode: 4), 2);
    await store.removeSeries(selected.storageKey);
    expect(store.seriesLength, 2);
  });

  group('DanmakuSeriesBinding & DanmakuSeriesBindingStore', () {
    test('JSON roundtrip preserves all fields and malformed JSON returns null', () {
      final now = DateTime.utc(2026, 12, 1, 8, 30, 0);
      final binding = DanmakuSeriesBinding(
        seriesKey: 'folder-frieren|sousou no frieren',
        bangumiId: 400602,
        bangumiTitle: '葬送的芙莉莲',
        serverUrl: 'http://127.0.0.1:9321',
        serverLabel: 'local',
        updatedAt: now,
        isManual: true,
      );

      final json = binding.toJson();
      final decoded = DanmakuSeriesBinding.fromJson(json);
      expect(decoded, isNotNull);
      expect(decoded!.seriesKey, 'folder-frieren|sousou no frieren');
      expect(decoded.bangumiId, 400602);
      expect(decoded.bangumiTitle, '葬送的芙莉莲');
      expect(decoded.serverUrl, 'http://127.0.0.1:9321');
      expect(decoded.serverLabel, 'local');
      expect(decoded.updatedAt, now);
      expect(decoded.isManual, isTrue);

      // Malformed payloads return null instead of throwing.
      expect(DanmakuSeriesBinding.fromJson(null), isNull);
      expect(DanmakuSeriesBinding.fromJson('not-a-map'), isNull);
      expect(DanmakuSeriesBinding.fromJson(<Object?, Object?>{}), isNull);
      expect(
        DanmakuSeriesBinding.fromJson(<String, Object?>{
          'seriesKey': '',
          'bangumiId': 400602,
          'updatedAt': now.toIso8601String(),
        }),
        isNull,
      );
      expect(
        DanmakuSeriesBinding.fromJson(<String, Object?>{
          'seriesKey': 'show-1',
          'bangumiId': '../not-an-id',
          'updatedAt': now.toIso8601String(),
        }),
        isNull,
      );
      expect(
        DanmakuSeriesBinding.fromJson(<String, Object?>{
          'seriesKey': 'show-1',
          'bangumiId': 123,
          'updatedAt': 'invalid-date',
        }),
        isNull,
      );
    });

    test('isExpired enforces 30-day auto TTL and 180-day manual TTL', () {
      final created = DateTime.utc(2026, 1, 1);
      final autoBinding = DanmakuSeriesBinding(
        seriesKey: 'series-a',
        bangumiId: 100,
        bangumiTitle: 'Series A',
        serverUrl: 'http://127.0.0.1:9321',
        serverLabel: 'local',
        updatedAt: created,
        isManual: false,
      );
      final manualBinding = DanmakuSeriesBinding(
        seriesKey: 'series-a',
        bangumiId: 100,
        bangumiTitle: 'Series A',
        serverUrl: 'http://127.0.0.1:9321',
        serverLabel: 'local',
        updatedAt: created,
        isManual: true,
      );

      expect(
        autoBinding.isExpired(created.add(const Duration(days: 30))),
        isFalse,
      );
      expect(
        autoBinding.isExpired(created.add(const Duration(days: 31))),
        isTrue,
      );
      expect(
        manualBinding.isExpired(created.add(const Duration(days: 180))),
        isFalse,
      );
      expect(
        manualBinding.isExpired(created.add(const Duration(days: 181))),
        isTrue,
      );
    });

    test('InMemoryDanmakuBindingCacheStore enforces series LRU, export/import, and clear', () async {
      final store = InMemoryDanmakuBindingCacheStore(
        maxEntries: 4,
        maxSeriesEntries: 2,
      );
      expect(store, isA<DanmakuBindingCacheStore>());
      expect(store, isA<DanmakuSeriesBindingStore>());

      final now = DateTime.utc(2026, 12, 1);
      DanmakuSeriesBinding makeSeries(String key, int id) => DanmakuSeriesBinding(
            seriesKey: key,
            bangumiId: id,
            bangumiTitle: 'Title $id',
            serverUrl: 'http://127.0.0.1:9321',
            serverLabel: 'local',
            updatedAt: now,
          );

      await store.putSeries(makeSeries('Series-One', 1));
      await store.putSeries(makeSeries('Series-Two', 2));
      expect(store.seriesLength, 2);

      // Touch Series-One (case-insensitive) so Series-Two becomes least recently used.
      expect(store.getSeries('  series-one  ')?.bangumiId, 1);

      await store.putSeries(makeSeries('Series-Three', 3));
      expect(store.seriesLength, 2);
      expect(store.getSeries('series-two'), isNull);
      expect(store.getSeries('series-one')?.bangumiId, 1);
      expect(store.getSeries('series-three')?.bangumiId, 3);

      // Export & import preserves series entries and respects maxSeriesEntries.
      final exported = store.exportAllSeries();
      expect(exported.length, 2);

      final reimported = InMemoryDanmakuBindingCacheStore(maxSeriesEntries: 2);
      reimported.importAllSeries(<DanmakuSeriesBinding>[
        ...exported,
        makeSeries('Series-Four', 4),
      ]);
      expect(reimported.seriesLength, 2);
      expect(reimported.exportAllSeries().map((e) => e.bangumiId), <int>[3, 4]);

      await store.removeSeries('SERIES-ONE');
      expect(store.getSeries('series-one'), isNull);

      // clear() clears both episode and series bindings.
      await store.put(
        DanmakuEpisodeBinding(
          mediaCanonicalId: 'canon-1',
          episodeKey: 'ep-1',
          episodeId: 101,
          label: 'Ep 1',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'local',
          updatedAt: now,
        ),
      );
      expect(store.length, 1);
      expect(store.seriesLength, 1);
      await store.clear();
      expect(store.length, 0);
      expect(store.seriesLength, 0);
    });
  });
}
