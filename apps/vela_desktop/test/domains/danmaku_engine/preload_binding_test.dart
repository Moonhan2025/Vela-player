import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

const _server = 'http://localhost';
const _title = '至高之力';
const _catalogue = '$_title(2026)【动漫】from dandan';

class _Ready extends DanmuApiSidecarClient {
  _Ready(http.Client transport, DateTime Function() clock)
    : super(
        baseEndpoint: _server,
        launcherPath: 'managed',
        parentEnvironmentOverride: const {},
        clock: clock,
        httpClient: transport,
      );

  @override
  Future<bool> ensureSidecarAvailable() async => true;
}

MediaItem _episode(int n) => MediaItem(
  id: 'ep$n',
  providerId: 'stream',
  kind: MediaSourceKind.communityExtension,
  displayTitle: '$_title【第$n集】',
  locator: 'vela-stream://series/$n',
  metadata: {'seasonNumber': '1', 'seasonEpisodeNumber': '$n', 'absoluteEpisodeNumber': '$n', 'year': '2026'},
  episodeIdentity: MediaEpisodeIdentity(
    series: const MediaIdentity(canonicalId: 'bangumi:42', title: _title),
    episodeKey: 's01e0$n',
    episodeIndex: n,
    episodeNumber: n,
  ),
);

// Read the real managed child environment, without starting an external process.
Future<int> _managedQuota(Directory dir) async {
  final launcher = await File(p.join(dir.path, 'start.ps1')).create();
  await File(p.join(dir.path, 'server.js')).create();
  int? quota;
  final client = DanmuApiSidecarClient(
    launcherPath: launcher.path,
    baseEndpoint: 'http://127.0.0.1:9321',
    parentEnvironmentOverride: const {},
    httpClient: MockClient((_) async => http.Response('', 503)),
    portOccupied: (_, _) async => false,
    probePort: () async => false,
    processStarter: (exe, args, {workingDirectory, environment, includeParentEnvironment = true}) async {
      quota = int.parse(environment?['RATE_LIMIT_MAX_REQUESTS'] ?? '3');
      return null;
    },
  );
  addTearDown(client.dispose);
  await client.ensureSidecarAvailable();
  return quota!;
}

