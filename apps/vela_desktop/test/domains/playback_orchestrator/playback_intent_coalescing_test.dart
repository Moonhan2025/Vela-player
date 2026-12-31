import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/audio_coordinator.dart';
import 'package:vela_desktop/src/app/playback_queue_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

class _Audio extends ControlCenterFakePlayerBackend {
  final gate = Completer<void>();
  final writes = <double>[];
  double actual = 100;
  double? reject;
  double? snapshot;
  bool exposeVolume = true;
  bool muted = false;
  @override
  Future<void> setMuted(bool value) async => muted = value;
  @override
  PlaybackState get currentState => super.currentState.copyWith(volume: snapshot ?? actual, isMuted: muted);
  @override
  Future<String?> getEngineProperty(String name) async =>
      exposeVolume && name == 'volume' ? '$actual' : '';
  @override
  Future<void> setVolume(double volume) async {
    await gate.future;
    if (volume == reject) throw StateError('volume rejected');
    writes.add(actual = volume);
  }
}

class _DropBackend extends ControlCenterFakePlayerBackend {
  final actions = <String>[];
  String? rejectUri;
  void record(String file) => actions.add('${currentState.currentUri} $file');

  @override
  Future<void> open(MediaOpenRequest request) async {
    actions.add(request.uri);
    if (request.uri == rejectUri) throw StateError('first rejected');
    await super.open(request);
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    if (const {'sub-add', 'audio-add'}.contains(command.first)) record(command[1]);
  }
}

class _Comments extends VelaDanmakuPipeline {
  _Comments(this.backend);
  final _DropBackend backend;
  @override
  Future<DanmakuSourceInfo?> attachLocalDanmakuFile(String filePath) async {
    backend.record(filePath);
    return null;
  }
}

class _SlowLocal extends LocalFileMediaSourceProvider {
  _SlowLocal(LocalWatchHistoryStore history) : super(historyStore: history);
  final resume = Completer<void>();

  @override
  Future<List<String>> listSiblingVideoPaths(String filePath) async {
    await resume.future;
    return super.listSiblingVideoPaths(filePath);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final step in [5.0, -5.0]) {
    test('overlapping steps from 50 preserve mute across media change, delta=$step', () async {
      final backend = _Audio()..actual = 50..snapshot = 50..exposeVolume = false;
      final audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
      addTearDown(backend.dispose);
      addTearDown(audio.dispose);
      await audio.applyOnBackendReady();
      final writes = [
        audio.adjustVolume(5),
        audio.toggleMute(),
        audio.onMediaOpened(2),
        audio.adjustVolume(step),
      ];
      backend.gate.complete();
      await Future.wait(writes);
      expect(backend.writes, [55, 55 + step]);
      expect(backend.muted, isTrue);
      await audio.toggleMute();
      expect(backend.muted, isFalse);
    });
  }

  test('failed first relative write does not advance the next base', () async {
    final backend = _Audio()..actual = 50..reject = 55;
    final audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
    addTearDown(backend.dispose);
    addTearDown(audio.dispose);
    await audio.applyOnBackendReady();
    final first = expectLater(audio.adjustVolume(5), throwsStateError);
    final second = audio.adjustVolume(-5);
    backend.gate.complete();
    await Future.wait([first, second]);
    expect(backend.writes, [45]);
  });

  test('snapshot-only cap actually writes 100 before raising the limit', () async {
    final backend = _Audio()..actual = 50..snapshot = 50..exposeVolume = false;
    final audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
    addTearDown(backend.dispose);
    addTearDown(audio.dispose);
    await audio.applyOnBackendReady();
    await audio.setVolumeMax(200);
    final writes = [
      audio.setVolume(150),
      audio.setVolumeMax(100),
      audio.setVolumeMax(200),
      audio.adjustVolume(5),
    ];
    backend.gate.complete();
    await Future.wait(writes);
    expect(backend.writes, [150, 100, 105]);
  });

  for (final step in [5.0, -5.0]) {
    test('successful cap controls the next pending step $step', () async {
      final backend = _Audio();
      final audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
      addTearDown(backend.dispose);
      addTearDown(audio.dispose);
      await audio.applyOnBackendReady();
      await audio.setVolumeMax(200);
      final writes = [
        audio.setVolume(150),
        audio.setVolumeMax(100),
        audio.setVolumeMax(200),
        audio.adjustVolume(step),
      ];
      backend.gate.complete();
      await Future.wait(writes);
      expect(backend.writes, [150, 100, 100 + step]);
      backend.actual = 40;
      backend.reject = 60;
      await Future.wait([
        expectLater(audio.setVolume(60), throwsStateError),
        audio.adjustVolume(step),
      ]);
      expect(backend.writes.last, 40 + step);
    });
  }

