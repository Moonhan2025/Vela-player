import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/episodes.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail/episode_still_batch.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

Finder card(int n) => find.byKey(ValueKey('work-detail-chapter-e$n'));

void main() {
  testWidgets(
    'missing still keeps grid clickable without duplicating the poster',
    (t) async {
      await t.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final plays = <WorkPlayRequest>[];
      await t.pumpWidget(
        MaterialApp(
          home: WorkDetailView(
            onPlayChapter: plays.add,
            model: WorkDetailViewModel(
              workId: 'series',
              title: 'Series',
              posterUrl: 'https://example.test/poster.jpg',
              seasons: [
                WorkSeasonViewData(
                  seasonKey: 'first',
                  label: 'First',
                  chapters: [
                    for (var i = 1; i <= 13; i++)
                      WorkChapterViewData(
                        chapterKey: 'e$i',
                        title: 'Episode $i',
                        episodeNumber: i,
                        sources: const [
                          WorkPlaySourceViewData(
                            sourceId: 'local',
                            displayName: 'Local',
                            isLocal: true,
                          ),
                        ],
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      await t.tap(card(1));
      expect(plays.single.chapterKey, 'e1');
      expect(
        find.descendant(of: card(1), matching: find.byType(StreamCoverImage)),
        findsNothing,
      );
      expect(find.byType(EpisodeStillBatch), findsOneWidget);
      expect(
        find.descendant(
          of: card(1),
          matching: find.byIcon(Icons.image_not_supported_outlined),
        ),
        findsOneWidget,
      );
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  group('detail host', () {
    late Directory root;
    late StreamCoverCache cache;
    late ui.Image frame;
    final decoded = <(int, int), Completer<ImageInfo>>{};
    final plays = <WorkPlayRequest>[];
    String url(int i) => 'https://image.tmdb.org/t/p/w500/grid-$i.png';
    setUp(() async {
      decoded.clear();
      plays.clear();
      root = Directory.systemTemp.createTempSync('detail-grid-');
      final old = StreamCoverCache.instance;
      cache = StreamCoverCache.instance = StreamCoverCache(
        dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
        clientFactory: () async =>
            throw StateError('Unexpected network request'),
      );
      frame = await createTestImage(width: 160, height: 90);
      addTearDown(() async {
        StreamCoverCache.instance = old;
        cache.close();
        frame.dispose();
        await root.delete(recursive: true);
      });
    });

    Future<void> prepare(
      WidgetTester t,
      Iterable<int> ids, {
      int width = 237,
    }) async {
      await t.runAsync(() async {
        final dir = Directory(cache.dataDir!.child('stream_covers'))
          ..createSync(recursive: true);
        final png = (await frame.toByteData(format: ui.ImageByteFormat.png))!
            .buffer
            .asUint8List();
        for (final i in ids) {
          final file = File.fromUri(
            dir.uri.resolve('${deriveThumbnailCacheKey(url(i))}.jpg'),
          );
          file.writeAsBytesSync(png);
          expect((await cache.resolve(url(i), still: true))?.path, file.path);
        }
      });
      for (final i in ids) {
        final key = await ResizeImage(
          FileImage(cache.peek(url(i))!),
          width: width,
        ).obtainKey(ImageConfiguration.empty);
        final next = decoded[(i, width)] = Completer<ImageInfo>();
        imageCache.putIfAbsent(
          key,
          () => OneFrameImageStreamCompleter(next.future),
        );
        addTearDown(() => imageCache.evict(key));
      }
    }

    void arrive(int i, {int width = 237}) =>
        decoded[(i, width)]!.complete(ImageInfo(image: frame.clone()));
    Future<void> tick(WidgetTester t, [int ms = 0]) async {
      await t.pump(Duration(milliseconds: ms));
      await t.pump();
    }

    Future<void> show(
      WidgetTester t,
      int count, {
      int first = 1,
      int offset = 0,
      int generation = 1,
      String scope = 'A',
      int specials = 0,
      Set<int>? mapped,
      double height = 1200,
      double dpr = 1,
    }) async {
      t.view.devicePixelRatio = dpr;
      t.view.physicalSize = Size(1280 * dpr, height * dpr);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      final seasons = applyStreamEpisodeStills(
        [
          WorkSeasonViewData(
            seasonKey: 's2',
            label: 'Season 2',
            chapters: [
              for (var i = 1; i <= count + specials; i++)
                WorkChapterViewData(
                  chapterKey: 'e$i',
                  title: 'Episode $i',
                  episodeNumber: i,
                  seasonNumber: 2,
                  kind: i > count
                      ? WorkChapterKind.special
                      : WorkChapterKind.main,
                  sources: const [
                    WorkPlaySourceViewData(
                      sourceId: 'stream-rule:r:1',
                      displayName: 'Stream',
                    ),
                  ],
                ),
            ],
          ),
        ],
        {
          for (var i = 1; i <= count + specials; i++)
            if (mapped == null || mapped.contains(i)) i: url(offset + i),
        },
        targetSeason: 2,
      );
      await t.pumpWidget(
        MaterialApp(
          home: WorkDetailView(
            model: WorkDetailViewModel(
              workId: 'series',
              title: 'Series',
              networkScope: (1, 1, scope, 0, 0),
              generation: generation,
              seasons: seasons,
              selectedChapterKey: 'e$first',
            ),
            onPlayChapter: plays.add,
          ),
        ),
      );
    }

    final batch = find.byType(EpisodeStillBatch);
    final raw = find.descendant(of: batch, matching: find.byType(RawImage));
    final fade = find.descendant(
      of: batch,
      matching: find.byWidgetPredicate(
        (w) => w is FadeTransition && w.child is RawImage,
      ),
    );
    Future<void> close(WidgetTester t) => t.pumpWidget(const SizedBox.shrink());

    testWidgets('deadline releases visible local fallback exactly once', (
      t,
    ) async {
      await prepare(t, [1, 2]);
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 1200);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      final reads = <String>[];
      await t.pumpWidget(
        MaterialApp(
          home: WorkDetailView(
            resolveLocalFrame: (chapter, source, current) async {
              reads.add(current() ? chapter.chapterKey : 'stale');
              return null;
            },
            onPlayChapter: plays.add,
            model: WorkDetailViewModel(
              workId: 'series',
              title: 'Series',
              seasons: [
                WorkSeasonViewData(
                  seasonKey: 'first',
                  label: 'First',
                  chapters: [
                    for (var i = 1; i <= 2; i++)
                      WorkChapterViewData(
                        chapterKey: 'e$i',
                        title: 'Episode $i',
                        stillUrl: url(i),
                        episodeNumber: i,
                        sources: const [
                          WorkPlaySourceViewData(
                            sourceId: 'local',
                            displayName: 'Local',
                            isLocal: true,
                          ),
                        ],
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      arrive(2);
      await tick(t, 2499);
      expect(reads, isEmpty);
      await tick(t, 1);
      expect(reads, ['e1']);
      arrive(1);
      await tick(t);
      await tick(t, 1000);
      expect(raw, findsNWidgets(2));
      expect(reads, ['e1']);
      await t.tap(card(1));
      expect(plays.single.chapterKey, 'e1');
      await close(t);
    });

    testWidgets(
      'stream mapping, 13 simultaneous stills, two extras, immediate tap and hot return',
      (t) async {
        await prepare(t, Iterable.generate(13, (i) => i + 1));
        await show(t, 13, specials: 2);
        final b = t.widget<EpisodeStillBatch>(batch);
        expect(b.pixelWidth, t.getSize(card(1)).width.ceil());
        expect(b.chapters.last.stillUrl, isNull);
        final before = t.getRect(card(1));
        await t.tap(card(1));
        expect(plays.single.chapterKey, 'e1');
        for (final i in [2, 1, 4, 5, 6, 7, 3, 9, 12, 13, 8, 11]) {
          arrive(i);
          await tick(t, 60);
          expect(raw, findsNothing);
        }
        arrive(10);
        await tick(t);
        expect(raw, findsNWidgets(13));
        expect(t.getRect(card(1)), before);
        expect(fade, findsNWidgets(13));
        expect(
          t.widgetList<FadeTransition>(fade).map((w) => w.opacity).toSet(),
          hasLength(1),
        );
        await close(t);
        await show(t, 13, specials: 2);
        expect(raw, findsNWidgets(13));
        expect(fade, findsNothing);
        await close(t);
      },
    );

    testWidgets('scope A B A, deadline, DPR change and list detach', (t) async {
      await prepare(t, [1, 2, 3, 4, 5, 6]);
      await prepare(t, [5, 6], width: 474);
      await show(t, 2);
      final initial = t.widget<EpisodeStillBatch>(batch).scope;
      await show(t, 2, offset: 2, scope: 'B');
      expect(t.widget<EpisodeStillBatch>(batch).scope, isNot(initial));
      await show(t, 2, offset: 4, generation: 2);
      expect(t.widget<EpisodeStillBatch>(batch).scope, isNot(initial));
      for (final i in [3, 4, 2, 1, 5]) {
        arrive(i);
      }
      await tick(t, 2499);
      expect(raw, findsNothing);
      await tick(t, 1);
      expect(raw, findsOneWidget);
      arrive(6);
      await tick(t);
      expect(raw, findsOneWidget);
      await show(t, 2, offset: 4, generation: 2, dpr: 2);
      expect(t.widget<EpisodeStillBatch>(batch).pixelWidth, 474);
      expect(raw, findsNothing);
      arrive(5, width: 474);
      await tick(t);
      expect(raw, findsNothing);
      await t.tap(find.byKey(const ValueKey('work-detail-view-list')));
      await tick(t);
      expect(batch, findsNothing);
      arrive(6, width: 474);
      await tick(t);
      expect(find.byType(SliverList), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('work-detail-view-grid')));
      await tick(t);
      expect(raw, findsNWidgets(2));
      expect(fade, findsNothing);
      await close(t);
    });

    testWidgets('sparse long catalog never waits for a distant mapped row', (
      t,
    ) async {
      await prepare(t, [1, 45]);
      await show(t, 45, mapped: {1, 45}, height: 800);
      expect(card(45), findsNothing);
      arrive(1);
      await tick(t);
      expect(raw, findsOneWidget);
      await close(t);
    });

    testWidgets(
      'short final page of a long series still uses a bounded window',
      (t) async {
        await prepare(t, Iterable.generate(16, (i) => i + 401));
        await show(t, 416, first: 401, height: 630);
        final b = t.widget<EpisodeStillBatch>(batch);
        expect(b.chapters.first.chapterKey, 'e401');
        expect(b.lastVisible, inInclusiveRange(0, 9));
        for (var i = 0; i <= b.lastVisible + b.columns; i++) {
          arrive(i + 401);
        }
        await tick(t);
        expect(
          find.descendant(of: card(401), matching: find.byType(RawImage)),
          findsOneWidget,
        );
        await close(t);
      },
    );

    testWidgets('400 episodes, real scroll bounds and pagination', (t) async {
      await prepare(t, Iterable.generate(50, (i) => i + 301));
      await show(t, 400, first: 301, height: 800);
      final b = t.widget<EpisodeStillBatch>(batch);
      expect(b.firstVisible, 0);
      expect(b.lastVisible, inInclusiveRange(0, 24));
      expect(b.chapters.first.chapterKey, 'e301');
      expect(b.chapters.last.chapterKey, 'e350');
      for (var i = 0; i <= b.lastVisible + b.columns; i++) {
        arrive(i + 301);
      }
      await tick(t);
      expect(
        find.descendant(of: card(301), matching: find.byType(RawImage)),
        findsOneWidget,
      );
      final controller = t
          .widget<CustomScrollView>(
            find.byKey(const ValueKey('work-detail-scroll')),
          )
          .controller!;
      controller.jumpTo(controller.position.maxScrollExtent);
      await tick(t);
      final end = t.widget<EpisodeStillBatch>(batch);
      expect(end.firstVisible, greaterThan(0));
      expect(end.lastVisible, greaterThanOrEqualTo(49));
      expect(card(301), findsNothing);
      expect(raw, findsNothing);
      for (var i = 301 + end.firstVisible - end.columns; i <= 350; i++) {
        if (!decoded[(i, 237)]!.isCompleted) arrive(i);
      }
      await tick(t);
      expect(
        find.descendant(of: card(350), matching: find.byType(RawImage)),
        findsOneWidget,
      );
      await close(t);
    });

    testWidgets('extracted local frame retains priority when slow remote still arrives after 3.2s', (t) async {
      await prepare(t, Iterable.generate(12, (i) => i + 1));
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 1200);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      final localFile = cache.peek(url(12))!;
      final localKey = await ResizeImage(
        FileImage(localFile),
        width: 400,
      ).obtainKey(ImageConfiguration.empty);
      imageCache.putIfAbsent(
        localKey,
        () => OneFrameImageStreamCompleter(
          Future.value(ImageInfo(image: frame.clone())),
        ),
      );
      addTearDown(() => imageCache.evict(localKey));
      final model = WorkDetailViewModel(
        workId: 'local-priority',
        title: 'Local Priority',
        seasons: [
          WorkSeasonViewData(
            seasonKey: 's1',
            label: 'S1',
            chapters: [
              for (var i = 1; i <= 12; i++)
                WorkChapterViewData(
                  chapterKey: 'e$i',
                  title: 'E$i',
                  episodeNumber: i,
                  stillUrl: url(i),
                  sources: const [
                    WorkPlaySourceViewData(
                      sourceId: 'local',
                      displayName: 'Local',
                      isLocal: true,
                    ),
                  ],
                ),
            ],
          ),
        ],
      );
      await t.pumpWidget(
        MaterialApp(
          home: WorkDetailView(
            model: model,
            resolveLocalFrame: (chapter, source, visible) async =>
                chapter.chapterKey == 'e12' ? localFile : null,
          ),
        ),
      );
      await tick(t, 2500);
      for (var i = 1; i <= 11; i++) {
        arrive(i);
      }
      await tick(t, 700); // 3.2s -> 11 remote stills visible, e12 extracted local frame
      expect(
        find.descendant(of: card(11), matching: find.byType(RawImage)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: card(12), matching: find.byType(Image)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: card(12), matching: find.byType(RawImage)),
        findsOneWidget,
      );
      arrive(12); // late remote still for e12
      await tick(t, 500);
      // Local extracted Image must stay mounted instead of blinking back to remote RawImage-only.
      expect(
        find.descendant(of: card(12), matching: find.byType(Image)),
        findsOneWidget,
      );
      expect(
        find.descendant(of: card(11), matching: find.byType(Image)),
        findsNothing,
      );
      await close(t);
    });
  });
}
