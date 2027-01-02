import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import "package:http/http.dart" as http;
import "package:http/testing.dart";

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail/models.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail/episode_still_batch.dart';

String url(int i) => 'https://image.tmdb.org/t/p/w500/ep-$i.png';
WorkChapterViewData episode(int i, {int? duplicate, bool extra = false}) =>
    WorkChapterViewData(
      chapterKey: 'c$i',
      title: 'E$i',
      episodeNumber: i + 1,
      kind: extra ? WorkChapterKind.special : WorkChapterKind.main,
      stillUrl: url(duplicate ?? i),
    );

void main() {
  late Directory root;
  late StreamCoverCache cache;
  late ui.Image image;
  final frames = <int, Completer<ImageInfo>>{};
  late List<int> png;
  var taps = 0;
  setUp(() async {
    taps = 0;
    frames.clear();
    root = Directory.systemTemp.createTempSync('grid-batch-');
    final old = StreamCoverCache.instance;
    cache = StreamCoverCache.instance = StreamCoverCache(
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      clientFactory: () async =>
          throw StateError('no remote requests in decoded grid fixture'),
    );
    image = await createTestImage(width: 160, height: 90);
    png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer
        .asUint8List();
    addTearDown(() async {
      StreamCoverCache.instance = old;
      cache.close();
      image.dispose();
      await root.delete(recursive: true);
    });
  });

  Future<void> prepare(
    WidgetTester t,
    Iterable<int> keys, {
    int width = 160,
  }) async {
    final dir = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    final folder = Directory(dir.child('stream_covers'))
      ..createSync(recursive: true);
    for (final i in keys) {
      final file = File.fromUri(
        folder.uri.resolve('${deriveThumbnailCacheKey(url(i))}.jpg'),
      );
      await t.runAsync(() async {
        await file.writeAsBytes(png);
        expect((await cache.resolve(url(i), still: true))?.path, file.path);
      });
      final key = await ResizeImage(
        FileImage(file),
        width: width,
      ).obtainKey(ImageConfiguration.empty);
      final frame = frames[i] = Completer<ImageInfo>();
      PaintingBinding.instance.imageCache.putIfAbsent(
        key,
        () => OneFrameImageStreamCompleter(frame.future),
      );
      addTearDown(() => PaintingBinding.instance.imageCache.evict(key));
    }
  }

  void arrive(int i) => frames[i]!.complete(ImageInfo(image: image.clone()));
  Future<void> tick(WidgetTester t, [int ms = 0]) async {
    await t.pump(Duration(milliseconds: ms));
    await t.pump();
  }

  Future<void> show(
    WidgetTester t,
    List<WorkChapterViewData> entries, {
    String work = 'A',
    int generation = 1,
    int first = 0,
    int last = 5,
    int width = 160,
    bool visible = true,
    bool reduced = true,
  }) => t.pumpWidget(
    Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: MediaQueryData(disableAnimations: reduced),
        child: TickerMode(
          enabled: visible,
          child: EpisodeStillBatch(
            scope: ('profile', work, 's1', generation),
            chapters: entries,
            firstVisible: first,
            lastVisible: last,
            columns: 3,
            pixelWidth: width,
            builder: (context, batch) => Wrap(
              children: [
                for (final c in entries.skip(first).take(last - first + 1))
                  GestureDetector(
                    key: ValueKey(c.chapterKey),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => taps++,
                    child: SizedBox(
                      width: 80,
                      height: 45,
                      child: batch.background(
                        c.chapterKey,
                        const SizedBox.expand(),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  final raw = find.byType(RawImage);
  Future<void> close(WidgetTester t) => t.pumpWidget(const SizedBox.shrink());

  testWidgets('thirteen out of order frames publish once; input stays live', (
    t,
  ) async {
    final entries = List.generate(13, episode);
    await prepare(t, List.generate(13, (i) => i));
    await show(t, entries, last: 12);
    await t.tap(find.byKey(const ValueKey('c0')));
    expect(taps, 1);
    for (final i in [1, 0, 5, 4, 3, 8, 7, 6, 2, 10, 11, 12]) {
      arrive(i);
      await tick(t, 90);
      expect(raw, findsNothing);
    }
    arrive(9);
    await tick(t, 120);
    expect(raw, findsNWidgets(13));
    expect(find.byType(FadeTransition), findsNothing);
    await close(t);
    await show(t, entries, last: 12);
    expect(raw, findsNWidgets(13));
    await close(t);
  });

  testWidgets(
    'missing or stuck frame expires, no late flash; specials do not join',
    (t) async {
      final entries = [
        episode(0),
        episode(1),
        episode(2, extra: true),
        episode(3, extra: true),
      ];
      await prepare(t, [0, 1]);
      await show(t, entries);
      arrive(0);
      await tick(t, 2499);
      expect(raw, findsNothing);
      await tick(t, 1);
      expect(raw, findsOneWidget);
      arrive(1);
      await tick(t, 500);
      expect(raw, findsOneWidget);
      await show(t, entries, generation: 2);
      await tick(t);
      expect(raw, findsNWidgets(2));
      await close(t);
    },
  );

  testWidgets(
    'A B A rejects earlier consumers and same URL only decodes once',
    (t) async {
      await prepare(t, [0, 1, 2]);
      await show(t, [episode(0)]);
      await show(t, [episode(1)], work: 'B');
      await show(t, [episode(2), episode(3, duplicate: 2)], generation: 3);
      arrive(1);
      arrive(0);
      await tick(t);
      expect(raw, findsNothing);
      arrive(2);
      await tick(t);
      expect(raw, findsNWidgets(2));
      await show(t, [episode(2)], visible: false);
      expect(raw, findsNothing);
      await close(t);
    },
  );

  testWidgets('long series resolves only current rows plus neighbors', (
    t,
  ) async {
    final entries = List.generate(400, episode);
    await prepare(t, [
      for (var i = 0; i < 9; i++) i,
      for (var i = 297; i < 309; i++) i,
    ]);
    await show(t, entries);
    for (var i = 0; i < 9; i++) {
      arrive(i);
    }
    await tick(t);
    expect(raw, findsNWidgets(6));
    await show(t, entries, first: 300, last: 305);
    expect(raw, findsNothing);
    for (var i = 297; i < 309; i++) {
      arrive(i);
    }
    await tick(t);
    expect(raw, findsNWidgets(6));
    await close(t);
  });

  testWidgets(
    'single animation is shared; resize forgets previous decoded size',
    (t) async {
      final entries = [episode(0), episode(1)];
      await prepare(t, [0, 1]);
      await show(t, entries, reduced: false);
      arrive(0);
      arrive(1);
      await tick(t);
      final fades = t.widgetList<FadeTransition>(find.byType(FadeTransition));
      expect(fades.length, 2);
      expect(identical(fades.first.opacity, fades.last.opacity), isTrue);
      await tick(t, 80);
      expect(fades.first.opacity.value, inExclusiveRange(0, 1));
      await tick(t, 140);
      expect(fades.first.opacity.value, 1);
      await prepare(t, [0, 1], width: 320);
      await show(t, entries, width: 320);
      expect(raw, findsNothing);
      arrive(0);
      arrive(1);
      await tick(t);
      expect(raw, findsNWidgets(2));
      await close(t);
    },
  );

  testWidgets('real cache, two bad decodes, shared URL, 429 and cooldown', (
    t,
  ) async {
    cache.close();
    final calls = <String, int>{};
    cache = StreamCoverCache.instance = StreamCoverCache(
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
      clientFactory: () async => MockClient((request) async {
        final path = request.url.pathSegments.last;
        calls.update(path, (n) => n + 1, ifAbsent: () => 1);
        if (path == 'ep-2.png') {
          return http.Response('', 429, headers: {'retry-after': '30'});
        }
        return http.Response.bytes(
          path == 'ep-1.png' ? [137, 80, 78, 71] : png,
          200,
          headers: {'content-type': 'image/png'},
        );
      }),
    );
    final chapters = [episode(0), episode(1), episode(3, duplicate: 0)];
    Future<void> waitFor(bool Function() ready) async {
      for (var n = 0; n < 150 && !ready(); n++) {
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tick(t, 5);
      }
      expect(ready(), isTrue, reason: 'calls=$calls');
    }

    await show(t, chapters);
    await waitFor(() => raw.evaluate().length == 2);
    expect(calls, {'ep-0.png': 1, 'ep-1.png': 2});
    expect(cache.peek(url(1)), isNull);
    expect(t.widgetList<RawImage>(raw).map((i) => i.image!.width), [160, 160]);
    await show(t, [episode(1), episode(2)], generation: 2);
    await waitFor(() => calls['ep-2.png'] == 1);
    await tick(t, 30);
    await show(t, [episode(1), episode(2)], generation: 3);
    await tick(t, 2500);
    expect(calls, {'ep-0.png': 1, 'ep-1.png': 2, 'ep-2.png': 1});
    expect(raw, findsNothing);
    await t.tap(find.byKey(const ValueKey('c2')));
    expect(taps, 1);
    await close(t);
  });
  testWidgets('scroll one row retains overlap while the new neighbor stalls', (
    t,
  ) async {
    final entries = List.generate(400, episode);
    await prepare(t, [for (var i = 0; i < 12; i++) i]);
    await show(t, entries, reduced: false);
    for (var i = 0; i < 9; i++) {
      arrive(i);
    }
    await tick(t);
    await tick(t, 180);
    expect(raw, findsNWidgets(6));
    for (final start in [3, 0, 3]) {
      await show(t, entries, first: start, last: start + 5, reduced: false);
      expect(raw, findsNWidgets(6));
      expect(find.byType(FadeTransition), findsNothing);
      await tick(t, 50);
    }
    await tick(t, 2500);
    for (var i = 9; i < 12; i++) {
      arrive(i);
    }
    await tick(t);
    expect(raw, findsNWidgets(6));
    await close(t);
  });

  testWidgets('extras never split a thirteen episode batch', (t) async {
    final entries = [
      ...List.generate(13, episode),
      for (var i = 13; i < 17; i++) episode(i, extra: true),
    ];
    await prepare(t, [for (var i = 0; i < 13; i++) i]);
    await show(t, entries);
    for (var i = 0; i < 12; i++) {
      arrive(i);
    }
    await tick(t);
    expect(raw, findsNothing);
    arrive(12);
    await tick(t);
    expect(raw, findsNWidgets(6));
    await close(t);
  });

  testWidgets('first paint keeps 11 and 12 while the first ten recover once', (
    t,
  ) async {
    final entries = List.generate(12, episode);
    await prepare(t, Iterable.generate(12));
    await show(t, entries, first: 10, last: 11, reduced: false);
    arrive(10);
    arrive(11);
    await tick(t);
    await tick(t, 2500);
    expect(raw, findsNWidgets(2));
    await show(t, entries, last: 11, reduced: false);
    for (var i = 0; i < 9; i++) {
      arrive(i);
      await tick(t, 100);
      // 3.2s settle (i == 6, 700ms after firstPaint) releases ready 0..6 once;
      // 7..8 still batch with 9 without per-still flickering.
      expect(raw, findsNWidgets(i < 6 ? 2 : 9));
    }
    await t.tap(find.byKey(const ValueKey('c0')));
    expect(taps, 1);
    arrive(9);
    await tick(t, 1000);
    expect(raw, findsNWidgets(12));
    for (final key in ['c10', 'c11']) {
      expect(
        find.descendant(
          of: find.byKey(ValueKey(key)),
          matching: find.byType(FadeTransition),
        ),
        findsNothing,
      );
    }
    await close(t);
  });

  testWidgets('late all-miss recovery is bounded and revoked on leaving', (
    t,
  ) async {
    await prepare(t, [0, 1, 2, 3]);
    await show(t, [episode(0)]);
    await tick(t, 2500);
    expect(raw, findsNothing);
    arrive(0);
    await tick(t);
    await tick(t, 1000);
    expect(raw, findsOneWidget);
    await show(t, [episode(1)], generation: 2);
    await tick(t, 2500);
    await show(t, [episode(1)], generation: 2, visible: false);
    arrive(1);
    await tick(t, 2000);
    expect(raw, findsNothing);
    await show(t, [episode(2), episode(3)], generation: 3);
    await tick(t, 2500);
    arrive(2);
    await tick(t);
    await tick(t, 30000);
    expect(raw, findsOneWidget);
    arrive(3);
    await tick(t, 30000);
    expect(raw, findsOneWidget);
    await close(t);
  });

  testWidgets('a hot frame beats a cold neighbour without a second fade', (t) async {
    await prepare(t, [0, 1]);
    await show(t, [episode(0)]);
    arrive(0);
    await tick(t);
    await close(t);
    await show(t, [episode(0), episode(1)], reduced: false);
    expect(raw, findsOneWidget);
    expect(find.byType(FadeTransition), findsNothing);
    await tick(t, 2500);
    expect(raw, findsOneWidget);
    arrive(1);
    await tick(t);
    await tick(t, 1000);
    expect(raw, findsNWidgets(2));
    expect(find.byType(FadeTransition), findsOneWidget);
    await close(t);
  });

  testWidgets('cold first window owns four slots and recovers via the same requests', (t) async {
    cache.close();
    final unlock = Completer<void>();
    final sent = <String>[];
    int active = 0, peak = 0;
    cache = StreamCoverCache.instance = StreamCoverCache(
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
      clientFactory: () async => MockClient((r) async {
        sent.add(r.url.toString());
        active++;
        if (active > peak) peak = active;
        await unlock.future;
        active--;
        return http.Response.bytes(png, 200, headers: {'content-type': 'image/png'});
      }),
    );
    Future<void> waitFor(bool Function() ready) async {
      for (var n = 0; n < 200 && !ready(); n++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tick(t, 10);
      }
      expect(ready(), isTrue, reason: '$sent');
    }
    final entries = List.generate(12, episode);
    await show(t, entries, first: 8, last: 11);
    await waitFor(() => sent.length == 4);
    expect(sent, unorderedEquals([url(8), url(9), url(10), url(11)]));
    await tick(t, 2500);
    expect(raw, findsNothing);
    unlock.complete();
    await waitFor(() => raw.evaluate().length == 4);
    await show(t, entries, last: 11);
    expect(raw, findsNWidgets(12));
    expect(sent, unorderedEquals(List.generate(12, url)));
    expect(peak, 4);
    await close(t);
  });

  testWidgets('short season retries only returning transport failures after cooldown', (t) async {
    cache.close();
    final sent = <String, int>{};
    final pending = Completer<void>();
    var now = DateTime.now();
    cache = StreamCoverCache.instance = StreamCoverCache(
      cooldownClock: () => now,
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
      clientFactory: () async => MockClient((r) async {
        final key = r.url.toString();
        final count = sent.update(key, (n) => n + 1, ifAbsent: () => 1);
        if (count == 1 && List.generate(4, url).contains(key)) await pending.future;
        if (key == url(1) && count > 1) {
          return http.Response('', 429, headers: {'retry-after': '0'});
        }
        if (key == url(30)) return http.Response('', 429, headers: {'retry-after': '90'});
        return http.Response.bytes(png, 200, headers: {'content-type': 'image/png'});
      }),
    );
    Future<void> waitFor(bool Function() ready) async {
      for (var n = 0; n < 200 && !ready(); n++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tick(t, 5);
      }
      expect(ready(), isTrue, reason: '$sent');
    }
    final entries = List.generate(12, episode);
    final initial = {for (var i = 0; i < 12; i++) url(i): 1};
    Future<void> away() => show(t, entries, first: 6, last: 11);
    await show(t, entries);
    await waitFor(() => sent.length == 4);
    await tick(t, 2500);
    await tick(t, 5600);
    await waitFor(() => sent.length == 12 && raw.evaluate().length == 2);
    pending.complete();
    await tick(t, 2500);
    await away();
    expect(raw, findsNWidgets(6));
    now = now.add(const Duration(milliseconds: 14999));
    expect(cache.canRetryStill(url(0)), isFalse);
    await show(t, entries);
    expect(raw, findsNWidgets(2));
    expect(sent, initial);
    now = now.add(const Duration(milliseconds: 1));
    expect(cache.canRetryStill(url(0)), isTrue);
    await show(t, entries);
    expect(sent, initial);
    await away();
    await show(t, entries, last: 1);
    await waitFor(() => raw.evaluate().length == 1);
    final recovered = {...initial, url(0): 2, url(1): 2};
    expect(sent, recovered);
    expect(cache.peek(url(0)), isNotNull);
    expect(cache.peek(url(1)), isNull);
    for (var i = 0; i < 3; i++) {
      await away();
      await show(t, entries, last: 1);
      await tick(t, 100);
      expect(raw, findsOneWidget);
    }
    var finished = false;
    final throttle = cache.resolve(url(30), still: true).whenComplete(() => finished = true);
    await waitFor(() => finished);
    expect(await throttle, isNull);
    expect(cache.canRetryStill(url(2)), isFalse);
    await show(t, entries, last: 5);
    await tick(t, 3000);
    expect(sent, {...recovered, url(30): 1});
    expect(raw, findsNWidgets(3));
    now = now.add(const Duration(minutes: 2));
    expect(cache.canRetryStill(url(2)), isTrue);
    await show(t, entries, last: 5);
    expect(sent, {...recovered, url(30): 1});
    await away();
    await show(t, entries);
    await waitFor(() => raw.evaluate().length == 5);
    expect(sent, {...recovered, url(30): 1, url(2): 2, url(3): 2});
    await close(t);
  });

  testWidgets('3.2s settle releases 11 ready stills without waiting for 1 slow still', (t) async {
    final entries = List.generate(12, episode);
    await prepare(t, Iterable.generate(12));
    EpisodeStillFrames? latestFrames;
    await t.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: TickerMode(
            enabled: true,
            child: EpisodeStillBatch(
              scope: const ('profile', 'A', 's1', 1),
              chapters: entries,
              firstVisible: 0,
              lastVisible: 11,
              columns: 3,
              pixelWidth: 160,
              builder: (context, batch) {
                latestFrames = batch;
                return Wrap(
                  children: [
                    for (final c in entries)
                      SizedBox(
                        key: ValueKey(c.chapterKey),
                        width: 80,
                        height: 45,
                        child: batch.background(c.chapterKey, const SizedBox.expand()),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
    await tick(t, 2500);
    expect(raw, findsNothing);
    for (var i = 0; i < 11; i++) {
      arrive(i);
      await tick(t, 40);
      expect(raw, findsNothing, reason: 'must not flicker one-by-one before 3.2s');
    }
    await tick(t, 259);
    expect(raw, findsNothing);
    await tick(t, 1); // 3200 ms total
    expect(raw, findsNWidgets(11));
    expect(latestFrames!.allowLocalRead(entries[0]), isFalse);
    expect(latestFrames!.allowLocalRead(entries[11]), isTrue);
    await tick(t, 2000);
    arrive(11);
    await tick(t);
    expect(raw, findsNWidgets(12));
    expect(latestFrames!.allowLocalRead(entries[11]), isFalse);
    await close(t);
  });

  testWidgets('3.2s settle control publishes all 12/12 ready stills in one batch', (t) async {
    final entries = List.generate(12, episode);
    await prepare(t, Iterable.generate(12));
    await show(t, entries, last: 11);
    await tick(t, 2500);
    expect(raw, findsNothing);
    for (var i = 0; i < 12; i++) {
      arrive(i);
    }
    await tick(t, 699);
    expect(raw, findsNothing);
    await tick(t, 1);
    expect(raw, findsNWidgets(12));
    await close(t);
  });

  testWidgets('late still after 8s deadline is dropped without re-request', (t) async {
    final entries = List.generate(12, episode);
    await prepare(t, Iterable.generate(12));
    await show(t, entries, last: 11);
    await tick(t, 2500);
    for (var i = 0; i < 11; i++) {
      arrive(i);
    }
    await tick(t, 700); // 3.2s -> 11/12 released
    expect(raw, findsNWidgets(11));
    await tick(t, 7300); // 10.5s total -> deadline fires
    expect(raw, findsNWidgets(11));
    arrive(11);
    await tick(t, 1000);
    expect(raw, findsNWidgets(11));
    await close(t);
  });

  testWidgets('remaining slow stills after 3.2s batch together without per-still flicker', (t) async {
    final entries = List.generate(12, episode);
    await prepare(t, Iterable.generate(12));
    await show(t, entries, last: 11);
    await tick(t, 2500);
    for (var i = 0; i < 10; i++) {
      arrive(i);
    }
    await tick(t, 700);
    expect(raw, findsNWidgets(10));
    arrive(10);
    await tick(t, 500);
    expect(raw, findsNWidgets(10), reason: 'remaining slow stills batch together');
    arrive(11);
    await tick(t);
    expect(raw, findsNWidgets(12));
    await close(t);
  });

  testWidgets('fast switch to another work or season after 3.2s rejects late still', (t) async {
    final entries = List.generate(12, episode);
    await prepare(t, Iterable.generate(13));
    await show(t, entries, last: 11, work: 'A', generation: 1);
    await tick(t, 2500);
    for (var i = 0; i < 11; i++) {
      arrive(i);
    }
    await tick(t, 700);
    expect(raw, findsNWidgets(11));
    await show(t, [episode(12)], last: 0, work: 'B', generation: 1);
    expect(raw, findsNothing);
    arrive(11); // late frame from work A
    await tick(t, 1000);
    expect(raw, findsNothing);
    arrive(12);
    await tick(t);
    expect(raw, findsOneWidget);
    await close(t);
  });
}
