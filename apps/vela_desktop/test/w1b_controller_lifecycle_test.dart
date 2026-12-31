import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';

import 'package:flutter/widgets.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart' show MaterialApp, Scaffold;
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/platform/win32_wake_lock.dart';
import 'package:vela_desktop/src/playback/win32_plan_b_surface_host.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/ui/control_center/diagnostics_pane.dart';
import 'package:vela_desktop/src/ui/home_shelf_cover_coordinator.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

import 'control_center_ui_test.dart'
    show ControlCenterFakeDanmakuPipeline, ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend, ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

const _episode = MediaItem(
  id: 'ep1',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Frieren - 01.mkv',
  locator: 'Frieren - 01.mkv',
  episodeIdentity: MediaEpisodeIdentity(
    episodeKey: 'ep1',
    series: MediaIdentity(canonicalId: 'frieren', title: 'Frieren'),
    episodeIndex: 1,
  ),
);
const _nextEpisode = MediaItem(
  id: 'ep2',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Frieren - 02.mkv',
  locator: 'Frieren - 02.mkv',
  episodeIdentity: MediaEpisodeIdentity(
    episodeKey: 'ep2',
    series: MediaIdentity(canonicalId: 'frieren', title: 'Frieren'),
    episodeIndex: 2,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('mpv log storm updates the ring buffer without notifying the shell', () async {
    final backend = _Backend();
    final controller = _Controller(backend);
    addTearDown(controller.dispose);
    await controller.initialize();
    var notifications = 0;
    controller.addListener(() => notifications++);
    for (var index = 0; index < 350; index++) {
      backend.logs.add(BackendLogEntry(
        level: BackendLogLevel.warn,
        prefix: 'demux',
        message: 'log $index',
        timestamp: DateTime.utc(2026),
      ));
    }
    expect(controller.recentLogs, hasLength(300));
    expect(controller.recentLogs.last.message, 'log 349');
    expect(controller.logsRevisionListenable.value, 350);
    expect(notifications, 0);
  });

  test('toast publishes locally without notifying the shell', () {
    final controller = _Controller(_Backend());
    addTearDown(controller.dispose);
    var local = 0;
    var global = 0;
    controller.toastListenable.addListener(() => local++);
    controller.addListener(() => global++);
    controller.pushToast('saved');
    expect(controller.activeToast?.title, 'saved');
    expect(local, 1);
    expect(global, 0);
  });

  testWidgets('diagnostics renders new log lines without rebuilding its parent', (tester) async {
    final backend = _Backend();
    final controller = _Controller(backend);
    addTearDown(controller.dispose);
    await controller.initialize();
    var builds = 0;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) {
      builds++;
      return Scaffold(body: DiagnosticsPane(
        controller: controller,
        enhancementStatus: controller.enhancementStatus,
        snapshotLoader: () async => const StartupEnvironmentSnapshot(
          status: StartupStatus.ready,
        ),
      ));
    })));
    await tester.pump();
    final beforeLog = builds;
    backend.logs.add(BackendLogEntry(
      level: BackendLogLevel.warn,
      prefix: 'demux',
      message: 'visible log',
      timestamp: DateTime.utc(2026),
    ));
    await tester.pump();
    expect(find.text('[warn] demux: visible log'), findsOneWidget);
    backend.logs.add(BackendLogEntry(
      level: BackendLogLevel.warn,
      prefix: 'demux',
      message: 'Authorization: Basic dTpw https://private.invalid/video',
      timestamp: DateTime.utc(2026),
    ));
    await tester.pump();
    expect(find.textContaining('dTpw'), findsNothing);
    expect(find.textContaining('private.invalid'), findsNothing);
    expect(find.textContaining('<redacted>'), findsOneWidget);
    final report = controller.formatDiagnosticsReport(60);
    expect(report, isNot(contains('dTpw')));
    expect(report, isNot(contains('private.invalid')));
    expect(builds, beforeLog);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('confirmed Bangumi ID updates the live identity without notifying the shell', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final search = _BangumiSearch();
    final controller = _Controller(
      _Backend(),
      history: history,
      matcher: BangumiTitleMatcher(
        client: search,
        overrideStore: history,
        minRequestInterval: Duration.zero,
      ),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.openMediaItem(_episode, showToast: false);
    await pumpEventQueue();
    var global = 0;
    controller.addListener(() => global++);
    search.reply.complete(const [
      BangumiSubjectCandidate(id: 400602, name: 'Frieren', nameCn: '葬送的芙莉莲'),
    ]);
    await pumpEventQueue();
    expect(controller.currentIdentity?.series.bangumiId, 400602);
    expect(history.findByLocator(_episode.locator)?.bangumiSubjectId, 400602);
    expect(global, 0);
  });

  test('going home drops the wake lock before backend stop completes', () async {
    final backend = _Backend();
    final lock = Win32WakeLock(backend: _WakeBackend());
    final controller = _Controller(backend, wakeLock: lock);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.openMediaItem(_episode, showToast: false);
    expect(lock.isActive, isTrue);
    final blockedStop = backend.stopGate = Completer<void>();
    final close = controller.closeCurrentMedia();
    final activeWhenCloseReturned = lock.isActive;
    backend.emit(backend.currentState);
    final activeAfterStaleSample = lock.isActive;
    blockedStop.complete();
    await close;
    expect(activeWhenCloseReturned, isFalse);
    expect(activeAfterStaleSample, isFalse);
  });

  testWidgets('update shutdown releases wake lock and cancels window saves', (tester) async {
    final host = _StageHost();
    final lock = Win32WakeLock(backend: _WakeBackend());
    final controller = _Controller(
      _Backend(host: host),
      wakeLock: lock,
      settings: AppSettingsStore(),
    );
    addTearDown(controller.dispose);
    final aids = controller.systemWatchAidsCoordinator;
    aids.onPlaybackActiveChanged(true);
    aids.scheduleWindowBoundsSave();
    aids.onUpdateShutdown();
    final wakeReleased = !lock.isActive;
    aids.onPlaybackActiveChanged(true);
    aids.scheduleWindowBoundsSave();
    await tester.pump(const Duration(milliseconds: 300));
    expect(wakeReleased, isTrue);
    expect(lock.isActive, isFalse);
    expect(host.boundsReads, 0);
  });

  test('sleep shuts down playback before requesting system sleep', () async {
    final backend = _Backend();
    final lock = Win32WakeLock(backend: _WakeBackend());
    var requestedSleep = false;
    final controller = _Controller(
      backend,
      wakeLock: lock,
      onRequestSystemSleep: () async => requestedSleep = true,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.openMediaItem(_episode, showToast: false);
    final playing = backend.currentState;
    expect(lock.isActive, isTrue);
    final blockedStop = backend.stopGate = Completer<void>();
    await controller.setSleepTimerAction(SleepTimerAction.systemSleep);
    backend.emit(playing.copyWith(status: PlaybackStatus.completed, position: playing.duration));
    await pumpEventQueue();
    backend.emit(playing);
    final activeDuringShutdown = lock.isActive;
    final requestedBeforeStop = requestedSleep;
    blockedStop.complete();
    await pumpEventQueue();
    expect(activeDuringShutdown, isFalse);
    expect(requestedBeforeStop, isFalse);
    expect(requestedSleep, isTrue);
    expect(controller.sleepTimerNotifier.value, SleepTimerAction.off);
  });

  test('late manual binding cannot replace the next episode identity', () async {
    final pipeline = _DelayedBindingPipeline();
    final controller = _Controller(_Backend(), pipeline: pipeline);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.openMediaItem(_episode, showToast: false);
    final binding = controller.bindDanmakuEpisode(
      episodeId: 17, label: 'old episode', bangumiId: 400602,
    );
    await controller.openMediaItem(_nextEpisode, showToast: false);
    pipeline.binding.complete(const DanmakuLoadResult(
      episodeKey: 'ep1', sources: [], totalMergedCount: 1, densityBuckets: [],
    ));
    expect(await binding, isFalse);
    expect(controller.currentIdentity?.episodeKey, 'ep2');
    expect(controller.currentIdentity?.series.bangumiId, isNull);
  });

  test('a unique verified catalogue match also writes the series mapping', () async {
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'https://mock.invalid',
      httpClient: MockClient((request) async {
        final path = request.url.path;
        final Object body = switch (path) {
          _ when path.contains('/search/') => {
            'animes': [
              {'animeId': 19625, 'animeTitle': 'Frieren', 'episodeCount': 1},
            ],
          },
          _ when path.contains('/bangumi/') => {
            'bangumi': {
              'episodes': [
                {'episodeId': 101, 'episodeNumber': '1', 'episodeTitle': '第1话'},
              ],
            },
          },
          _ when path.contains('/comment/') => [
            {'timestampMs': 1, 'text': 'hello'},
          ],
          _ => {},
        };
        return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
      }),
    );
    addTearDown(client.dispose);
    final verified = await client.matchAndFetch(
      sourceId: 'danmu_api', fileName: 'Frieren', fallbackTitle: 'Frieren',
      fallbackEpisodeNumber: 1,
      context: DanmuSearchContext(
        ['Frieren'], absolute: 1, season: 1, seasonEpisode: 1, complete: true,
      ),
    );
    expect(verified, isA<VerifiedSeriesMatch>());
    final pipeline = _DelayedMatchPipeline();
    final bindings = DiskDanmakuBindingStore(persistToDisk: false);
    final controller = _Controller(_Backend(), pipeline: pipeline, bindings: bindings);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.openMediaItem(_episode, showToast: false);
    await pipeline.started.future;
    pipeline.result.complete(verified);
    await pumpEventQueue();
    expect(bindings.getSeries('frieren')?.bangumiId, 19625);
    expect(bindings.getSeries('frieren')?.mappingEvidence, 'verifiedCatalogue');
  });

  test('one remote danmaku merge sends one shell notification', () async {
    final pipeline = _DelayedMatchPipeline();
    final bindings = DiskDanmakuBindingStore(persistToDisk: false);
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final search = _BangumiSearch();
    final controller = _Controller(
      _Backend(), pipeline: pipeline, bindings: bindings, history: history,
      matcher: BangumiTitleMatcher(
        client: search, overrideStore: history, minRequestInterval: Duration.zero,
      ),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.openMediaItem(_episode, showToast: false);
    await pipeline.started.future;
    const cover = 'https://lain.bgm.tv/pic/cover/l/ed/dc/590353_M0laM.jpg';
    search.reply.complete(const [
      BangumiSubjectCandidate(id: 590353, name: 'Frieren', nameCn: '葬送的芙莉莲', coverUrl: cover),
    ]);
    await pumpEventQueue();
    expect(controller.currentIdentity?.series.bangumiId, 590353);
    await history.updateRecentMetadata(
      _episode.locator, bangumiSubjectId: 590353, bangumiCoverUrl: cover,
    );
    expect(history.findByLocator(_episode.locator)?.bangumiCoverUrl, cover);
    var notifications = 0;
    controller.addListener(() => notifications++);
    pipeline.result.complete(const DanmuMatchFetchResult(
      label: 'episode',
      episodeId: 1,
      serverUrl: '',
      serverLabel: '',
      bangumiId: 19625,
      comments: [
        DanmakuComment(
          id: 'remote',
          sourceId: 'danmu_api',
          timestamp: Duration(seconds: 2),
          text: 'on screen',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xFFFFFFFF,
        ),
      ],
    ));
    await pumpEventQueue();
    expect(controller.danmakuSources.any((source) => source.commentCount == 1), isTrue);
    expect(bindings.get(const DanmakuBindingKey(
      mediaCanonicalId: 'frieren', episodeKey: 'ep1',
    ))?.episodeId, 1);
    // An unverified match can bind this episode only.
    expect(bindings.getSeries('frieren'), isNull);
    expect(controller.currentIdentity?.series.bangumiId, 590353);
    expect(history.findByLocator(_episode.locator)?.bangumiSubjectId, 590353);
    expect(history.findByLocator(_episode.locator)?.bangumiCoverUrl, cover);
    expect(controller.displayInfoListenable.value['ep1']?.bangumiSubjectId, 590353);
    expect(notifications, 1);
  });

  test('closing media unblocks a drop waiting on a cancelled remote match', () async {
    final pipeline = _DelayedMatchPipeline();
    final controller = _Controller(_Backend(), pipeline: pipeline);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.openMediaItem(_episode, showToast: false);
    await pipeline.started.future;
    var completed = false;
    final drop = controller.handleDroppedPaths(['local.xml']).then((_) {
      completed = true;
    });
    await pumpEventQueue();
    await controller.closeCurrentMedia();
    await pumpEventQueue();
    final completedBeforeReply = completed;
    pipeline.result.complete(null);
    await drop;
    expect(completedBeforeReply, isTrue);
  });

  testWidgets('changing episode cancels the previous chapter retry immediately', (tester) async {
    final controller = _Controller(_Backend());
    addTearDown(controller.dispose);
    final timers = <Timer>[];
    await controller.initialize();
    await runZoned(
      () => controller.openMediaItem(_episode, showToast: false),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          if (duration == const Duration(milliseconds: 150)) timers.add(timer);
          return timer;
        },
      ),
    );
    expect(timers.single.isActive, isTrue);
    final next = controller.openMediaItem(_nextEpisode, showToast: false);
    final stillActive = timers.single.isActive;
    await next;
    controller.dispose();
    expect(stillActive, isFalse);
  });

  test('late Bangumi response after dispose produces no display publication', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final search = _BangumiSearch();
    final controller = _Controller(
      _Backend(),
      history: history,
      matcher: BangumiTitleMatcher(client: search, overrideStore: history),
    );
    addTearDown(controller.dispose);
    controller.requestDisplayInfoForPaths([_episode.locator]);
    await search.started.future;
    var updates = 0;
    controller.displayInfoListenable.addListener(() => updates++);
    controller.dispose();
    search.reply.complete(const [
      BangumiSubjectCandidate(id: 400602, name: 'Frieren', nameCn: '葬送的芙莉莲'),
    ]);
    await pumpEventQueue();
    expect(updates, 0);
  });

  test('reopening the same locator publishes one display backfill', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final search = _BangumiSearch();
    final controller = _Controller(
      _Backend(),
      history: history,
      matcher: BangumiTitleMatcher(
        client: search, overrideStore: history, minRequestInterval: Duration.zero,
      ),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.openMediaItem(_episode, showToast: false);
    await search.started.future;
    await controller.closeCurrentMedia();
    await controller.openMediaItem(_episode, showToast: false);
    var backfills = 0;
    controller.displayInfoListenable.addListener(() {
      if (controller.displayInfoListenable.value['ep1']?.bangumiSubjectId == 400602) {
        backfills++;
      }
    });
    search.reply.complete(const [
      BangumiSubjectCandidate(id: 400602, name: 'Frieren', nameCn: '葬送的芙莉莲'),
    ]);
    await pumpEventQueue();
    expect(backfills, 1);
  });

  for (final action in ['drop', 'forward', 'close', 'override EOF']) {
    test('local input waits through a quality transition: $action', () async {
      final backend = _Backend();
      final controller = _Controller(backend);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.handleDroppedPaths([_episode.locator, _nextEpisode.locator]);
      final gate = backend.widthGate = Completer<void>();
      final switching = controller.switchQualitySlot(1);
      await pumpEventQueue();
      expect(controller.busy, isTrue);
      const file = 'Frieren - 03.mkv';
      Future<void>? drop;
      if (action == 'forward') {
        controller.dispatchForwardedLaunch(SingleInstanceLaunchPayload([file]));
        await Future<void>.delayed(const Duration(milliseconds: 400));
      } else {
        drop = controller.handleDroppedPaths([file]);
      }
      await pumpEventQueue();
      Future<void>? next;
      if (action == 'override EOF') {
        backend.emit(backend.currentState.copyWith(status: PlaybackStatus.completed, position: backend.currentState.duration));
        next = controller.playNextLocalEpisode(
          silent: true, respectSkipNonMainFeature: true,
        );
      }
      if (action == 'close') await controller.closeCurrentMedia();
      expect(backend.openCount, 1);
      gate.complete();
      await switching;
      await drop;
      await next;
      await pumpEventQueue();
      expect(backend.openCount, action == 'close' ? 1 : 2);
      if (action != 'close') expect(controller.currentItem?.locator, file);
    });
  }

  for (final automatic in [false, true]) {
    test('manual switch defers exactly one next episode, automatic=$automatic', () async {
      final backend = _Backend();
      final controller = _Controller(backend);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.handleDroppedPaths([
        _episode.locator, _nextEpisode.locator, 'Frieren - 03.mkv',
      ]);
      final gate = backend.widthGate = Completer<void>();
      final switching = controller.switchQualitySlot(1);
      await pumpEventQueue();
      expect(controller.busy, isTrue);
      if (automatic) {
        backend.emit(backend.currentState.copyWith(status: PlaybackStatus.completed, position: backend.currentState.duration));
        expect(controller.autoNextEnabled, isTrue);
      }
      Future<void> next() => controller.playNextLocalEpisode(
        silent: automatic,
        respectSkipNonMainFeature: automatic,
      );
      final first = next();
      final repeated = next();
      await pumpEventQueue();
      expect(backend.openCount, 1);
      gate.complete();
      await Future.wait([switching, first, repeated]);
      expect(backend.openCount, 2);
      expect(controller.queueListenable.value.current?.localPath, _nextEpisode.locator);
    });
  }

  test('episode selection wins over completion through two manual switches', () async {
    final backend = _Backend();
    final controller = _Controller(backend);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.handleDroppedPaths([
      _episode.locator, _nextEpisode.locator, 'Frieren - 03.mkv',
    ]);
    final firstGate = backend.widthGate = Completer<void>();
    final first = controller.switchQualitySlot(1);
    await pumpEventQueue();
    final selection = controller.playLocalQueueIndex(2);
    backend.emit(backend.currentState.copyWith(status: PlaybackStatus.completed, position: backend.currentState.duration));
    final automatic = controller.playNextLocalEpisode(
      silent: true, respectSkipNonMainFeature: true,
    );
    final secondGate = backend.widthGate = Completer<void>();
    final second = controller.switchQualitySlot(1);
    firstGate.complete();
    await first;
    await pumpEventQueue();
    expect(backend.openCount, 1);
    secondGate.complete();
    await Future.wait([selection, automatic, second]);
    expect(backend.openCount, 2);
    expect(controller.queueListenable.value.currentIndex, 2);
  });

  for (final cancel in ['close', 'resume', 'disable auto-next', 'dispose']) {
    test('manual switch drops a deferred auto-next on $cancel', () async {
      final backend = _Backend();
      final controller = _Controller(backend, settings: AppSettingsStore(persistToDisk: false));
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.handleDroppedPaths([_episode.locator, _nextEpisode.locator]);
      final gate = backend.widthGate = Completer<void>();
      final switching = controller.switchQualitySlot(1);
      await pumpEventQueue();
      expect(controller.busy, isTrue);
      final playing = backend.currentState;
      backend.emit(playing.copyWith(status: PlaybackStatus.completed, position: playing.duration));
      final next = controller.playNextLocalEpisode(
        silent: true, respectSkipNonMainFeature: true,
      );
      switch (cancel) {
        case 'close':
          await controller.closeCurrentMedia();
        case 'resume':
          backend.emit(playing);
        case 'disable auto-next':
          await controller.setAutoNextEnabled(false);
        case 'dispose':
          controller.dispose();
      }
      gate.complete();
      await Future.wait([switching, next]);
      expect(backend.openCount, 1);
    });
  }

  test('queue listenable tracks duration and clears on return home', () async {
    final controller = _Controller(_Backend());
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.handleDroppedPaths([_episode.locator, _nextEpisode.locator]);
    expect(controller.queueListenable.value.length, 2);
    expect(controller.queueListenable.value.current?.duration, const Duration(minutes: 20));
    await controller.playNextLocalEpisode(silent: true);
    expect(controller.queueListenable.value.current?.localPath, _nextEpisode.locator);
    await controller.closeCurrentMedia();
    expect(controller.queueListenable.value.isEmpty, isTrue);
  });

  testWidgets('shell moves its controller listener on a widget update', (tester) async {
    final first = _Controller(_Backend());
    final second = _Controller(_Backend());
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    Widget shell(_Controller controller) =>
        MaterialApp(home: VelaShellPage(controller: controller));
    await tester.pumpWidget(shell(first));
    expect(first.directListeners, isNotEmpty);
    await tester.pumpWidget(shell(second));
    expect(first.directListeners, isEmpty);
    expect(second.directListeners, isNotEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(second.directListeners, isEmpty);
  });

  testWidgets('close cancels the pending Plan B stage reassertion timer', (tester) async {
    final host = _StageHost();
    final controller = _Controller(_Backend(host: host));
    addTearDown(controller.dispose);
    final activeReassertions = <Timer>[];
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(controller.initialize);
    await controller.syncStageBounds(const Rect.fromLTWH(0, 0, 100, 100), 1);
    final open = runZoned(
      () => controller.openMediaItem(_episode, showToast: false),
      zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        final timer = parent.createTimer(zone, duration, callback);
        if (duration == const Duration(milliseconds: 350)) {
          activeReassertions.add(timer);
        }
        return timer;
      },
    ));
    for (var i = 0; i < 5 && activeReassertions.isEmpty; i++) {
      await tester.pump();
    }
    expect(activeReassertions, hasLength(1));
    await open;
    expect(activeReassertions.single.isActive, isTrue);
    final close = controller.closeCurrentMedia();
    final stillActive = activeReassertions.single.isActive;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await close;
    expect(stillActive, isFalse);
    expect(host.reassertions, 1);
  });

  test('splash completion between sleep disposal and shell replacement cannot reattach', () async {
    final retired = _Controller(_Backend());
    var current = retired;
    final replacement = _Controller(_Backend());
    addTearDown(replacement.dispose);
    final covers = HomeShelfCoverCoordinator(
      readController: () => current,
      readCache: _BlockingCoverCache.new,
      readLibmpvPath: () => null,
      readContext: _Context.new,
      isMounted: () => true,
    );
    addTearDown(covers.dispose);
    await covers.backfillHomeCovers();
    final before = retired.revisionReads;
    expect(before, isPositive);
    final startup = Completer<void>();
    final lateBackfill = startup.future.then((_) => covers.backfillHomeCovers());
    retired.dispose();
    startup.complete();
    await lateBackfill;
    expect(retired.revisionReads, before);
    current = replacement;
    covers.onControllerChanged();
    await covers.backfillHomeCovers();
    expect(replacement.revisionReads, isPositive);
  });

  test('cover coordinator drops pending captures and isolates active results on dispose', () async {
    final controller = _Controller(_Backend());
    addTearDown(controller.dispose);
    final cache = _BlockingCoverCache();
    final covers = HomeShelfCoverCoordinator(
      readController: () => controller,
      readCache: () => cache,
      readLibmpvPath: () => 'unused-test-libmpv',
      readContext: _Context.new,
      isMounted: () => false,
    );
    addTearDown(() => covers.dispose());
    await controller.initialize();
    await controller.openMediaItem(_episode, showToast: false);
    covers.syncRecentCover(wasMediaVisible: true);
    await cache.started.future;
    await controller.openMediaItem(_nextEpisode, showToast: false);
    covers.syncRecentCover(wasMediaVisible: true);
    covers.dispose();
    cache.result.complete(File('unused-test-cover'));
    await pumpEventQueue();
    expect(cache.calls, 1);
    expect(controller.recentEntryForLocator(_episode.locator)?.thumbnailKey, isNull);
  });
}

