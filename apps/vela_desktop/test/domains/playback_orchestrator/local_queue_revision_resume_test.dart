import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

class _DirectoryProvider extends LocalFileMediaSourceProvider {
  _DirectoryProvider(LocalWatchHistoryStore history, this.paths)
      : super(historyStore: history);

  final List<String> paths;

  @override
  Future<List<String>> listSiblingVideoPaths(String path) async =>
      path == paths.first ? paths : [path];

  @override
  Future<List<String>> findSiblingSubtitles(String path) async => [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FileStat stat, directory;
  setUpAll(() async {
    stat = await FileStat.stat(Platform.resolvedExecutable);
    directory = await FileStat.stat(Directory.current.path);
  });
  final paths = List.generate(
    9,
    (i) => 'batch/ep${(i + 1).toString().padLeft(2, '0')}.mkv',
  );
  final ep2 = paths[1];
  final ep9 = paths[8];
  const duration = Duration(minutes: 24);
  late LocalWatchHistoryStore history;
  late _DirectoryProvider local;
  late MultiSourceTestBackend backend;
  late VelaPlayerController player;
  late String revision;
  late Completer<FileStat> slow;
  late List<String> reads;
  late int syncReads, elapsed;

  Future<void> withSlowFile(String path, Future<void> Function() run) async {
    history = LocalWatchHistoryStore(persistToDisk: false);
    local = _DirectoryProvider(history, paths);
    backend = MultiSourceTestBackend();
    slow = Completer<FileStat>();
    reads = [];
    syncReads = 0;
    elapsed = 0;
    player = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      settingsStore: AppSettingsStore(persistToDisk: false),
      mediaProvider: local,
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: history,
      watchElapsedMs: () => elapsed,
    );
    try {
      await player.initialize();
      await player.ensureHistoryLoaded();
      final r1 = await IOOverrides.runZoned(
        () => LocalFileMediaSourceProvider.localFileRevisionForAsync(ep9),
        stat: (_) async => stat,
      );
      expect(r1, isNotNull);
      revision = r1!;
      await history.upsert(
        RecentWatchEntry(
          locator: ep9,
          episodeKey: ep9,
          displayTitle: ep9,
          localFileRevision: revision,
          lastPosition: const Duration(seconds: 120),
          duration: duration,
          lastOpenedAt: DateTime.now(),
        ),
      );

      await IOOverrides.runZoned(
        run,
        stat: (file) {
          reads.add(file);
          if (file == path && !slow.isCompleted) return slow.future;
          return Future.value(stat);
        },
        statSync: (_) {
          syncReads++;
          return stat;
        },
      );
    } finally {
      if (!slow.isCompleted) slow.complete(stat);
      player.dispose();
    }
  }

  int bookmark() => history.entries
      .singleWhere((e) => e.locator == ep9 && e.localFileRevision == revision)
      .lastPosition
      .inSeconds;

  void playFiveSeconds(Duration start) {
    elapsed += 5000;
    player.streamPlaybackSession.events.publish(
      backend.currentState.copyWith(
        status: PlaybackStatus.playing,
        position: start + const Duration(seconds: 5),
        duration: duration,
      ),
    );
  }

  Future<int> reopen() async {
    final item = await local.createLocalPlaybackItemAsync(ep9);
    expect(item.metadata['localFileRevision'], revision);
    final previousOpens = backend.openRequests.length;
    await player.openMediaItem(item);
    expect(backend.openRequests, hasLength(previousOpens + 1));
    expect(backend.openRequests.last.uri, ep9);
    return backend.openRequests.last.startPosition.inSeconds;
  }

  test('unprobed healthy episode keeps its exact bookmark', () async {
    await withSlowFile(ep2, () async {
      final queue = player.playbackQueueCoordinator;
      final first = await local.createLocalPlaybackItemAsync(paths.first);
      await player.openMediaItem(first);
      expect(player.localQueueSnapshot().length, 9);
      expect(reads, contains(ep2));
      expect(reads, isNot(contains(ep9)));
      expect(bookmark(), 120);

      await player.playLocalQueueIndex(8);
      expect(backend.openRequests.last.uri, ep9);
      final start = backend.openRequests.last.startPosition;
      final readsAtOpen = reads.where((p) => p == ep9).length;

      // Follow the actual start, including a degraded zero start, through close.
      playFiveSeconds(start);
      await queue.persistCurrentWatchProgress(force: false);
      final afterRecovery = bookmark();
      await player.closeCurrentMedia();
      await history.flush();
      final afterClose = bookmark();

      slow.complete(stat);
      await pumpEventQueue();
      final reopenedAt = await reopen();
      expect(
        (
          start.inSeconds,
          readsAtOpen,
          afterRecovery,
          afterClose,
          reopenedAt,
          syncReads,
        ),
        (120, 1, 125, 125, 125, 0),
      );
    });
  });

