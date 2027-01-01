import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

// Only bypass process startup. Keep the transport, matcher and timeline real.
class _ReadyClient extends DanmuApiSidecarClient {
  _ReadyClient(http.Client httpClient)
    : super(
        baseEndpoint: 'http://localhost',
        launcherPath: 'managed',
        parentEnvironmentOverride: const {},
        httpClient: httpClient,
      );
  @override
  Future<bool> ensureSidecarAvailable() async => true;
}

const _title = '至高之力';
const _catalogue = '至高之力(2026)【动漫】from bahamut';
const _alias = '仮の原題';
MediaItem _episode(int n, {bool alias = false}) => MediaItem(
  id: 'ep$n',
  providerId: 'stream',
  kind: MediaSourceKind.communityExtension,
  displayTitle: '$_title【第$n集】',
  locator: 'vela-stream://series/$n',
  metadata: {
    'seasonNumber': '1',
    'seasonEpisodeNumber': '$n',
    'absoluteEpisodeNumber': '$n',
    'year': '2026',
    if (alias) 'originalTitle': _alias,
  },
  episodeIdentity: MediaEpisodeIdentity(
    series: const MediaIdentity(canonicalId: 'bangumi:42', title: _title),
    episodeKey: 's01e0$n',
    episodeIndex: n,
    episodeNumber: n,
  ),
);