class _Controller extends VelaPlayerController {
  _Controller(
    _Backend backend, {
    DanmakuPipeline? pipeline,
    super.wakeLock,
    super.onRequestSystemSleep,
    LocalWatchHistoryStore? history,
    BangumiTitleMatcher? matcher,
    AppSettingsStore? settings,
    DanmakuBindingCacheStore? bindings,
  }) : super(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: backend,
    qualityEngine: ControlCenterFakeQualityEngine(),
    danmakuPipeline: pipeline ?? ControlCenterFakeDanmakuPipeline(),
    mediaProvider: ControlCenterFakeMediaProvider(),
    identityResolver: ControlCenterFakeMediaProvider(),
    historyStore: history ?? LocalWatchHistoryStore(persistToDisk: false),
    titleMatcher: matcher,
    settingsStore: settings,
    danmakuBindingCache: bindings,
  );

  int revisionReads = 0;
  @override
  int get homeMetadataRevision {
    revisionReads++;
    return super.homeMetadataRevision;
  }

  final directListeners = <VoidCallback>[];

  @override
  void addListener(VoidCallback listener) {
    directListeners.add(listener);
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    directListeners.remove(listener);
    super.removeListener(listener);
  }
}

class _Backend extends ControlCenterFakePlayerBackend {
  _Backend({this._host});