  testWidgets(
    'truly slow degraded episode preserves higher same-version bookmark after late recovery',
    (tester) async {
      await withSlowFile(ep9, () async {
        final queue = player.playbackQueueCoordinator;
        expect(bookmark(), 120);
        final opening = queue.enqueueLocalPaths([ep9], expandFolders: false);
        await tester.pump(const Duration(milliseconds: 4999));
        expect(reads, [ep9]);
        expect(backend.openRequests, isEmpty);
        await tester.pump(const Duration(milliseconds: 1));
        final request = backend.openRequests.single;
        expect(request.uri, ep9);
        expect(request.startPosition, Duration.zero);
        await opening;

        await tester.pump(const Duration(milliseconds: 1));
        slow.complete(stat);
        await tester.pump();
        expect(backend.openRequests, hasLength(1));
        expect(player.currentItem!.locator, ep9);
        expect(player.currentItem!.metadata['localFileRevision'], isNull);
        expect(player.localQueueSnapshot().current!.item.metadata['localFileRevision'], isNull);
        expect(player.playbackState.position, Duration.zero);
        expect(bookmark(), 120);
        expect(reads, [ep9]);

        playFiveSeconds(request.startPosition);
        await queue.persistCurrentWatchProgress(force: false);
        // Only a new stat can confirm R1 after the selection timed out.
        expect(reads, [ep9, ep9]);
        final afterRecovery = bookmark();
        await queue.persistCurrentWatchProgress(force: true);
        final afterForced = bookmark();
        await player.closeCurrentMedia();
        await history.flush();
        final afterClose = bookmark();
        final reopenedAt = await reopen();
        expect(
          (afterRecovery, afterForced, afterClose, reopenedAt, syncReads),
          (120, 120, 120, 120, 0),
        );
      });
    },
  );

  const ep10 = 'batch/ep10.mkv';
  const stream = 'https://example.invalid/stream.mp4';
  const deferred = 'localRevisionDeferred';
  const unavailable = LocalFileMediaSourceProvider.revisionUnavailableKey;

  Future<void> withBatch(WidgetTester tester, Future<void> Function() run) =>
      withSlowFile(ep2, () async {
        final queue = player.playbackQueueCoordinator;
        final opening = queue.enqueueLocalPaths([...paths, ep10], expandFolders: false);
        await tester.pump(const Duration(seconds: 5));
        await opening;
        final rows = player.localQueueSnapshot().entries;
        expect(rows, hasLength(10));
        expect(reads, paths.take(8));
        expect(rows[1].item.metadata[unavailable], '1');
        expect(rows[1].item.metadata[deferred], isNull);
        for (final row in rows.skip(8)) {
          expect(row.item.metadata[deferred], '1');
          expect(row.item.metadata[unavailable], '1');
        }
        reads.clear();
        await run();
        expect(syncReads, 0);
      });

  Future<void> probeNine(Future<FileStat> result, Future<void> Function() run) =>
      IOOverrides.runZoned(
        run,
        stat: (path) {
          reads.add(path);
          return path == ep9 ? result : Future.value(stat);
        },
        statSync: (_) {
          syncReads++;
          return stat;
        },
      );

  for (final mode in ['normal', 'offline', 'next', 'previous', 'auto']) {
    testWidgets('only the selected deferred episode is refreshed: $mode', (tester) async {
      await withBatch(tester, () async {
        if (mode == 'offline') player.offlineSession!.lostNetwork();
        if (mode == 'next' || mode == 'auto') await player.playLocalQueueIndex(7);
        if (mode == 'previous') await player.playLocalQueueIndex(9);
        final before = player.localQueueSnapshot();
        reads.clear();
        if (mode == 'previous') {
          await player.playPreviousLocalEpisode();
        } else if (mode == 'next' || mode == 'auto') {
          if (mode == 'auto') {
            player.streamPlaybackSession.events.publish(backend.currentState.copyWith(
              status: PlaybackStatus.completed, position: duration,
            ));
          }
          await player.playNextLocalEpisode(respectSkipNonMainFeature: mode == 'auto');
        } else {
          await player.playLocalQueueIndex(8);
        }
        final after = player.localQueueSnapshot();
        expect(after.currentIndex, 8);
        expect(after.current!.item.metadata['localFileRevision'], revision);
        expect(after.current!.item.metadata[deferred], isNull);
        expect(after.current!.item.metadata[unavailable], isNull);
        expect(backend.openRequests.last.startPosition.inSeconds, 120);
        expect(after.entries.last, same(before.entries.last));
        await player.playLocalQueueIndex(0);
        await player.playLocalQueueIndex(8);
        expect(reads, [ep9]);
      });
    });
  }

