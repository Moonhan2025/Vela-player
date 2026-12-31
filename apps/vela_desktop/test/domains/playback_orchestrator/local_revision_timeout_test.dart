import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/playback_queue_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

const _before = Duration(milliseconds: 4999);
const _tick = Duration(milliseconds: 1);
const _handoff = Duration(seconds: 3);

class _History extends LocalWatchHistoryStore {
  _History() : super(persistToDisk: false);
  final writes = <RecentWatchEntry>[];

  @override
  Future<void> upsert(RecentWatchEntry entry) {
    writes.add(entry);
    return super.upsert(entry);
  }
}

class _Local extends LocalFileMediaSourceProvider {
  _Local(LocalWatchHistoryStore history) : super(historyStore: history);
  final picked = Completer<String?>();
  late final listing = Completer<List<String>>();
  String? held;

  @override
  Future<String?> pickLocalVideoPath({String? initialDirectory}) => picked.future;

  @override
  Future<List<String>> listSiblingVideoPaths(String filePath) =>
      filePath == held ? listing.future : super.listSiblingVideoPaths(filePath);

  @override
  Future<List<String>> findSiblingSubtitles(String videoPath) async => [];
}

class _DropBackend extends ControlCenterFakePlayerBackend {
  final openRequests = <MediaOpenRequest>[];
  final subtitles = <(String?, String)>[];
  final seeks = <Duration>[];
  final entered = Completer<void>();
  Completer<void>? gate;

  @override
  Future<void> open(MediaOpenRequest request) async {
    openRequests.add(request);
    if (!entered.isCompleted) {
      entered.complete();
      await gate?.future;
    }
    await super.open(request);
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    if (command.first == 'sub-add') subtitles.add((currentState.currentUri, command[1]));
  }

  @override
  Future<void> seek(Duration position, {bool exact = false}) async => seeks.add(position);
}

class _Identity extends ControlCenterFakeMediaProvider {
  final result = Completer<MediaEpisodeIdentity?>();
  String? held;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) =>
      item.locator == held ? result.future : Future<MediaEpisodeIdentity?>.value();
}