void main() {
  late DanmakuSessionCoordinator session;
  late VelaDanmakuPipeline pipeline;
  late DiskDanmakuBindingStore store;
  late MediaItem item;
  late Directory dir;
  late DateTime now;
  late int generation, quota;
  late String mode;
  late List<String> calls, notices;
  late List<int> comments;
  late bool disposed;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vela-preload-');
    now = DateTime.now();
    generation = 1;
    quota = 12;
    item = _episode(1);
    mode = 'success';
    calls = [];
    notices = [];
    comments = [];
    disposed = false;
    final client = _Ready(
      MockClient((req) async {
        http.Response json(Object data) => http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
        final path = req.url.path;
        calls.add(path);
        if (path.endsWith('/search/anime')) {
          return json({
            'animes': [
              {'animeId': 11, 'animeTitle': '$_title(2026)【动漫】from animeko', 'episodeCount': 12, 'type': '动漫'},
            ],
          });
        }
        if (path.contains('/bangumi/')) {
          final auto = path.endsWith('/11');
          return json({
            'bangumi': {
              'animeTitle': auto ? '$_title(2026)【动漫】from animeko' : _catalogue,
              'episodes': [
                for (var n = 1; n <= 12; n++)
                  {'episodeId': (auto ? 100 : 200) + n, 'episodeTitle': '【${auto ? "animeko" : "dandan"}】 第$n集'},
              ],
            },
          });
        }
        if (path.contains('/comment/')) {
          final id = int.parse(req.url.pathSegments.last);
          comments.add(id);
          if (comments.length > quota) return http.Response('', 429);
          if (id == 202) {
            switch (mode) {
              case 'slow':
                await Future<void>.delayed(const Duration(milliseconds: 2500));
              case 'empty':
                return json({'comments': <Object>[]});
              case 'TLS':
                throw const HandshakeException('TLS handshake failed');
              case 'limited':
                return http.Response('', 429, headers: {'retry-after': '60'});
              case 'default':
                return http.Response('', 429);
            }
          }
          return json({
            'comments': [
              for (var i = 0; i < 320; i++) {'p': '${i * 4},1,16777215', 'm': '$id-$i'},
            ],
          });
        }
        return json({});
      }),
      () => now,
    );
    pipeline = VelaDanmakuPipeline(sidecarClient: client, userDanmakuDir: dir.path);
    store = DiskDanmakuBindingStore(persistToDisk: false);
    session = DanmakuSessionCoordinator(
      bindingCache: store,
      danmakuPipeline: pipeline,
      clock: () => now,
      mediaProvider: LocalFileMediaSourceProvider(historyStore: LocalWatchHistoryStore(persistToDisk: false)),
      readSession: () => (
        generation: generation,
        item: item,
        identity: item.episodeIdentity,
        playback: const PlaybackState(status: PlaybackStatus.playing, duration: Duration(minutes: 23)),
        visible: true,
      ),
      readDisplayInfo: (_, _) => null,
      readInterpolatedPosition: () => Duration.zero,
      seekTo: (_) async {},
      publishToast: (title, {subtitle, kind = VelaToastKind.info}) => notices.add('$title $subtitle'),
      onChanged: () {},
      persistToDisk: false,
    )..attach();
    addTearDown(() async {
      if (!disposed) session.dispose();
      await pipeline.dispose();
      await store.close();
      await dir.delete(recursive: true);
    });
  });

  Future<void> waitUntil(bool Function() done) async {
    final watch = Stopwatch()..start();
    while (!done()) {
      if (watch.elapsed >= const Duration(seconds: 5)) fail('calls=$calls notices=$notices');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> bind(int n) async {
    expect(
      await session.bindDanmakuEpisode(
        episodeId: 200 + n,
        label: '$_catalogue · 第$n集',
        bangumiId: 22,
        bangumiTitle: _catalogue,
        providerEpisodeNumber: n,
        serverUrl: _server,
        serverLabel: 'fixture',
      ),
      isTrue,
    );
    expect(store.getSeries('bangumi:42', seasonNumber: 1)?.isManual, isTrue);
    calls.clear();
    notices.clear();
  }

  void enter(int n, {bool preload = true}) {
    final next = _episode(n);
    if (preload) session.preloadStream(next, () => true);
    generation++;
    session.cancelLoad();
    item = next;
    session.loadForCurrent(item, generation);
  }

  test('R1 managed default covers E01 automatic, manual, E02 and E03', () async {
    quota = await _managedQuota(dir);
    session.loadForCurrent(item, generation);
    await waitUntil(() => pipeline.lastMatchedEpisodeId == 101);
    await bind(1);
    for (final n in [2, 3]) {
      enter(n);
      await waitUntil(() => pipeline.lastMatchedEpisodeId == 200 + n || notices.any((m) => m.contains('限流')));
      expect(pipeline.lastMatchedEpisodeId, 200 + n);
    }
    expect(comments, [101, 201, 202, 203]);
    expect(quota, 12);
    expect(notices.join(), isNot(contains('限流')));
  });

  for (final (id, outcome) in [('R2', 'success'), ('R3', 'slow'), ('R4', 'empty'), ('R5', 'limited'), ('R7', 'TLS')]) {
    test('$id manual season preload $outcome has one catalogue and one comment request', () async {
      await bind(1);
      mode = outcome;
      enter(2);
      if (outcome == 'success' || outcome == 'slow') {
        await waitUntil(() => pipeline.lastMatchedEpisodeId == 202);
      } else {
        await waitUntil(() => notices.isNotEmpty || session.danmakuSearchPromptVersion > 0);
        await pumpEventQueue();
      }
      expect(calls, ['/api/v2/bangumi/22', '/api/v2/comment/202']);
      expect(store.getSeries('bangumi:42', seasonNumber: 1)?.isManual, isTrue);
      expect(session.danmakuSearchPromptVersion, 0);
      if (outcome == 'limited') {
        expect(notices, hasLength(1));
        expect(notices.single, contains('已绑定'));
        expect(notices.single, contains('限流'));
        expect(notices.single, contains('自动重试'));
      } else if (outcome == 'TLS' || outcome == 'empty') {
        expect(notices.single, contains('保留'));
        expect(notices.single.contains('TLS'), outcome == 'TLS');
        enter(3);
        await waitUntil(() => pipeline.lastMatchedEpisodeId == 203);
        expect(comments, [201, 202, 203]);
      }
    });
  }

  for (final action in ['recover', 'limited again', 'switch', 'hide', 'rebind', 'dispose']) {
    test('R8 single controlled recovery with $action', () async {
      await bind(1);
      final seconds = action == 'recover' ? 30 : 60;
      mode = seconds == 30 ? 'default' : 'limited';
      final timers = <(Timer, void Function())>[];
      runZoned(
        () => enter(2),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration == Duration(seconds: seconds)) timers.add((timer, zone.bindCallback(callback)));
            return timer;
          },
        ),
      );
      await waitUntil(() => notices.isNotEmpty);
      expect(timers, hasLength(1));
      final (timer, fire) = timers.single;
      expect(timer.isActive, isTrue);
      now = now.add(Duration(seconds: seconds));
      if (action != 'limited again') mode = 'success';
      if (action == 'recover' || action == 'limited again') {
        timer.cancel();
        fire();
        await waitUntil(() => comments.length == 3);
        await pumpEventQueue();
        expect(timers, hasLength(1));
        expect(comments, [201, 202, 202]);
        if (action == 'recover') {
          await waitUntil(() => pipeline.lastMatchedEpisodeId == 202);
        }
      } else {
        switch (action) {
          case 'switch':
            enter(3, preload: false);
            await waitUntil(() => pipeline.lastMatchedEpisodeId == 203);
          case 'hide':
            session.toggleDanmakuVisible();
          case 'rebind':
            await bind(2);
          case 'dispose':
            session.dispose();
            disposed = true;
        }
        expect(timer.isActive, isFalse);
        fire();
        await pumpEventQueue();
        expect(comments.where((id) => id == 202), hasLength(action == 'rebind' ? 2 : 1));
        if (action == 'switch') expect(pipeline.lastMatchedEpisodeId, 203);
      }
    });
  }
}
