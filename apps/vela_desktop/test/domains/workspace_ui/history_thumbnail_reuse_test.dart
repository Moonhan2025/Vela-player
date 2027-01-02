import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show ImageByteFormat;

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
import 'package:vela_desktop/src/ui/vela_poster_card.dart';
import 'package:vela_desktop/src/ui/workspace/history/workspace_history_page.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';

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
  String work = 'show',
  String? chapter,
  int? duration = 120000,
  int? position = 31000,
  bool? completed,
}) {
  final file = path ?? p.absolute('test-$episode.mkv');
  final key = chapter ?? 's${season}e$episode';
  SourceItemRef source(String id, String locator) => SourceItemRef(
    endpointId: 'local',
    providerItemId: id,
    kind: MediaSourceKind.localFile,
    seriesCanonicalId: work,
    episodeKey: key,
    locator: locator,
  );
  return (
    rowKey: '$work:$key',
    workId: work,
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

WorkspaceSeriesCardModel _card({
  String work = 'show', int season = 1, int seasons = 1, File? poster, File? frame,
  int? subject, String? url, BangumiSubjectCandidate? localSubject,
  WorkspaceMatchStatus status = WorkspaceMatchStatus.unmatched,
}) => WorkspaceSeriesCardModel(
  canonicalId: work,
  title: 'Same',
  episodeCount: 12,
  seasonCount: subject == null ? seasons : 0,
  action: SeriesPlaybackActionResolver.resolve(
    resolvedSeriesId: work,
    episodes: [
      LibraryEpisodeRecord(
        seriesCanonicalId: work, episodeKey: 's${season}e1', title: 'Same',
        updatedAt: DateTime.utc(2026), seasonNumber: season, episodeNumber: 1,
      ),
    ],
    sources: const [],
    selection: SourceSelectionPolicy(identity: IdentityResolutionEngine(const [])),
  ),
  isOnlineOnly: subject != null,
  matchStatus: status,
  discoverySubject: subject == null ? localSubject : BangumiSubjectCandidate(
    id: subject, name: 'Same 第$season季', nameCn: '', coverUrl: url,
  ),
  posterFile: poster,
  fallbackThumbnailFile: frame,
  remoteCoverUrl: url,
);

Finder get _placeholder => find.byKey(const ValueKey('history-cover-title'));

Widget _host(Widget child) => MediaQuery(
  data: const MediaQueryData(),
  child: Directionality(textDirection: TextDirection.ltr, child: Center(child: child)),
);

Future<File> _warm(WidgetTester tester, int number) async {
  final file = File('synthetic-$number.png');
  final key = await ResizeImage(FileImage(file), width: canonicalPosterCacheWidth(1))
      .obtainKey(ImageConfiguration.empty);
  final image = await tester.runAsync(() => createTestImage(width: 48, height: 72));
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

  testWidgets('warm recent LRU, inherited keys and replaced videos never supply art', (t) async {
    var requests = 0;
    final dir = Directory.systemTemp.createTempSync('history-thumb-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final client = MockClient((_) async {
      requests++;
      fail('unexpected remote request');
    });
    final cache = RecentThumbCache(
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
      coverClient: client,
    );
    addTearDown(cache.close);
    addTearDown(client.close);
    final media = File(p.join(dir.path, 'episode.mkv'))..createSync();
    final revision = await t.runAsync(
      () => LocalFileMediaSourceProvider.localFileRevisionForAsync(media.path),
    );
    expect(revision, isNotNull);
    final row = _row(path: media.path, sourceRevision: revision);
    final recent = RecentWatchEntry(
      locator: media.path, seriesKey: 'show', episodeKey: 's1e1', episodeNumber: 1,
      displayTitle: row.title, lastPosition: Duration.zero, duration: Duration.zero,
      lastOpenedAt: row.at, localFileRevision: revision,
    );
    final pixels = Uint8List(160 * 90 * 4);
    pixels.fillRange(0, pixels.length ~/ 2, 200);
    for (final (i, key) in [
      recent.thumbnailSourceKey, deriveThumbnailCacheKey('other'), recent.thumbnailSourceKey,
    ].indexed) {
      if (i == 2) media.writeAsBytesSync([1, 2, 3]);
      final frame = await t.runAsync(() async {
        await cache.storeRgba(key, pixels, 160, 90);
        return cache.lookupUsableCover(key);
      });
      expect(frame, isNotNull);
      await t.pumpWidget(_host(HistoryThumbnail(
        row: row, generation: i, lookup: (_) async => _card(frame: frame),
      )));
      await t.pumpAndSettle();
      expect(find.byType(Image), findsNothing);
      expect(_placeholder, findsOneWidget);
    }
    expect(requests, 0);
  });

  testWidgets('library art wins for the exact work and season, never the frame', (t) async {
    final poster = await _warm(t, 201);
    final other = await _warm(t, 202);
    final library = _card(poster: poster, frame: other);
    final remake = _card(work: 'remake', poster: other);
    final rows = [_row(position: 19200), _row(episode: 11, position: 2400)];
    await t.pumpWidget(_host(Row(children: [
      for (final row in rows)
        HistoryThumbnail(row: row, generation: 1,
            lookup: (r) async => historyLibraryCard(r, [remake, library])),
    ])));
    await t.pumpAndSettle();
    expect(t.widgetList<Image>(find.byType(Image)).map(_path), [poster.path, poster.path]);
    expect(rows.map((r) => historyProgress(r).label), ['16%', '2%']);
    expect(historyLibraryCard(rows.first, [library, library]), isNull);
    expect(historyLibraryCard(rows.first, [remake]), isNull);
    for (final (i, card) in [
      _card(poster: other, season: 2), _card(poster: other, seasons: 2), remake,
    ].indexed) {
      await t.pumpWidget(_host(HistoryThumbnail(
        row: rows.first, generation: i, lookup: (_) async => card,
      )));
      await t.pumpAndSettle();
      expect(find.byType(Image), findsNothing);
      expect(_placeholder, findsOneWidget);
    }
  });

  testWidgets('only an explicitly bound season supplies an aggregate poster', (t) async {
    const url = 'https://lain.bgm.tv/pic/cover/l/ab/cd/321.jpg';
    final aggregate = await _warm(t, 203);
    final reads = <String>[];
    StreamCoverImage.resolveForTesting = (uri, _) async {
      reads.add(uri);
      return null;
    };
    addTearDown(() => StreamCoverImage.resolveForTesting = null);
    var generation = 0;
    Future<void> show({
      String name = 'Same 第2季',
      String? remote = url,
      int season = 2,
      WorkspaceMatchStatus status = WorkspaceMatchStatus.manual,
    }) async {
      final card = _card(
        seasons: 3, poster: aggregate, url: remote, status: status,
        localSubject: BangumiSubjectCandidate(
          id: 321, name: name, nameCn: '', coverUrl: url,
        ),
      );
      await t.pumpWidget(_host(HistoryThumbnail(
        row: _row(season: season), generation: generation++, lookup: (_) async => card,
      )));
      await t.pumpAndSettle();
      expect(find.byType(Image), findsNothing);
    }

    await show(name: 'Same');
    await show(season: 1);
    await show(remote: 'https://lain.bgm.tv/pic/cover/l/ab/cd/999.jpg');
    await show(status: WorkspaceMatchStatus.unmatched);
    expect(reads, isEmpty);
    await show();
    await show(status: WorkspaceMatchStatus.matched);
    expect(reads, [url, url]);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a deduplicated online subject borrows only its bound local URL', (t) async {
    const url = 'https://lain.bgm.tv/pic/cover/l/ab/cd/987.jpg';
    const work = 'bangumi:987';
    final poster = await _warm(t, 204);
    final reads = <String>[];
    StreamCoverImage.resolveForTesting = (uri, _) async {
      reads.add(uri);
      return null;
    };
    addTearDown(() => StreamCoverImage.resolveForTesting = null);
    WorkspaceHistoryRow row(String key, [int? season]) => _row(
      online: true, work: work, chapter: key, season: season,
      path: 'vela-stream://${Uri.encodeComponent(work)}/${Uri.encodeComponent(key)}',
    );
    final local = _card(
      seasons: 2, poster: poster, url: url, status: WorkspaceMatchStatus.matched,
      localSubject: BangumiSubjectCandidate(
        id: 987, name: 'Same 第2季', nameCn: '', coverUrl: url,
      ),
    );
    final official = row('$work:ep:344');
    expect(historyLibraryCard(official, [local]), isNull);
    var generation = 0;
    Future<void> show(WorkspaceHistoryRow item, List<WorkspaceSeriesCardModel> cards) async {
      await t.pumpWidget(_host(HistoryThumbnail(
        row: item, generation: generation++, lookup: (r) async => historyPosterCard(r, cards),
      )));
      await t.pumpAndSettle();
      expect(find.byType(Image), findsNothing);
    }
    await show(official, [local, local]);
    await show(row('provisional:v1:b987:s1:main:1', 1), [local]);
    await show(row('bangumi:988:ep:344'), [local]);
    expect(reads, isEmpty);
    await show(official, [local]);
    await show(row('provisional:v1:b987:s2:main:1', 2), [local]);
    expect(reads, [url, url]);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('online subject, exact chapter and provisional season use only the library URL',
      (t) async {
    const url = 'https://lain.bgm.tv/pic/cover/l/ab/cd/123.jpg';
    final root = Directory.systemTemp.createTempSync('history-cover-');
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    final previous = StreamCoverCache.instance;
    final requests = <String>[];
    final cache = StreamCoverCache.instance = StreamCoverCache(
      dataDir: data,
      clientFactory: () async => MockClient((request) async {
        requests.add(request.url.toString());
        fail('unexpected network request');
      }),
    );
    addTearDown(() {
      StreamCoverImage.resolveForTesting = null;
      StreamCoverCache.instance = previous;
      cache.close();
      root.deleteSync(recursive: true);
    });
    const work = 'bangumi:123';
    final card = _card(work: work, subject: 123, season: 2, url: url);
    WorkspaceHistoryRow online(String key, {int? season, bool disabled = false}) =>
        _row(work: work, chapter: key, season: season, online: true, disabled: disabled,
          path: 'vela-stream://${Uri.encodeComponent(work)}/${Uri.encodeComponent(key)}');
    final directory = Directory(data.child('stream_covers'))..createSync(recursive: true);
    final file = File(p.join(directory.path, '${deriveThumbnailCacheKey(url)}.jpg'));
    await t.pumpWidget(_host(const SizedBox()));
    final context = t.element(find.byType(Center));
    await t.runAsync(() async {
      final image = await createTestImage(width: 48, height: 72);
      final bytes = (await image.toByteData(format: ImageByteFormat.png))!;
      image.dispose();
      await file.writeAsBytes(bytes.buffer.asUint8List());
      final resolved = (await cache.resolve(url))!;
      if (!context.mounted) throw StateError('unmounted');
      await precacheImage(ResizeImage(FileImage(resolved),
          width: canonicalPosterCacheWidth(1)), context);
    });
    expect(cache.peek(url)?.path, file.path);
    StreamCoverImage.resolveForTesting = (requested, _) async {
      requests.add(requested);
      return null;
    };
    final official = online('$work:ep:456');
    final provisional = online('provisional:v1:b123:s2:main:1', season: 2);
    await t.pumpWidget(_host(Row(children: [
      for (final entry in [official, provisional])
        HistoryThumbnail(row: entry, generation: 1,
            lookup: (r) async => historyLibraryCard(r, [card])),
    ])));
    await t.pumpAndSettle();
    expect(t.widgetList<Image>(find.byType(Image)).map(_path), [file.path, file.path]);
    expect(requests, isEmpty);
    for (final (i, pair) in [
      (online('bangumi:124:ep:456'), card),
      (online('$work:ep:456', disabled: true), card),
      (online('provisional:v1:b123:s1:main:1', season: 1), card),
      (online('provisional:v1:b123:s2:main:2', season: 2), card),
      (online('opaque'), card),
      (official, _card(work: work, subject: 124, url: url)),
    ].indexed) {
      await t.pumpWidget(_host(HistoryThumbnail(
        row: pair.$1, generation: i, lookup: (_) async => pair.$2,
      )));
      await t.pumpAndSettle();
      expect(find.byType(StreamCoverImage), findsNothing);
      expect(_placeholder, findsOneWidget);
    }
    expect(requests, isEmpty);
    const missing = 'https://lain.bgm.tv/pic/cover/l/ab/cd/missing.jpg';
    await t.pumpWidget(_host(HistoryThumbnail(
      row: official, generation: 10,
      lookup: (_) async => _card(work: work, subject: 123, url: missing),
    )));
    await t.pumpAndSettle();
    expect(requests, [missing]);
    expect(_placeholder, findsOneWidget);
    expect(t.getSize(find.byType(HistoryThumbnail)), const Size(48, 72));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('library and history share providers, recycled profile drops late covers', (t) async {
    final first = await _warm(t, 211);
    final next = await _warm(t, 212);
    final current = _card(poster: next, frame: first);
    final obsolete = Completer<File?>();
    var cancelled = false;
    final requests = <String>[];
    const url = 'https://lain.bgm.tv/pic/cover/l/ab/cd/211.jpg';
    StreamCoverImage.resolveForTesting = (uri, token) {
      requests.add(uri);
      token.addListener(() => cancelled = true);
      return obsolete.future;
    };
    addTearDown(() => StreamCoverImage.resolveForTesting = null);
    final rows = [_row(position: 19200), _row(episode: 11, position: 2400)];
    Widget page(int profile) => MaterialApp(home: Scaffold(body: WorkspaceHistoryPage(
      binding: profile,
      revision: 1,
      load: () async => profile == 1 ? [rows.first] : rows,
      lookup: (row) async => historyLibraryCard(row, [profile == 1 ? _card(url: url) : current]),
      detailsFor: (_) => null,
      onBack: () => fail('unexpected back'),
    )));
    await t.pumpWidget(MaterialApp(home: Scaffold(body: SizedBox(
      width: 120, height: 250, child: VelaPosterCard(
        title: current.title, posterFile: current.posterFile,
        fallbackThumbnailFile: current.fallbackThumbnailFile,
        onTap: () => fail('unexpected navigation'),
      ),
    ))));
    await t.pumpAndSettle();
    final reference = t.widget<Image>(find.byType(Image)).image;
    await t.pumpWidget(page(1));
    await t.pump();
    await t.pump();
    expect(requests, [url]);
    await t.pumpWidget(page(2));
    await t.pumpAndSettle();
    expect(cancelled, isTrue);
    obsolete.complete(first);
    await t.pumpAndSettle();
    expect(t.widgetList<Image>(find.byType(Image)).map((image) => image.image),
        [reference, reference]);
    expect(t.widgetList<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
        .map((bar) => bar.value), [.16, .02]);
    expect(requests, [url]);
    await t.pumpWidget(const SizedBox());
    expect(t.takeException(), isNull);
  });

  testWidgets('bad local poster keeps the title and never opens a cached frame', (t) async {
    final frame = await _warm(t, 301);
    final bad = File('broken-poster.png');
    final provider = FileImage(bad);
    final decode = Completer<ImageInfo>();
    imageCache.putIfAbsent(provider, () => OneFrameImageStreamCompleter(decode.future));
    addTearDown(() => imageCache.evict(provider));
    await t.pumpWidget(_host(HistoryThumbnail(
      row: _row(), generation: 1,
      lookup: (_) async => _card(poster: bad, frame: frame),
    )));
    await t.pump();
    expect(t.widget<Image>(find.byType(Image)).image, provider);
    decode.completeError(StateError('bad poster'));
    await t.pumpAndSettle();
    expect(_placeholder, findsOneWidget);
    expect(t.widget<RichText>(find.byType(RichText)).text.toPlainText(), 'Same');
    expect(t.getSize(find.byType(HistoryThumbnail)), const Size(48, 72));
    expect(t.takeException(), isNull);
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
      expect(t.getSize(find.byType(HistoryThumbnail)), const Size(48, 72));
      expect(_placeholder, findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(historyProgress(row).fraction, 31000 / 120000);
      expect(t.widget<RichText>(find.byType(RichText)).text.toPlainText(), row.title);
    }
    expect(reads, 0);
  });

  testWidgets('projection, episode, route and revision invalidate a pending image', (t) async {
    final stale = await _warm(t, 1);
    final fresh = await _warm(t, 2);
    final pending = <Completer<WorkspaceSeriesCardModel?>>[];
    Future<void> show(WorkspaceHistoryRow row, int generation) => t.pumpWidget(
      _host(HistoryThumbnail(row: row, generation: generation, lookup: (_) {
        final next = Completer<WorkspaceSeriesCardModel?>();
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
    pending.last.complete(_card(poster: fresh));
    await t.pumpAndSettle();
    expect(_path(t.widget<Image>(find.byType(Image))), fresh.path);
    for (final old in pending.take(5)) {
      old.complete(_card(poster: stale));
      await t.pump();
      expect(_path(t.widget<Image>(find.byType(Image))), fresh.path);
    }
    await show(_row(episode: 3, duration: null), 2);
    expect(find.byType(Image), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(t.getSize(find.byType(HistoryThumbnail)), const Size(48, 72));
    await t.pumpWidget(const SizedBox());
    pending.last.completeError(StateError('late error'));
    await t.pump();
    expect(t.takeException(), isNull);
  });

  testWidgets('timeout and error stay empty, a fresh generation retries', (t) async {
    final pending = Completer<WorkspaceSeriesCardModel?>();
    final fresh = await _warm(t, 3);
    Future<void> show(int generation) => t.pumpWidget(_host(HistoryThumbnail(
      row: _row(completed: true),
      generation: generation,
      lookup: (_) => switch (generation) {
        1 => pending.future,
        2 => throw const FileSystemException('unavailable'),
        _ => Future.value(_card(poster: fresh)),
      },
    )));
    await show(1);
    await t.pump(const Duration(seconds: 6));
    pending.complete(_card(poster: fresh));
    await t.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await show(2);
    await t.pumpAndSettle();
    expect(_placeholder, findsOneWidget);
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
            return _card(poster: files[row.episodeNumber]);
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
    expect(_placeholder, findsNWidgets(4));
    for (final element in find.byType(HistoryThumbnail).evaluate()) {
      expect(element.size, const Size(48, 72));
    }
    debugPrint('History widget reads=$reads hits=8/12 available=8/8 '
        'duplicate=0 mismatch=0 fallback=4/12');
  });

  testWidgets('120 rows, lazy jump sequence and sampled tester memory', (t) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final pending = <int, Completer<WorkspaceSeriesCardModel?>>{};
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
      height: 288,
      child: ListView.builder(
        controller: scroll,
        itemCount: 120,
        itemExtent: 72,
        itemBuilder: (_, i) => Center(child: HistoryThumbnail(
          row: _row(episode: i + 1),
          generation: 1,
          lookup: (row) {
            reads++;
            final number = row.episodeNumber!;
            return (pending[number] = Completer<WorkspaceSeriesCardModel?>()).future;
          },
        )),
      ),
    )));
    final firstReads = reads;
    expect(firstReads, inInclusiveRange(4, 119));
    for (final index in [0, 16, 32, 48, 64, 80, 96, 116, 64, 0]) {
      scroll.jumpTo(index * 72.0);
      await t.pump();
      final cards = t.widgetList<HistoryThumbnail>(
          find.byType(HistoryThumbnail, skipOffstage: false)).length;
      if (cards > peakCards) peakCards = cards;
      for (final item in pending.entries) {
        final file = files[item.key] ??= await _warm(t, item.key);
        item.value.complete(_card(poster: file));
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
    expect(peakCards, lessThan(20));
    expect(samples, 10);
    debugPrint('History simulated list 120, visible checks=40/40, '
        'firstReads=$firstReads totalReads=$reads unique=${files.length} '
        'peakMounted=$peakCards samples=$samples '
        'cacheBytes=$initialBytes..$peakBytes rssBytes=$initialRss..$peakRss');
    await t.pumpWidget(const SizedBox());
    expect(t.takeException(), isNull);
  });

  testWidgets('simplified history row keeps verified covers across refresh/detail return and blocks mismatch', (t) async {
    final poster = await _warm(t, 401);
    final wrongSeason = _card(poster: poster, season: 2);
    final aggregate = _card(poster: poster, seasons: 2);
    final matched = _card(poster: poster, season: 1);
    final row1 = _row(episode: 1, season: 1, revision: 3, sourceRevision: 'v3');
    final row2 = _row(episode: 2, season: 1, revision: 3, sourceRevision: 'v3');
    final row3 = _row(episode: 3, season: 1, revision: 3, sourceRevision: 'v3');
    var openedDetails = 0;
    Widget page(int revision, {bool active = true}) => MaterialApp(
      home: Scaffold(
        body: WorkspaceHistoryPage(
          binding: 'same-binding',
          revision: revision,
          active: active,
          load: () async => [row1, row2, row3],
          lookup: (r) async => switch (r.episodeNumber) {
            1 => historyLibraryCard(r, [matched]),
            2 => historyLibraryCard(r, [wrongSeason]),
            _ => historyLibraryCard(r, [aggregate]),
          },
          detailsFor: (_) => () async { openedDetails++; },
          onBack: () => fail('unexpected back'),
        ),
      ),
    );
    Finder inRow(String key) => find.descendant(
      of: find.byKey(ValueKey(key)),
      matching: find.byType(Image),
    );
    Finder placeholderInRow(String key) => find.descendant(
      of: find.byKey(ValueKey(key)),
      matching: _placeholder,
    );
    await t.pumpWidget(page(1));
    await t.pumpAndSettle();
    expect(find.byIcon(Icons.expand_more), findsNothing);
    expect(inRow(row1.rowKey), findsOneWidget);
    expect(_path(t.widget<Image>(inRow(row1.rowKey))), poster.path);
    expect(placeholderInRow(row2.rowKey), findsOneWidget);
    expect(placeholderInRow(row3.rowKey), findsOneWidget);

    // Open details from the simplified row body, deactivate, then return & refresh.
    await t.tap(find.descendant(
      of: find.byKey(ValueKey(row1.rowKey)),
      matching: find.byType(HistoryThumbnail),
    ));
    await t.pumpAndSettle();
    expect(openedDetails, 1);
    await t.pumpWidget(page(1, active: false));
    await t.pumpAndSettle();
    await t.pumpWidget(page(2, active: true));
    await t.pumpAndSettle();
    expect(inRow(row1.rowKey), findsOneWidget);
    expect(_path(t.widget<Image>(inRow(row1.rowKey))), poster.path);
    expect(placeholderInRow(row2.rowKey), findsOneWidget);
    expect(placeholderInRow(row3.rowKey), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    expect(t.takeException(), isNull);
  });
}
