import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/storage/index.dart' show SqliteLibraryRepository;
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/bangumi_rebind_dialog.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/home_shelf_cover_coordinator.dart';
import 'package:vela_desktop/src/ui/vela_overlay_transition.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

final _now = DateTime.utc(2026, 12, 8);

RecentWatchEntry _entry(
  String locator, {
  String? episodeKey,
  int? subjectId,
  String? chineseTitle,
  String? coverUrl,
  String? seriesKey,
  int? episodeNumber,
  String? failureReason,
  DateTime? nextRetryAt,
  int retryCount = 0,
  int? rejectedId,
  int order = 0,
}) => RecentWatchEntry(
  locator: locator,
  displayTitle: p.basename(locator),
  episodeKey: episodeKey ?? 'ep:${p.basename(locator)}',
  lastPosition: const Duration(minutes: 4),
  duration: const Duration(minutes: 24),
  lastOpenedAt: _now.add(Duration(minutes: order)),
  bangumiSubjectId: subjectId,
  bangumiChineseTitle: chineseTitle,
  bangumiCoverUrl: coverUrl,
  seriesKey: seriesKey,
  episodeNumber: episodeNumber,
  failureReason: failureReason,
  nextRetryAt: nextRetryAt,
  retryCount: retryCount,
  rejectedBangumiSubjectId: rejectedId,
);

Map<String, Object?> _subjectJson(
  int id,
  String name,
  String nameCn, {
  List<String> aliases = const <String>[],
  String? coverUrl,
}) => <String, Object?>{
  'id': id,
  'type': 2,
  'name': name,
  'name_cn': nameCn,
  if (aliases.isNotEmpty) 'aliases': aliases,
  if (coverUrl != null) 'images': <String, Object?>{'common': coverUrl},
};

http.Response _jsonResponse(Object payload) =>
    http.Response.bytes(utf8.encode(jsonEncode(payload)), 200);

String _extractKeyword(http.Request request) =>
    (jsonDecode(request.body) as Map<String, Object?>)['keyword']! as String;

class _TestController extends VelaPlayerController {
  _TestController({
    required super.historyStore,
    required HttpBangumiSearchClient bangumiClient,
    super.danmakuBindingCache,
  }) : super(
         runtimeConfig: kTestRuntimeConfig,
         playerBackend: ControlCenterFakePlayerBackend(),
         qualityEngine: ControlCenterFakeQualityEngine(),
         danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
         mediaProvider: ControlCenterFakeMediaProvider(),
         identityResolver: ControlCenterFakeMediaProvider(),
         settingsStore: AppSettingsStore(persistToDisk: false),
         bangumiSearchClient: bangumiClient,
       );

  bool fakeMediaVisible = false;

  @override
  bool get mediaVisible => fakeMediaVisible;
}

class _FakeCoverCache extends RecentThumbCache {
  _FakeCoverCache(this.onDownload);

  final FutureOr<File?> Function(String key, String url) onDownload;

  @override
  Future<File?> ensureRemoteCover(String key, String coverUrl) async =>
      onDownload(key, coverUrl);

  @override
  Future<Map<String, File>> precacheTopEntries(
    BuildContext context,
    Iterable<RecentWatchEntry> entries, {
    Duration? timeout,
  }) async => const <String, File>{};
}

class _FakeContext extends Fake implements BuildContext {}