  for (final mode in ['different', 'independent', 'legacy']) {
    testWidgets('queue resume needs the actual partition: $mode', (tester) async {
      await withBatch(tester, () async {
        if (mode != 'independent') await history.remove(ep9);
        await history.upsert(RecentWatchEntry(
          locator: ep9, episodeKey: ep9, displayTitle: ep9,
          localFileRevision: mode == 'legacy' ? null : 'older',
          lastPosition: const Duration(seconds: 200),
          duration: const Duration(minutes: 30), lastOpenedAt: DateTime.now(),
        ));
        await player.playLocalQueueIndex(8);
        final start = backend.openRequests.last.startPosition;
        expect(start.inSeconds, mode == 'independent' ? 120 : 0);
        expect(player.currentItem!.metadata['localFileRevision'], revision);
        if (mode != 'legacy') {
          playFiveSeconds(start);
          await player.playbackQueueCoordinator.persistCurrentWatchProgress(force: false);
          expect(bookmark(), start.inSeconds + 5);
          expect(history.findByLocator(ep9, fileRevision: 'older')!.lastPosition.inSeconds, 200);
        }
      });
    });
  }

  for (final mode in ['missing', 'denied', 'directory', 'timeout', 'ready', 'disconnect']) {
    testWidgets('selection spends one independent deadline: $mode', (tester) async {
      await withBatch(tester, () async {
        final gate = Completer<FileStat>();
        await probeNine(gate.future, () async {
          final selecting = player.playLocalQueueIndex(8);
          await tester.pump(const Duration(milliseconds: 4999));
          expect(reads, [ep9]);
          expect(backend.openRequests, hasLength(1));
          expect(player.localQueueSnapshot().currentIndex, 0);
          if (mode == 'ready') gate.complete(stat);
          if (mode == 'directory') gate.complete(directory);
          if (mode == 'missing' || mode == 'denied') {
            gate.completeError(FileSystemException(mode, ep9, OSError(mode, mode == 'denied' ? 5 : 2)));
          }
          final session = player.offlineSession;
          if (mode == 'disconnect') session!.lostNetwork();
          final timeout = mode == 'timeout' || mode == 'disconnect';
          await tester.pump(Duration(milliseconds: timeout ? 1 : 0));
          expect(backend.openRequests, hasLength(2));
          await selecting;
          if (mode == 'disconnect') expect(player.offlineSession, same(session));
          final selected = player.currentItem!;
          if (!gate.isCompleted) gate.complete(stat);
          await tester.pump();
          expect(player.currentItem, same(selected));
          expect(selected.metadata[deferred], isNull);
          expect(selected.metadata[unavailable], mode == 'ready' ? isNull : '1');
          expect(backend.openRequests.last.startPosition.inSeconds, mode == 'ready' ? 120 : 0);
          expect(reads, [ep9]);
          expect(bookmark(), 120);
        });
      });
    });
  }

  testWidgets('an attempted slow sibling opens without another selection wait', (tester) async {
    await withBatch(tester, () async {
      final opening = player.playLocalQueueIndex(1);
      await tester.pump();
      expect(backend.openRequests.last.uri, ep2);
      await opening;
      expect(reads, isEmpty);
      expect(player.currentItem!.metadata[unavailable], '1');
    });
  });