  test('completed writes beat a delayed playback volume sample', () async {
    final backend = _Audio();
    backend.gate.complete();
    final audio = AudioCoordinator(playerBackend: backend, persistToDisk: false);
    addTearDown(backend.dispose);
    addTearDown(audio.dispose);
    await audio.applyOnBackendReady();
    await audio.setVolumeMax(200);
    await audio.setVolume(150);
    backend.snapshot = backend.actual;
    await audio.setVolumeMax(100);
    await audio.setVolumeMax(200);
    expect(backend.currentState.volume, 150);
    expect(await backend.getEngineProperty('volume'), '100.0');
    await audio.adjustVolume(5);
    expect(backend.writes, [150, 100, 105]);
    backend.actual = 40;
    backend.reject = 60;
    await expectLater(audio.setVolume(60), throwsStateError);
    await audio.adjustVolume(5);
    expect(backend.writes.last, 45);
  });

  group('local revision lookup', () {
    late Directory dir;
    late PlaybackQueueCoordinator queue;
    late List<String> paths;
    int generation = 1;
    late List<(int, String)> attached;
    Completer<void>? hold;
    late List<MediaItem> opened;
    PlaybackQueue? prepared;
    late List<Duration> inherited;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('queue-items-');
      addTearDown(() => dir.delete(recursive: true));
      paths = [];
      for (final n in [1, 2, 3, 4]) {
        final file = File.fromUri(dir.uri.resolve('show-E0$n.mkv'));
        await file.writeAsString('episode $n');
        paths.add(file.path.replaceAll(Platform.pathSeparator, '/'));
      }
      final history = LocalWatchHistoryStore(persistToDisk: false);
      attached = [];
      hold = null;
      opened = [];
      prepared = null;
      inherited = [];
      queue = PlaybackQueueCoordinator(
        historyStore: history,
        mediaProvider: LocalFileMediaSourceProvider(historyStore: history),
        readSession: () => (
          generation: generation, item: null, identity: null,
          playback: const PlaybackState(), visible: true, open: true,
        ),
        openMedia: (item, {showToast = true, recent, localQueue}) async {
          opened.add(item);
          prepared = localQueue;
        },
        isOpeningBlocked: () => false,
        hasCurrentMedia: (_) => false,
        attachDroppedFiles: (xml, subs, audio, owner) async {
          for (final f in [...xml, ...subs, ...audio]) {
            attached.add((owner, f));
          }
          if (hold != null) await hold!.future;
        },
        autoResume: () => true,
        seekToInheritedPosition: (pos) async => inherited.add(pos),
        restoreInheritedSlot: (_, _) async {},
        readPersistableSlot: () => 0,
        onChanged: () {},
      );
      addTearDown(queue.dispose);
    });

    for (final change in [false, true]) {
      test('pending lookup only fences its own attachments, switch=$change', () async {
        final stat = await FileStat.stat(paths.first);
        final waiting = Completer<void>();
        final release = Completer<void>();
        await IOOverrides.runZoned(() async {
          final prior = queue.enqueueLocalPaths([paths.first], expandFolders: false);
          await waiting.future;
          final stale = queue.handleDroppedPaths(['old.flac']);
          if (change) generation++;
          final tracks = ['new.FLAC', 'new.ass', 'new.xml'];
          final pending = tracks.map((f) => queue.handleDroppedPaths([f])).toList();
          release.complete();
          await Future.wait([prior, stale, ...pending]);
          // A standalone open never attests to ownership, even if it returned.
          expect(opened.map((e) => e.locator), [if (!change) paths.first]);
          expect(attached, [if (change) for (final f in tracks) (generation, f)]);
        }, stat: (_) async {
          waiting.complete();
          await release.future;
          return stat;
        }, statSync: (_) => throw StateError('blocking stat'));
      });
    }

    test('a late successful owner cannot steal the next session audio', () async {
      hold = Completer<void>();
      final prior = queue.enqueueLocalPaths(['old.ass'], expandFolders: false);
      final old = generation++;
      final current = queue.handleDroppedPaths(['now.FLAC']);
      hold!.complete();
      await Future.wait([prior, current]);
      expect(attached, [(old, 'old.ass'), (generation, 'now.FLAC')]);
    });

