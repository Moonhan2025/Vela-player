import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/local_revision_waiter.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final source in ['missing', 'denied', 'directory', 'bare', 'ready']) {
    test('local start uses only supplied evidence for $source', () async {
      final store = LocalWatchHistoryStore(persistToDisk: false);
      final provider = LocalFileMediaSourceProvider(historyStore: store);
      const path = 'missing/episode.mkv';
      const position = Duration(minutes: 2);
      final previous = RecentWatchEntry(
        locator: path,
        displayTitle: path,
        episodeKey: path,
        lastPosition: position,
        duration: const Duration(minutes: 24),
        lastOpenedAt: DateTime.now(),
        localFileRevision: 'previous',
      );
      await store.upsert(previous);
      final file = FileStat.statSync(Platform.resolvedExecutable);
      final directory = FileStat.statSync(Directory.current.path);
      final missing = FileStat.statSync(path);
      var sync = 0, reads = 0;
      final (item, request) = await IOOverrides.runZoned(() async {
        final item = source == 'bare'
            ? MediaItem(
                id: path,
                providerId: provider.providerId,
                kind: MediaSourceKind.localFile,
                locator: path,
                displayTitle: path,
              )
            : await provider.createLocalPlaybackItemAsync(path);
        return (item, provider.resolveLocalPlaybackStart(item));
      }, stat: (_) async {
        reads++;
        return switch (source) {
          'ready' => file,
          'directory' => directory,
          'denied' => throw const FileSystemException('denied'),
          _ => missing,
        };
      }, statSync: (_) {
        sync++;
        return file;
      });
      expect(sync, 0);
      expect(reads, source == 'bare' ? 0 : 1);
      expect(item.metadata['localFileRevision'], source == 'ready' ? isNotNull : isNull);
      expect(request.uri, path);
      expect(request.startPosition, source == 'bare' ? position : Duration.zero);
      expect(store.entries.single.localFileRevision, 'previous');
      if (source != 'missing' && source != 'denied') return;

      final backend = MultiSourceTestBackend();
      final player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        settingsStore: AppSettingsStore(persistToDisk: false),
        mediaProvider: provider,
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: store,
      );
      addTearDown(player.dispose);
      await player.initialize();
      await store.upsert(previous);
      expect(player.playbackPreferencesNotifier.value.autoResumeLastPosition, isTrue);
      await IOOverrides.runZoned(
        () => player.playbackQueueCoordinator.enqueueLocalPaths([path], expandFolders: false),
        stat: (_) async {
          if (source == 'denied') throw const FileSystemException('denied');
          return missing;
        },
        statSync: (_) {
          sync++;
          return file;
        },
      );
      expect(backend.openRequests.single.startPosition, Duration.zero);
      expect(sync, 0);
      expect(store.entries.single.lastPosition, position);
    });
  }

  for (final exit in ['session', 'dispose', 'timeout']) {
    testWidgets('outgoing local revision cannot commit after $exit', (tester) async {
      final store = LocalWatchHistoryStore(persistToDisk: false);
      final local = LocalFileMediaSourceProvider(historyStore: store);
      final waiter = LocalRevisionWaiter(local, store, () => 30000);
      addTearDown(waiter.dispose);
      final item = MediaItem(
        id: 'episode',
        providerId: local.providerId,
        kind: MediaSourceKind.localFile,
        displayTitle: 'Episode',
        locator: 'episode.mkv',
      );
      final file = FileStat.statSync(Platform.resolvedExecutable);
      final gate = Completer<FileStat>();
      final submitted = <String?>[];
      var reads = 0;
      var done = false;
      waiter.cancelSession();
      final saving = IOOverrides.runZoned(
        () => waiter.withRevision(
          item, 1, retired: true, force: true,
          submit: (revision) async => submitted.add(revision),
        ),
        stat: (_) {
          reads++;
          return gate.future;
        },
      ).whenComplete(() => done = true);
      await tester.pump(const Duration(milliseconds: 4999));
      expect(reads, 1);
      expect(done, isFalse);
      if (exit == 'session') waiter.cancelSession();
      if (exit == 'dispose') waiter.dispose();
      await tester.pump(exit == 'timeout' ? const Duration(milliseconds: 1) : Duration.zero);
      expect(done, isTrue);
      await saving;
      gate.complete(file);
      await tester.pump();
      expect(submitted, isEmpty);
      expect(waiter.recoveredRevision(1, item), isNull);
    });
  }
}