  final Win32PlanBSurfaceHost? _host;
  final logs = StreamController<BackendLogEntry>.broadcast(sync: true);
  final _states = StreamController<PlaybackState>.broadcast(sync: true);
  PlaybackState _state = const PlaybackState();
  Completer<void>? stopGate;
  Completer<void>? widthGate;
  int openCount = 0;

  @override
  Future<String?> getEngineProperty(String name) async {
    if (name == 'width') await widthGate?.future;
    return super.getEngineProperty(name);
  }

  @override
  NativeVideoSurfaceHost get surfaceHost => _host ?? super.surfaceHost;
  @override
  Stream<BackendLogEntry> get logStream => logs.stream;
  @override
  Stream<PlaybackState> get stateStream => _states.stream;
  @override
  PlaybackState get currentState => _state;

  void emit(PlaybackState state) {
    _state = state;
    if (!_states.isClosed) _states.add(state);
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    openCount++;
    final playing = PlaybackState(
      currentUri: request.uri,
      status: PlaybackStatus.playing,
      tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
      position: const Duration(seconds: 5),
      duration: const Duration(minutes: 20),
    );
    emit(playing.copyWith(position: const Duration(milliseconds: 4960)));
    emit(playing);
  }

  @override
  Future<void> stop() async {
    await stopGate?.future;
    emit(const PlaybackState());
  }

