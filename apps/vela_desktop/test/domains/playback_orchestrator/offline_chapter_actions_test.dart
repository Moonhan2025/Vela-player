import 'dart:async';
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';

import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import '../../control_center_ui_test.dart';

class _Host extends ControlCenterFakeSurfaceHost {
  final events = <String>[];
  @override
  Future<void> syncStageRect(
    SurfaceRect rect,
    double dpr, {
    bool visible = true,
  }) async {
    events.add('visible:$visible');
  }
}

class _Backend extends ControlCenterFakePlayerBackend {
  final requests = <MediaOpenRequest>[];
  final _host = _Host();
  @override
  _Host get surfaceHost => _host;

  @override
  Future<void> open(MediaOpenRequest request) async {
    requests.add(request);
    surfaceHost.events.add('open');
    await super.open(request);
  }
}

class _Provider extends ControlCenterFakeMediaProvider {
  final entered = Completer<void>();
  Completer<void>? delay;
  bool empty = false;
  final ids = <String>[];
  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async {
    ids.add(item.id);
    if (!entered.isCompleted) entered.complete();
    await delay?.future;
    return MediaOpenRequest(
      uri: empty ? '' : item.locator,
      startPosition: const Duration(seconds: 999),
    );
  }
}

class _BrokenComments extends ControlCenterFakeDanmakuPipeline {
  final keys = <String>[];
  @override
  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
  }) async {
    keys.add(episodeKey);
    throw const SocketException('offline');
  }
}