    for (final count in [0, 1, 32, 100, 500]) {
      test('raw sibling queue $count bounded, selected first, ordered', () async {
        final files = List.generate(count, (n) => 'folder$n/show.mkv');
        final selected = files.isEmpty ? '' : files[count ~/ 2];
        final stat = await FileStat.stat(paths.first);
        final seen = <String>[];
        var sync = 0, busy = 0, peak = 0;
        await IOOverrides.runZoned(() => queue.setLocalPlaylist(files, selected),
          stat: (path) async {
            seen.add(path);
            if (++busy > peak) peak = busy;
            await Future<void>.delayed(Duration.zero);
            busy--;
            return stat;
          },
          statSync: (_) {
            sync++;
            return stat;
          },
        );
        final result = queue.queueListenable.value;
        expect(sync, 0);
        expect(peak, lessThanOrEqualTo(8));
        expect(seen, hasLength(count));
        expect(result.entries.map((e) => e.localPath), files);
        if (count == 0) return;
        expect(seen.first, selected);
        expect(result.current?.localPath, selected);
        expect(result.entries.every((e) => e.item.metadata['localFileRevision'] != null), isTrue);
      });
    }

    for (final count in [0, 1, 32, 100, 500]) {
      test('disk queue prepares $count files without synchronous stat', () async {
        final files = <String>[];
        for (var i = 0; i < count; i++) {
          final file = await File.fromUri(dir.uri.resolve('Clip-$i.mkv')).create();
          files.add(file.path.replaceAll(Platform.pathSeparator, '/'));
        }
        final caller = Zone.current;
        final reads = <String>[];
        var sync = 0;
        await IOOverrides.runZoned(
          () => queue.enqueueLocalPaths(files.reversed.toList(), expandFolders: false),
          stat: (path) {
            reads.add(path);
            return caller.run(() => FileStat.stat(path));
          },
          statSync: (path) {
            sync++;
            return caller.run(() => FileStat.statSync(path));
          },
        );
        expect(sync, 0);
        expect(reads, files);
        expect(opened.map((e) => e.locator), files.take(1));
        if (count > 1) {
          expect(prepared!.entries.map((e) => e.localPath), files);
          expect(prepared!.entries.map((e) => e.item.metadata['localFileRevision']), everyElement(isNotNull));
        }
      });
    }

    test('missing first and unreadable sibling never substitute a different file', () async {
      final moved = await File(paths.first).rename('${paths.first}.moved');
      await File(paths[2]).delete();
      final caller = Zone.current;
      await IOOverrides.runZoned(
        () => queue.setLocalPlaylist(paths, paths.first),
        stat: (path) {
          if (path == paths[1]) throw const FileSystemException('access denied');
          return caller.run(() => FileStat.stat(path));
        },
      );
      final result = queue.queueListenable.value;
      expect(result.current?.localPath, paths.first);
      expect(result.entries.take(3).map((e) => e.item.metadata['localFileRevision']), everyElement(isNull));
      expect(result.entries.last.item.metadata['localFileRevision'], isNotNull);
      expect(await moved.exists(), isTrue);
    });

    test('a second drop waiting for slow storage must not reopen after a switch', () async {
      final started = Completer<void>(), release = Completer<void>();
      final stat = await FileStat.stat(paths.first);
      await IOOverrides.runZoned(() async {
        final old = queue.enqueueLocalPaths([paths.first], expandFolders: false);
        await started.future;
        final next = queue.handleDroppedPaths([paths.last, 'old.ass', 'old.flac', 'old.xml']);
        final queued = queue.handleDroppedPaths(['also-old.flac']);
        generation++;
        release.complete();
        await Future.wait([old, next, queued]);
      }, stat: (path) async {
        if (path == paths.first) {
          started.complete();
          await release.future;
        }
        return stat;
      }, statSync: (_) => throw StateError('blocking stat'));
      expect(opened, isEmpty);
      expect(attached, isEmpty);
    });

