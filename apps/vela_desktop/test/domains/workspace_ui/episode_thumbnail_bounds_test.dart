import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart' show SourceItemAvailability;
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

typedef _Resolve = Future<File?> Function(
  WorkChapterViewData,
  WorkPlaySourceViewData,
  bool Function(),
);

Widget _page(
  _Resolve resolve, {
  String preferred = 'bad',
  int count = 1,
  int minutes = 4,
  int generation = 1,
}) => MaterialApp(
  home: WorkDetailView(
    resolveLocalFrame: resolve,
    model: WorkDetailViewModel(
      workId: 'w',
      title: 'Short',
      generation: generation,
      seasons: [
        WorkSeasonViewData(
          seasonKey: 's1',
          label: 'S1',
          chapters: [
            for (var i = 1; i <= count; i++)
              WorkChapterViewData(
                chapterKey: 'e$i',
                title: 'Episode $i',
                episodeNumber: i,
                durationLabel: '$minutes:00',
                preferredSourceId: preferred,
                sources: const [
                  WorkPlaySourceViewData(sourceId: 'remote', displayName: 'r'),
                  WorkPlaySourceViewData(
                    sourceId: 'disabled',
                    displayName: 'x',
                    isLocal: true,
                    availability: SourceItemAvailability.disabled,
                  ),
                  WorkPlaySourceViewData(
                    sourceId: 'offline',
                    displayName: 'y',
                    isLocal: true,
                    routes: [WorkPlayRouteViewData(routeId: 'r', label: 'r', available: false)],
                  ),
                  WorkPlaySourceViewData(sourceId: 'ok', displayName: 'A', isLocal: true),
                  WorkPlaySourceViewData(sourceId: 'bad', displayName: 'B', isLocal: true),
                ],
              ),
          ],
        ),
      ],
    ),
  ),
);

Future<void> _desktop(WidgetTester t) async {
  await t.binding.setSurfaceSize(const Size(1300, 950));
  addTearDown(() => t.binding.setSurfaceSize(null));
}

Future<File> _cache(WidgetTester t, String name) async {
  final file = File('$name.png');
  final key = await ResizeImage(FileImage(file), width: 400)
      .obtainKey(ImageConfiguration.empty);
  final image = await t.runAsync(() => createTestImage(width: 16, height: 9));
  imageCache.putIfAbsent(key, () => OneFrameImageStreamCompleter(
    Future.value(ImageInfo(image: image!)),
  ));
  addTearDown(() => imageCache.evict(key));
  return file;
}

File _still(WidgetTester t) {
  final widget = t.widget<Image>(
    find.byKey(const ValueKey('work-detail-chapter-still-e1')),
  );
  return ((widget.image as ResizeImage).imageProvider as FileImage).file;
}

