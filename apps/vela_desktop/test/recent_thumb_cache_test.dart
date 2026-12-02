import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';
import 'package:vela_desktop/src/ui/vela_startup_splash.dart';

import 'control_center_ui_test.dart';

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
    final key = latest.thumbnailSourceKey;
    await Future.wait([
      store.updateRecentMetadata(
        latest.locator,
        expectedThumbnailSourceKey: key,
        thumbnailKey: key,
        bangumiSubjectId: 42,
        bangumiChineseTitle: '葬送的芙莉莲',
      ),
      store.upsert(latest),
    ]);

    final reloaded = LocalWatchHistoryStore(stateFilePath: historyPath);
    await reloaded.load();
    final entry = reloaded.seriesEntries.single;
    expect(entry.homeTitle, '葬送的芙莉莲');
    expect(entry.bangumiSubjectId, 42);
    expect(entry.thumbnailKey, key);
    expect(entry.lastOpenedAt, latest.lastOpenedAt);
    expect(reloaded.entries, hasLength(2));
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

  testWidgets('splash precaches up to eight files before home reveal', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final cache = _RecordingCache(dataDir);
    await tester.runAsync(() async {
      await controller.initialize();
      await covers.create(recursive: true);
      for (var i = 1; i <= 9; i++) {
        final key = deriveThumbnailCacheKey('cover $i');
        if (i != 8) {
          final file = File(p.join(covers.path, '$key.jpg'));
          await file.writeAsBytes(i == 7 ? [255, 216, 0, 255, 217] : _jpeg);
        }
        await controller.historyStore.upsert(_episode('Show $i', i, thumbnailKey: key));
      }
    });
    await tester.binding.setSurfaceSize(const Size(900, 600));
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
    final validKeys = [2, 3, 4, 5, 6, 9]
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
    expect(images, findsNWidgets(6));
    for (final image in tester.widgetList<Image>(images)) {
      expect(image.gaplessPlayback, isTrue);
      expect(PaintingBinding.instance.imageCache.containsKey(image.image), isTrue);
    }
    final firstFrame = tester.widgetList<RawImage>(find.descendant(
      of: images,
      matching: find.byType(RawImage),
    ));
    expect(firstFrame, hasLength(6));
    expect(firstFrame.every((image) => image.image != null), isTrue);
    expect(find.byKey(const ValueKey<String>('recent-cover-placeholder')), findsNWidgets(2));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}

class _RecordingCache extends RecentThumbCache {
  _RecordingCache(VelaDataDir dataDir) : super(dataDir: dataDir);

  final prepared = Completer<Map<String, File>>();

  @override
  Future<Map<String, File>> precacheTopEntries(
    BuildContext context,
    Iterable<RecentWatchEntry> entries, {
    Duration timeout = const Duration(milliseconds: 450),
  }) async {
    final images = await super.precacheTopEntries(context, entries, timeout: timeout);
    prepared.complete(images);
    return images;
  }
}
