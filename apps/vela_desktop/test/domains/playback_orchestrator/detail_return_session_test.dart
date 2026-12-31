import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late SqliteLibraryRepository repo;
  late LocalWatchHistoryStore history;
  late LocalFileMediaSourceProvider local;
  late MultiSourceTestBackend backend;
  late VelaPlayerController player;
  late List<PlaybackQueueEntry> items;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vela-return-');
    addTearDown(() => dir.delete(recursive: true));
    final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
    repo = await SqliteLibraryRepository.open(data);
    addTearDown(repo.close);
    history = LocalWatchHistoryStore(repository: repo);
    addTearDown(history.close);
    await history.load();
    local = LocalFileMediaSourceProvider(historyStore: history);
    backend = MultiSourceTestBackend();
    player = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: local,
      identityResolver: local,
      settingsStore: AppSettingsStore(persistToDisk: false),
      historyStore: history,
      dataDir: data,
    );
    addTearDown(player.dispose);
    await player.initialize();
    items = [];
    for (final n in [1, 2, 3]) {
      final file = File.fromUri(dir.uri.resolve('Series-E0$n.mkv'));
      await file.writeAsBytes(List.filled(100 * n, n));
      final item = await local.createLocalPlaybackItemAsync(file.path);
      expect(item.metadata['localFileRevision'], isNotEmpty);
      items.add(PlaybackQueueEntry(item: item, localPath: item.locator));
    }
  });

  Future<RecentWatchEntry> persisted(MediaItem item) async {
    final fresh = LocalWatchHistoryStore(repository: repo);
    await fresh.load();
    addTearDown(fresh.close);
    return fresh.findByLocator(item.locator,
        fileRevision: item.metadata['localFileRevision'])!;
  }

  for (final (length, at, expected, previous) in [
    (1440000, 120000, 120000, false),
    (18123, 6130, 6130, false),
    (18123, 6130, 6130, true),
    (18123, 18060, 0, true),
    (18123, 18080, 0, false),
    (1440000, 1439937, 0, true),
  ]) {
    test('durable local $length / $at previous=$previous', () async {
      backend.defaultDuration = Duration(milliseconds: length);
      final item = items[1].item;
      await player.openMediaItem(item, showToast: false);
      final generation = player.qaPlaybackGeneration;
      expect(player.currentItem?.locator, item.locator);
      final position = Duration(milliseconds: at);
      final video = backend.currentState.copyWith(tracks: const [
        TrackInfo(id: '1', type: TrackType.video, isSelected: true),
      ]);
      backend.emitState(video.copyWith(position: position - const Duration(milliseconds: 40)));
      backend.emitState(video.copyWith(position: position));
      backend.emitState(video.copyWith(position: position, status: PlaybackStatus.paused));
      expect(player.playbackState.position, position);
      final holding = Completer<void>();
      final ready = Completer<void>();
      final writer = repo.m4Transaction((tx) async {
        ready.complete();
        await holding.future;
      });
      await ready.future;
      var released = false;
      final closing = player.closeCurrentMedia().then((_) => released = true);
      try {
        await Future<void>.delayed(Duration.zero);
        expect(released, isFalse);
      } finally {
        holding.complete();
        await writer;
        await closing;
      }
      expect(player.qaPlaybackGeneration, generation + 1);
      expect(player.mediaVisible, isFalse);
      expect(player.currentItem, isNull);
      final row = await persisted(item);
      expect(row.lastPosition, position);
      expect(row.localFileRevision, item.metadata['localFileRevision']);
      final refreshed = await local.createLocalPlaybackItemAsync(item.locator);
      expect(refreshed.metadata['localFileRevision'], row.localFileRevision);
      final raw = local.resolveLocalPlaybackStart(refreshed);
      if (previous) {
        await player.openMediaItem(items.last.item, showToast: false);
        player.playbackQueueCoordinator.setQueue(
          PlaybackQueue(entries: items, currentIndex: 2), items.last.item.locator);
        await player.playPreviousLocalEpisode();
      } else {
        await player.openMediaItem(refreshed, showToast: false);
      }
      final request = backend.openRequests.last;
      final g = player.qaPlaybackGeneration;
      // Capture provider decision separately from the controller's request.
      stdout.writeln('RETURN g=$generation->$g at=$at stored=${row.lastPosition.inMilliseconds} '
          'revision=${row.localFileRevision} hash=${row.partialHash16Mb} '
          'raw=${raw.startPosition.inMilliseconds} target=${request.startPosition.inMilliseconds}');
      expect(g, generation + (previous ? 3 : 2));
      expect(request.uri, item.locator);
      expect(backend.openRequests, hasLength(previous ? 3 : 2));
      expect(request.startPosition.inMilliseconds, expected);
      expect((await persisted(item)).lastPosition, position);
    });
  }
}