    for (final cancel in ['none', 'generation', 'drop', 'dispose']) {
      test('prepare in order, cancellation by $cancel', () async {
        final caller = Zone.current;
        final gate = Completer<void>();
        final started = Completer<void>();
        final done = <String>[];
        final sync = <String>[];
        await IOOverrides.runZoned(() async {
          final first = queue.enqueueLocalPaths(paths.take(3).toList(), expandFolders: false);
          await Future.any([first, started.future]);
          if (cancel == 'generation') generation++;
          if (cancel == 'dispose') queue.dispose();
          final second = cancel == 'drop'
              ? queue.enqueueLocalPaths([paths.last], expandFolders: true)
              : Future<void>.value();
          gate.complete();
          await Future.wait([first, second]);
        }, statSync: (path) {
          sync.add(path);
          return caller.run(() => FileStat.statSync(path));
        }, stat: (path) async {
          if (path == paths[1]) await gate.future;
          done.add(path);
          if (path == paths[2]) started.complete();
          return caller.run(() => FileStat.stat(path));
        });
        expect(sync, isEmpty);
        expect(done.take(3), [paths[0], paths[2], paths[1]]);
        expect(opened.map((e) => e.locator), [
          if (cancel == 'none') paths.first,
          if (cancel == 'drop') paths.last,
        ]);
      });
    }