void main() {
  late DanmakuSessionCoordinator session;
  late VelaDanmakuPipeline pipeline;
  late DiskDanmakuBindingStore store;
  late MediaItem item;
  late int generation;
  late List<String> searches, notices;
  late List<int> catalogues, comments;
  late Completer<void> started, aborted, release;
  late Duration delay;
  late bool alias, sparse, quietOpening, bound;

  setUp(() async {
    generation = 1;
    item = _episode(1);
    searches = [];
    notices = [];
    catalogues = [];
    comments = [];
    started = Completer();
    aborted = Completer();
    release = Completer();
    delay = Duration.zero;
    alias = sparse = quietOpening = bound = false;
    final dir = await Directory.systemTemp.createTemp('vela-fix7c-');
    final client = _ReadyClient(
      MockClient.streaming((req, body) async {
        await body.drain<void>();
        http.StreamedResponse json(Object data) => http.StreamedResponse(
          Stream.value(utf8.encode(jsonEncode(data))),
          200,
        );
        final path = req.url.path;
        if (path.endsWith('/search/anime')) {
          final keyword = req.url.queryParameters['keyword']!;
          searches.add(keyword);
          if (!started.isCompleted &&
              (alias
                  ? keyword == _alias
                  : sparse && searches.length == (bound ? 1 : 2))) {
            started.complete();
            unawaited(
              (req as http.AbortableRequest).abortTrigger!.then(
                (_) => aborted.complete(),
              ),
            );
            await release.future;
            return http.StreamedResponse(const Stream.empty(), 429);
          }
          return json({
            'animes': [
              {
                'animeId': 51779,
                'animeTitle': _catalogue,
                'episodeCount': 12,
                'type': '动漫',
              },
            ],
          });
        }
        final id = int.tryParse(req.url.pathSegments.last);
        if (path.contains('/bangumi/')) {
          catalogues.add(id!);
          return json({
            'bangumi': {
              'animeTitle': _catalogue,
              'episodes': [
                for (var n = 1; n <= 12; n++)
                  {'episodeId': 10001 + n, 'episodeTitle': '【bahamut】 第$n集'},
              ],
            },
          });
        }
        if (path.contains('/comment/')) {
          comments.add(id!);
          if (id == 10003) {
            if (started.isCompleted) {
              await Future.any([release.future, aborted.future]);
            }
            await Future<void>.delayed(delay);
          }
          final count = id == 10003
              ? 251
              : sparse
              ? 2
              : 320;
          return json({
            'comments': [
              for (var i = 0; i < count; i++)
                {
                  'p':
                      '${i * 4 + (quietOpening && id == 10003 ? 135 : 0)},1,16777215',
                  'm': '$id-$i',
                },
            ],
          });
        }
        return json({});
      }),
    );
    pipeline = VelaDanmakuPipeline(
      sidecarClient: client,
      userDanmakuDir: dir.path,
    );
    store = DiskDanmakuBindingStore(persistToDisk: false);
    session = DanmakuSessionCoordinator(
      bindingCache: store,
      danmakuPipeline: pipeline,
      mediaProvider: LocalFileMediaSourceProvider(
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      ),
      readSession: () => (
        generation: generation,
        item: item,
        identity: item.episodeIdentity,
        playback: const PlaybackState(
          status: PlaybackStatus.playing,
          duration: Duration(minutes: 23, seconds: 45),
        ),
        visible: true,
      ),
      readDisplayInfo: (_, _) => null,
      readInterpolatedPosition: () => Duration.zero,
      seekTo: (_) async {},
      publishToast: (title, {subtitle, kind = VelaToastKind.info}) =>
          notices.add('$title $subtitle'),
      onChanged: () {},
      persistToDisk: false,
    )..attach();
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      session.dispose();
      await pipeline.dispose();
      await store.close();
      await dir.delete(recursive: true);
    });
  });

  Future<void> mounted(int id) async {
    final clock = Stopwatch()..start();
    while (pipeline.lastMatchedEpisodeId != id ||
        pipeline.totalMergedCount == 0) {
      if (clock.elapsed >= const Duration(seconds: 2)) {
        fail('Waiting for $id, got $comments / $searches / $notices');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> first() async {
    session.loadForCurrent(item, generation);
    await mounted(10002);
    expect(store.getSeries('bangumi:42', seasonNumber: 1)?.catalogId, '51779');
  }

  void next({bool preload = true}) {
    final next = _episode(2);
    if (preload) session.preloadStream(next, () => true);
    generation++;
    session.cancelLoad();
    item = next;
    session.loadForCurrent(item, generation);
  }

  test(
    'a restored series also aborts a blocked supplement on switch',
    () async {
      bound = sparse = true;
      await store.putSeries(
        DanmakuSeriesBinding(
          seriesKey: 'bangumi:42',
          seasonNumber: 1,
          bangumiId: 51779,
          bangumiTitle: _catalogue,
          serverUrl: 'http://localhost',
          serverLabel: 'fixture',
          updatedAt: DateTime.now(),
        ),
      );
      await first();
      await started.future.timeout(const Duration(seconds: 2));
      next(preload: false);
      await mounted(10003);
      expect(aborted.isCompleted, isTrue);
      expect(comments, [10002, 10003]);
      expect(catalogues, [51779, 51779]);
      expect(pipeline.totalMergedCount, 251);
      release.complete();
      await pumpEventQueue();
      expect(pipeline.lastMatchedEpisodeId, 10003);
    },
  );

  test('retiring a slow load also retires its pending toast', () async {
    await first();
    delay = const Duration(seconds: 3);
    next(preload: false);
    await Future.doWhile(() async {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      return !comments.contains(10003);
    }).timeout(const Duration(seconds: 2));
    session.onMediaClosing(++generation);
    await Future<void>.delayed(const Duration(milliseconds: 1600));
    expect(notices.join(), isNot(contains('正在加载弹幕')));
    expect(pipeline.totalMergedCount, 0);
  });

  test('immediate next aborts sparse ep1 enrichment and mounts ep2 before any late 429', () async {
    sparse = true;
    await first();
    await started.future.timeout(const Duration(seconds: 2));
    next();
    await mounted(10003);
    expect(aborted.isCompleted, isTrue);
    expect(comments, [10002, 10003]);
    expect(catalogues, [51779, 51779]);
    expect(searches, [_title, _title]);
    expect(pipeline.totalMergedCount, 251);
    expect(pipeline.queryWindow(Duration.zero).single.text, '10003-0');
    release.complete();
    await pumpEventQueue();
    expect(pipeline.lastMatchedEpisodeId, 10003);
    expect(pipeline.currentSources, hasLength(1));
  });
  test(
    'superseded Fix-6B alias preload aborts without cooling the next lookup',
    () async {
      alias = true;
      session.preloadStream(_episode(1, alias: true), () => true);
      await started.future.timeout(const Duration(seconds: 2));
      session.discardStreamPreload();
      await pumpEventQueue();
      expect(aborted.isCompleted, isTrue);
      release.complete();
      await first();
      next();
      await mounted(10003);
      expect(searches, [_title, _alias, _title]);
    },
  );
  test(
    'a 950ms bound preload only requests the catalogue and ep2 once',
    () async {
      await first();
      delay = const Duration(milliseconds: 950);
      next();
      await mounted(10003);
      expect(catalogues, [51779, 51779]);
      expect(comments, [10002, 10003]);
      expect(searches, [_title]);
    },
  );
  test(
    'slow direct load signals progress and distinguishes a quiet opening',
    () async {
      await first();
      delay = const Duration(milliseconds: 1650);
      quietOpening = true;
      next(preload: false);
      await mounted(10003);
      expect(notices.join(), contains('正在加载弹幕'));
      expect(notices.join(), contains('02:15'));
      expect(pipeline.queryWindow(const Duration(seconds: 126)), isEmpty);
      expect(
        pipeline.queryWindow(const Duration(seconds: 135)).single.text,
        '10003-0',
      );
      expect(searches, [_title]);
    },
  );
}