PlaybackQueueEntry _row(int n, {String provider = 'fake'}) =>
    PlaybackQueueEntry(
      item: MediaItem(
        id: 'id-$n',
        providerId: provider,
        kind: MediaSourceKind.localFile,
        displayTitle: 'Show $n',
        locator: 'file-$n.mkv',
        episodeIdentity: MediaEpisodeIdentity(
          episodeKey: 'original-$n',
          series: const MediaIdentity(canonicalId: 'original', title: 'Show'),
          episodeIndex: n,
          episodeNumber: n,
        ),
      ),
      seasonNumber: 1,
      episodeNumber: n,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Backend backend;
  late _Provider provider;
  late _BrokenComments comments;
  late VelaPlayerController player;
  late PlaybackQueue directory;
  late LocalWatchHistoryStore history;
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('vela-directory-');
    addTearDown(() => dir.delete(recursive: true));
    backend = _Backend();
    provider = _Provider();
    comments = _BrokenComments();
    history = LocalWatchHistoryStore(persistToDisk: false);
    player = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: comments,
      mediaProvider: provider,
      identityResolver: provider,
      settingsStore: AppSettingsStore(persistToDisk: false),
      historyStore: history,
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
    );
    addTearDown(player.dispose);
    await player.initialize();
    await player.syncStageBounds(const Rect.fromLTWH(0, 0, 800, 450), 1);
    directory = PlaybackQueue(
      entries: [
        _row(1),
        _row(2),
        _row(3),
        _row(4, provider: 'other'),
      ],
      currentIndex: 0,
    );
    player.streamPlaybackSession.sourceChapters.bind(
      key: 'original',
      directory: () => directory,
      snapshot: (item) => (
        progress: item?.id == 'id-1'
            ? const Duration(seconds: 42)
            : Duration.zero,
        manualTitle: null,
        cached: null,
      ),
      commit: (_) => fail('no remote result may be published'),
    );
    player.offlineSession!.lostNetwork();
  });

  test('zero cache, exact resume, select and same-source automatic advance survive comment failure', () async {
    final chapters = player.streamPlaybackSession.sourceChapters;
    final session = player.offlineSession!;
    expect(session.phase, ConnectionPhase.offline);
    expect(session.missingMetadata, isTrue);
    expect(player.mediaVisible, isFalse);
    expect(await chapters.resume(), isTrue);
    expect(
      backend.surfaceHost.events,
      containsAllInOrder(['visible:false', 'visible:true', 'open']),
    );
    expect(backend.requests.single.startPosition, const Duration(seconds: 42));
    await pumpEventQueue();
    expect(comments.keys, isNotEmpty);
    final count = comments.keys.length;
    session.loadDanmaku();
    await pumpEventQueue();
    expect(comments.keys.length, count + 1);
    await player.playLocalQueueIndex(1);
    expect(player.currentItem?.id, 'id-2');
    await player.playNextLocalEpisode(
      silent: true,
      respectSkipNonMainFeature: true,
    );
    expect(player.currentItem?.id, 'id-3');
    expect(await chapters.autoNext(), isFalse);
    expect(backend.requests.map((e) => e.startPosition.inSeconds), [42, 0, 0]);
    expect(provider.ids, ['id-1', 'id-2', 'id-3']);
    expect(player.currentIdentity?.series.canonicalId, 'original');
    expect(history.findByLocator('file-3.mkv')?.episodeKey, 'original-3');
    await player.closeCurrentMedia();
    expect(player.mediaVisible, isFalse);
    expect(backend.surfaceHost.events.last, 'visible:false');
    session.resume();
    expect(backend.requests, hasLength(3));
  });

  test('regular mixed drop exposes the live local directory without an external binder', () async {
    await player.handleDroppedPaths(['local-01.mkv', 'local-02.mkv']);
    final local = player.offlineSession!;
    local.lostNetwork();
    expect(local.search('local-'), hasLength(2));
    expect(player.currentItem?.locator, 'local-01.mkv');
    await player.playNextLocalEpisode(
      silent: true,
      respectSkipNonMainFeature: true,
    );
    expect(player.currentItem?.locator, 'local-02.mkv');
    expect(player.offlineSession, same(local));
    expect(backend.requests.last.startPosition, Duration.zero);
    await player.closeCurrentMedia();
    expect(player.offlineSession, isNull);
  });

  test(
    'empty source, unavailable URI and invalid selection never open',
    () async {
      final chapters = player.streamPlaybackSession.sourceChapters;
      expect(await chapters.select(99), isFalse);
      provider.empty = true;
      expect(await chapters.select(0), isFalse);
      directory = const PlaybackQueue.empty();
      expect(await chapters.resume(), isFalse);
      expect(await chapters.autoNext(), isFalse);
      expect(player.mediaVisible, isFalse);
      expect(backend.requests, isEmpty);
    },
  );

  test('replacing the source while resolving revokes the actual row', () async {
    provider.delay = Completer<void>();
    final pending = player.streamPlaybackSession.sourceChapters.resume();
    await provider.entered.future;
    directory = PlaybackQueue(
      entries: [_row(1, provider: 'other')],
      currentIndex: 0,
    );
    provider.delay!.complete();
    expect(await pending, isFalse);
    expect(backend.requests, isEmpty);
    expect(player.mediaVisible, isFalse);
  });

  test('network recovery shares one refresh, only fills gaps and drops late results', () async {
    final chapters = player.streamPlaybackSession.sourceChapters;
    var calls = 0, writes = 0;
    final reply = Completer<MetadataPatch?>();
    var cached = const MetadataPatch('work', '', cover: 'mine');
    var position = Duration.zero;
    chapters.bind(
      key: 'work',
      directory: () => directory,
      snapshot: (_) =>
          (progress: position, manualTitle: 'manual', cached: cached),
      commit: (patch) {
        cached = patch;
        writes++;
      },
      readers: {
        MetadataSourceTier.bangumiPrimary: (key, abort) {
          calls++;
          return reply.future;
        },
      },
    );
    final session = player.offlineSession!..lostNetwork();
    final jobs = [session.recover(), session.recover()];
    position = const Duration(seconds: 28);
    reply.complete(const MetadataPatch('work', 'restored', cover: 'remote'));
    await Future.wait(jobs);
    expect([calls, writes], [1, 1]);
    expect(
      [cached.title, cached.cover, session.detailTitle, position.inSeconds],
      ['restored', 'mine', 'manual', 28],
    );
    expect(session.phase, ConnectionPhase.online);
    final late = Completer<MetadataPatch?>();
    final started = Completer<void>();
    chapters.bind(
      key: 'old',
      directory: () => directory,
      snapshot: (_) => (progress: position, manualTitle: null, cached: null),
      commit: (_) => writes++,
      readers: {
        MetadataSourceTier.bangumiPrimary: (key, abort) {
          if (!started.isCompleted) started.complete();
          return late.future;
        },
      },
    );
    final old = player.offlineSession!;
    final lookup = chapters.lookup();
    final recovering = old.recover();
    await started.future;
    await player.closeCurrentMedia();
    late.complete(const MetadataPatch('old', 'stale'));
    await recovering;
    expect(await lookup, isNull);
    expect(old.phase, ConnectionPhase.offline);
    expect(writes, 1);
  });
}