    for (final (length, pos, seek) in [
      (18123, 6130, true), (18123, 18060, false),
      (18123, 17760, true), (18123, 17761, false),
      (29000, 28419, true), (29000, 28420, false),
      (30000, 29399, true), (30000, 29400, false),
      (30001, 15000, true), (30001, 15001, false),
      (31000, 15999, true), (31000, 16000, false),
      (1440000, 1424999, true), (1440000, 1425000, false),
    ]) {
      test('inherited position $pos / $length', () async {
        final entry = RecentWatchEntry(
          locator: paths.first, displayTitle: 'episode', episodeKey: 'episode-1',
          lastPosition: Duration(milliseconds: pos),
          duration: Duration(milliseconds: length), lastOpenedAt: DateTime.now(),
        );
        await queue.applyInheritance(entry, generation - 1);
        expect(inherited, isEmpty);
        await queue.applyInheritance(entry, generation);
        expect(inherited, [if (seek) entry.lastPosition]);
        inherited.clear();
        queue.markManualSeek();
        await queue.applyInheritance(entry, generation);
        expect(inherited, isEmpty);
      });
    }
  });

  for (final (drops, expected) in [
    (['2.mkv', '2.ass'], ['2.mkv', '2.mkv 2.ass']),
    (['2.mkv', ' ', 'bad.txt', '2.ass'], ['2.mkv', '2.mkv 2.ass']),
    (['2.mkv', 'bad.txt'], ['2.mkv']),
    (['1.ass', '1.flac', '1.xml'], ['1.mkv 1.ass', '1.mkv 1.flac', '1.mkv 1.xml']),
    (['2.mkv', '3.mkv'], ['3.mkv']),
    (['2.mkv', '2.xml', '2.ass', '3.mkv', '3.flac'], ['3.mkv', '3.mkv 3.flac']),
  ]) {
    test('separate drops keep attachment order and owner $drops', () async {
      final backend = _DropBackend();
      final provider = ControlCenterFakeMediaProvider();
      final player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: _Comments(backend),
        mediaProvider: provider,
        identityResolver: provider,
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(player.dispose);
      await player.initialize();
      await player.handleDroppedPaths(['1.mkv']);
      await Future.wait(drops.map((path) => player.handleDroppedPaths([path])));
      expect(backend.actions, ['1.mkv', ...expected]);
    });
  }

  test('failed first item never falls through or grants queued audio to the previous item', () async {
    final backend = _DropBackend()..rejectUri = '1.mkv';
    final provider = ControlCenterFakeMediaProvider();
    final player = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: provider, identityResolver: provider,
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
    );
    addTearDown(player.dispose);
    await player.initialize();
    await player.handleDroppedPaths(['before.mkv']);
    await Future.wait([
      player.handleDroppedPaths(['2.mkv', '1.mkv', 'old.ass']),
      player.handleDroppedPaths(['old.flac']),
    ]);
    expect(backend.actions, ['before.mkv', '1.mkv']);
    expect(player.mediaVisible, isFalse);
    expect(player.historyStore.findByLocator('2.mkv'), isNull);
    await player.handleDroppedPaths(['after.mkv']);
    expect(backend.currentState.currentUri, 'after.mkv');
  });

  test('real local drop followed by sidecars publishes the new generation first', () async {
    final dir = await Directory.systemTemp.createTemp('sidecars-');
    addTearDown(() => dir.delete(recursive: true));
    Future<String> create(String name) async {
      final file = File.fromUri(dir.uri.resolve(name));
      await file.writeAsString(name);
      return file.path.replaceAll(Platform.pathSeparator, '/');
    }

    final one = await create('Show-E01.mkv');
    final two = await create('Show-E02.mkv');
    final tracks = await Future.wait(['words.ass', 'dub.flac', 'comments.xml'].map(create));
    final backend = _DropBackend();
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final local = LocalFileMediaSourceProvider(historyStore: history);
    final player = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(), danmakuPipeline: _Comments(backend),
      mediaProvider: local, identityResolver: local, historyStore: history,
    );
    addTearDown(player.dispose);
    await player.initialize();
    await player.handleDroppedPaths([one]);
    await Future.wait([two, ...tracks].map((path) => player.handleDroppedPaths([path])));
    expect(backend.actions, [one, two, for (final path in tracks) '$two $path']);
  });

  for (final (status, milliseconds) in [
    (PlaybackStatus.buffering, 70000),
    (PlaybackStatus.playing, 70040),
    (PlaybackStatus.paused, 69960),
    (PlaybackStatus.playing, 75300),
    (PlaybackStatus.buffering, 75500),
  ]) {
    test('acknowledged seek survives $status at $milliseconds', () async {
      final backend = MultiSourceTestBackend();
      final provider = ControlCenterFakeMediaProvider();
      final player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: provider,
        identityResolver: provider,
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(player.dispose);
      await player.initialize();
      await player.handleDroppedPaths(['1.mkv']);
      final first = backend.currentState.copyWith(
        tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
      );
      backend.emitState(first.copyWith(position: const Duration(seconds: 60)));
      for (var i = 0; i < 3; i++) {
        await player.seekBy(const Duration(seconds: 5));
      }
      backend.emitState(first.copyWith(position: const Duration(seconds: 75)));
      backend.emitState(first.copyWith(
        status: status, position: Duration(milliseconds: milliseconds),
      ));
      final accepted = Duration(milliseconds: milliseconds < 75000 ? 75000 : milliseconds);
      expect(player.playbackState.status, status);
      await player.seekBy(const Duration(seconds: -5));
      expect(backend.currentState.position, accepted - const Duration(seconds: 5));
      backend.emitState(first.copyWith(status: PlaybackStatus.completed, position: first.duration));
      expect(player.playbackState.status, PlaybackStatus.completed);
    });
  }

  for (final status in [
    PlaybackStatus.playing,
    PlaybackStatus.paused,
    PlaybackStatus.buffering,
  ]) {
    test('queued local EOF after same URI reopen cannot complete $status', () async {
      final backend = MultiSourceTestBackend()
        ..defaultDuration = const Duration(milliseconds: 18123);
      final provider = ControlCenterFakeMediaProvider();
      final player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: provider,
        identityResolver: provider,
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(player.dispose);
      await player.initialize();
      Future<void> open(int i) => player.openMediaItem(MediaItem(
        id: 'e$i', providerId: 'fake', kind: MediaSourceKind.localFile,
        displayTitle: 'Episode $i', locator: 'episode-$i.mkv',
      ));
      await open(2);
      final previous = backend.currentState;
      final oldGeneration = player.qaPlaybackGeneration;
      await open(1);
      await open(2);
      final generation = player.qaPlaybackGeneration;
      expect(generation, greaterThan(oldGeneration));
      final live = backend.currentState.copyWith(
        tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
        status: status, position: const Duration(milliseconds: 710),
      );
      expect(live.currentUri, previous.currentUri);
      backend.emitState(live.copyWith(status: PlaybackStatus.playing, position: const Duration(milliseconds: 670)));
      backend.emitState(live);
      // A queued sample reaches the listener after the backend has moved on.
      backend.states.add(previous.copyWith(
        status: PlaybackStatus.completed, position: previous.duration,
      ));
      expect(player.playbackState.status, status);
      expect(player.playbackState.position, live.position);
      expect(player.qaPlaybackGeneration, generation);
      expect(player.playbackEndState, isNull);
      // The current backend may really finish short of the reported duration.
      final tail = live.copyWith(
        status: PlaybackStatus.completed,
        position: live.duration - const Duration(milliseconds: 100),
      );
      backend.emitState(tail);
      expect(player.playbackState.status, PlaybackStatus.completed);
      backend.emitState(tail.copyWith(status: PlaybackStatus.paused));
      expect(player.playbackState.status, PlaybackStatus.completed);
      expect(backend.openRequests, hasLength(3));
    });
  }

  test('live local completed is indistinguishable from a backend misclassification', () async {
    final backend = MultiSourceTestBackend()..defaultDuration = const Duration(milliseconds: 18123);
    final provider = ControlCenterFakeMediaProvider();
    final player = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: provider, identityResolver: provider,
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
    );
    addTearDown(player.dispose);
    await player.initialize();
    await player.handleDroppedPaths(['second.mkv']);
    final old = backend.currentState;
    await player.handleDroppedPaths(['first.mkv']);
    await player.handleDroppedPaths(['second.mkv']);
    final video = old.copyWith(
      position: const Duration(milliseconds: 40), tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
    );
    backend.emitState(video);
    final end = video.copyWith(status: PlaybackStatus.completed, position: old.duration);
    backend.states.add(end);
    expect(player.playbackState.status, PlaybackStatus.playing);
    // Same payload, but now the live backend also claims EOF. No origin
    // generation is exposed, so rejecting this would drop genuine sparse EOF.
    backend.emitState(end);
    expect(player.playbackState.status, PlaybackStatus.completed);
    backend.emitState(end.copyWith(status: PlaybackStatus.buffering));
    expect(player.playbackState.status, PlaybackStatus.completed);
    await player.replayCurrentMedia();
    expect(backend.currentState.position, Duration.zero);
    backend.emitState(end);
    expect(player.playbackState.status, isNot(PlaybackStatus.completed));
    backend.emitState(old);
    backend.emitState(end.copyWith(position: old.duration - const Duration(milliseconds: 100)));
    expect(player.playbackState.status, PlaybackStatus.completed);
    expect(backend.openRequests, hasLength(3));
  });

  for (final strong in [false, true]) {
    test('identical file copies require strong evidence for cross-path resume: $strong', () async {
      final dir = await Directory.systemTemp.createTemp('copy-resume-');
      addTearDown(() => dir.delete(recursive: true));
      final file = await File.fromUri(dir.uri.resolve('Example-E02.mkv')).writeAsString('same bytes');
      final folder = await Directory.fromUri(dir.uri.resolve('copy/')).create();
      final copy = await file.copy(File.fromUri(folder.uri.resolve('Example-E02.mkv')).path);
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final local = LocalFileMediaSourceProvider(historyStore: history);
      final backend = MultiSourceTestBackend()..defaultDuration = const Duration(milliseconds: 18123);
      final player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: local, identityResolver: local, historyStore: history,
      );
      addTearDown(player.dispose);
      await player.initialize();
      const identity = MediaEpisodeIdentity(
        episodeKey: 'example:ep2', episodeIndex: 2, episodeNumber: 2,
        series: MediaIdentity(canonicalId: 'example', seriesKey: 'example', title: 'Example'),
      );
      Future<MediaItem> item(File source) => local.createLocalPlaybackItemAsync(
        source.path, identity: identity, strongVersionKey: strong ? 'same-version' : null,
      );
      final a = await item(file), b = await item(copy);
      await player.openMediaItem(a);
      const position = Duration(milliseconds: 6130);
      backend.emitState(backend.currentState.copyWith(
        position: const Duration(milliseconds: 6090),
        tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
      ));
      backend.emitState(backend.currentState.copyWith(status: PlaybackStatus.paused, position: position));
      await player.closeCurrentMedia();
      final saved = history.findByLocator(a.locator)!;
      expect(saved.lastPosition, position);
      await player.openMediaItem(b);
      expect(backend.openRequests.last.uri, b.locator);
      expect(backend.openRequests.last.startPosition, strong ? position : Duration.zero);
      expect(history.findByLocator(a.locator)!.lastPosition, position);
      await player.closeCurrentMedia();
      await player.openRecentEntry(saved);
      expect(backend.openRequests.last.uri, a.locator);
      expect(backend.openRequests.last.startPosition, position);
    });
  }

  test('seek target survives out of order samples but never a switch', () async {
    final backend = MultiSourceTestBackend();
    final provider = ControlCenterFakeMediaProvider();
    final player = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: provider,
      identityResolver: provider,
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
    );
    addTearDown(player.dispose);
    await player.initialize();
    MediaItem episode(int n) => MediaItem(
      id: 'e$n', providerId: 'fake', kind: MediaSourceKind.localFile,
      displayTitle: 'Episode $n', locator: 'episode-$n.mkv',
    );
    await player.openMediaItem(episode(1));
    final first = backend.currentState;
    void sample(int seconds) => backend.emitState(
      first.copyWith(position: Duration(seconds: seconds)),
    );
    sample(60);
    final targets = <int>[];
    for (final delta in [5, 5, 5]) {
      await player.seekBy(Duration(seconds: delta));
      targets.add(backend.currentState.position.inSeconds);
    }
    expect(targets, [65, 70, 75]);
    for (final ack in [75, 70, 65]) {
      sample(ack);
      expect(player.playbackState.position.inSeconds, 75);
    }
    await player.seekBy(const Duration(seconds: -5));
    expect(backend.currentState.position.inSeconds, 70);
    sample(70);
    sample(75);
    expect(player.playbackState.position.inSeconds, 70);
    await player.seekBy(const Duration(seconds: -5));
    await player.seekBy(const Duration(seconds: -5));
    sample(60);
    sample(65);
    expect(player.playbackState.position.inSeconds, 60);
    await player.seekTo(const Duration(seconds: 18));
    await player.seekBy(const Duration(seconds: -5));
    expect(backend.currentState.position.inSeconds, 13);
    await player.openMediaItem(episode(2));
    final generation = player.qaPlaybackGeneration;
    backend.emitState(first.copyWith(
      status: PlaybackStatus.completed, position: first.duration,
    ));
    expect(player.playbackState.currentUri, episode(2).locator);
    expect(player.playbackState.status, PlaybackStatus.playing);
    await player.seekBy(const Duration(seconds: 5));
    expect(backend.currentState.position.inSeconds, 5);
    await player.seekBy(const Duration(seconds: -10));
    expect(backend.currentState.position, Duration.zero);
    await player.seekTo(const Duration(days: 1));
    expect(backend.currentState.position, first.duration);
    expect(player.qaPlaybackGeneration, generation);
  });

  for (final kind in ['own', 'thumbnail', 'other writer', 'episode', 'manual', 'reopen']) {
    test('progress before sibling discovery keeps ownership only for this open $kind', () async {
      final dir = await Directory.systemTemp.createTemp('first-sample-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File.fromUri(dir.uri.resolve('Show-E01.mkv'));
      await file.writeAsString('one');
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final local = _SlowLocal(history);
      final item = await local.createLocalPlaybackItemAsync(file.path);
      final backend = MultiSourceTestBackend()..defaultDuration = const Duration(milliseconds: 18123);
      final player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: local, identityResolver: local, historyStore: history,
      );
      addTearDown(player.dispose);
      await player.initialize();
      final first = backend.stateStream.firstWhere((s) => s.currentUri == item.locator);
      final open = player.handleDroppedPaths([item.locator]);
      await first;
      await pumpEventQueue();
      backend.emitState(backend.currentState.copyWith(
        position: const Duration(milliseconds: 1),
        tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
      ));
      backend.emitState(backend.currentState.copyWith(position: const Duration(milliseconds: 41)));
      await pumpEventQueue();
      final initial = history.findByLocator(item.locator)!;
      expect(initial.lastPosition.inMilliseconds, 41);
      expect(initial.partialHash16Mb, isNull);
      if (kind == 'thumbnail') await history.updateRecentMetadata(item.locator, thumbnailKey: 'thumb');
      if (kind == 'episode') await history.updateRecentMetadata(item.locator, episodeNumber: 2);
      if (kind == 'manual') await history.setManualTitle(item.locator, 'bound');
      if (kind == 'other writer') {
        await history.upsert(RecentWatchEntry(
          locator: item.locator, displayTitle: item.displayTitle, episodeKey: item.locator,
          localFileRevision: initial.localFileRevision, lastPosition: initial.lastPosition,
          duration: initial.duration,
          lastOpenedAt: DateTime.fromMicrosecondsSinceEpoch(initial.lastOpenedAt.microsecondsSinceEpoch),
        ));
      }
      const natural = Duration(milliseconds: 6130);
      if (kind != 'reopen') {
        backend.emitState(backend.currentState.copyWith(position: natural));
        expect(player.playbackState.position, natural);
      }
      if (kind == 'reopen') await player.closeCurrentMedia();
      local.resume.complete();
      await open;
      if (kind == 'own' || kind == 'thumbnail') {
        expect(backend.currentState.position, natural);
      } else if (kind != 'reopen') {
        expect(backend.currentState.position, Duration.zero);
      }
      if (kind == 'reopen') await player.handleDroppedPaths([item.locator]);
      backend.emitState(backend.currentState.copyWith(position: const Duration(milliseconds: 6130)));
      await player.playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
      final row = history.findByLocator(item.locator)!;
      if (kind == 'thumbnail') expect(row.thumbnailKey, 'thumb');
      if (kind == 'own' || kind == 'thumbnail') {
        expect(row.lastPosition.inMilliseconds, 6130);
        expect(row.partialHash16Mb, isNotEmpty);
      } else {
        expect(row.lastPosition.inMilliseconds, 41);
        expect(row.partialHash16Mb, isNull);
      }
    });
  }

  test('preexisting locator-only resume still corrected on conflicting resolution', () async {
    final dir = await Directory.systemTemp.createTemp('foreign-resume-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File.fromUri(dir.uri.resolve('Show-E01.mkv'));
    await file.writeAsString('one');
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final local = LocalFileMediaSourceProvider(historyStore: history);
    final item = await local.createLocalPlaybackItemAsync(file.path);
    final backend = MultiSourceTestBackend()..defaultDuration = const Duration(milliseconds: 18123);
    final player = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: local, identityResolver: local, historyStore: history,
    );
    addTearDown(player.dispose);
    await player.initialize();
    const stored = Duration(milliseconds: 6130);
    await history.upsert(RecentWatchEntry(
      locator: item.locator, displayTitle: item.displayTitle, episodeKey: item.locator,
      localFileRevision: item.metadata['localFileRevision'], lastPosition: stored,
      duration: backend.defaultDuration, lastOpenedAt: DateTime.now(),
    ));
    await player.handleDroppedPaths([item.locator]);
    expect(backend.openRequests.single.startPosition, stored);
    expect(backend.currentState.position, Duration.zero);
    expect(history.findByLocator(item.locator)!.lastPosition, stored);
  });

  for (final kind in ['series', 'bare', 'revision', 'hash', 'manual', 'strong', 'subject', 'episode', 'other', 'no hash']) {
    test('locator-only bookmark admission $kind', () async {
      final dir = await Directory.systemTemp.createTemp('bookmark-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File.fromUri(dir.uri.resolve(kind == 'series' ? 'Show-E01.mkv' : 'clip.mkv'));
      await file.writeAsString(kind == 'no hash' ? '' : 'one');
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final local = LocalFileMediaSourceProvider(historyStore: history);
      final item = await local.createLocalPlaybackItemAsync(file.path);
      final revision = item.metadata['localFileRevision']!;
      final backend = MultiSourceTestBackend();
      final player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: local, identityResolver: local, historyStore: history,
      );
      addTearDown(player.dispose);
      await player.initialize();
      await history.upsert(RecentWatchEntry(
        locator: item.locator, displayTitle: item.displayTitle,
        episodeKey: kind == 'other' ? 'other' : item.locator,
        localFileRevision: kind == 'revision' ? 'retired' : revision,
        partialHash16Mb: kind == 'hash' ? '1234567890abcdef1234567890abcdef' : null,
        strongVersionKey: kind == 'strong' ? 'other' : null,
        episodeNumber: kind == 'episode' ? 2 : null,
        bangumiSubjectId: kind == 'subject' ? 23 : null,
        lastPosition: Duration.zero, duration: const Duration(milliseconds: 18123),
        lastOpenedAt: DateTime.now(), thumbnailKey: 'thumb',
        failureReason: 'no match', retryCount: 1,
      ));
      if (kind == 'manual') await history.setManualTitle(item.locator, 'Custom');
      backend.defaultDuration = const Duration(milliseconds: 18123);
      await player.handleDroppedPaths([item.locator]);
      void startVideo(Duration start) {
        for (final at in [1, 41]) {
          backend.emitState(backend.currentState.copyWith(
            position: start + Duration(milliseconds: at),
            tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
          ));
        }
      }
      startVideo(Duration.zero);
      for (final pos in [6080, 6130, 7000]) {
        final value = Duration(milliseconds: pos);
        await player.seekTo(value, exact: true);
        backend.emitState(backend.currentState.copyWith(status: PlaybackStatus.paused));
        await player.playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
        final row = history.findByLocator(item.locator)!;
        expect(row.thumbnailKey, 'thumb');
        if (kind != 'series' && kind != 'bare') {
          expect(row.lastPosition, Duration.zero);
          expect(row.localFileRevision, kind == 'revision' ? 'retired' : revision);
          return;
        }
        expect(row.lastPosition, value);
        expect(row.partialHash16Mb, isNotEmpty);
        if (pos == 6130) {
          await player.closeCurrentMedia();
          await player.handleDroppedPaths([item.locator]);
          expect(backend.openRequests.last.startPosition, value);
          startVideo(value);
        }
      }
    });
  }
}