  @override
  Future<void> dispose() async {
    await logs.close();
    await _states.close();
    await super.dispose();
  }
}

class _BangumiSearch implements BangumiSearchClient {
  final started = Completer<void>();
  final reply = Completer<List<BangumiSubjectCandidate>>();

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) {
    if (!started.isCompleted) started.complete();
    return reply.future;
  }
}

class _WakeBackend implements WakeLockBackend {
  @override
  bool setExecutionState(int flags) => true;
}

class _DelayedBindingPipeline extends VelaDanmakuPipeline {
  final binding = Completer<DanmakuLoadResult>();

  @override
  Future<DanmakuLoadResult> bindSidecarEpisode({
    DanmuMatchRun? execution,
    required String episodeKey,
    required int episodeId,
    required String label,
    String? serverUrl,
    String? serverLabel,
    int? bangumiId,
    String? bangumiTitle,
    Duration? mediaDuration,
  }) => binding.future;
}

class _DelayedMatchPipeline extends VelaDanmakuPipeline {
  final started = Completer<void>();
  final result = Completer<DanmuMatchFetchResult?>();

  @override
  bool get canQuerySidecar => true;

  @override
  Future<bool> ensureSidecarAvailable() async => true;

  @override
  Future<DanmuMatchFetchResult?> matchSidecarEpisode({
    DanmuMatchRun? execution,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    DanmuSearchContext? context,
    Duration? deadlineOverride,
  }) {
    if (!started.isCompleted) started.complete();
    return result.future;
  }
}

class _StageHost extends Win32PlanBSurfaceHost {
  int reassertions = 0;
  int boundsReads = 0;

  @override
  Future<int?> acquireNativeHandle() async => 1;

  @override
  Future<List<MonitorWorkArea>> getMonitorWorkAreas() async => const [];

  @override
  Future<WindowRectBounds?> getWindowBounds() async {
    boundsReads++;
    return null;
  }

  @override
  Future<void> syncStageRect(SurfaceRect rect, double devicePixelRatio, {
    required bool visible,
  }) async {}

  @override
  Future<void> reassertStageRect() async => reassertions++;
}

class _Context extends Fake implements BuildContext {}

class _BlockingCoverCache extends RecentThumbCache {
  int calls = 0;
  final started = Completer<void>();
  final result = Completer<File?>();

  @override
  Future<File?> store(String key, Future<bool> Function(String) encode) {
    calls++;
    if (!started.isCompleted) started.complete();
    return result.future;
  }
}