void main() {
  for (final minutes in [4, 7, 11, 15, 24]) {
    testWidgets('$minutes min: second trusted file, revisit and switch', (t) async {
      await _desktop(t);
      final ok = await _cache(t, 'ok');
      final replacement = await _cache(t, 'replacement');
      final calls = <String>[];
      var active = 0, peak = 0;
      Future<File?> resolve(WorkChapterViewData c, WorkPlaySourceViewData s, bool Function() current) async {
        active++;
        if (active > peak) peak = active;
        calls.add(s.sourceId);
        await Future<void>.value();
        active--;
        if (s.sourceId == 'bad') throw const FileSystemException('broken');
        return calls.length == 2 ? ok : replacement;
      }

      await t.pumpWidget(_page(resolve, minutes: minutes));
      await t.pumpAndSettle();
      expect(calls, ['bad', 'ok']);
      expect(_still(t), ok);
      await t.pumpWidget(_page(resolve, minutes: minutes));
      await t.pumpAndSettle();
      expect(calls, hasLength(2));
      await t.pumpWidget(_page(resolve, preferred: 'ok', minutes: minutes));
      await t.pumpAndSettle();
      expect(_still(t), replacement);
      expect(calls, ['bad', 'ok', 'ok']);
      expect(peak, 1);
      debugPrint('$minutes min order=$calls peak=$peak');
    });
  }

  testWidgets('late source cannot fill the same key after a switch', (t) async {
    await _desktop(t);
    final stale = await _cache(t, 'stale');
    final fresh = await _cache(t, 'fresh');
    final pending = Completer<File?>();
    late bool Function() old;
    final calls = <String>[];
    Future<File?> resolve(WorkChapterViewData c, WorkPlaySourceViewData s, bool Function() current) async {
      calls.add(s.sourceId);
      if (calls.length == 1) {
        old = current;
        return pending.future;
      }
      return fresh;
    }

    await t.pumpWidget(_page(resolve));
    await t.pump();
    expect(old(), isTrue);
    await t.pumpWidget(_page(resolve, preferred: 'ok'));
    expect(old(), isFalse);
    pending.complete(stale);
    await t.pumpAndSettle();
    expect(calls, ['bad', 'ok']);
    expect(_still(t), fresh);
  });

  for (final minutes in [4, 7, 11, 15, 24]) {
    testWidgets('$minutes min: fast scroll, recycle and retry a failed card', (t) async {
      await _desktop(t);
      final first = Completer<File?>();
      final seen = <String>[];
      final valid = <bool>[];
      late bool Function() old;
      Future<File?> resolve(WorkChapterViewData c, WorkPlaySourceViewData s, bool Function() current) async {
        seen.add('${c.chapterKey}/${s.sourceId}');
        valid.add(current());
        if (seen.length == 1) {
          old = current;
          return first.future;
        }
        return null;
      }

      await t.pumpWidget(_page(resolve, count: 50, minutes: minutes));
      await t.pump();
      final scroll = t.widget<CustomScrollView>(find.byKey(
        const ValueKey('work-detail-scroll'),
      )).controller!;
      expect(seen, ['e1/bad']);
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await t.pump();
      expect(old(), isFalse);
      first.complete(File('discard.png'));
      await t.pumpAndSettle();
      expect(seen, contains('e50/bad'));
      expect(seen, isNot(contains('e1/ok')));
      expect(seen.length, lessThan(100));
      scroll.jumpTo(0);
      await t.pumpAndSettle();
      expect(seen, contains('e1/ok'));
      expect(seen.where((s) => s == 'e1/bad'), hasLength(2));
      expect(valid, everyElement(isTrue));
      expect(t.binding.transientCallbackCount, 0);
      debugPrint('$minutes min fast scroll visible attempts=$seen');
    });
  }

  testWidgets('a model refresh may retry a prior miss after generation changes', (t) async {
    await _desktop(t);
    final calls = <String>[];
    Future<File?> resolve(WorkChapterViewData c, WorkPlaySourceViewData s, bool Function() current) async {
      calls.add(s.sourceId);
      return null;
    }
    for (final g in [1, 1, 2]) {
      await t.pumpWidget(_page(resolve, generation: g));
      await t.pumpAndSettle();
    }
    expect(calls, ['bad', 'ok', 'bad', 'ok']);
  });

  testWidgets('all twelve visible episodes keep their own image across rebuilds', (t) async {
    await t.binding.setSurfaceSize(const Size(1300, 1700));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final files = <String, File>{
      for (var i = 1; i <= 12; i++) 'e$i': await _cache(t, 'local-$i'),
    };
    final requests = <String>[];
    Future<File?> resolve(WorkChapterViewData c, WorkPlaySourceViewData s, bool Function() current) async {
      requests.add(c.chapterKey);
      return files[c.chapterKey];
    }
    for (var i = 0; i < 2; i++) {
      await t.pumpWidget(_page(resolve, preferred: 'ok', count: 12));
      await t.pumpAndSettle();
      expect(requests, files.keys.toList());
      for (final entry in files.entries) {
        final tile = t.widget<Image>(
          find.byKey(ValueKey('work-detail-chapter-still-${entry.key}')),
        );
        final file = (tile.image as ResizeImage).imageProvider as FileImage;
        expect(file.file, entry.value);
      }
    }
  });

  testWidgets('deadline releases stalled source and invalidates its late callback', (t) async {
    await _desktop(t);
    final pending = Completer<File?>();
    final good = await _cache(t, 'good');
    late bool Function() old;
    Future<File?> resolve(WorkChapterViewData c, WorkPlaySourceViewData s, bool Function() current) async {
      if (s.sourceId == 'bad') {
        old = current;
        return pending.future;
      }
      return good;
    }
    await t.pumpWidget(_page(resolve));
    await t.pump();
    await t.pump(const Duration(minutes: 1));
    await t.pumpAndSettle();
    expect(old(), isFalse);
    expect(_still(t), good);
    pending.complete(File('late.png'));
    await t.pumpAndSettle();
    expect(_still(t), good);
  });

  testWidgets('disposing the page cancels a pending deadline', (t) async {
    await _desktop(t);
    final pending = Completer<File?>();
    late bool Function() old;
    await t.pumpWidget(_page((c, s, current) {
      old = current;
      return pending.future;
    }));
    await t.pump();
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump();
    expect(old(), isFalse);
    expect(t.binding.transientCallbackCount, 0);
  });
}
