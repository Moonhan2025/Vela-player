import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';
import 'package:vela_desktop/src/ui/vela_startup_splash.dart';

import 'control_center_ui_test.dart';

const _coverUrl = 'https://images.example/frieren.jpg';

// A 1×1 baseline grayscale JPEG. Production dimensions are set by libmpv.
final _jpeg = base64Decode(
  '/9j/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB'
  'AQEBAQEBAQEBAQEBAQH/wAALCAABAAEBAREA/8QAJgABAAAAAAAAAAAAAAAAAAAAABABAAAAAAAA'
  'AAAAAAAAAAAAAP/aAAgBAQAAPwA//9k=',
);

RecentWatchEntry _episode(
  String title,
  int episode, {
  int? subjectId,
  String? chinese,
  String? thumbnailKey,
}) => RecentWatchEntry(
  locator: p.join('videos', '$title EP$episode.mkv'),
  displayTitle: '$title EP$episode.mkv',
  episodeKey: '$title-$episode',
  lastPosition: const Duration(minutes: 4),
  duration: const Duration(minutes: 24),
  lastOpenedAt: DateTime.utc(2026, 1, 1, 0, episode),
  bangumiSubjectId: subjectId,
  bangumiChineseTitle: chinese,
  thumbnailKey: thumbnailKey,
);

