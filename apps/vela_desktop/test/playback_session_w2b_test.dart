import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart' show DanmuMatchRun;
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import 'control_center_ui_test.dart'
    show ControlCenterFakeDanmakuPipeline, ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend, ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

const _limit = Duration(seconds: 3);

MediaEpisodeIdentity _identity(int number) => MediaEpisodeIdentity(
  episodeKey: 'ep$number',
  series: const MediaIdentity(canonicalId: 'show', title: 'Show'),
  partialFileHash16Mb: 'hash-$number',
  episodeNumber: number,
  episodeIndex: number,
);

MediaItem _episode(int number, {bool resolved = true}) => MediaItem(
  id: 'file$number',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Show - 0$number.mkv',
  locator: 'show/Show - 0$number.mkv',
  episodeIdentity: resolved ? _identity(number) : null,
);

class _Backend extends ControlCenterFakePlayerBackend {
  final states = StreamController<PlaybackState>.broadcast(sync: true);
  final calls = <String>[];
  bool emitOnSeek = false;
  void Function()? beforeOpen;
  final entered = Completer<void>();
  final stopping = Completer<void>();
  Completer<void>? openGate;
  Completer<void>? stopGate;
  bool rejectOpen = false;
  bool rejectStop = false;

  @override
  Stream<PlaybackState> get stateStream => states.stream;

  @override
  Future<void> open(MediaOpenRequest request) async {
    beforeOpen?.call();
    calls.add('open ${request.uri}');
    if (!entered.isCompleted) entered.complete();
    await openGate?.future;
    final state = PlaybackState(
      currentUri: request.uri,
      status: rejectOpen ? PlaybackStatus.error : PlaybackStatus.playing,
      tracks: rejectOpen ? const [] : const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
      position: const Duration(seconds: 3),
    );
    if (!rejectOpen) states.add(state.copyWith(position: const Duration(milliseconds: 2960)));
    states.add(state);
    calls.add('done ${request.uri}');
  }

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    if (emitOnSeek) {
      states.add(PlaybackState(
        currentUri: _episode(1).locator,
        status: PlaybackStatus.playing,
        position: position,
      ));
    }
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    if (!stopping.isCompleted) stopping.complete();
    await stopGate?.future;
    if (rejectStop) throw StateError('stop rejected');
    states.add(const PlaybackState(status: PlaybackStatus.idle));
  }

  @override
  Future<void> dispose() async {
    await states.close();
    await super.dispose();
  }
}

class _DelayedResolver extends ControlCenterFakeMediaProvider {
  final pending = Completer<MediaEpisodeIdentity?>();

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) => pending.future;
}

class _Search implements BangumiSearchClient {
  final started = Completer<void>();
  final result = Completer<List<BangumiSubjectCandidate>>();

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) {
    if (!started.isCompleted) started.complete();
    return result.future;
  }
}

class _BindingPipeline extends VelaDanmakuPipeline {
  Completer<void>? bindingGate;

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
  }) async {
    await bindingGate?.future;
    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: const [],
      totalMergedCount: 1,
      densityBuckets: const [],
    );
  }
}

class _History extends LocalWatchHistoryStore {
  _History() : super(persistToDisk: false);

  int updates = 0;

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
    updates++;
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

Future<VelaPlayerController> _start(
  _Backend backend, {
  MediaIdentityResolver? resolver,
  DanmakuPipeline? pipeline,
  LocalWatchHistoryStore? history,
  BangumiSearchClient? search,
}) async {
  final player = VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: backend,
    qualityEngine: ControlCenterFakeQualityEngine(),
    danmakuPipeline: pipeline ?? ControlCenterFakeDanmakuPipeline(),
    mediaProvider: ControlCenterFakeMediaProvider(),
    identityResolver: resolver ?? ControlCenterFakeMediaProvider(),
    historyStore: history ?? _History(),
    bangumiSearchClient: search,
  );
  addTearDown(player.dispose);
  await player.initialize();
  return player;
}

