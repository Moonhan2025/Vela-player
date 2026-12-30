import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import '../../control_center_ui_test.dart';

const _duration = Duration(minutes: 24);
const _unavailable = LocalFileMediaSourceProvider.revisionUnavailableKey;

// Deliver the preceding write exactly between queue admission and Store commit.
class _History extends LocalWatchHistoryStore {
  _History() : super(persistToDisk: false);
  RecentWatchEntry? preceding;

  @override
  Future<bool> advanceProgress(RecentWatchEntry entry) async {
    final higher = preceding;
    preceding = null;
    if (higher != null) await upsert(higher);
    return super.advanceProgress(entry);
  }
}

class _SeekBackend extends ControlCenterFakePlayerBackend {
  final seeks = <Duration>[];
  final starts = <Duration>[];
  Completer<void>? pending;
  bool reject = false;
  bool chapters = false;

  @override
  PlaybackState get currentState => super.currentState.copyWith(duration: _duration);

  @override
  Future<void> open(MediaOpenRequest request) async {
    starts.add(request.startPosition);
    await super.open(request);
  }

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    seeks.add(position);
    if (reject) throw StateError('seek rejected');
    await pending?.future;
  }

  @override
  Future<String?> getEngineProperty(String name) async =>
      chapters && name == 'chapter-list'
          ? '[{"title":"OP","time":0},{"title":"Story","time":90}]'
          : super.getEngineProperty(name);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const a = 'unmounted/ep01.mkv', b = 'unmounted/ep02.mkv';
  const target = Duration(seconds: 30);
  late FileStat file;
  late String revision;
  late _History history;
  late LocalFileMediaSourceProvider local;
  late _SeekBackend backend;
  late VelaPlayerController player;
  late int elapsed, syncReads;
  late List<String> reads;
  late bool offline;

  setUpAll(() async {
    file = await FileStat.stat(Platform.resolvedExecutable);
    revision = (await IOOverrides.runZoned(
      () => LocalFileMediaSourceProvider.localFileRevisionForAsync(a),
      stat: (_) async => file,
    ))!;
  });

  setUp(() async {
    elapsed = syncReads = 0;
    reads = [];
    offline = false;
    history = _History();
    local = LocalFileMediaSourceProvider(historyStore: history);
    backend = _SeekBackend();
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
    addTearDown(player.dispose);
    await player.initialize();
    await player.ensureHistoryLoaded();
  });

  Future<void> observe(Future<void> Function() run) async {
    await IOOverrides.runZoned(
      run,
      stat: (path) async {
        reads.add(path);
        if (offline) throw FileSystemException('offline', path);
        return file;
      },
      statSync: (_) {
        syncReads++;
        return file;
      },
    );
    expect(syncReads, 0);
  }

  RecentWatchEntry row(String path, int seconds, {String? version}) => RecentWatchEntry(
    locator: path,
    episodeKey: path,
    displayTitle: path,
    localFileRevision: version ?? revision,
    lastPosition: Duration(seconds: seconds),
    duration: _duration,
    lastOpenedAt: DateTime.now(),
  );

  MediaItem degraded(String path) => MediaItem(
    id: path,
    providerId: local.providerId,
    kind: MediaSourceKind.localFile,
    displayTitle: path,
    locator: path,
    metadata: const {_unavailable: '1'},
  );

  Future<void> open({String path = a, String? version, bool seed = true}) async {
    if (seed) await history.upsert(row(path, 120, version: version));
    await player.openMediaItem(degraded(path));
    expect(backend.starts.last, Duration.zero);
    expect(player.currentItem!.metadata[_unavailable], '1');
  }

  void sample(int seconds, {PlaybackStatus status = PlaybackStatus.playing}) {
    elapsed += 5000;
    player.streamPlaybackSession.events.publish(backend.currentState.copyWith(
      status: status,
      position: Duration(seconds: seconds),
    ));
  }

  Future<void> save({bool force = false}) =>
      player.playbackQueueCoordinator.persistCurrentWatchProgress(force: force);

  int position([String path = a]) =>
      history.findByLocator(path, fileRevision: revision)!.lastPosition.inSeconds;

  for (final seconds in [5, 120, 121]) {
    test('natural playback at ${seconds}s only advances the recovered revision', () async {
      await observe(() async {
        await open();
        final previous = history.entries.single;
        expect(reads, isEmpty);
        sample(seconds);
        await save();
        expect(reads, [a]);
        expect(player.currentItem!.metadata[_unavailable], '1');
        if (seconds <= 120) expect(history.entries.single, same(previous));
        await save(force: true);
        await player.closeCurrentMedia();
        await history.flush();
        expect(position(), seconds > 120 ? seconds : 120);
        if (seconds <= 120) expect(history.entries.single, same(previous));
        expect(reads, [a]);
      });
    });
  }

  for (final action in ['seek', 'replay', 'failed seek', 'failed replay', 'completed']) {
    test('only a successful explicit action grants rewind: $action', () async {
      await observe(() async {
        await open();
        sample(5);
        await save();
        expect(position(), 120);
        backend.reject = action.startsWith('failed');
        if (action != 'completed') {
          final command = action.endsWith('replay') ? player.replayCurrentMedia() : player.seekTo(target);
          if (backend.reject) {
            await expectLater(command, throwsStateError);
          } else {
            await command;
          }
          expect(backend.seeks.single, action.endsWith('replay') ? Duration.zero : target);
        }
        sample(action == 'seek' ? 30 : 5,
            status: action == 'completed' ? PlaybackStatus.completed : PlaybackStatus.playing);
        // No intervening sample save: close resets inheritance and advances generation.
        await player.closeCurrentMedia();
        expect(position(), switch (action) {
          'seek' => 30,
          'replay' => 5,
          _ => 120,
        });
        expect(reads, [a]);
      });
    });
  }

  test('permission stays on the retiring instance and never follows a reopen', () async {
    await observe(() async {
      await open();
      sample(5);
      await save();
      await player.seekTo(target);
      sample(30);
      await open(path: b);
      expect(position(), 30);
      sample(5);
      await save(force: true);
      expect(position(b), 120);
      await open(seed: false);
      sample(5);
      await save();
      await player.closeCurrentMedia();
      expect(position(), 30);
      expect(reads, [a, b, a]);
    });
  });

  for (final stale in ['newer failure', 'new generation']) {
    test('late seek success cannot authorize a rewind after $stale', () async {
      await observe(() async {
        await open();
        final pending = backend.pending = Completer<void>();
        final old = player.seekTo(target);
        expect(backend.seeks, [target]);
        backend.pending = null;
        if (stale == 'new generation') {
          await open(path: b);
        } else {
          backend.reject = true;
          await expectLater(player.seekTo(const Duration(seconds: 20)), throwsStateError);
        }
        pending.complete();
        await old;
        sample(5);
        await save(force: true);
        expect(position(player.currentItem!.locator), 120);
      });
    });
  }

  for (final action in ['automatic OP', 'identity correction', 'inheritance']) {
    test('$action does not authorize a shorter bookmark', () async {
      await observe(() async {
        backend.chapters = action == 'automatic OP';
        await open();
        final queue = player.playbackQueueCoordinator;
        final generation = player.streamPlaybackSession.generation;
        if (action == 'automatic OP') {
          await player.setAutoSkipOpEd(true);
          await pumpEventQueue();
          expect(backend.seeks.single.inSeconds, 90);
          sample(90);
        } else if (action == 'identity correction') {
          sample(10);
          await queue.discardConflictingDirectResume(generation);
          expect(backend.seeks.single, Duration.zero);
          sample(5);
        } else {
          await queue.applyInheritance(row(b, 180), generation);
          expect(backend.seeks.single.inSeconds, 180);
          sample(5);
        }
        await save(force: true);
        await player.closeCurrentMedia();
        expect(reads, [a]);
        expect(position(), 120);
      });
    });
  }

  test('a user seek while the automatic OP command is pending is explicit', () async {
    await observe(() async {
      backend.chapters = true;
      await open();
      final pending = backend.pending = Completer<void>();
      await player.setAutoSkipOpEd(true);
      await pumpEventQueue();
      expect(backend.seeks.single.inSeconds, 90);
      backend.pending = null;
      await player.seekTo(target);
      pending.complete();
      await pumpEventQueue();
      sample(30);
      await save(force: true);
      expect(position(), 30);
    });
  });

  for (final mode in ['new revision', 'new file', 'offline']) {
    test('degraded playback needs real evidence: $mode', () async {
      await observe(() async {
        offline = mode == 'offline';
        await open(seed: mode != 'new file', version: 'old');
        expect(reads, isEmpty);
        sample(5);
        await save();
        await save(force: true);
        await player.closeCurrentMedia();
        await history.flush();
        if (mode != 'new file') {
          expect(history.findByLocator(a, fileRevision: 'old')!.lastPosition.inSeconds, 120);
        }
        if (offline) {
          expect(reads, [a, a]);
          expect(history.entries, hasLength(1));
        } else {
          expect(reads, [a]);
          expect(position(), 5);
          expect(history.entries, hasLength(mode == 'new file' ? 1 : 2));
        }
      });
    });
  }

  for (final mode in ['changed', 'same', 'legacy']) {
    test('degraded hash conflict after restart: $mode revision', () async {
      final root = await Directory.systemTemp.createTemp('vela-revision-');
      addTearDown(() => root.delete(recursive: true));
      final path = '${root.path}/Movie.mkv'.replaceAll('\\', '/');
      final state = '${root.path}/history.json';
      final store = LocalWatchHistoryStore(stateFilePath: state);
      addTearDown(store.close);
      final provider = LocalFileMediaSourceProvider(historyStore: store);
      final live = _SeekBackend();
      final controller = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: live,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: provider,
        identityResolver: provider,
        historyStore: store,
        watchElapsedMs: () => elapsed,
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.ensureHistoryLoaded();

      final movie = await File(path).writeAsString('original');
      final original = (await provider.resolveFromLocalFile(path))!;
      final r1 = (await LocalFileMediaSourceProvider.localFileRevisionForAsync(path))!;
      expect(original.partialFileHash16Mb, isNotEmpty);
      expect(original.episodeKey, 'md5-${original.partialFileHash16Mb}');
      expect(original.series.seriesKey, isNull);
      expect(original.episodeNumber, isNull);
      await movie.writeAsString('replacement with a different size');
      final r2 = (await LocalFileMediaSourceProvider.localFileRevisionForAsync(path))!;
      expect(r2, isNot(r1));
      final previous = RecentWatchEntry(
        locator: path,
        displayTitle: 'Movie',
        episodeKey: original.episodeKey,
        partialHash16Mb: original.partialFileHash16Mb,
        localFileRevision: switch (mode) {
          'changed' => r1,
          'same' => r2,
          _ => null,
        },
        lastPosition: const Duration(seconds: 120),
        duration: _duration,
        lastOpenedAt: DateTime.now().subtract(const Duration(minutes: 1)),
      );
      await store.upsert(previous);
      await controller.openMediaItem(degraded(path));
      expect(live.starts.single, Duration.zero);
      final current = controller.currentIdentity!;
      expect(current.partialFileHash16Mb, isNotEmpty);
      expect(current.partialFileHash16Mb, isNot(original.partialFileHash16Mb));
      expect(current.episodeKey, 'md5-${current.partialFileHash16Mb}');
      expect(previous.conflictsWithEpisodeMetadata(current), isTrue);
      expect(store.entries, hasLength(1));

      elapsed += 5000;
      controller.streamPlaybackSession.events.publish(
        live.currentState.copyWith(position: const Duration(seconds: 5)),
      );
      final queue = controller.playbackQueueCoordinator;
      await queue.persistCurrentWatchProgress(force: false);
      final changed = mode == 'changed';
      expect(store.entries, hasLength(changed ? 2 : 1));
      await queue.persistCurrentWatchProgress(force: true);
      await controller.closeCurrentMedia();
      await store.flush();

      final reader = LocalWatchHistoryStore(stateFilePath: state);
      addTearDown(reader.close);
      await reader.load();
      expect(reader.entries, hasLength(changed ? 2 : 1));
      expect(reader.entries.last.toJson(), previous.toJson());
      if (!changed) return;
      final saved = reader.findByLocator(
        path,
        fileRevision: r2,
        partialHash16Mb: current.partialFileHash16Mb,
      )!;
      expect(saved.episodeKey, current.episodeKey);
      expect(saved.partialHash16Mb, current.partialFileHash16Mb);
      expect(saved.localFileRevision, r2);
      expect(saved.lastPosition.inSeconds, 5);
      final restarted = LocalFileMediaSourceProvider(historyStore: reader);
      final item = await restarted.createLocalPlaybackItemAsync(path);
      expect(restarted.resolveLocalPlaybackStart(item).startPosition.inSeconds, 5);
    });
  }

  test('confirmed normal open with resume disabled keeps normal write semantics', () async {
    await observe(() async {
      await history.upsert(row(a, 120));
      await player.setPlaybackPreferences(
        player.playbackPreferencesNotifier.value.copyWith(autoResumeLastPosition: false),
      );
      await player.openMediaItem(await local.createLocalPlaybackItemAsync(a));
      expect(backend.starts.single, Duration.zero);
      sample(5);
      await save(force: true);
      expect(position(), 5);
      expect(reads, [a]);
    });
  });

  test('a preceding higher write wins after Queue admission and survives close', () async {
    await observe(() async {
      await open(seed: false);
      final higher = row(a, 120);
      history.preceding = higher;
      sample(5);
      await save();
      expect(history.preceding, isNull);
      expect(history.entries.single, same(higher));
      await player.closeCurrentMedia();
      expect(history.entries.single, same(higher));
      expect(reads, [a]);
    });
  });

  test('a retired unmarked library item still gets its final evidence', () async {
    await observe(() async {
      final item = MediaItem(
        id: a, providerId: local.providerId, kind: MediaSourceKind.localFile,
        displayTitle: a, locator: a,
      );
      offline = true;
      await player.openMediaItem(item);
      expect(reads, [a]);
      offline = false;
      sample(30);
      await player.closeCurrentMedia();
      expect(reads, [a, a]);
      expect(position(), 30);
    });
  });
}