MediaItem _item(String path) => MediaItem(
  id: path, providerId: 'local_file', kind: MediaSourceKind.localFile,
  displayTitle: path, locator: path,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final file = FileStat.statSync(Platform.resolvedExecutable);
  late _History history;
  late _Local local;
  setUp(() {
    history = _History();
    local = _Local(history);
  });

  group('bounded revision waits', () {
    late PlaybackQueueCoordinator queue;
    late List<MediaItem> opened;
    late List<String> attachments;
    late List<String> reads;
    late Map<String, Completer<FileStat>> gates;
    late int sync, seconds, generation;
    late MediaItem current;
    PlaybackQueue? prepared;

    setUp(() {
      sync = 0;
      seconds = 10;
      generation = 1;
      current = _item('A.mkv');
      opened = [];
      attachments = [];
      reads = [];
      gates = {};
      prepared = null;
      queue = PlaybackQueueCoordinator(
        historyStore: history,
        mediaProvider: local,
        readSession: () => (
          generation: generation, item: current, identity: null,
          playback: PlaybackState(position: Duration(seconds: seconds), duration: const Duration(minutes: 24)),
          open: true, visible: true,
        ),
        openMedia: (item, {showToast = true, recent, localQueue}) async {
          opened.add(item);
          prepared = localQueue;
        },
        isOpeningBlocked: () => false,
        hasCurrentMedia: (_) => false,
        attachDroppedFiles: (xml, sub, audio, owner) async => attachments.addAll([...xml, ...sub, ...audio]),
        autoResume: () => true,
        seekToInheritedPosition: (_) async {},
        restoreInheritedSlot: (_, _) async {},
        readPersistableSlot: () => 1,
        onChanged: () {},
      );
      addTearDown(queue.dispose);
    });

    Future<T> probe<T>(Future<T> Function() start) => IOOverrides.runZoned(start, stat: (path) {
      reads.add(path);
      return gates[path]?.future ?? Future.value(file);
    }, statSync: (_) {
      sync++;
      return file;
    });

    Future<void> drop(List<String> paths) =>
        probe(() => queue.enqueueLocalPaths(paths, expandFolders: false));

    for (final mode in ['success', 'missing', 'timeout']) {
      testWidgets('first file keeps its locator at 4999 and 5000 ms: $mode', (tester) async {
        final gate = gates['A.mkv'] = Completer<FileStat>();
        final pending = drop(['A.mkv']);
        await tester.pump(_before);
        expect(opened, isEmpty);
        expect(reads, ['A.mkv']);
        if (mode == 'success') gate.complete(file);
        if (mode == 'missing') gate.completeError(const FileSystemException('missing'));
        await tester.pump(mode == 'timeout' ? _tick : Duration.zero);
        expect(opened.single.locator, 'A.mkv');
        expect(opened.single.metadata['localFileRevision'], mode == 'success' ? isNotNull : isNull);
        await pending;
        if (mode == 'timeout') gate.complete(file);
        await tester.pump();
        expect(opened, hasLength(1));
        expect(sync, 0);
      });
    }

    testWidgets('B and C preempt A without a clock tick or stale attachments', (tester) async {
      final a = gates['A.mkv'] = Completer<FileStat>();
      final b = gates['B.mkv'] = Completer<FileStat>();
      final first = drop(['A.mkv', 'A.ass']);
      final second = drop(['B.mkv', 'B.ass']);
      await tester.pump();
      expect(reads, ['A.mkv', 'B.mkv']);
      final third = drop(['C.mkv']);
      await tester.pump();
      expect(opened.single.locator, 'C.mkv');
      await Future.wait([first, second, third]);
      b.completeError(const FileSystemException('late'));
      a.complete(file);
      await tester.pump();
      expect(opened, hasLength(1));
      expect(attachments, isEmpty);
      expect(history.writes, isEmpty);
      expect(sync, 0);
    });

    for (final dispose in [true, false]) {
      testWidgets('one deadline for 500 paths, dispose=$dispose', (tester) async {
        final paths = List.generate(500, (i) => 'episode-$i.mkv');
        final first = gates[paths.first] = Completer<FileStat>();
        gates[paths[2]] = Completer<FileStat>();
        var done = false;
        final pending = drop(paths.reversed.toList()).whenComplete(() => done = true);
        await tester.pump(const Duration(seconds: 4));
        expect(reads, [paths.first]);
        first.complete(file);
        await tester.pump(const Duration(milliseconds: 999));
        expect(done, isFalse);
        expect(reads, paths.take(8));
        if (dispose) queue.dispose();
        await tester.pump(dispose ? Duration.zero : _tick);
        expect(done, isTrue);
        await pending;
        expect(reads, paths.take(8));
        expect(sync, 0);
        if (dispose) {
          expect(opened, isEmpty);
          return;
        }
        expect(opened.single.locator, paths.first);
        final entries = prepared!.entries;
        expect(entries.map((e) => e.localPath), paths);
        expect(entries.where((e) => e.item.metadata.containsKey('localFileRevision'))
            .map((e) => e.localPath), paths.take(8).where((p) => p != paths[2]));
      });
    }

    testWidgets('sibling enumeration times out and a prepared list loses publication rights', (tester) async {
      local.held = current.locator;
      List<String>? result;
      final slow = queue.findLocalPlaylist(current, local).then((paths) => result = paths);
      await tester.pump(_before);
      expect(result, isNull);
      await tester.pump(_tick);
      expect(result, isEmpty);
      await slow;
      local.listing.complete(['A.mkv', 'B.mkv']);
      final ready = probe(() => queue.findLocalPlaylist(current, local));
      await tester.pump();
      final stale = await ready;
      expect(stale, ['A.mkv', 'B.mkv']);
      final newer = probe(() => queue.setLocalPlaylist(['A.mkv', 'C.mkv'], 'A.mkv'));
      await tester.pump();
      await newer;
      await queue.setLocalPlaylist(stale, 'A.mkv');
      expect(queue.queueListenable.value.next?.localPath, 'C.mkv');
    });

    testWidgets('progress waits once, times out without borrowing history, and recovers', (tester) async {
      await history.upsert(RecentWatchEntry(
        locator: 'A.mkv', episodeKey: 'A.mkv', displayTitle: 'A', localFileRevision: 'old',
        lastPosition: const Duration(seconds: 7), duration: const Duration(minutes: 24),
        lastOpenedAt: DateTime.utc(2026),
      ));
      history.writes.clear();
      final lateStat = gates['A.mkv'] = Completer<FileStat>();
      Future<void> save() => probe(() => queue.persistCurrentWatchProgress(force: true));
      var done = false;
      final pending = Future.wait([save(), save()]).whenComplete(() => done = true);
      await tester.pump(_before);
      expect(done, isFalse);
      expect(reads, ['A.mkv']);
      await tester.pump(_tick);
      expect(done, isTrue);
      await pending;
      lateStat.complete(file);
      await tester.pump();
      expect(history.writes, isEmpty);
      expect(history.entries.single.lastPosition.inSeconds, 7);
      final retry = gates['A.mkv'] = Completer<FileStat>();
      final recovered = Future.wait([save(), save()]);
      seconds = 42;
      retry.complete(file);
      await tester.pump();
      await recovered;
      expect(history.writes.single.lastPosition.inSeconds, 42);
      expect(history.writes.single.localFileRevision, startsWith('size:'));
      await save();
      expect(reads, ['A.mkv', 'A.mkv']);
      generation++;
      current = _item('A.mkv');
      await save();
      expect(reads, hasLength(3));
      expect(sync, 0);
    });
  });

  group('drop recovery and revision evidence', () {
    late _DropBackend backend;
    late _Identity identity;
    late VelaPlayerController player;
    const a = 'A.mkv', c = 'C.mkv';
    setUp(() async {
      backend = _DropBackend();
      identity = _Identity();
      player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        settingsStore: AppSettingsStore(persistToDisk: false),
        mediaProvider: local, identityResolver: identity, historyStore: history,
      );
      addTearDown(player.dispose);
      await player.initialize();
    });

    for (final (replace, close) in [(true, false), (false, true), (true, true)]) {
      test('backend rejection transfers no attachment ownership, replace=$replace close=$close', () async {
        final gate = backend.gate = Completer<void>();
        final first = player.handleDroppedPaths([a, 'A.ass']);
        await backend.entered.future.timeout(_handoff);
        final pending = [
          first,
          if (replace) player.handleDroppedPaths([c, 'C.ass']),
          if (close) player.closeCurrentMedia(),
        ];
        gate.completeError(StateError('A rejected'));
        await Future.wait(pending).timeout(_handoff);
        expect(backend.openRequests.map((r) => r.uri), [a, if (replace && !close) c]);
        expect(player.currentItem?.locator, replace && !close ? c : null);
        expect(backend.subtitles, [if (replace && !close) (c, 'C.ass')]);
      });
    }

    for (final mode in ['previous', 'own', 'foreign']) {
      test('timed out drop starts at zero and protects only its own progress: $mode', () async {
        const position = Duration(seconds: 30), duration = Duration(minutes: 24);
        Future<void> write(String revision, Duration at) => history.upsert(RecentWatchEntry(
          locator: a, episodeKey: a, displayTitle: a, localFileRevision: revision,
          lastPosition: at, duration: duration, lastOpenedAt: DateTime.now(),
        ));
        if (mode == 'previous') await write('previous', const Duration(seconds: 120));
        identity.held = local.held = a;
        local.listing.complete([a]);
        final slow = Completer<FileStat>();
        var sync = 0, reads = 0;
        final pending = IOOverrides.runZoned(
          () => player.playbackQueueCoordinator.enqueueLocalPaths([a], expandFolders: false),
          stat: (_) => ++reads == 1 ? slow.future : Future.value(file),
          statSync: (_) {
            sync++;
            return file;
          },
        );
        await backend.entered.future;
        await pumpEventQueue();
        expect(player.playbackPreferencesNotifier.value.autoResumeLastPosition, isTrue);
        expect(backend.openRequests.single.startPosition, Duration.zero);
        expect(player.currentItem?.metadata['localFileRevision'], isNull);
        expect(sync, 0);
        slow.complete(file);
        if (mode == 'previous') {
          identity.result.complete(null);
          await pending;
          expect(history.entries.single.lastPosition.inSeconds, 120);
          return;
        }
        publishLocalVideo(player, backend.currentState.copyWith(position: position, duration: duration));
        await IOOverrides.runZoned(
          () => player.playbackQueueCoordinator.persistCurrentWatchProgress(force: true),
          stat: (_) async => file,
        );
        final row = history.entries.single;
        expect(row.lastPosition, position);
        expect(row.localFileRevision, isNotNull);
        if (mode == 'foreign') await write(row.localFileRevision!, position);
        identity.result.complete(MediaEpisodeIdentity(
          episodeKey: 'resolved', episodeIndex: 1, partialFileHash16Mb: 'a' * 32,
          series: const MediaIdentity(canonicalId: 'series', title: 'Series'),
        ));
        await pending;
        expect(backend.seeks, [if (mode == 'foreign') Duration.zero]);
      });
    }
  });

  group('session handoff', () {
    late VelaPlayerController player;
    late MultiSourceTestBackend backend;
    late _Identity identity;
    late String a, sibling, c;
    late int elapsed;
    late List<String?> subtitles;
    late Completer<void> release;

    setUp(() async {
      final root = await Directory.systemTemp.createTemp('local-wait-');
      addTearDown(() => root.delete(recursive: true));
      Future<String> create(String name) async {
        final file = await File.fromUri(root.uri.resolve(name)).create(recursive: true);
        return file.path.replaceAll('\\', '/');
      }

      a = await create('B/B01.mkv');
      sibling = await create('B/B02.mkv');
      c = await create('C/C01.mkv');
      elapsed = 0;
      release = Completer<void>();
      identity = _Identity();
      backend = MultiSourceTestBackend();
      player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        settingsStore: AppSettingsStore(persistToDisk: false),
        mediaProvider: local, identityResolver: identity, historyStore: history,
        watchElapsedMs: () => elapsed,
      );
      addTearDown(player.dispose);
      addTearDown(() {
        if (!release.isCompleted) release.complete();
        if (!identity.result.isCompleted) identity.result.complete(null);
        if (!local.listing.isCompleted) local.listing.complete([a, sibling]);
      });
      subtitles = [];
      player.toastListenable.addListener(() {
        final toast = player.activeToast;
        if (toast?.title == '已加载外挂字幕') subtitles.add(player.currentItem?.locator);
      });
      await player.initialize();
    });

    Iterable<String> uris() => backend.openRequests.map((r) => r.uri);
    Iterable<String> queue() => player.localQueueSnapshot().entries.map((e) => e.item.locator);

    for (final block in ['enumeration', 'stat', 'identity', 'merge']) {
      test('second direct drop passes blocked $block and revokes old attachments', () async {
        if (block == 'enumeration') local.held = a;
        if (block == 'identity' || block == 'merge') identity.held = a;
        final started = Completer<void>();
        final caller = Zone.current;
        final live = backend.stateStream.firstWhere((state) => state.currentUri == a);
        final first = IOOverrides.runZoned(
          () => player.handleDroppedPaths([a, 'old.ass']),
          stat: (path) async {
            final value = await caller.run(() => FileStat.stat(path));
            if (path == sibling) {
              if (!started.isCompleted) started.complete();
              if (block == 'stat') await release.future;
            }
            return value;
          },
        );
        await live.timeout(_handoff);
        if (block != 'enumeration') await started.future.timeout(_handoff);
        await pumpEventQueue();
        expect(queue(), [a]);
        final merge = block == 'merge';
        final second = player.handleDroppedPaths([if (merge) a, c, 'new.ass']);
        await Future.wait([first, second]).timeout(_handoff);
        expect(uris(), [a, if (!merge) c]);
        expect(subtitles, [merge ? a : c]);
        expect(queue(), [if (merge) a, c]);
        release.complete();
        identity.result.complete(null);
        local.listing.complete([a, sibling]);
        await pumpEventQueue();
        expect(queue(), [if (merge) a, c]);
        expect(subtitles, [merge ? a : c]);
      });
    }

    for (final mode in ['picker', 'folder', 'subtitle', 'retry', 'quality']) {
      test('EOF still publishes B02 during $mode', () async {
        local.held = a;
        final live = backend.stateStream.firstWhere((state) => state.currentUri == a);
        final first = player.handleDroppedPaths([a]);
        final state = await live.timeout(_handoff);
        await pumpEventQueue();
        final video = state.copyWith(position: const Duration(milliseconds: 40),
            tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)]);
        backend.emitState(video);
        backend.emitState(video.copyWith(status: PlaybackStatus.completed, position: state.duration));
        expect(player.playbackEndState?.canAutoAdvance, isFalse);
        final ready = Completer<void>();
        player.queueListenable.addListener(() {
          if (!ready.isCompleted && player.playbackEndState?.next?.item.locator == sibling) ready.complete();
        });
        final pending = <Future<void>>[
          if (mode == 'picker') player.pickAndOpenLocalVideo(),
          if (mode == 'folder') player.handleDroppedPaths([File(c).parent.path]),
          if (mode == 'folder' || mode == 'subtitle') player.handleDroppedPaths(['manual.ass']),
          if (mode == 'retry') player.retryStreamPlay().then<void>((_) {}),
          if (mode == 'quality') player.switchQualitySlot(1),
        ];
        local.listing.complete([a, sibling]);
        await ready.future.timeout(_handoff);
        expect(queue(), [a, sibling]);
        if (mode == 'picker') {
          await player.playNextLocalEpisode(respectSkipNonMainFeature: true);
          expect(uris(), [a]);
          local.picked.complete(null);
        }
        await Future.wait([first, ...pending]).timeout(_handoff);
        if (mode == 'picker') await player.playNextLocalEpisode();
        expect(uris(), [a, if (mode == 'folder') c, if (mode == 'picker') sibling]);
        expect(subtitles, [if (mode == 'folder') c, if (mode == 'subtitle') a]);
      });
    }

    test('picker prepares the chosen path asynchronously and never stats it synchronously', () async {
      var reads = 0, sync = 0;
      final caller = Zone.current;
      local.picked.complete(a);
      await IOOverrides.runZoned(player.pickAndOpenLocalVideo, stat: (path) {
        if (path == a) reads++;
        return caller.run(() => FileStat.stat(path));
      }, statSync: (path) {
        if (path == a) sync++;
        return caller.run(() => FileStat.statSync(path));
      });
      expect(uris(), [a]);
      expect(queue(), [a, sibling]);
      expect(player.currentItem?.metadata['localFileRevision'], isNotNull);
      expect((reads, sync), (1, 0));
    });

    for (final action in ['close', 'switch']) {
      test('a blocked progress retry does not delay $action or restart for retired media', () async {
        final entered = Completer<void>();
        final next = await local.createLocalPlaybackItemAsync(c);
        final caller = Zone.current;
        var attempts = 0;
        await IOOverrides.runZoned(() async {
          final first = player.openMediaItem(_item(a));
          await entered.future.timeout(_handoff);
          final replacement = action == 'close' ? player.closeCurrentMedia() : player.openMediaItem(next);
          await Future.wait([first, replacement]).timeout(_handoff);
          release.complete();
          await pumpEventQueue();
        }, stat: (path) async {
          if (path == a) {
            attempts++;
            if (!entered.isCompleted) entered.complete();
            await release.future;
          }
          return caller.run(() => FileStat.stat(path));
        });
        expect(attempts, 1);
        expect(history.findByLocator(a), isNull);
        expect(player.currentItem?.locator, action == 'close' ? null : c);
      });
    }

    for (final mode in ['plain', 'periodic', 'unavailable']) {
      test('final snapshot resolves only an unmarked outgoing item: $mode', () async {
        final unavailable = mode == 'unavailable';
        final hash = 'a' * 32;
        final item = MediaItem(
          id: a, providerId: local.providerId, kind: MediaSourceKind.localFile,
          displayTitle: 'episode', locator: a,
          episodeIdentity: MediaEpisodeIdentity(
            episodeKey: 'episode', episodeIndex: 1, partialFileHash16Mb: hash,
            series: const MediaIdentity(canonicalId: 'series', title: 'Series'),
          ),
          metadata: {if (unavailable) LocalFileMediaSourceProvider.revisionUnavailableKey: '1'},
        );
        local.held = a;
        local.listing.complete([a]);
        await IOOverrides.runZoned(
          () => player.openMediaItem(item),
          stat: (_) async => throw const FileSystemException('no opening evidence'),
        );
        expect(history.writes, isEmpty);
        elapsed = 30000;
        const position = Duration(seconds: 30);
        publishLocalVideo(player, backend.currentState.copyWith(position: position));
        final caller = Zone.current;
        final old = Completer<FileStat>();
        var reads = 0, sync = 0;
        await IOOverrides.runZoned(() async {
          final sample = mode == 'periodic'
              ? player.playbackQueueCoordinator.persistCurrentWatchProgress(force: false)
              : null;
          await player.closeCurrentMedia().timeout(_handoff);
          await sample;
        }, stat: (path) {
          if (path == a) {
            reads++;
            if (mode == 'periodic' && reads == 1) return old.future;
          }
          return caller.run(() => FileStat.stat(path));
        }, statSync: (_) {
          sync++;
          return file;
        });
        old.complete(file);
        await pumpEventQueue();
        expect(sync, 0);
        expect(reads, unavailable ? 0 : mode == 'periodic' ? 2 : 1);
        if (unavailable) {
          expect(history.writes, isEmpty);
          return;
        }
        final row = history.entries.single;
        expect(history.writes, hasLength(1));
        expect(row.localFileRevision, isNotNull);
        expect(row.localFileRevision, await LocalFileMediaSourceProvider.localFileRevisionForAsync(a));
        expect(row.partialHash16Mb, hash);
        expect(row.lastPosition, position);
        expect(row.episodeKey, 'episode');
      });
    }

    test('progress retry clock and final snapshot share only this open’s evidence', () async {
      var attempts = 0;
      final caller = Zone.current;
      await IOOverrides.runZoned(() async {
        await player.openMediaItem(_item(a));
        final queue = player.playbackQueueCoordinator;
        elapsed = 4999;
        publishLocalVideo(player, backend.currentState.copyWith(position: _before));
        await queue.persistCurrentWatchProgress(force: false);
        expect(attempts, 1);
        expect(history.writes, isEmpty);
        elapsed = 5000;
        await queue.persistCurrentWatchProgress(force: false);
        expect(history.writes.single.localFileRevision, isNotNull);
        backend.emitState(backend.currentState.copyWith(position: const Duration(seconds: 23)));
        await player.closeCurrentMedia();
      }, stat: (path) async {
        if (path == a && ++attempts == 1) throw const FileSystemException('offline');
        return caller.run(() => FileStat.stat(path));
      });
      expect(attempts, 2);
      expect(history.writes.last.localFileRevision, history.writes.first.localFileRevision);
      expect(history.writes.last.lastPosition.inSeconds, 23);
    });
  });
}