void main() {
  late Directory sandbox;
  late VelaDataDir dataDir;
  late Directory covers;

  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('vela_recent_covers_');
    dataDir = VelaDataDir.resolve({'LOCALAPPDATA': sandbox.path});
    covers = Directory(dataDir.child('thumbs'));
  });

  tearDown(() async {
    await sandbox.delete(recursive: true);
  });

  test('publishes one complete JPEG through a same-directory .tmp file', () async {
    final cache = RecentThumbCache(dataDir: dataDir);
    final key = deriveThumbnailCacheKey('episode one');
    final target = File(p.join(covers.path, '$key.jpg'));
    final started = Completer<void>();
    final proceed = Completer<void>();
    var calls = 0;

    final store = cache.store(key, (path) async {
      calls++;
      expect(p.dirname(path), covers.path);
      expect(path, endsWith('.tmp'));
      await File(path).writeAsBytes(_jpeg);
      started.complete();
      await proceed.future;
      return true;
    });
    await started.future;
    expect(await target.exists(), isFalse);
    final duplicate = cache.store(key, (_) async {
      calls++;
      return false;
    });
    proceed.complete();
    expect((await store)?.path, target.path);
    expect((await duplicate)?.path, target.path);
    expect(await target.readAsBytes(), _jpeg);
    expect(await covers.list().map((e) => e.path).toList(), [target.path]);
    expect(calls, 1);

    final failedKey = deriveThumbnailCacheKey('failed episode');
    expect(await cache.store(failedKey, (path) async {
      await File(path).writeAsString('partial output');
      return true;
    }), isNull);
    expect(await cache.store('../escape', (_) async => throw StateError('write')), isNull);
    expect(await covers.list().map((e) => e.path).toList(), [target.path]);
  });

  test('evicts the least recently used JPEG only', () async {
    final cache = RecentThumbCache(dataDir: dataDir, maxEntries: 8);
    final keys = List.generate(9, (i) => deriveThumbnailCacheKey('episode $i'));
    for (var i = 0; i < keys.length; i++) {
      final file = await cache.store(keys[i], (path) async {
        await File(path).writeAsBytes(_jpeg);
        return true;
      });
      expect(file, isNotNull);
      await file!.setLastModified(DateTime.utc(2026, 1, 1, 0, i));
    }
    expect(await File(p.join(covers.path, '${keys.first}.jpg')).exists(), isFalse);
    expect(await covers.list().length, 8);
  });

  test('deduplicates cover requests and reuses complete files across cache instances', () async {
    final response = Completer<http.Response>();
    final started = Completer<void>();
    var requests = 0;
    final client = MockClient((request) {
      expect(request.url.toString(), _coverUrl);
      requests++;
      started.complete();
      return response.future;
    });
    final cache = RecentThumbCache(dataDir: dataDir, coverClient: client);
    final key = deriveThumbnailCacheKey(_coverUrl);
    final target = File(p.join(covers.path, 'bgm_$key.jpg'));
    final first = cache.ensureRemoteCover(key, _coverUrl);
    await started.future;
    final second = cache.ensureRemoteCover(key, _coverUrl);
    expect(await target.exists(), isFalse);
    response.complete(http.Response.bytes(_jpeg, 200));
    expect((await first)?.path, target.path);
    expect((await second)?.path, target.path);

    final fresh = RecentThumbCache(dataDir: dataDir, coverClient: client);
    expect((await fresh.ensureRemoteCover(key, _coverUrl))?.path, target.path);
    expect(await target.readAsBytes(), _jpeg);
    expect(await covers.list().map((file) => file.path).toList(), [target.path]);
    expect(requests, 1);
  });

  test('rejects 404, HTML, empty, invalid, offline and timed-out covers', () async {
    final handlers = <Future<http.Response> Function()>[
      () async => http.Response('<html>404</html>', 404),
      () async => http.Response('<html>access denied</html>', 200),
      () async => http.Response('', 200),
      () async => http.Response.bytes([255, 216, 0, 255, 217], 200),
      () async => throw http.ClientException('offline'),
      () => Completer<http.Response>().future,
    ];
    for (var i = 0; i < handlers.length; i++) {
      var requests = 0;
      final cache = RecentThumbCache(
        dataDir: dataDir,
        coverTimeout: const Duration(milliseconds: 100),
        coverClient: MockClient((_) {
          requests++;
          return handlers[i]();
        }),
      );
      final url = '$_coverUrl?case=$i';
      final key = deriveThumbnailCacheKey(url);
      expect(await cache.ensureRemoteCover(key, url), isNull, reason: url);
      expect(await cache.ensureRemoteCover(key, url), isNull, reason: url);
      expect(requests, 1, reason: url);
    }
    expect(await covers.list().toList(), isEmpty);
  });

  test('loads legacy entries and keeps recent metadata through progress writes', () async {
    final historyPath = dataDir.child('vela_state.json');
    final historyFile = File(historyPath);
    await historyFile.parent.create(recursive: true);
    final first = _episode('Frieren', 1);
    final latest = _episode('Frieren', 2);
    await historyFile.writeAsString(jsonEncode({
      'recent': [first.toJson(), latest.toJson()],
    }));
    final store = LocalWatchHistoryStore(stateFilePath: historyPath);
    await store.load();
    expect(store.seriesEntries.single.locator, latest.locator);
    expect(store.findByLocator(first.locator)?.lastPosition, first.lastPosition);
    expect(store.findByLocator(first.locator)?.thumbnailKey, isNull);
    expect(store.findByLocator(first.locator)?.bangumiCoverUrl, isNull);
    final key = latest.thumbnailSourceKey;
    await Future.wait([
      store.updateRecentMetadata(
        latest.locator,
        expectedThumbnailSourceKey: key,
        thumbnailKey: key,
        bangumiSubjectId: 42,
        bangumiChineseTitle: '葬送的芙莉莲',
        bangumiCoverUrl: _coverUrl,
      ),
      store.upsert(latest),
    ]);

    final reloaded = LocalWatchHistoryStore(stateFilePath: historyPath);
    await reloaded.load();
    final entry = reloaded.seriesEntries.single;
    expect(entry.homeTitle, '葬送的芙莉莲');
    expect(entry.bangumiSubjectId, 42);
    expect(entry.bangumiCoverUrl, _coverUrl);
    expect(entry.thumbnailKey, key);
    expect(entry.lastOpenedAt, latest.lastOpenedAt);
    expect(reloaded.entries, hasLength(2));
  });

  testWidgets('home backfills covers, keeps unmatched frames and reopens cached covers offline', (tester) async {
    final historyPath = dataDir.child('vela_state.json');
    final offlineKey = deriveThumbnailCacheKey('unmatched frame');
    final frieren = _episode('Frieren', 1);
    final unmatched = _episode('4k60', 2, thumbnailKey: offlineKey);
    final broken = _episode('Missing Cover', 3, thumbnailKey: offlineKey);
    const brokenUrl = 'https://images.example/404.jpg';
    final searchQueries = <String>[];
    var downloads = 0;
    var failedDownloads = 0;
    final searchClient = MockClient((request) async {
      final body = jsonDecode(request.body) as Map<String, Object?>;
      final keyword = body['keyword'] as String;
      searchQueries.add(keyword);
      return http.Response(jsonEncode({
        'data': [
          if (keyword == 'Frieren')
            {'id': 42, 'name': 'Frieren', 'name_cn': 'Frieren', 'images': {'common': _coverUrl}},
          if (keyword == 'Missing Cover')
            {'id': 43, 'name': keyword, 'name_cn': keyword, 'images': {'common': brokenUrl}},
        ],
      }), 200);
    });
    final coverClient = MockClient((request) async {
      if (request.url.toString() == brokenUrl) {
        failedDownloads++;
        return http.Response('<html>404</html>', 404);
      }
      downloads++;
      return http.Response.bytes(_jpeg, 200);
    });
    VelaPlayerController createController() => VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: ControlCenterFakePlayerBackend(),
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: LocalWatchHistoryStore(stateFilePath: historyPath),
      titleMatcher: BangumiTitleMatcher(
        client: HttpBangumiSearchClient(client: searchClient),
        minRequestInterval: Duration.zero,
      ),
    );

    await tester.runAsync(() async {
      final store = LocalWatchHistoryStore(stateFilePath: historyPath);
      await store.upsert(frieren);
      await store.upsert(unmatched);
      await store.upsert(broken);
      await RecentThumbCache(dataDir: dataDir).store(offlineKey, (path) async {
        await File(path).writeAsBytes(_jpeg);
        return true;
      });
    });
    await tester.binding.setSurfaceSize(const Size(900, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    for (var launch = 0; launch < 2; launch++) {
      final controller = createController();
      final cache = _RecordingCache(dataDir, coverClient: coverClient);
      addTearDown(controller.dispose);
      await tester.pumpWidget(MaterialApp(home: VelaShellPage(
        controller: controller,
        recentThumbCache: cache,
      )));
      final homeImages = find.descendant(
        of: find.byType(EmptyStageHome), matching: find.byType(Image),
      );
      for (var i = 0; i < 100; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 20));
        if (homeImages.evaluate().length == 3 &&
            failedDownloads == launch + 1 &&
            find.byType(VelaStartupSplash).evaluate().isEmpty) {
          break;
        }
      }
      expect(homeImages, findsNWidgets(3));
      final images = tester.widgetList<Image>(homeImages);
      final official = images.singleWhere((image) => image.alignment == Alignment.topCenter);
      expect(official.fit, BoxFit.cover);
      expect((official.image as FileImage).file.path, endsWith('bgm_${deriveThumbnailCacheKey(_coverUrl)}.jpg'));
      expect(images.where((image) =>
        (image.image as FileImage).file.path.endsWith('$offlineKey.jpg'),
      ), hasLength(2));
      expect(controller.recentEntryForLocator(frieren.locator)?.bangumiCoverUrl, _coverUrl);
      expect(controller.recentEntryForLocator(broken.locator)?.bangumiCoverUrl, brokenUrl);
      expect(File(p.join(covers.path, 'bgm_${deriveThumbnailCacheKey(brokenUrl)}.jpg')).existsSync(), isFalse);
      expect(downloads, 1);
      expect(searchQueries.where((query) => query == 'Frieren'), hasLength(1));
      await tester.pumpWidget(const SizedBox());
      await cache.drain(tester);
    }
  });

  testWidgets('shows the latest episode per series and prefers Chinese titles', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await controller.historyStore.upsert(_episode('Frieren', 1, subjectId: 42));
    await controller.historyStore.upsert(_episode(
      'Frieren', 2, subjectId: 42, chinese: ' 葬送的芙莉莲 ',
    ));
    await controller.historyStore.upsert(_episode('Another Show', 3));
    await tester.binding.setSurfaceSize(const Size(600, 480));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: EmptyStageHome(controller: controller)),
    ));
    expect(find.text('葬送的芙莉莲'), findsOneWidget);
    expect(find.text('Frieren'), findsNothing);
    expect(find.text('Another Show'), findsOneWidget);
    expect(find.text('第 2 集 · 04:00 / 24:00'), findsOneWidget);
    expect(find.textContaining('第 1 集'), findsNothing);
    expect(find.byKey(const ValueKey<String>('recent-cover-placeholder')), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('splash precaches up to ten files before home reveal', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final cache = _RecordingCache(dataDir);
    await tester.runAsync(() async {
      await controller.initialize();
      await covers.create(recursive: true);
      for (var i = 1; i <= 11; i++) {
        final key = deriveThumbnailCacheKey('cover $i');
        if (i != 8) {
          final file = File(p.join(covers.path, '$key.jpg'));
          await file.writeAsBytes(i == 7 ? [255, 216, 0, 255, 217] : _jpeg);
        }
        await controller.historyStore.upsert(_episode('Show $i', i, thumbnailKey: key));
      }
    });
    await tester.binding.setSurfaceSize(const Size(1440, 900));
    await tester.pumpWidget(MaterialApp(home: VelaShellPage(
      controller: controller,
      recentThumbCache: cache,
    )));
    expect(find.byType(VelaStartupSplash), findsOneWidget);
    for (var i = 0; i < 100 && !cache.prepared.isCompleted; i++) {
      // Allow real disk/codec work while the splash clock stays paused.
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(cache.prepared.isCompleted, isTrue);
    final warmed = await cache.prepared.future;
    final validKeys = [2, 3, 4, 5, 6, 9, 10, 11]
        .map((i) => deriveThumbnailCacheKey('cover $i'));
    expect(warmed.keys, unorderedEquals(validKeys));
    for (var i = 0; i < 10 && find.byType(VelaStartupSplash).evaluate().isNotEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(find.byType(VelaStartupSplash), findsNothing);
    final images = find.descendant(
      of: find.byType(EmptyStageHome),
      matching: find.byType(Image),
    );
    expect(images, findsNWidgets(8));
    for (final image in tester.widgetList<Image>(images)) {
      expect(image.gaplessPlayback, isTrue);
      expect(PaintingBinding.instance.imageCache.containsKey(image.image), isTrue);
    }
    final firstFrame = tester.widgetList<RawImage>(find.descendant(
      of: images,
      matching: find.byType(RawImage),
    ));
    expect(firstFrame, hasLength(8));
    expect(firstFrame.every((image) => image.image != null), isTrue);
    expect(find.byKey(const ValueKey<String>('recent-cover-placeholder')), findsNWidgets(2));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await cache.drain(tester);
  });

  testWidgets(
    'persists and downloads a playback match that precedes its history entry',
    (tester) async {
      final historyStore = _CountingHistoryStore();
      final mediaPath = p.join('videos', 'Koori no Jouheki - 17.mkv');
      var downloads = 0;
      final cache = _RecordingCache(
        dataDir,
        coverClient: MockClient((_) async {
          downloads++;
          return http.Response.bytes(_jpeg, 200);
        }),
      );
      final controller = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: historyStore,
      );
      addTearDown(controller.dispose);
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.binding.setSurfaceSize(const Size(900, 600));
      await tester.pumpWidget(
        MaterialApp(
          home: VelaShellPage(
            controller: controller,
            startupArgs: const <String>['skip'],
            recentThumbCache: cache,
          ),
        ),
      );
      await tester.pump();

      await controller.openMediaItem(
        MediaItem(
          id: mediaPath,
          providerId: 'fake',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Koori no Jouheki - 17.mkv',
          locator: mediaPath,
        ),
        showToast: false,
      );
      await tester.pump(const Duration(milliseconds: 50));

      // Remove the history entry so we reproduce displayInfo arriving before
      // historyStore has persisted the entry, then re-insert and notify/close.
      await historyStore.remove(mediaPath);
      expect(controller.recentEntryForLocator(mediaPath), isNull);

      final normalizedKey = mediaPath.replaceAll('\\', '/').toLowerCase();
      final infoNotifier =
          controller.displayInfoListenable
              as ValueNotifier<Map<String, MediaDisplayInfo>>;
      infoNotifier.value = <String, MediaDisplayInfo>{
        ...infoNotifier.value,
        normalizedKey: const MediaDisplayInfo(
          identityKey: 'koori|17',
          primaryTitle: '冰之城墙',
          originalFileName: 'Koori no Jouheki - 17.mkv',
          source: DisplayTitleSource.bangumiMatched,
          bangumiSubjectId: 512345,
          coverUrl: _coverUrl,
        ),
      };
      await tester.pump();
      expect(historyStore.metadataUpdateCalls, 0);

      // Now historyStore receives the entry and playback closes (notifies shell).
      await historyStore.upsert(
        RecentWatchEntry(
          locator: mediaPath,
          displayTitle: 'Koori no Jouheki - 17.mkv',
          episodeKey: 'koori|17',
          lastPosition: const Duration(seconds: 15),
          duration: const Duration(minutes: 24),
          lastOpenedAt: DateTime.utc(2026, 12, 2),
        ),
      );
      await controller.closeCurrentMedia();
      await tester.pump();

      final savedEntry = controller.recentEntryForLocator(mediaPath);
      expect(savedEntry?.bangumiChineseTitle, '冰之城墙');
      expect(savedEntry?.bangumiSubjectId, 512345);
      expect(savedEntry?.bangumiCoverUrl, _coverUrl);
      expect(historyStore.metadataUpdateCalls, 1);

      // Repeated notifications when metadata already matches skip extra writes.
      infoNotifier.value = <String, MediaDisplayInfo>{
        ...infoNotifier.value,
        'koori|17': const MediaDisplayInfo(
          identityKey: 'koori|17',
          primaryTitle: '冰之城墙',
          originalFileName: 'Koori no Jouheki - 17.mkv',
          source: DisplayTitleSource.bangumiMatched,
          bangumiSubjectId: 512345,
        ),
      };
      await tester.pump();
      expect(historyStore.metadataUpdateCalls, 1);

      final file = File(p.join(covers.path, 'bgm_${deriveThumbnailCacheKey(_coverUrl)}.jpg'));
      for (var attempt = 0; attempt < 100 && !file.existsSync(); attempt++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
      }
      expect(file.readAsBytesSync(), _jpeg);
      expect(downloads, 1);

      await tester.pumpWidget(const SizedBox());
      await cache.drain(tester);
    },
  );
}