Future<bool> _bind(VelaPlayerController player, int id) =>
    player.bindDanmakuEpisode(episodeId: 7, label: 'show', bangumiId: id);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('overlapping queue switches serialize backend calls and skip stale opens', () async {
    final backend = _Backend()..openGate = Completer<void>();
    final player = await _start(backend);
    final paths = [for (var i = 1; i <= 4; i++) _episode(i).locator];
    player.playbackQueueCoordinator.setLocalPlaylist(paths, paths.first);
    final first = player.playLocalQueueIndex(1);
    await backend.entered.future.timeout(_limit);
    final second = player.playLocalQueueIndex(2);
    final last = player.playLocalQueueIndex(3);
    await pumpEventQueue();
    expect(backend.calls, ['open ${paths[1]}']);
    backend.openGate!.complete();
    await Future.wait([first, second, last]).timeout(_limit);
    expect(backend.calls, [
      'open ${paths[1]}', 'done ${paths[1]}', 'open ${paths[3]}', 'done ${paths[3]}',
    ]);
    expect(player.queueListenable.value.currentIndex, 3);
    expect(player.recentWatch.single.locator, paths.last);
    backend.states.add(PlaybackState(
      currentUri: paths[1], status: PlaybackStatus.playing,
    ));
    expect(player.playbackState.currentUri, paths.last);
  });

  test('error event recovers inline, hides the host and leaves the chain usable', () async {
    final backend = _Backend()..rejectOpen = true;
    final player = await _start(backend);
    await player.syncStageBounds(const Rect.fromLTWH(0, 0, 640, 360), 1);
    final visibility = <(bool, bool)>[];
    backend.beforeOpen = () => visibility.add((
      player.mediaVisible, backend.surfaceHost.currentWindowState.isStageVisible,
    ));
    final paths = [_episode(1).locator, _episode(2).locator];
    player.playbackQueueCoordinator.setLocalPlaylist(paths, paths.first);
    await player.playLocalQueueIndex(1).timeout(_limit);
    expect(visibility, [(true, true)]);
    expect(backend.calls.last, 'stop');
    expect(player.mediaVisible, isFalse);
    expect(backend.surfaceHost.currentWindowState.isStageVisible, isFalse);
    expect(player.queueListenable.value.length, 2);
    expect(player.currentItem, isNull);
    expect(player.currentIdentity, isNull);
    expect(player.busy, isFalse);
    backend.rejectOpen = false;
    await player.playLocalQueueIndex(1).timeout(_limit);
    expect(player.currentItem?.locator, paths.last);
  });

  test('a rejected stop during recovery cannot strand the native surface', () async {
    final backend = _Backend()..rejectOpen = true..rejectStop = true;
    final player = await _start(backend);
    await player.syncStageBounds(const Rect.fromLTWH(0, 0, 640, 360), 1);
    await player.openMediaItem(_episode(1)).timeout(_limit);
    expect(backend.surfaceHost.currentWindowState.isStageVisible, isFalse);
    expect(player.currentIdentity, isNull);
    expect(player.playbackState.status, PlaybackStatus.idle);
    expect(player.activeToast?.title, '打开媒体失败');
  });

  test('open during blocked stop wins without overlapping backend work', () async {
    final backend = _Backend()..stopGate = Completer<void>();
    final player = await _start(backend);
    await player.openMediaItem(_episode(1));
    final close = player.closeCurrentMedia();
    await backend.stopping.future.timeout(_limit);
    final next = player.openMediaItem(_episode(2));
    await pumpEventQueue();
    expect(backend.calls.last, 'stop');
    backend.stopGate!.complete();
    await Future.wait([close, next]).timeout(_limit);
    expect(player.currentIdentity?.episodeKey, 'ep2');
    expect(player.mediaVisible, isTrue);
  });

  test('old hash completion cannot contaminate a new episode or block it', () async {
    final resolver = _DelayedResolver();
    final backend = _Backend();
    final player = await _start(backend, resolver: resolver);
    final old = player.openMediaItem(_episode(1, resolved: false));
    await backend.entered.future;
    await pumpEventQueue();
    await player.openMediaItem(_episode(2)).timeout(_limit);
    resolver.pending.complete(_identity(1));
    await old.timeout(_limit);
    expect(player.currentIdentity?.partialFileHash16Mb, 'hash-2');
    expect(player.recentWatch.first.partialHash16Mb, 'hash-2');
  });

  test('manual sidecar binding before the hash settles cannot set a subject', () async {
    final resolver = _DelayedResolver();
    final backend = _Backend();
    final player = await _start(backend, resolver: resolver, pipeline: _BindingPipeline());
    final open = player.openMediaItem(_episode(1, resolved: false));
    await backend.entered.future;
    await pumpEventQueue();
    expect(await _bind(player, 41), isTrue);
    resolver.pending.complete(_identity(1));
    await open.timeout(_limit);
    expect(player.currentIdentity?.series.bangumiId, isNull);
    expect(player.currentIdentity?.partialFileHash16Mb, 'hash-1');
    expect(player.recentWatch.single.bangumiSubjectId, isNull);
  });

  test('display backfill publishes once after session and history agree', () async {
    final search = _Search();
    final history = _History();
    final player = await _start(_Backend(), history: history, search: search);
    await player.openMediaItem(_episode(1));
    await search.started.future.timeout(_limit);
    final observations = <(int?, int?, int?)>[];
    player.displayInfoListenable.addListener(() {
      observations.add((
        player.currentIdentity?.series.bangumiId,
        history.entries.single.bangumiSubjectId,
        player.displayInfoListenable.value['ep1']?.bangumiSubjectId,
      ));
    });
    search.result.complete(const [
      BangumiSubjectCandidate(id: 41, name: 'Show', nameCn: 'Show'),
    ]);
    await pumpEventQueue();
    expect(observations, [(41, 41, 41)]);
    expect(history.updates, 1);
  });

  test('repeated sidecar picks leave subject evidence to Bangumi and manual correction', () async {
    final history = _History();
    final player = await _start(_Backend(), pipeline: _BindingPipeline(), history: history);
    await player.openMediaItem(_episode(1));
    await pumpEventQueue();
    var shellUpdates = 0;
    player.addListener(() => shellUpdates++);
    expect(await _bind(player, 41), isTrue);
    final identity = player.currentIdentity;
    expect(await _bind(player, 41), isTrue);
    await pumpEventQueue();
    expect(player.currentIdentity, same(identity));
    expect(history.updates, 0);
    expect(player.currentIdentity?.series.bangumiId, isNull);
    expect(shellUpdates, 0);
    expect(await player.rebindRecentSeriesBangumi(
      player.recentWatch.single,
      const BangumiSubjectCandidate(id: 42, name: 'Show', nameCn: '修正'),
    ), isTrue);
    expect(player.currentIdentity?.series.bangumiId, 42);
    expect(player.recentWatch.single.bangumiSubjectId, 42);
    expect(await _bind(player, 41), isTrue);
    expect(player.currentIdentity?.series.bangumiId, 42);
    expect(await player.restoreRecentSeriesAutoBangumi(player.recentWatch.single), isTrue);
    expect(player.currentIdentity?.series.bangumiId, isNull);
  });

  test('replay from a synchronous sample cannot re-enter backend dispatch', () async {
    final backend = _Backend()..emitOnSeek = true;
    final player = await _start(backend);
    await player.openMediaItem(_episode(1));
    late Future<void> replay;
    void listen() {
      player.playbackPositionListenable.removeListener(listen);
      replay = player.replayCurrentMedia();
    }
    player.playbackPositionListenable.addListener(listen);
    backend.states.add(PlaybackState(
      status: PlaybackStatus.playing,
      currentUri: _episode(1).locator,
      position: const Duration(minutes: 1),
    ));
    await replay.timeout(_limit);
    expect(player.playbackState.position, Duration.zero);
  });

  test('binding started between queue admission and item replacement is stale', () async {
    final pipeline = _BindingPipeline()..bindingGate = Completer<void>();
    final player = await _start(_Backend(), pipeline: pipeline);
    await player.openMediaItem(_episode(1));
    final next = player.openMediaItem(_episode(2));
    final binding = _bind(player, 41);
    await next.timeout(_limit);
    pipeline.bindingGate!.complete();
    expect(await binding.timeout(_limit), isFalse);
    expect(player.currentIdentity?.series.bangumiId, isNull);
    expect(player.recentWatch.first.bangumiSubjectId, isNull);
  });

  test('closing settles a pending open without waiting for its hash', () async {
    final resolver = _DelayedResolver();
    final backend = _Backend();
    final player = await _start(backend, resolver: resolver);
    final open = player.openMediaItem(_episode(1, resolved: false));
    await backend.entered.future;
    await pumpEventQueue();
    await player.closeCurrentMedia().timeout(_limit);
    try {
      await open.timeout(_limit);
    } finally {
      resolver.pending.complete(_identity(1));
    }
    await pumpEventQueue();
    expect(player.currentItem, isNull);
    expect(player.currentIdentity, isNull);
    expect(player.mediaVisible, isFalse);
  });

  test('missing recent file does not orphan a playing session', () async {
    final player = await _start(_Backend(), pipeline: _BindingPipeline());
    await player.openMediaItem(_episode(1));
    await player.openRecentEntry(RecentWatchEntry(
      locator: 'missing-w2b/not-there.mkv',
      displayTitle: 'missing',
      episodeKey: 'missing',
      lastPosition: Duration.zero,
      duration: Duration.zero,
      lastOpenedAt: DateTime.utc(2026),
    ));
    expect(player.activeToast?.title, '文件不存在或已移动');
    expect(player.currentItem?.id, 'file1');
    expect(await _bind(player, 41), isTrue);
    expect(player.currentIdentity?.series.bangumiId, isNull);
  });

  test('dispose fences a pending open and its queued successor', () async {
    final backend = _Backend()..openGate = Completer<void>();
    final player = await _start(backend);
    final first = player.openMediaItem(_episode(1));
    await backend.entered.future;
    final next = player.openMediaItem(_episode(2));
    player.dispose();
    backend.openGate!.complete();
    await Future.wait([first, next]).timeout(_limit);
    expect(backend.calls.where((call) => call.startsWith('open ')), hasLength(1));
    expect(player.recentWatch, isEmpty);
    expect(player.currentItem, isNull);
    expect(player.currentIdentity, isNull);
    expect(player.mediaVisible, isFalse);
    expect(player.openingMediaNotifier.value.isOpening, isFalse);
  });
}
