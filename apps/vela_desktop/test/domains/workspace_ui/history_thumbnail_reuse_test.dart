import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_history_and_labels.dart';
import 'package:vela_desktop/src/ui/workspace/history/history_thumbnail.dart';

WorkspaceHistoryRow _row({
  int episode = 1,
  int? season = 1,
  int? revision = 1,
  String? sourceRevision = 'v1',
  String? path,
  bool online = false,
  bool disabled = false,
  bool duplicate = false,
  String provider = 'a',
  int? duration = 120000,
  int? position = 31000,
  bool? completed,
}) {
  final file = path ?? p.absolute('test-$episode.mkv');
  final key = 's${season}e$episode';
  SourceItemRef source(String id, String locator) => SourceItemRef(
    endpointId: 'local',
    providerItemId: id,
    kind: MediaSourceKind.localFile,
    seriesCanonicalId: 'show',
    episodeKey: key,
    locator: locator,
  );
  return (
    rowKey: 'show:$key',
    workId: 'show',
    season: season,
    episodeKey: key,
    episodeNumber: episode,
    online: online,
    locator: file,
    sources: [source('other', duplicate ? file : '$file.alt'), source(provider, file)],
    revision: revision,
    sourceRevision: sourceRevision,
    title: 'Same',
    detail: 'Same',
    rawQuery: 'raw',
    at: DateTime.utc(2026),
    positionMs: position,
    durationMs: duration,
    completed: completed,
    disabledReason: disabled ? '不可用' : null,
    open: disabled ? null : () async => fail('unexpected playback'),
  );
}

Widget _host(Widget child) => MediaQuery(
  data: const MediaQueryData(),
  child: Directionality(textDirection: TextDirection.ltr, child: Center(child: child)),
);

Future<File> _warm(WidgetTester tester, int number) async {
  final file = File('synthetic-$number.png');
  final key = await ResizeImage(FileImage(file), width: 112)
      .obtainKey(ImageConfiguration.empty);
  final image = await tester.runAsync(() => createTestImage(width: 112, height: 63));
  imageCache.putIfAbsent(key, () => OneFrameImageStreamCompleter(
    Future.value(ImageInfo(image: image!)),
  ));
  addTearDown(() => imageCache.evict(key));
  return file;
}