  for (final mode in ['next', 'late error', 'clear', 'replace', 'close', 'dispose', 'offline', 'drop', 'stream']) {
    testWidgets('pending episode cannot publish after $mode', (tester) async {
      await withBatch(tester, () async {
        final gate = Completer<FileStat>();
        await probeNine(gate.future, () async {
          final queue = player.playbackQueueCoordinator;
          if (mode == 'offline') player.offlineSession!.lostNetwork();
          var done = false;
          final first = player.playLocalQueueIndex(8).whenComplete(() => done = true);
          await tester.pump(const Duration(milliseconds: 4999));
          expect(done, isFalse);
          expect(reads, [ep9]);
          if (mode == 'dispose') {
            player.dispose();
          } else if (mode == 'clear') {
            queue.clearQueue();
          } else if (mode == 'replace') {
            await queue.setLocalPlaylist([...paths.take(8), ep10], paths.first);
          } else if (mode == 'drop') {
            await queue.enqueueLocalPaths([ep10], expandFolders: false);
          } else if (mode == 'close') {
            await player.closeCurrentMedia();
          } else if (mode == 'stream') {
            await player.streamPlaybackSession.selectStream(() => tester.pump());
            expect(done, isTrue);
            await player.openMediaItem(await local.createLocalPlaybackItemAsync(stream));
          } else {
            await player.playLocalQueueIndex(9);
          }
          await tester.pump();
          expect(done, isTrue);
          await first;
          if (mode == 'late error') {
            gate.completeError(const FileSystemException('late'));
          } else {
            gate.complete(stat);
          }
          await tester.pump();
          expect(backend.openRequests.map((r) => r.uri), [
            paths.first,
            if (mode == 'stream') stream,
            if (['next', 'late error', 'offline', 'drop'].contains(mode)) ep10,
          ]);
          if (mode == 'clear' || mode == 'close') expect(player.localQueueSnapshot().isEmpty, isTrue);
          if (mode == 'replace') expect(player.localQueueSnapshot().entries[8].localPath, ep10);
          expect(bookmark(), 120);
        });
      });
    });
  }

  testWidgets('manual selection owns EOF while history refreshes durations', (tester) async {
    await withBatch(tester, () async {
      final gate = Completer<FileStat>();
      await probeNine(gate.future, () async {
        final first = player.playLocalQueueIndex(8);
        await tester.pump();
        expect(reads, [ep9]);
        await player.playbackQueueCoordinator.removeRecentEntry(ep9);
        expect(player.localQueueSnapshot().entries[8].duration, isNull);
        player.streamPlaybackSession.events.publish(backend.currentState.copyWith(
          status: PlaybackStatus.completed, position: duration,
        ));
        await player.playNextLocalEpisode(respectSkipNonMainFeature: true);
        expect(backend.openRequests, hasLength(1));
        gate.complete(stat);
        await first;
        expect(backend.openRequests.last.uri, ep9);
      });
    });
  });

  testWidgets('auto next rechecks preferences after the target stat', (tester) async {
    await withBatch(tester, () async {
      await player.playLocalQueueIndex(7);
      player.streamPlaybackSession.events.publish(backend.currentState.copyWith(
        status: PlaybackStatus.completed, position: duration,
      ));
      final gate = Completer<FileStat>();
      await probeNine(gate.future, () async {
        final next = player.playNextLocalEpisode(respectSkipNonMainFeature: true);
        await tester.pump();
        expect(reads, [ep9]);
        await player.setAutoNextEnabled(false);
        gate.complete(stat);
        await next;
        expect(player.localQueueSnapshot().currentIndex, 7);
        expect(backend.openRequests.last.uri, paths[7]);
      });
    });
  });

  for (final (length, position, resume) in [
    (30000, 29399, true), (30000, 29400, false),
    (1440000, 1424999, true), (1440000, 1425000, false),
  ]) {
    testWidgets('selected revision honors the end boundary $position/$length', (tester) async {
      await withBatch(tester, () async {
        await history.upsert(RecentWatchEntry(
          locator: ep9, episodeKey: ep9, displayTitle: ep9, localFileRevision: revision,
          lastPosition: Duration(milliseconds: position),
          duration: Duration(milliseconds: length), lastOpenedAt: DateTime.now(),
        ));
        await player.playLocalQueueIndex(8);
        expect(backend.openRequests.last.startPosition.inMilliseconds, resume ? position : 0);
        expect(reads, [ep9]);
      });
    });
  }

  testWidgets('a backend rejection cannot publish a probed candidate', (tester) async {
    await withBatch(tester, () async {
      backend.failOpenByUri[ep9] = StateError('rejected');
      await player.playLocalQueueIndex(8);
      expect(backend.openRequests.last.uri, ep9);
      expect(player.localQueueSnapshot().currentIndex, 0);
      expect(player.localQueueSnapshot().entries[8].item.metadata[deferred], '1');
    });
  });

