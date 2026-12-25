import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/danmaku/danmaku_layout_engine.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/cover_tint_sampler.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/ui/home_shelf_cover_coordinator.dart';

import 'control_center_ui_test.dart';

final _jpeg = base64Decode(
  '/9j/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB'
  'AQEBAQEBAQEBAQEBAQH/wAALCAABAAEBAREA/8QAJgABAAAAAAAAAAAAAAAAAAAAABABAAAAAAAA'
  'AAAAAAAAAAAAAP/aAAgBAQAAPwA//9k=',
);

class _FakeContext extends Fake implements BuildContext {}

class _TestController extends VelaPlayerController {
  _TestController(LocalWatchHistoryStore history, HttpBangumiSearchClient client)
    : super(
        runtimeConfig: kTestRuntimeConfig,
        historyStore: history,
        bangumiSearchClient: client,
        titleMatcher: BangumiTitleMatcher(
          client: client,
          overrideStore: history,
          minRequestInterval: Duration.zero,
        ),
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
      );

  @override
  bool get mediaVisible => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DanmakuLayoutEngine reverse-audit boundaries', () {
    test('seek backward/forward resets active items, cap counters, and upcoming cursor', () {
      final comments = <DanmakuComment>[
        for (var i = 0; i < 60; i++)
          DanmakuComment(
            id: 'c_$i',
            sourceId: 'src',
            timestamp: Duration(milliseconds: i * 100),
            text: '弹幕 #$i',
            mode: DanmakuMode.scrollRtl,
            colorArgb: 0xFFFFFFFF,
          ),
      ];

      final engine = DanmakuLayoutEngine(
        comments: comments,
        canvasWidth: 1920,
        canvasHeight: 1080,
        measureWidth: (text, fontSize) => text.length * fontSize * 0.6,
        maxScreenDanmaku: 10,
      );

      // Advance forward to fill active cap.
      final activeForward = engine.advance(const Duration(seconds: 3));
      expect(activeForward.length, 10);

      // Consume upcoming ahead of 3s.
      final prewarmed = engine.upcoming(const Duration(seconds: 4)).toList();
      expect(prewarmed.first.id, 'c_31');

      // Seek backward to 200ms: active items & non-self cap must reset cleanly,
      // and upcoming cursor must jump back as well.
      final activeAfterBackSeek = engine.advance(
        const Duration(milliseconds: 200),
        seek: true,
      );
      expect(activeAfterBackSeek.map((e) => e.comment.id), ['c_0', 'c_1', 'c_2']);
      final upcomingAfterBackSeek = engine
          .upcoming(const Duration(milliseconds: 500))
          .map((e) => e.id)
          .toList();
      expect(upcomingAfterBackSeek, ['c_3', 'c_4', 'c_5']);

      // Implicit backward seek (negative delta without seek flag) also resets.
      final implicitBack = engine.advance(const Duration(milliseconds: 100));
      expect(implicitBack.map((e) => e.comment.id), ['c_0', 'c_1']);
    });
  });

  group('Cover cache external deletion recovery (red-green)', () {
    test('HomeShelfCoverCoordinator, RecentThumbCache, and CoverTintSampler recover after external deletion', () async {
      final sandbox = await Directory.systemTemp.createTemp('vela_w2c_cover_');
      addTearDown(() => sandbox.delete(recursive: true));
      final dataDir = VelaDataDir.resolve({'LOCALAPPDATA': sandbox.path});

      const coverUrl = 'https://cover.example/400602.jpg';
      final coverKey = deriveThumbnailCacheKey(coverUrl);
      var downloads = 0;

      final coverClient = MockClient((_) async {
        downloads++;
        return http.Response.bytes(_jpeg, 200, headers: {'content-type': 'image/jpeg'});
      });
      final searchClient = MockClient((_) async => http.Response('{"data":[]}', 200));

      final cache = RecentThumbCache(dataDir: dataDir, coverClient: coverClient);
      final history = LocalWatchHistoryStore(persistToDisk: false);
      await history.upsert(
        RecentWatchEntry(
          locator: 'Frieren - 01.mkv',
          displayTitle: 'Frieren - 01.mkv',
          episodeKey: 'ep-1',
          lastPosition: const Duration(minutes: 2),
          duration: const Duration(minutes: 24),
          lastOpenedAt: DateTime.utc(2026, 1, 1),
          bangumiSubjectId: 400602,
          bangumiChineseTitle: '葬送的芙莉莲',
          bangumiCoverUrl: coverUrl,
        ),
      );

      final httpSearch = HttpBangumiSearchClient(client: searchClient);
      final controller = _TestController(history, httpSearch);
      addTearDown(controller.dispose);
      addTearDown(searchClient.close);
      addTearDown(coverClient.close);

      final coordinator = HomeShelfCoverCoordinator(
        readController: () => controller,
        readCache: () => cache,
        readLibmpvPath: () => null,
        readContext: _FakeContext.new,
        isMounted: () => true,
      );
      addTearDown(coordinator.dispose);

      // 1. Initial backfill caches the cover on disk and publishes it.
      await coordinator.backfillHomeCovers();
      final cachedFile = coordinator.thumbnails.value['bgm_$coverKey'];
      expect(cachedFile, isNotNull);
      expect(cachedFile!.existsSync(), isTrue);
      expect(downloads, 1);

      // 2. Externally delete the cached cover file on disk.
      await cachedFile.delete();
      expect(cachedFile.existsSync(), isFalse);

      // 3. Re-running backfillHomeCovers must detect the missing file,
      // invalidate stale memory cache, and re-download the cover.
      await coordinator.backfillHomeCovers();
      final recoveredFile = coordinator.thumbnails.value['bgm_$coverKey'];
      expect(recoveredFile, isNotNull);
      expect(recoveredFile!.existsSync(), isTrue);
      expect(downloads, 2);

      // 4. CoverTintSampler also drops stale entry when file is deleted.
      final pngFile = File(p.join(sandbox.path, 'tint_test.png'));
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(const ui.Color(0xFFC54926), ui.BlendMode.src);
      final picture = recorder.endRecording();
      final image = await picture.toImage(32, 32);
      final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      await pngFile.writeAsBytes(
        png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
      image.dispose();
      picture.dispose();

      final sampler = CoverTintSampler(capacity: 8);
      expect(await sampler.sample(pngFile), isNotNull);
      await pngFile.delete();
      expect(await sampler.sample(pngFile), isNull);
    });
  });
}
