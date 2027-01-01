import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

class _RecordingBangumiClient implements BangumiSearchClient {
  _RecordingBangumiClient(this._handler);

  final Future<List<BangumiSubjectCandidate>> Function(String keyword) _handler;
  final List<String> queries = <String>[];

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) async {
    queries.add(cleanKeyword);
    return _handler(cleanKeyword);
  }
}

void main() {
  group('AppRuntimePreferences.skipStartupSplash', () {
    test('effectiveSkipStartupSplash truth table and JSON compatibility', () {
      const defaults = AppRuntimePreferences.defaults;
      expect(defaults.skipStartupSplash, isFalse);
      expect(defaults.effectiveSkipStartupSplash, isFalse);

      const explicitSkip = AppRuntimePreferences(skipStartupSplash: true);
      expect(explicitSkip.effectiveReduceMotion, isFalse);
      expect(explicitSkip.effectiveSkipStartupSplash, isTrue);

      const lowMemReduce = AppRuntimePreferences(
        lowMemoryMode: true,
        lowMemoryReduceMotion: true,
        skipStartupSplash: false,
      );
      expect(lowMemReduce.effectiveSkipStartupSplash, isTrue);

      const lowMemNoReduce = AppRuntimePreferences(
        lowMemoryMode: true,
        lowMemoryReduceMotion: false,
        skipStartupSplash: false,
      );
      expect(lowMemNoReduce.effectiveSkipStartupSplash, isFalse);

      final missingKey = AppRuntimePreferences.fromJson(const {
        'allowMultiInstance': true,
        'lowMemoryMode': false,
      });
      expect(missingKey.skipStartupSplash, isFalse);
      expect(
        AppRuntimePreferences.fromJson(const {
          'skipStartupSplash': 'true',
        }).skipStartupSplash,
        isFalse,
      );

      final roundTrip = AppRuntimePreferences.fromJson(explicitSkip.toJson());
      expect(roundTrip, explicitSkip);
      expect(roundTrip.hashCode, explicitSkip.hashCode);
      expect(
        defaults.copyWith(skipStartupSplash: true),
        explicitSkip,
      );
    });

    test('VelaProfileBackup round-trips skipStartupSplash and reads legacy backups', () {
      final profile = VelaProfileBackup.sanitized(
        exportedAtUtcIso: '2026-12-08T00:00:00Z',
        appVersion: '0.10.6',
        runtime: const AppRuntimePreferences(skipStartupSplash: true),
      );
      final encoded = profile.encodePrettyJson();
      final decoded = VelaProfileBackup.decodeAndValidate(encoded);
      expect(decoded.isValid, isTrue, reason: decoded.errorMessage);
      expect(decoded.profile!.runtime!.skipStartupSplash, isTrue);
      expect(decoded.profile!.runtime!.effectiveSkipStartupSplash, isTrue);

      final raw = jsonDecode(encoded) as Map<String, Object?>;
      final runtime = Map<String, Object?>.from(
        raw['runtime']! as Map<String, Object?>,
      )..remove('skipStartupSplash');
      raw['runtime'] = runtime;
      final legacyDecoded = VelaProfileBackup.decodeAndValidate(jsonEncode(raw));
      expect(legacyDecoded.isValid, isTrue, reason: legacyDecoded.errorMessage);
      expect(legacyDecoded.profile!.runtime!.skipStartupSplash, isFalse);
    });
  });

  group('ManualBangumiSeriesBinding & Store', () {
    test('derives path-free scope keys with folder > title > item precedence', () {
      final folderKeyA = ManualBangumiSeriesBinding.buildScopeKey(
        seriesFolderKey: r'C:\Users\Alice\Anime\Frieren\',
        normalizedSeriesTitle: 'Frieren',
        fallbackLocatorKey: 'ep:1',
      );
      final folderKeyB = ManualBangumiSeriesBinding.buildScopeKey(
        seriesFolderKey: 'c:/users/alice/anime/frieren',
        normalizedSeriesTitle: 'Different Title',
        fallbackLocatorKey: 'ep:2',
      );
      expect(folderKeyA, startsWith('folder:'));
      expect(folderKeyA, folderKeyB);
      expect(folderKeyA, isNot(contains('Alice')));
      expect(folderKeyA, isNot(contains('C:')));
      expect(folderKeyA, isNot(contains('Frieren')));

      final titleKeyA = ManualBangumiSeriesBinding.buildScopeKey(
        normalizedSeriesTitle: '  Ｆｒｉｅｒｅｎ！ ',
        fallbackLocatorKey: 'ep:1',
      );
      final titleKeyB = ManualBangumiSeriesBinding.buildScopeKey(
        normalizedSeriesTitle: 'frieren',
        fallbackLocatorKey: 'ep:2',
      );
      expect(titleKeyA, 'title:frieren');
      expect(titleKeyA, titleKeyB);

      final itemKey = ManualBangumiSeriesBinding.buildScopeKey(
        normalizedSeriesTitle: '---',
        fallbackLocatorKey: r'D:\Downloads\01.mkv',
      );
      expect(itemKey, startsWith('item:'));
      expect(itemKey, isNot(contains('D:')));
      expect(itemKey, isNot(contains('01.mkv')));

      expect(ManualBangumiSeriesBinding.buildScopeKey(), isEmpty);
      expect(ManualBangumiSeriesBinding.candidateScopeKeys(), isEmpty);
      expect(
        ManualBangumiSeriesBinding.candidateScopeKeys(
          seriesFolderKey: 'c:/anime/show',
          normalizedSeriesTitle: 'Show!',
          fallbackLocatorKey: 'ep1',
        ),
        <String>[
          'folder:${deriveThumbnailCacheKey('c:/anime/show')}',
          'title:show',
          'item:${deriveThumbnailCacheKey('ep1')}',
        ],
      );
    });

    test('round-trips JSON, rejects invalid entries, and computes displayTitle', () async {
      const binding = ManualBangumiSeriesBinding(
        seriesScopeKey: 'title:frieren',
        bangumiSubjectId: 400602,
        bangumiChineseTitle: '葬送的芙莉莲',
        bangumiOriginalTitle: '葬送のフリーレン',
        bangumiCoverUrl: 'https://lain.bgm.tv/pic/cover/l/12/34/400602.jpg',
        updatedAtUtcIso: '2026-12-08T00:00:00Z',
      );
      expect(binding.displayTitle, '葬送的芙莉莲');

      final restored = ManualBangumiSeriesBinding.fromJson(binding.toJson());
      expect(restored, binding);
      expect(restored.hashCode, binding.hashCode);

      const originalOnly = ManualBangumiSeriesBinding(
        seriesScopeKey: 'title:only',
        bangumiSubjectId: 100,
        bangumiChineseTitle: '   ',
        bangumiOriginalTitle: 'Original Title',
        bangumiCoverUrl: 'file:///local/cover.jpg',
        updatedAtUtcIso: '2026-12-08T00:00:00Z',
      );
      expect(originalOnly.displayTitle, 'Original Title');
      expect(
        ManualBangumiSeriesBinding.fromJson(originalOnly.toJson())?.bangumiCoverUrl,
        isNull,
      );

      expect(ManualBangumiSeriesBinding.fromJson(null), isNull);
      expect(
        ManualBangumiSeriesBinding.fromJson({
          'seriesScopeKey': '',
          'bangumiSubjectId': 1,
          'bangumiChineseTitle': 'A',
          'updatedAtUtcIso': '2026-12-08T00:00:00Z',
        }),
        isNull,
      );
      expect(
        ManualBangumiSeriesBinding.fromJson({
          'seriesScopeKey': 'title:a',
          'bangumiSubjectId': 0,
          'bangumiChineseTitle': 'A',
          'updatedAtUtcIso': '2026-12-08T00:00:00Z',
        }),
        isNull,
      );
      expect(
        ManualBangumiSeriesBinding.fromJson({
          'seriesScopeKey': 'title:a',
          'bangumiSubjectId': 10,
          'bangumiChineseTitle': '',
          'bangumiOriginalTitle': '',
          'updatedAtUtcIso': '2026-12-08T00:00:00Z',
        }),
        isNull,
      );

      final store = InMemoryManualBangumiSeriesBindingStore();
      await store.setManualBangumiBinding(binding);
      expect(store.getManualBangumiBinding('title:frieren'), binding);
      await store.removeManualBangumiBinding('title:frieren');
      expect(store.getManualBangumiBinding('title:frieren'), isNull);
    });
  });

  group('BangumiTitleMatcher + ManualBangumiSeriesBindingStore', () {
    test('manual series binding beats auto-search, SP/OVA fallback, and coverInspection', () async {
      final client = _RecordingBangumiClient((_) async => const [
        BangumiSubjectCandidate(
          id: 999,
          name: 'Wrong Show',
          nameCn: '错误匹配',
        ),
      ]);
      final overrideStore = InMemoryManualTitleOverrideStore();
      final manualSeriesStore = InMemoryManualBangumiSeriesBindingStore();
      final matcher = BangumiTitleMatcher(
        client: client,
        overrideStore: overrideStore,
        manualBindingStore: manualSeriesStore,
        minRequestInterval: Duration.zero,
      );
      addTearDown(matcher.dispose);

      final folderScope = ManualBangumiSeriesBinding.buildScopeKey(
        seriesFolderKey: 'c:/anime/frieren',
      );
      await manualSeriesStore.setManualBangumiBinding(
        ManualBangumiSeriesBinding(
          seriesScopeKey: folderScope,
          bangumiSubjectId: 400602,
          bangumiChineseTitle: '葬送的芙莉莲',
          bangumiOriginalTitle: '葬送のフリーレン',
          bangumiCoverUrl: 'https://lain.bgm.tv/pic/cover/l/frieren.jpg',
          updatedAtUtcIso: '2026-12-08T00:00:00Z',
        ),
      );

      final immediate = matcher.resolveImmediate(
        identityKey: 'ep1',
        rawPathOrFileName: r'C:\Anime\Frieren\[ANi] Frieren - 01.mkv',
        seriesFolderKey: 'c:/anime/frieren',
      );
      expect(immediate.source, DisplayTitleSource.bangumiMatched);
      expect(immediate.bangumiSubjectId, 400602);
      expect(immediate.primaryTitle, '葬送的芙莉莲');
      expect(immediate.originalTitle, '葬送のフリーレン');
      expect(immediate.coverUrl, 'https://lain.bgm.tv/pic/cover/l/frieren.jpg');
      expect(immediate.confidence, 1.0);

      // Even SP/OVA and coverInspection must honor manual series binding
      // without firing automatic search.
      final spResolved = await matcher.resolve(
        identityKey: 'sp1',
        rawPathOrFileName: r'C:\Anime\Frieren\[ANi] Frieren [SP1].mkv',
        seriesFolderKey: 'c:/anime/frieren',
        coverInspection: Completer<void>(),
      );
      expect(spResolved.source, DisplayTitleSource.bangumiMatched);
      expect(spResolved.bangumiSubjectId, 400602);
      expect(spResolved.isSpecialOrExtra, isTrue);
      expect(client.queries, isEmpty);

      // Episode manual override still beats series binding when coverInspection
      // is null, while coverInspection still gets the series binding.
      await overrideStore.setManualTitle('ep1', '自定义第一话');
      final renamed = await matcher.resolve(
        identityKey: 'ep1',
        rawPathOrFileName: r'C:\Anime\Frieren\[ANi] Frieren - 01.mkv',
        seriesFolderKey: 'c:/anime/frieren',
      );
      expect(renamed.source, DisplayTitleSource.manualOverride);
      expect(renamed.primaryTitle, '自定义第一话');

      final coverCheck = await matcher.resolve(
        identityKey: 'ep1',
        rawPathOrFileName: r'C:\Anime\Frieren\[ANi] Frieren - 01.mkv',
        seriesFolderKey: 'c:/anime/frieren',
        coverInspection: Completer<void>(),
      );
      expect(coverCheck.source, DisplayTitleSource.bangumiMatched);
      expect(coverCheck.bangumiSubjectId, 400602);
    });

    test('clearSeriesCache invalidates auto-match and ignores stale in-flight results', () async {
      final firstLookupStarted = Completer<void>();
      final firstLookupRelease = Completer<void>();
      var callCount = 0;
      final client = _RecordingBangumiClient((_) async {
        callCount++;
        if (callCount == 1) {
          firstLookupStarted.complete();
          await firstLookupRelease.future;
          return const [
            BangumiSubjectCandidate(
              id: 111,
              name: 'Demo Show',
              nameCn: '旧自动匹配',
            ),
          ];
        }
        return const [
          BangumiSubjectCandidate(
            id: 222,
            name: 'Demo Show',
            nameCn: '新自动匹配',
          ),
        ];
      });
      final manualSeriesStore = InMemoryManualBangumiSeriesBindingStore();
      final matcher = BangumiTitleMatcher(
        client: client,
        manualBindingStore: manualSeriesStore,
        minRequestInterval: Duration.zero,
      );
      addTearDown(matcher.dispose);

      final inFlight = matcher.resolve(
        identityKey: 'ep1',
        rawPathOrFileName: 'Demo Show 01.mkv',
      );
      await firstLookupStarted.future;

      // User clears series cache while first request is still in flight.
      matcher.clearSeriesCache();
      firstLookupRelease.complete();
      await inFlight;

      // Because clearSeriesCache bumped epoch, the stale result was NOT cached.
      final immediateAfterClear = matcher.resolveImmediate(
        identityKey: 'ep1',
        rawPathOrFileName: 'Demo Show 01.mkv',
      );
      expect(immediateAfterClear.source, DisplayTitleSource.filenameFallback);

      final second = await matcher.resolve(
        identityKey: 'ep1',
        rawPathOrFileName: 'Demo Show 01.mkv',
      );
      expect(second.bangumiSubjectId, 222);
      expect(second.primaryTitle, '新自动匹配');
    });
  });
}