class _CountingHistoryStore extends LocalWatchHistoryStore {
  _CountingHistoryStore() : super(persistToDisk: false);

  int metadataUpdateCalls = 0;

  @override
  Future<void> updateRecentMetadata(
    String locator, {
    String? expectedThumbnailSourceKey,
    int? bangumiSubjectId,
    String? bangumiChineseTitle,
    String? bangumiCoverUrl,
    String? thumbnailKey,
    String? seriesKey,
    int? episodeNumber,
  }) {
    metadataUpdateCalls++;
    return super.updateRecentMetadata(
      locator,
      expectedThumbnailSourceKey: expectedThumbnailSourceKey,
      bangumiSubjectId: bangumiSubjectId,
      bangumiChineseTitle: bangumiChineseTitle,
      bangumiCoverUrl: bangumiCoverUrl,
      thumbnailKey: thumbnailKey,
      seriesKey: seriesKey,
      episodeNumber: episodeNumber,
    );
  }
}

class _RecordingCache extends RecentThumbCache {
  _RecordingCache(VelaDataDir dataDir, {super.coverClient})
      : super(dataDir: dataDir);

  final prepared = Completer<Map<String, File>>();
  int _pending = 0;

  Future<void> drain(WidgetTester tester) async {
    for (var attempt = 0; attempt < 100 && _pending != 0; attempt++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(_pending, 0);
  }

  @override
  Future<File?> ensureRemoteCover(String key, String coverUrl) async {
    _pending++;
    try {
      return await super.ensureRemoteCover(key, coverUrl);
    } finally {
      _pending--;
    }
  }

  @override
  Future<Map<String, File>> precacheTopEntries(
    BuildContext context,
    Iterable<RecentWatchEntry> entries, {
    Duration? timeout = const Duration(milliseconds: 450),
  }) async {
    _pending++;
    try {
      final images = await super.precacheTopEntries(context, entries, timeout: timeout);
      if (!prepared.isCompleted) prepared.complete(images);
      return images;
    } finally {
      _pending--;
    }
  }
}