({
  VelaPlayerController controller,
  LocalWatchHistoryStore history,
  DiskDanmakuBindingStore danmakuStore,
  HomeShelfCoverCoordinator coordinator,
  List<String> requestedKeywords,
  List<String> downloadedCoverUrls,
}) _buildHarness({
  required Directory tempDir,
  required MockClientHandler handler,
  FutureOr<File?> Function(String key, String url)? onCoverDownload,
  bool persistToDisk = true,
}) {
  final statePath = p.join(tempDir.path, 'vela_state.json');
  final danmakuPath = p.join(tempDir.path, 'vela_danmaku_bindings.json');
  final history = LocalWatchHistoryStore(
    stateFilePath: statePath,
    persistToDisk: persistToDisk,
  );
  final danmakuStore = DiskDanmakuBindingStore(
    filePath: danmakuPath,
    persistToDisk: persistToDisk,
  );
  final requestedKeywords = <String>[];
  final downloadedCoverUrls = <String>[];

  final mockClient = MockClient((request) async {
    if (request.method == 'POST') {
      requestedKeywords.add(_extractKeyword(request));
    }
    return handler(request);
  });
  final searchClient = HttpBangumiSearchClient(client: mockClient);
  final controller = _TestController(
    historyStore: history,
    bangumiClient: searchClient,
    danmakuBindingCache: danmakuStore,
  );
  final cache = _FakeCoverCache((key, url) async {
    downloadedCoverUrls.add(url);
    if (onCoverDownload != null) return onCoverDownload(key, url);
    final file = File(p.join(tempDir.path, 'bgm_$key.jpg'))
      ..writeAsBytesSync(<int>[0xFF, 0xD8, 0xFF, 0xD9]);
    return file;
  });
  final coordinator = HomeShelfCoverCoordinator(
    readController: () => controller,
    readCache: () => cache,
    readLibmpvPath: () => null,
    readContext: _FakeContext.new,
    isMounted: () => true,
    sampleAmbientTint: (_) async => null,
  );

  addTearDown(mockClient.close);
  addTearDown(coordinator.dispose);
  addTearDown(controller.dispose);

  return (
    controller: controller,
    history: history,
    danmakuStore: danmakuStore,
    coordinator: coordinator,
    requestedKeywords: requestedKeywords,
    downloadedCoverUrls: downloadedCoverUrls,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('LocalWatchHistoryStore manualBangumiBindings persistence & series scope', () {
    test('persists manualBangumiBindings to vela_state.json and tolerates malformed entries', () async {
      final dir = await Directory.systemTemp.createTemp('vela_w2b_store_');
      addTearDown(() => dir.delete(recursive: true));
      final statePath = p.join(dir.path, 'vela_state.json');

      final store = LocalWatchHistoryStore(stateFilePath: statePath);
      await store.load();
      final ep1 = _entry(
        r'C:\Anime\Frieren\[ANi] Frieren - 01.mkv',
        episodeKey: 'md5-ep1',
        subjectId: 999,
        chineseTitle: '错误番剧',
        coverUrl: 'https://cover.example/999.jpg',
        failureReason: 'old_err',
        nextRetryAt: _now.add(const Duration(hours: 1)),
        retryCount: 2,
        rejectedId: 777,
      );
      final ep2 = _entry(
        r'C:\Anime\Frieren\[ANi] Frieren - 02.mkv',
        episodeKey: 'md5-ep2',
        subjectId: 999,
        chineseTitle: '错误番剧',
        coverUrl: 'https://cover.example/999.jpg',
        order: 1,
      );
      final otherSeriesSameOldId = _entry(
        r'C:\Anime\OtherShow\[ANi] OtherShow - 01.mkv',
        episodeKey: 'md5-other',
        subjectId: 999,
        chineseTitle: '错误番剧',
        coverUrl: 'https://cover.example/999.jpg',
        order: 2,
      );
      await store.upsert(ep1);
      await store.upsert(ep2);
      await store.upsert(otherSeriesSameOldId);

      final scopeKey = LocalWatchHistoryStore.primaryScopeKeyForEntry(ep2);
      final binding = ManualBangumiSeriesBinding(
        seriesScopeKey: scopeKey,
        bangumiSubjectId: 400602,
        bangumiChineseTitle: '葬送的芙莉莲',
        bangumiOriginalTitle: '葬送のフリーレン',
        bangumiCoverUrl: 'https://cover.example/400602.jpg',
        updatedAtUtcIso: '2026-12-08T00:00:00Z',
      );
      await store.applyManualBangumiBinding(ep2, binding);

      // Both Frieren episodes updated; OtherShow in a different folder & title
      // was NOT touched even though it shared old Bangumi ID 999.
      for (final locator in [ep1.locator, ep2.locator]) {
        final updated = store.findByLocator(locator)!;
        expect(updated.bangumiSubjectId, 400602);
        expect(updated.bangumiChineseTitle, '葬送的芙莉莲');
        expect(updated.bangumiCoverUrl, 'https://cover.example/400602.jpg');
        expect(updated.failureReason, isNull);
        expect(updated.nextRetryAt, isNull);
        expect(updated.retryCount, 0);
        expect(updated.rejectedBangumiSubjectId, isNull);
      }
      expect(
        store.findByLocator(otherSeriesSameOldId.locator)!.bangumiSubjectId,
        999,
      );

      // Reload from disk and verify manualBangumiBindings survives intact.
      final reloaded = LocalWatchHistoryStore(stateFilePath: statePath);
      await reloaded.load();
      expect(reloaded.getManualBangumiBinding(scopeKey), binding);
      expect(reloaded.findManualBangumiBindingForEntry(ep1), binding);
      expect(reloaded.findManualBangumiBindingForEntry(ep2), binding);
      expect(reloaded.findManualBangumiBindingForEntry(otherSeriesSameOldId), isNull);

      // Malformed entries in manualBangumiBindings are skipped individually.
      final rawJson =
          jsonDecode(await File(statePath).readAsString()) as Map<String, Object?>;
      final payload = (rawJson['payload'] as Map<String, Object?>?) ?? rawJson;
      final bindingsMap = Map<String, Object?>.from(
        payload['manualBangumiBindings']! as Map<String, Object?>,
      );
      bindingsMap['bad-entry'] = {'seriesScopeKey': '', 'bangumiSubjectId': -5};
      payload['manualBangumiBindings'] = bindingsMap;
      await File(statePath).writeAsString(jsonEncode(rawJson));

      final tolerantReload = LocalWatchHistoryStore(stateFilePath: statePath);
      await tolerantReload.load();
      expect(tolerantReload.manualBangumiBindings, hasLength(1));
      expect(tolerantReload.getManualBangumiBinding(scopeKey), binding);
    });

    test('upsert and background writes cannot overwrite an active manual binding', () async {
      final store = LocalWatchHistoryStore(persistToDisk: false);
      final ep1 = _entry(r'C:\Anime\Frieren\Frieren - 01.mkv', episodeKey: 'ep1');
      await store.upsert(ep1);
      final binding = ManualBangumiSeriesBinding(
        seriesScopeKey: LocalWatchHistoryStore.primaryScopeKeyForEntry(ep1),
        bangumiSubjectId: 400602,
        bangumiChineseTitle: '葬送的芙莉莲',
        bangumiOriginalTitle: '葬送のフリーレン',
        bangumiCoverUrl: 'https://cover.example/400602.jpg',
        updatedAtUtcIso: '2026-12-08T00:00:00Z',
      );
      await store.applyManualBangumiBinding(ep1, binding);

      // Late auto metadata write for wrong subject 111 is ignored.
      await store.updateRecentMetadata(
        ep1.locator,
        bangumiSubjectId: 111,
        bangumiChineseTitle: '错误结果',
        bangumiCoverUrl: 'https://cover.example/111.jpg',
        thumbnailKey: 'thumb1',
      );
      final afterMeta = store.findByLocator(ep1.locator)!;
      expect(afterMeta.bangumiSubjectId, 400602);
      expect(afterMeta.bangumiChineseTitle, '葬送的芙莉莲');
      expect(afterMeta.thumbnailKey, 'thumb1');

      // Background updateRecentBangumi refuses to overwrite manual binding.
      final bgUpdate = await store.updateRecentBangumi(
        afterMeta,
        subjectId: 222,
        chineseTitle: '后台覆盖',
        coverUrl: 'https://cover.example/222.jpg',
      );
      expect(bgUpdate, isNull);
      expect(store.findByLocator(ep1.locator)!.bangumiSubjectId, 400602);

      // New episode in same series inherits manual binding on upsert.
      final ep3 = _entry(
        r'C:\Anime\Frieren\Frieren - 03.mkv',
        episodeKey: 'ep3',
        order: 3,
      );
      await store.upsert(ep3);
      final inserted = store.findByLocator(ep3.locator)!;
      expect(inserted.bangumiSubjectId, 400602);
      expect(inserted.bangumiChineseTitle, '葬送的芙莉莲');
      expect(inserted.bangumiCoverUrl, 'https://cover.example/400602.jpg');
    });
  });

  group('DiskDanmakuBindingStore.invalidateAutoBindingsForSeries', () {
    test('removes non-manual episode and series bindings while preserving manual ones', () async {
      final dir = await Directory.systemTemp.createTemp('vela_w2b_dm_');
      addTearDown(() => dir.delete(recursive: true));
      final now = DateTime.now().toUtc();
      final path = p.join(dir.path, 'vela_danmaku_bindings.json');
      final store = DiskDanmakuBindingStore(filePath: path);
      await store.load();

      // Auto episode binding matched by episodeKey.
      await store.put(
        DanmakuEpisodeBinding(
          mediaCanonicalId: 'frieren',
          episodeKey: 'ep-auto-1',
          episodeId: 1001,
          label: 'Auto Ep 1',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'Local',
          updatedAt: _now,
          isManual: false,
        ),
      );
      // Auto episode binding matched by identityIndex (seriesKey / oldBangumiId).
      await store.putWithIdentity(
        DanmakuEpisodeBinding(
          mediaCanonicalId: 'frieren',
          episodeKey: 'ep-auto-2',
          episodeId: 1002,
          label: 'Auto Ep 2',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'Local',
          updatedAt: _now,
          isManual: false,
        ),
        const MediaEpisodeIdentity(
          episodeKey: 'ep-auto-2',
          series: MediaIdentity(
            canonicalId: 'frieren',
            title: 'Frieren',
            seriesKey: 'Frieren',
            bangumiId: 999,
          ),
          episodeIndex: 2,
          episodeNumber: 2,
        ),
      );
      // Manual episode binding for same series MUST be preserved!
      await store.putWithIdentity(
        DanmakuEpisodeBinding(
          mediaCanonicalId: 'frieren',
          episodeKey: 'ep-manual-3',
          episodeId: 2003,
          label: 'Manual Ep 3',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'Local',
          updatedAt: _now,
          isManual: true,
        ),
        const MediaEpisodeIdentity(
          episodeKey: 'ep-manual-3',
          series: MediaIdentity(
            canonicalId: 'frieren',
            title: 'Frieren',
            seriesKey: 'Frieren',
            bangumiId: 999,
          ),
          episodeIndex: 3,
          episodeNumber: 3,
        ),
      );
      // Unrelated auto binding MUST be preserved!
      await store.putWithIdentity(
        DanmakuEpisodeBinding(
          mediaCanonicalId: 'bocchi',
          episodeKey: 'ep-bocchi-1',
          episodeId: 3001,
          label: 'Bocchi Ep 1',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'Local',
          updatedAt: now,
          isManual: false,
        ),
        const MediaEpisodeIdentity(
          episodeKey: 'ep-bocchi-1',
          series: MediaIdentity(
            canonicalId: 'bocchi',
            title: 'Bocchi',
            seriesKey: 'Bocchi',
            bangumiId: 888,
          ),
          episodeIndex: 1,
          episodeNumber: 1,
        ),
      );

      // Auto series binding + manual series binding.
      await store.putSeries(
        DanmakuSeriesBinding(
          seriesKey: 'frieren',
          bangumiId: 999,
          bangumiTitle: 'Old Auto Series',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'Local',
          updatedAt: now,
          isManual: false,
        ),
      );
      await store.putSeries(
        DanmakuSeriesBinding(
          seriesKey: 'frieren-manual',
          bangumiId: 999,
          bangumiTitle: 'Manual Series',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'Local',
          updatedAt: now,
          isManual: true,
        ),
      );

      await store.putSeries(
        DanmakuSeriesBinding(
          seriesKey: 'other-series',
          bangumiId: 999,
          bangumiTitle: 'Same number, different catalog',
          serverUrl: 'https://sidecar.example',
          serverLabel: 'Sidecar',
          updatedAt: now,
          isManual: false,
        ),
      );
      final removed = await store.invalidateAutoBindingsForSeries(
        episodeKeys: const ['ep-auto-1', 'ep-manual-3'],
        seriesKeys: const ['Frieren'],
        oldBangumiId: 999,
      );
      expect(removed, 3); // ep-auto-1, ep-auto-2, series 'frieren'

      final reloaded = DiskDanmakuBindingStore(filePath: path);
      await reloaded.load();
      expect(
        reloaded.get(
          const DanmakuBindingKey(mediaCanonicalId: 'frieren', episodeKey: 'ep-auto-1'),
        ),
        isNull,
      );
      expect(
        reloaded.get(
          const DanmakuBindingKey(mediaCanonicalId: 'frieren', episodeKey: 'ep-auto-2'),
        ),
        isNull,
      );
      expect(
        reloaded.get(
          const DanmakuBindingKey(mediaCanonicalId: 'frieren', episodeKey: 'ep-manual-3'),
        )?.isManual,
        isTrue,
      );
      expect(
        reloaded.get(
          const DanmakuBindingKey(mediaCanonicalId: 'bocchi', episodeKey: 'ep-bocchi-1'),
        )?.episodeId,
        3001,
      );
      expect(reloaded.getSeries('frieren'), isNull);
      expect(reloaded.getSeries('other-series')?.bangumiId, 999);
      expect(reloaded.getSeries('frieren-manual')?.isManual, isTrue);
    });
  });

  group('VelaPlayerController.openContainingFolder', () {
    test('missing file pushes error toast without invoking reveal callback', () async {
      final dir = await Directory.systemTemp.createTemp('vela_w2b_reveal_');
      addTearDown(() => dir.delete(recursive: true));
      final harness = _buildHarness(
        tempDir: dir,
        handler: (_) async => _jsonResponse({'data': <Object?>[]}),
      );
      var revealCalled = false;

      final ok = await harness.controller.openContainingFolder(
        p.join(dir.path, 'missing_video.mkv'),
        revealInFolder: (_) async {
          revealCalled = true;
          return true;
        },
      );

      expect(ok, isFalse);
      expect(revealCalled, isFalse);
      expect(harness.controller.toastListenable.value?.title, '文件不存在或已移动');
      expect(harness.controller.toastListenable.value?.kind, VelaToastKind.error);
    });

    test('existing file invokes reveal callback with normalized path', () async {
      final dir = await Directory.systemTemp.createTemp('vela_w2b_reveal_ok_');
      addTearDown(() => dir.delete(recursive: true));
      final video = File(p.join(dir.path, 'Frieren - 01.mkv'))
        ..writeAsBytesSync(<int>[0, 1, 2]);
      final harness = _buildHarness(
        tempDir: dir,
        handler: (_) async => _jsonResponse({'data': <Object?>[]}),
      );
      String? revealedPath;

      final ok = await harness.controller.openContainingFolder(
        video.path.replaceAll('\\', '/'),
        revealInFolder: (nativePath) async {
          revealedPath = nativePath;
          return true;
        },
      );

      expect(ok, isTrue);
      expect(revealedPath, isNotNull);
      if (Platform.isWindows) {
        expect(revealedPath, contains('\\'));
      }
    });
  });

  group('Controller + HomeShelfCoverCoordinator rebind & restore-auto lifecycle', () {
    test('manual rebind updates entire series, downloads cover, protects against inspection, and restore re-scrapes', () async {
      final dir = await Directory.systemTemp.createTemp('vela_w2b_coord_');
      addTearDown(() {
        try {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        } catch (_) {}
      });

      var autoMode = 'wrong';
      final harness = _buildHarness(
        tempDir: dir,
        handler: (request) async {
          if (request.method == 'GET') {
            return http.Response('', 404);
          }
          if (autoMode == 'wrong') {
            return _jsonResponse({
              'data': [
                _subjectJson(
                  111,
                  'Frieren Wrong',
                  '错误自动匹配',
                  aliases: const <String>['Frieren'],
                  coverUrl: 'https://cover.example/111.jpg',
                ),
              ],
            });
          }
          return _jsonResponse({
            'data': [
              _subjectJson(
                400602,
                '葬送のフリーレン',
                '葬送的芙莉莲',
                aliases: const <String>['Frieren'],
                coverUrl: 'https://cover.example/400602.jpg',
              ),
            ],
          });
        },
      );

      final ep1 = _entry(
        p.join(dir.path, 'Frieren', '[ANi] Frieren - 01.mkv'),
        episodeKey: 'md5-f1',
        subjectId: 111,
        chineseTitle: '错误自动匹配',
        coverUrl: null, // suspicious so background inspection runs if not protected
        seriesKey: 'Frieren',
      );
      final ep2 = _entry(
        p.join(dir.path, 'Frieren', '[ANi] Frieren - 02.mkv'),
        episodeKey: 'md5-f2',
        subjectId: 111,
        chineseTitle: '错误自动匹配',
        coverUrl: 'https://cover.example/111.jpg',
        seriesKey: 'Frieren',
        order: 1,
      );
      await harness.history.upsert(ep1);
      await harness.history.upsert(ep2);
      await harness.danmakuStore.load();
      await harness.danmakuStore.put(
        DanmakuEpisodeBinding(
          mediaCanonicalId: 'frieren',
          episodeKey: 'md5-f1',
          episodeId: 5001,
          label: 'Auto',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'Local',
          updatedAt: _now,
          isManual: false,
        ),
      );
      await harness.danmakuStore.put(
        DanmakuEpisodeBinding(
          mediaCanonicalId: 'frieren',
          episodeKey: 'md5-f2',
          episodeId: 5002,
          label: 'Manual',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'Local',
          updatedAt: _now,
          isManual: true,
        ),
      );

      // Prime coordinator listener on controller.
      harness.coordinator.syncRecentCover(wasMediaVisible: false);

      final initialRev = harness.controller.homeMetadataRevision;
      final ok = await harness.controller.rebindRecentSeriesBangumi(
        ep2,
        const BangumiSubjectCandidate(
          id: 500999,
          name: '葬送のフリーレン OVA',
          nameCn: '手动绑定剧集',
          coverUrl: 'https://cover.example/500999.jpg',
        ),
      );
      expect(ok, isTrue);
      expect(harness.controller.homeMetadataRevision, initialRev + 1);
      expect(harness.controller.toastListenable.value?.title, '已修正番剧匹配');

      // Wait for async HomeShelfCoverCoordinator download & publish triggered by revision bump.
      final newCoverKey = deriveThumbnailCacheKey('https://cover.example/500999.jpg');
      for (var i = 0; i < 30; i++) {
        if (harness.coordinator.thumbnails.value['bgm_$newCoverKey'] != null) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(
        harness.downloadedCoverUrls,
        contains('https://cover.example/500999.jpg'),
      );
      expect(
        harness.coordinator.thumbnails.value['bgm_$newCoverKey'],
        isNotNull,
      );

      // Auto danmaku invalidated, manual preserved.
      expect(
        harness.danmakuStore.get(
          const DanmakuBindingKey(mediaCanonicalId: 'frieren', episodeKey: 'md5-f1'),
        ),
        isNull,
      );
      expect(
        harness.danmakuStore.get(
          const DanmakuBindingKey(mediaCanonicalId: 'frieren', episodeKey: 'md5-f2'),
        )?.isManual,
        isTrue,
      );

      // Even if a manually bound entry has null coverUrl, background inspection
      // MUST NEVER overwrite the manual Bangumi binding.
      final noCoverEp = _entry(
        p.join(dir.path, 'NoCoverShow', '[ANi] Frieren - 01.mkv'),
        episodeKey: 'md5-nocover',
      );
      await harness.history.upsert(noCoverEp);
      await harness.controller.rebindRecentSeriesBangumi(
        noCoverEp,
        const BangumiSubjectCandidate(
          id: 600111,
          name: 'Manual No Cover',
          nameCn: '无封面手动绑定',
          coverUrl: null,
        ),
      );
      harness.requestedKeywords.clear();
      await harness.coordinator.backfillHomeCovers();
      expect(harness.requestedKeywords, isEmpty);
      expect(
        harness.history.findByLocator(noCoverEp.locator)!.bangumiSubjectId,
        600111,
      );

      // Now restore auto-match on Frieren: manual binding is removed, cached
      // Bangumi fields cleared, and background backfill re-scrapes automatically.
      autoMode = 'fixed';
      final restoredOk = await harness.controller.restoreRecentSeriesAutoBangumi(ep2);
      expect(restoredOk, isTrue);
      expect(harness.controller.toastListenable.value?.title, '已恢复自动匹配');
      expect(harness.history.findManualBangumiBindingForEntry(ep2), isNull);

      for (var i = 0; i < 60; i++) {
        if (harness.history.findByLocator(ep2.locator)?.bangumiSubjectId ==
                400602 &&
            harness.downloadedCoverUrls.contains(
              'https://cover.example/400602.jpg',
            )) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(harness.history.findByLocator(ep2.locator)!.bangumiSubjectId, 400602);
      expect(
        harness.history.findByLocator(ep2.locator)!.bangumiChineseTitle,
        '葬送的芙莉莲',
      );
      expect(
        harness.downloadedCoverUrls,
        contains('https://cover.example/400602.jpg'),
      );
    });

    test('searchBangumiAnime never leaks local drive paths', () async {
      final dir = await Directory.systemTemp.createTemp('vela_w2b_privacy_');
      addTearDown(() => dir.delete(recursive: true));
      final harness = _buildHarness(
        tempDir: dir,
        handler: (_) async => _jsonResponse({'data': <Object?>[]}),
      );

      await harness.controller.searchBangumiAnime(
        r'H:\SecretUserFolder\PrivateAnime\[ANi] Frieren - 01 [1080p].mkv',
      );
      expect(harness.requestedKeywords, ['Frieren']);
      expect(harness.requestedKeywords.single, isNot(contains('H:')));
      expect(harness.requestedKeywords.single, isNot(contains('SecretUserFolder')));
    });
  });

  group('VelaPosterCard, EmptyStageHome context menu & BangumiRebindDialog UI', () {
    testWidgets('VelaPosterCard invokes onSecondaryTapUp without triggering onTap or adding card-face buttons', (
      tester,
    ) async {
      var tapped = 0;
      Offset? rightClickPos;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 220,
                child: VelaPosterCard(
                  title: 'Test Anime',
                  subtitle: '第 1 集 · 01:00 / 24:00',
                  onTap: () => tapped++,
                  onSecondaryTapUp: (details) =>
                      rightClickPos = details.globalPosition,
                ),
              ),
            ),
          ),
        ),
      );

      // Zero permanent buttons on card face.
      expect(find.byType(IconButton), findsNothing);
      expect(find.byType(PopupMenuButton), findsNothing);

      final center = tester.getCenter(find.byType(VelaPosterCard));
      await tester.tapAt(center, buttons: kSecondaryMouseButton);
      await tester.pump();

      expect(tapped, 0);
      expect(rightClickPos, isNotNull);
    });

    testWidgets('the shelf menu removes only its selected revision after a SQLite reopen', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final dir = Directory.systemTemp.createTempSync('vela_history_menu_');
      addTearDown(() => dir.delete(recursive: true));
      final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
      final repo = (await tester.runAsync(() => SqliteLibraryRepository.open(data)))!;
      final history = (await tester.runAsync(() async => LocalWatchHistoryStore(repository: repo)))!;
      final client = MockClient((_) async => _jsonResponse({'data': <Object?>[]}));
      addTearDown(client.close);
      final controller = _TestController(historyStore: history,
          bangumiClient: HttpBangumiSearchClient(client: client));
      addTearDown(controller.dispose);
      const locator = 'season/Show 01.mkv';
      RecentWatchEntry revision(int n) => RecentWatchEntry.fromJson({
        ..._entry(locator, subjectId: 42, order: n).toJson(), 'localFileRevision': 'rev$n',
      })!;
      await tester.runAsync(() async {
        await history.upsert(revision(1));
        await history.upsert(revision(2));
        await history.load();
      });
      expect(history.entries, hasLength(2));
      expect(controller.homeShelf.entries.single.localFileRevision, 'rev2');
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: EmptyStageHome(controller: controller))));
      await tester.pumpAndSettle();
      await tester.tapAt(tester.getCenter(find.byKey(const ValueKey(locator))), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('移出最近观看'));
      await tester.pumpAndSettle();
      // The gesture starts the write in FakeAsync. Pump its continuations
      // while the SQLite isolate replies on the real event loop.
      var flushed = false;
      unawaited(history.close().then((_) => repo.close()).then((_) => flushed = true));
      for (var i = 0; !flushed && i < 100; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(flushed, isTrue);
      final rows = await tester.runAsync(() async {
        final reopened = await SqliteLibraryRepository.open(data);
        try {
          return await reopened.readSnapshot((r) => r.watchHistory());
        } finally {
          await reopened.close();
        }
      });
      await tester.pumpAndSettle();
      expect(rows!.map((r) => r.toHistoryRow()), [revision(1).toJson()]);
      expect(controller.homeShelf.entries.single.toJson(), revision(1).toJson());
    });

    testWidgets('EmptyStageHome right-click menu supports remove, missing-file toast, and BangumiRebindDialog flow', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final dir = Directory.systemTemp.createTempSync('vela_w2b_ui_');
      addTearDown(() {
        try {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        } catch (_) {}
      });

      final pendingSearch = Completer<http.Response>();
      var searchCalls = 0;
      final harness = _buildHarness(
        tempDir: dir,
        persistToDisk: false,
        handler: (request) async {
          searchCalls++;
          final kw = _extractKeyword(request);
          if (kw == 'delayed-hang') {
            return pendingSearch.future;
          }
          if (kw == 'Bocchi') {
            return _jsonResponse({
              'data': [
                _subjectJson(328609, 'ぼっち・ざ・ろっく！', '孤独摇滚！'),
              ],
            });
          }
          return _jsonResponse({
            'data': [
              _subjectJson(
                400602,
                '葬送のフリーレン',
                '葬送的芙莉莲',
                coverUrl: 'https://cover.example/400602.jpg',
              ),
              _subjectJson(500001, '葬送のフリーレン 第2期', '葬送的芙莉莲 第二季'),
            ],
          });
        },
      );

      final missingEntry = _entry(
        p.join(dir.path, 'Frieren', '[ANi] Frieren - 01.mkv'),
        episodeKey: 'md5-ui-1',
        subjectId: 111,
        chineseTitle: '旧错误标题',
        order: 2,
      );
      final secondEntry = _entry(
        p.join(dir.path, 'Other', '[ANi] Other - 01.mkv'),
        episodeKey: 'md5-ui-2',
        order: 1,
      );
      await harness.history.upsert(missingEntry);
      await harness.history.upsert(secondEntry);

      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              AppearancePreferences.defaults,
            ),
            child: Scaffold(
              body: Stack(
                children: <Widget>[
                  ListenableBuilder(
                    listenable: harness.controller,
                    builder: (context, _) => EmptyStageHome(
                      controller: harness.controller,
                    ),
                  ),
                  ValueListenableBuilder<VelaToastMessage?>(
                    valueListenable: harness.controller.toastListenable,
                    builder: (context, toast, _) =>
                        VelaLeftSlideToast(toast: toast),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // 1. Right-click card and choose "打开文件所在目录" on missing file -> toast.
      await tester.tapAt(
        tester.getCenter(find.byKey(ValueKey(missingEntry.locator))),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      expect(find.text('修正 Bangumi 匹配'), findsOneWidget);
      expect(find.text('打开文件所在目录'), findsOneWidget);
      expect(find.text('移出最近观看'), findsOneWidget);

      await tester.tap(find.text('打开文件所在目录'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pumpAndSettle();
      expect(harness.controller.toastListenable.value?.title, '文件不存在或已移动');

      // 2. Right-click card and choose "修正 Bangumi 匹配" -> opens BangumiRebindDialog.
      await tester.tapAt(
        tester.getCenter(find.byKey(ValueKey(missingEntry.locator))),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('修正 Bangumi 匹配'));
      await tester.pumpAndSettle();

      expect(find.byType(BangumiRebindDialog), findsOneWidget);
      expect(find.byType(VelaOverlayTransition), findsOneWidget);
      // Prefilled with cleaned title "Frieren" (not wrong title "旧错误标题").
      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller!.text, 'Frieren');
      // Candidate list shows official Chinese title, original title, and ID.
      expect(find.text('葬送的芙莉莲'), findsOneWidget);
      expect(find.text('葬送のフリーレン'), findsOneWidget);
      expect(find.text('Subject #400602'), findsOneWidget);

      // Search with a new keyword via Enter.
      await tester.enterText(find.byType(TextField), 'Bocchi');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(find.text('孤独摇滚！'), findsOneWidget);
      expect(find.text('ぼっち・ざ・ろっく！'), findsOneWidget);

      // Search Frieren again and pick subject #400602.
      await tester.enterText(find.byType(TextField), 'Frieren');
      await tester.tap(find.text('搜索'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('bangumi-candidate-400602')),
      );
      await tester.pumpAndSettle();

      expect(find.byType(BangumiRebindDialog), findsNothing);
      expect(
        harness.history.findByLocator(missingEntry.locator)!.bangumiSubjectId,
        400602,
      );
      // Home card title immediately updated to 葬送的芙莉莲, and toast shown.
      expect(
        find.descendant(
          of: find.byType(VelaPosterCard),
          matching: find.text('葬送的芙莉莲'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(VelaLeftSlideToast),
          matching: find.text('已修正番剧匹配'),
        ),
        findsOneWidget,
      );

      // 3. Re-open dialog and verify Esc closes cleanly (S-01 Esc ladder).
      await tester.tapAt(
        tester.getCenter(find.byKey(ValueKey(missingEntry.locator))),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('修正 Bangumi 匹配'));
      await tester.pumpAndSettle();
      expect(find.byType(BangumiRebindDialog), findsOneWidget);
      expect(find.text('已启用手动剧集绑定'), findsOneWidget);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(BangumiRebindDialog), findsNothing);

      // 4. Re-open dialog, trigger in-flight search, close before it completes ->
      // no setState-after-dispose exception!
      await tester.tapAt(
        tester.getCenter(find.byKey(ValueKey(missingEntry.locator))),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('修正 Bangumi 匹配'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'delayed-hang');
      await tester.tap(find.text('搜索'));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(BangumiRebindDialog), findsNothing);

      pendingSearch.complete(
        _jsonResponse({
          'data': [_subjectJson(777, 'Late', '迟到结果')],
        }),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      // 5. Re-open dialog and click "恢复自动匹配".
      await tester.tapAt(
        tester.getCenter(find.byKey(ValueKey(missingEntry.locator))),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('修正 Bangumi 匹配'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey<String>('bangumi-restore-auto-button')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(BangumiRebindDialog), findsNothing);
      expect(harness.history.findManualBangumiBindingForEntry(missingEntry), isNull);

      // 6. Right-click second card and choose "移出最近观看".
      await tester.tapAt(
        tester.getCenter(find.byKey(ValueKey(secondEntry.locator))),
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('移出最近观看'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey(secondEntry.locator)), findsNothing);
      expect(searchCalls, greaterThan(0));
      expect(tester.takeException(), isNull);
    });
  });
}