  for (final mode in [
    '9 -> 10', '9 -> 10 -> 9', 'quality switch',
    '9 rejected alone', '9 rejected -> 10', '9 -> switch -> 10',
    '9 rejected -> switch -> 10', '9 -> switch -> clear', '9 -> unreadable 10',
  ]) {
    testWidgets('deferred selection retains ownership across $mode', (tester) async {
      final gated = _GatedBackend();
      final store = LocalWatchHistoryStore(persistToDisk: false);
      player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: gated,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: _DirectoryProvider(store, paths),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: store,
      );
      await player.initialize();
      await player.ensureHistoryLoaded();
      final ten = Completer<FileStat>();
      final quality = mode == 'quality switch';
      final repeat = mode == '9 -> 10 -> 9';
      final alone = mode == '9 rejected alone';
      final clear = mode == '9 -> switch -> clear';
      final broken = mode == '9 -> unreadable 10';
      if (mode.startsWith('9 rejected')) gated.reject = ep9;
      if (broken) gated.reject = ep10;
      final session = player.streamPlaybackSession;
      reads = [];
      await IOOverrides.runZoned(() async {
        final opening = player.playbackQueueCoordinator.enqueueLocalPaths([...paths, ep10], expandFolders: false);
        await tester.pump(const Duration(seconds: 5));
        await opening;
        if (!quality) gated.openGate = Completer<void>();
        final nine = quality ? null : player.playLocalQueueIndex(8);
        await tester.pump();
        if (!quality) expect(gated.opens.last, ep9);
        final generation = session.generation;
        final next = alone ? null : player.playLocalQueueIndex(9);
        await tester.pump();
        if (!quality) {
          expect(reads, [ep9, if (!alone) ep10]);
          gated.openGate!.complete();
          await nine;
          expect(player.localQueueSnapshot().currentIndex, 0);
          expect(gated.stops, 1);
          expect(session.isOpen, isFalse);
          expect(player.currentItem, isNull);
          expect(player.playbackState.status, PlaybackStatus.idle);
          expect(session.generation, alone ? greaterThan(generation) : equals(generation));
          if (alone) return;
          expect(player.playbackQueueCoordinator.hasPendingQueueTarget, isTrue);
        }
        expect(reads, [if (!quality) ep9, ep10]);
        if (quality || mode.contains('-> switch ->')) {
          gated.widthGate = Completer<void>();
          final switching = player.switchQualitySlot(1);
          await tester.pump();
          expect(player.busy, isTrue);
          expect(gated.waitingForWidth, isTrue);
          ten.complete(stat);
          await tester.pump();
          if (quality) {
            expect(gated.opens, [paths.first]);
          } else {
            expect(gated.opens, [paths.first, ep9]);
          }
          if (clear) player.playbackQueueCoordinator.clearQueue();
          gated.widthGate!.complete();
          await switching;
        } else if (broken) {
          ten.completeError(FileSystemException('unreadable', ep10));
        } else {
          if (repeat) await player.playLocalQueueIndex(8);
          ten.complete(stat);
        }
        await next;
        await tester.pump();
        if (clear || broken) {
          expect(gated.opens, [paths.first, ep9, if (broken) ep10]);
          expect(gated.stops, broken ? 2 : 1);
          expect(session.isOpen, isFalse);
          expect(player.currentItem, isNull);
          expect(player.playbackState.status, PlaybackStatus.idle);
          expect(player.localQueueSnapshot().isEmpty, clear);
          return;
        }
        expect(gated.opens, [paths.first, if (!quality) ep9, repeat ? ep9 : ep10]);
        expect(player.localQueueSnapshot().currentIndex, repeat ? 8 : 9);
        expect(reads, [if (!quality) ep9, ep10, if (repeat) ep9]);
        expect(session.isOpen, isTrue);
        expect(player.currentItem!.locator, repeat ? ep9 : ep10);
        expect(gated.currentState.currentUri, repeat ? ep9 : ep10);
        if (repeat) return;
        const position = Duration(seconds: 5);
        session.events.publish(gated.currentState.copyWith(position: position, duration: duration));
        await player.playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
        await store.flush();
        expect(store.findByLocator(ep10)!.lastPosition, position);
        expect(store.findByLocator(ep9), isNull);
      }, stat: (path) {
        if (path == ep2) return Future.delayed(const Duration(seconds: 5), () => stat);
        if (path == ep9 || path == ep10) reads.add(path);
        return path == ep10 ? ten.future : Future.value(stat);
      }).whenComplete(player.dispose);
    });
  }
}

class _GatedBackend extends ControlCenterFakePlayerBackend {
  final opens = <String>[];
  Completer<void>? openGate, widthGate;
  String? reject;
  int stops = 0;
  bool waitingForWidth = false;

  @override
  Future<void> stop() async {
    stops++;
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    opens.add(request.uri);
    await openGate?.future;
    if (request.uri == reject) throw StateError('rejected');
    await super.open(request);
  }

  @override
  Future<String?> getEngineProperty(String name) async {
    if (name == 'width' && widthGate != null) {
      waitingForWidth = true;
      await widthGate!.future;
    }
    return super.getEngineProperty(name);
  }
}