String _path(Image image) =>
    ((image.image as ResizeImage).imageProvider as FileImage).file.path;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('explicit completion, unknown, zero, partial and near-end remain distinct', () {
    for (final row in [
      _row(position: null), _row(position: -1), _row(duration: null),
      _row(duration: 0), _row(duration: -1), _row(position: 120001),
    ]) {
      expect(historyProgress(row), (fraction: null, label: '进度未知'));
    }
    expect(historyProgress(_row(position: 0)), (fraction: 0.0, label: '0%'));
    expect(historyProgress(_row()), (fraction: 31000 / 120000, label: '25%'));
    expect(historyProgress(_row(position: 119999)).label, '99%');
    expect(historyProgress(_row(position: 120000, completed: false)).label, '100%');
    expect(historyProgress(_row(completed: true, duration: null)),
        (fraction: null, label: '已看完'));
  });

  test('actual recent LRU, quality filter, inherited keys and replacement', () async {
    final dir = await Directory.systemTemp.createTemp('history-thumb-');
    addTearDown(() => dir.delete(recursive: true));
    var requests = 0;
    final client = MockClient((_) async {
      requests++;
      fail('unexpected remote request');
    });
    addTearDown(client.close);
    final cache = RecentThumbCache(
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
      coverClient: client,
    );
    addTearDown(cache.close);
    final media = await File(p.join(dir.path, 'episode.mkv')).create();
    final revision = await LocalFileMediaSourceProvider.localFileRevisionForAsync(media.path);
    expect(revision, isNotNull);
    final row = _row(path: media.path, sourceRevision: revision);
    RecentWatchEntry entry({String? thumb, String key = 's1e1', String work = 'show'}) =>
        RecentWatchEntry(
          locator: media.path,
          seriesKey: work,
          episodeKey: key,
          episodeNumber: 1,
          displayTitle: row.title,
          lastPosition: Duration.zero,
          duration: Duration.zero,
          lastOpenedAt: row.at,
          localFileRevision: revision,
          thumbnailKey: thumb,
        );
    final thumb = entry().thumbnailSourceKey;
    Future<File?> read(RecentWatchEntry recent) => lookupHistoryFrame(
      row, cache: cache, recentEntryForLocator: (locator) {
        expect(locator, media.path);
        return recent;
      },
    );
    final good = entry(thumb: thumb);
    expect(await read(good), isNull);
    final pixels = Uint8List(160 * 90 * 4);
    pixels.fillRange(0, pixels.length ~/ 2, 200);
    final image = await cache.storeRgba(thumb, pixels, 160, 90);
    expect(image, isNotNull);
    expect((await read(good))?.path, image!.path);
    expect(await read(entry()), isNull);
    expect(await read(entry(thumb: thumb, key: 's2e1')), isNull);
    expect(await read(entry(thumb: thumb, work: 'other')), isNull);
    final inherited = deriveThumbnailCacheKey('other');
    await cache.storeRgba(inherited, pixels, 160, 90);
    expect(await read(entry(thumb: inherited)), isNull);
    await media.writeAsBytes([1, 2, 3]);
    expect(await read(good), isNull);
    expect(requests, 0);
    debugPrint('History synthetic media, real LRU warm 1/1, HTTP calls $requests');
  });

  testWidgets('untrusted rows perform zero reads and reserve the same slot', (t) async {
    var reads = 0;
    for (final row in [
      _row(online: true), _row(duplicate: true), _row(revision: null),
      _row(sourceRevision: null), _row(sourceRevision: ''), _row(season: null),
      _row(episode: 0), _row(disabled: true), _row(path: 'relative.mkv'),
      _row(path: '//server/share/remote.mkv'),
    ]) {
      await t.pumpWidget(_host(HistoryThumbnail(
        row: row,
        generation: 1,
        lookup: (_) async { reads++; return null; },
      )));
      expect(t.getSize(find.byType(HistoryThumbnail)), const Size(112, 63));
      expect(find.byIcon(Icons.movie_outlined), findsOneWidget);
      final bar = t.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator));
      expect(bar.value, 31000 / 120000);
    }
    expect(reads, 0);
  });

  testWidgets('projection, episode, route and revision invalidate a pending image', (t) async {
    final stale = await _warm(t, 1);
    final fresh = await _warm(t, 2);
    final pending = <Completer<File?>>[];
    Future<void> show(WorkspaceHistoryRow row, int generation) => t.pumpWidget(
      _host(HistoryThumbnail(row: row, generation: generation, lookup: (_) {
        final next = Completer<File?>();
        pending.add(next);
        return next.future;
      })),
    );
    await show(_row(), 1);
    await show(_row(position: 1000), 1);
    expect(pending, hasLength(1));
    await show(_row(), 2);
    await show(_row(revision: 2), 2);
    await show(_row(revision: 2, sourceRevision: 'v2'), 2);
    await show(_row(revision: 2, sourceRevision: 'v2', provider: 'b'), 2);
    await show(_row(episode: 2), 2);
    expect(pending, hasLength(6));
    pending.last.complete(fresh);
    await t.pumpAndSettle();
    expect(_path(t.widget<Image>(find.byType(Image))), fresh.path);
    for (final old in pending.take(5)) {
      old.complete(stale);
      await t.pump();
      expect(_path(t.widget<Image>(find.byType(Image))), fresh.path);
    }
    await show(_row(episode: 3, duration: null), 2);
    expect(find.byType(Image), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(t.getSize(find.byType(HistoryThumbnail)), const Size(112, 63));
    await t.pumpWidget(const SizedBox());
    pending.last.completeError(StateError('late error'));
    await t.pump();
    expect(t.takeException(), isNull);
  });

  testWidgets('timeout and error stay empty, a fresh generation retries', (t) async {
    final pending = Completer<File?>();
    final fresh = await _warm(t, 3);
    Future<void> show(int generation) => t.pumpWidget(_host(HistoryThumbnail(
      row: _row(completed: true),
      generation: generation,
      lookup: (_) => switch (generation) {
        1 => pending.future,
        2 => throw const FileSystemException('unavailable'),
        _ => Future<File?>.value(fresh),
      },
    )));
    await show(1);
    await t.pump(const Duration(seconds: 6));
    pending.complete(fresh);
    await t.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await show(2);
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.movie_outlined), findsOneWidget);
    await show(3);
    await t.pumpAndSettle();
    expect(_path(t.widget<Image>(find.byType(Image))), fresh.path);
    expect(t.takeException(), isNull);
  });

  testWidgets('12 cards, eight available, no duplicate read on rebuild', (t) async {
    final files = <int, File>{for (var i = 1; i <= 8; i++) i: await _warm(t, i)};
    var reads = 0;
    Widget screen() => _host(SizedBox(
      width: 448,
      child: Wrap(children: [
        for (var i = 1; i <= 12; i++)
          HistoryThumbnail(row: _row(episode: i), generation: 1, lookup: (row) async {
            reads++;
            return files[row.episodeNumber];
          }),
      ]),
    ));
    await t.pumpWidget(screen());
    await t.pumpAndSettle();
    expect(reads, 12);
    await t.pumpWidget(screen());
    await t.pumpAndSettle();
    expect(reads, 12);
    expect(t.widgetList<Image>(find.byType(Image)).map(_path),
        files.values.map((file) => file.path));
    expect(find.byIcon(Icons.movie_outlined), findsNWidgets(4));
    for (final element in find.byType(HistoryThumbnail).evaluate()) {
      expect(element.size, const Size(112, 63));
    }
    debugPrint('History widget reads=$reads hits=8/12 available=8/8 '
        'duplicate=0 mismatch=0 fallback=4/12');
  });

  testWidgets('120 rows, lazy jump sequence and sampled tester memory', (t) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final pending = <int, Completer<File?>>{};
    final files = <int, File>{};
    var reads = 0;
    final initialBytes = imageCache.currentSizeBytes;
    final initialRss = ProcessInfo.currentRss;
    var peakBytes = initialBytes;
    var peakRss = initialRss;
    var samples = 0;
    var peakCards = 0;
    await t.pumpWidget(_host(SizedBox(
      width: 180,
      height: 260,
      child: ListView.builder(
        controller: scroll,
        itemCount: 120,
        itemExtent: 65,
        itemBuilder: (_, i) => Center(child: HistoryThumbnail(
          row: _row(episode: i + 1),
          generation: 1,
          lookup: (row) {
            reads++;
            final number = row.episodeNumber!;
            return (pending[number] = Completer<File?>()).future;
          },
        )),
      ),
    )));
    final firstReads = reads;
    expect(firstReads, inInclusiveRange(4, 119));
    for (final index in [0, 16, 32, 48, 64, 80, 96, 116, 64, 0]) {
      scroll.jumpTo(index * 65.0);
      await t.pump();
      final cards = t.widgetList<HistoryThumbnail>(
          find.byType(HistoryThumbnail, skipOffstage: false)).length;
      if (cards > peakCards) peakCards = cards;
      for (final item in pending.entries) {
        final file = files[item.key] ??= await _warm(t, item.key);
        item.value.complete(file);
      }
      pending.clear();
      await t.pumpAndSettle();
      for (var i = index + 1; i <= index + 4; i++) {
        final card = find.byWidgetPredicate(
          (w) => w is HistoryThumbnail && w.row.episodeNumber == i,
        );
        final image = t.widget<Image>(find.descendant(
          of: card, matching: find.byType(Image),
        ));
        expect(_path(image), files[i]!.path);
      }
      final bytes = imageCache.currentSizeBytes;
      final rss = ProcessInfo.currentRss;
      if (bytes > peakBytes) peakBytes = bytes;
      if (rss > peakRss) peakRss = rss;
      samples++;
    }
    expect(peakCards, lessThan(120));
    expect(samples, 10);
    debugPrint('History simulated list 120, visible checks=40/40, '
        'firstReads=$firstReads totalReads=$reads unique=${files.length} '
        'peakMounted=$peakCards samples=$samples '
        'cacheBytes=$initialBytes..$peakBytes rssBytes=$initialRss..$peakRss');
    await t.pumpWidget(const SizedBox());
    expect(t.takeException(), isNull);
  });
}
