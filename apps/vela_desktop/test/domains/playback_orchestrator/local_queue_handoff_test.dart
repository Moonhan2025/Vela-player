import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/playback_queue_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/index.dart';
import 'package:vela_desktop/src/storage/sqlite_database_isolate.dart' show LibrarySqliteFailure;

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;
import '../../stream_session_binding_test.dart' show streamFixtures;

class _GatedHistory extends LocalWatchHistoryStore {
  _GatedHistory({SqliteLibraryRepository? repository}) : super(repository: repository, persistToDisk: false);

  final entered = Completer<void>(), release = Completer<void>();
  final writes = <RecentWatchEntry>[];
  String? blockedLocator;
  Future<void>? _gate(RecentWatchEntry entry) {
    writes.add(entry);
    if (entry.locator == blockedLocator && !entered.isCompleted) {
      entered.complete();
      return release.future;
    }
    return null;
  }

  @override
  Future<void> upsert(RecentWatchEntry entry) async {
    final wait = _gate(entry);
    if (wait != null) await wait;
    await super.upsert(entry);
  }

  @override
  Future<bool> advanceProgress(RecentWatchEntry entry) async {
    final wait = _gate(entry);
    if (wait != null) await wait;
    return super.advanceProgress(entry);
  }
}

class _DeferredIdentity extends ControlCenterFakeMediaProvider {
  final result = Completer<MediaEpisodeIdentity?>();
  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) => result.future;
}

class _Local extends LocalFileMediaSourceProvider {
  _Local(LocalWatchHistoryStore history) : super(historyStore: history);
  @override
  Future<List<String>> findSiblingSubtitles(String videoPath) async => [];
}

class _Backend extends ControlCenterFakePlayerBackend {
  final live = MultiSourceTestBackend();
  void videoAt(Duration at) {
    live.emitState(currentState.copyWith(
      position: at, tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
    ));
  }
  final opens = <String>[], stopped = <String?>[];
  Completer<void>? openGate, widthGate;
  int widthReads = 0;
  @override
  PlaybackState get currentState => live.currentState;
  @override
  Stream<PlaybackState> get stateStream => live.stateStream;
  @override
  Future<void> open(MediaOpenRequest request) async {
    opens.add(request.uri);
    await openGate?.future;
    await live.open(request);
  }
  @override
  Future<void> stop() async {
    stopped.add(currentState.currentUri);
    await live.stop();
  }
  @override
  Future<String?> getEngineProperty(String name) async {
    if (name == 'width' && widthGate != null) {
      widthReads++;
      await widthGate!.future;
    }
    return super.getEngineProperty(name);
  }
  @override
  Future<void> dispose() async {
    await live.dispose();
    await super.dispose();
  }
}

class _SeekRecordingBackend extends _Backend {
  final seeks = <Duration>[];

  @override
  Future<void> seek(Duration position, {bool exact = false}) {
    seeks.add(position);
    return live.seek(position, exact: exact);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FileStat stat;
  setUpAll(() async => stat = await FileStat.stat(Platform.resolvedExecutable));
  final paths = List.generate(10, (i) => 'batch/ep${(i + 1).toString().padLeft(2, '0')}.mkv');
  final ep1 = paths.first, ep9 = paths[8], ep10 = paths.last;
  const five = Duration(seconds: 5);
  const stream = 'https://example.invalid/live.mp4';
  const liveItem = MediaItem(
    id: stream, providerId: 'local', kind: MediaSourceKind.communityExtension, displayTitle: 'Live', locator: stream,
  );
  late WidgetTester tester;
  late VelaPlayerController player;
  late _Backend backend;
  late _GatedHistory history;
  late Completer<FileStat> tenStat;
  late Future<void> nine, ten, switching;
  late bool tenDone;
  late int g9;
  final reads = <String>[], errors = <String>[], indices = <int>[];

  group('SQLite progress handoff', () {
    const hash = '0123456789abcdef0123456789abcdef';
    const resolved = MediaEpisodeIdentity(
      episodeKey: 'md5-$hash', episodeIndex: 1, partialFileHash16Mb: hash,
      series: MediaIdentity(canonicalId: 'series', title: 'Series'),
    );
    const sample = Duration(milliseconds: 41), upgradeAt = Duration(seconds: 12), finalAt = Duration(seconds: 17);
    late SqliteLibraryRepository db;
    late PlaybackQueueCoordinator queue;
    late MediaItem item;
    late MediaEpisodeIdentity? identity;
    late int generation;
    late Duration position;

    MediaItem episode(String path) => MediaItem(
      id: path, locator: path, displayTitle: path, providerId: 'local_file', kind: MediaSourceKind.localFile,
      metadata: const {'localFileRevision': 'rev1'},
    );

    setUp(() async {
      final temp = await Directory.systemTemp.createTemp('vela-progress-');
      addTearDown(() => temp.delete(recursive: true));
      final data = VelaDataDir.resolve({'LOCALAPPDATA': temp.path});
      await Directory(data.rootPath).create(recursive: true);
      db = await SqliteLibraryRepository.open(data);
      addTearDown(db.close);
      history = _GatedHistory(repository: db);
      addTearDown(history.close);
      addTearDown(() {
        if (!history.release.isCompleted) history.release.complete();
      });
      await history.load();
      item = episode(ep1);
      identity = null;
      generation = 1;
      position = sample;
      queue = PlaybackQueueCoordinator(
        historyStore: history, mediaProvider: _Local(history),
        readSession: () => (
          generation: generation, item: item, identity: identity, open: true, visible: true,
          playback: PlaybackState(position: position, duration: const Duration(minutes: 24)),
        ),
        openMedia: (_, {showToast = true, recent, localQueue}) async {},
        isOpeningBlocked: () => false, hasCurrentMedia: (g) => g == generation,
        attachDroppedFiles: (_, _, _, _) async {}, autoResume: () => true,
        seekToInheritedPosition: (_) async {}, restoreInheritedSlot: (_, _) async {},
        readPersistableSlot: () => 1, onChanged: () {},
      );
      addTearDown(queue.dispose);
    });

    // A preceding history mutation must still own the store tail when the sample arrives.
    Future<Future<void> Function()> blockHistory() async {
      final locked = Completer<void>(), release = Completer<void>();
      final lock = db.transaction((_) async {
        locked.complete();
        await release.future;
      });
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await locked.future;
      final preceding = history.setManualTitle('unrelated', 'Other');
      return () async {
        release.complete();
        await lock;
        await preceding;
      };
    }

    Future<void> save() => queue.persistCurrentWatchProgress(force: true);

    void Function() rejectPeriodicSample() {
      final raw = sqlite3.open(db.dataDir.child('library/vela.db'));
      addTearDown(raw.close);
      raw.execute(r"""
        CREATE TRIGGER reject_sample BEFORE INSERT ON watch_history
        WHEN json_extract(NEW.history, '$.lastPositionMs') = 5000
        BEGIN SELECT RAISE(ABORT, 'reject periodic sample'); END
      """);
      return () => raw.execute('DROP TRIGGER reject_sample');
    }

    final rejectedSample = throwsA(isA<LibrarySqliteFailure>().having(
        (error) => error.extendedResultCode, 'SQLITE_CONSTRAINT_TRIGGER', 1811));

    ({Future<List<LibraryWatchRecord>> snapshot, Future<void> Function() release}) holdCommit() {
      final snapshot = Completer<List<LibraryWatchRecord>>(), release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final lock = db.transaction((tx) async {
        snapshot.complete(tx.watchHistory());
        await release.future;
      });
      return (snapshot: snapshot.future, release: () {
        release.complete();
        return lock;
      });
    }

    Future<void> expectSingle(Duration at) async {
      // watchHistory reads every physical row, including duplicates with the same locator.
      final rows = await db.readSnapshot((view) => view.watchHistory());
      expect(rows, hasLength(1));
      final row = rows.single;
      expect((row.locator, row.metadata['localFileRevision']), (ep1, 'rev1'));
      expect((row.lastPositionMs, row.metadata['partialHash16Mb']), (at.inMilliseconds, hash));
    }

    for (final kind in ['own', 'thumbnail', 'other writer', 'manual', 'reopen']) {
      test('committed first sample ownership: $kind', () async {
        const natural = Duration(milliseconds: 6130);
        final resolver = _DeferredIdentity();
        final recorder = _SeekRecordingBackend();
        player = VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig, playerBackend: recorder,
          qualityEngine: ControlCenterFakeQualityEngine(), danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: ControlCenterFakeMediaProvider(), identityResolver: resolver,
          historyStore: history, settingsStore: AppSettingsStore(persistToDisk: false),
        );
        addTearDown(player.dispose);
        await player.initialize();
        await player.ensureHistoryLoaded();
        final session = player.streamPlaybackSession;
        Future<LibraryWatchRecord> singleRow() async {
          final rows = await db.readSnapshot((view) => view.watchHistory());
          expect(rows, hasLength(1));
          final row = rows.single;
          expect((row.locator, row.metadata['localFileRevision']), (ep1, 'rev1'));
          return row;
        }

        var opening = player.openMediaItem(item);
        await streamFixtures.wait(() => session.isOpen);
        recorder.videoAt(const Duration(milliseconds: 1));
        recorder.live.emitState(recorder.currentState.copyWith(position: sample));
        await history.flush();
        final first = await singleRow();
        expect((first.episodeKey, first.lastPositionMs, first.metadata['partialHash16Mb']), (ep1, 41, null));

        if (kind == 'thumbnail') {
          await history.updateRecentMetadata(ep1, thumbnailKey: 'thumb');
          expect((await singleRow()).metadata['thumbnailKey'], 'thumb');
        } else if (kind == 'other writer') {
          // Replay the persisted value as a fresh write with the very same timestamp.
          await history.upsert(RecentWatchEntry.fromJson(first.toHistoryRow())!);
        } else if (kind == 'manual') {
          await player.seekTo(natural);
        } else if (kind == 'reopen') {
          final before = session.generation;
          await player.closeCurrentMedia();
          await opening;
          opening = player.openMediaItem(episode(ep1));
          await streamFixtures.wait(() => session.isOpen);
          expect(session.generation, greaterThan(before));
        }

        // Publish the clock without starting another periodic save on the reopened item.
        void publish(Duration at) => publishLocalVideo(player, recorder.currentState.copyWith(position: at));
        publish(natural);
        expect(player.playbackState.position, natural);
        expect(session.currentIdentity, isNull);
        resolver.result.complete(resolved);
        await opening;
        expect(session.currentIdentity?.partialFileHash16Mb, hash);
        final foreign = kind == 'other writer' || kind == 'reopen';
        expect(recorder.seeks, [if (kind == 'manual') natural, if (foreign) Duration.zero]);

        publish(upgradeAt);
        await player.playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
        final saved = await singleRow();
        expect(saved.recordId, first.recordId);
        expect(saved.lastPositionMs, foreign ? sample.inMilliseconds : upgradeAt.inMilliseconds);
        expect(saved.metadata['partialHash16Mb'], foreign ? isNull : hash);
        if (kind == 'thumbnail') expect(saved.metadata['thumbnailKey'], 'thumb');
      });
    }

    test('upgrade waits for the 41ms sample and final save waits for the upgrade', () async {
      final unlock = await blockHistory();
      final first = queue.persistCurrentWatchProgress(force: false);
      expect(history.writes.single.lastPosition, sample);
      expect(history.entries, isEmpty);
      history.blockedLocator = ep1;
      identity = resolved;
      position = upgradeAt;
      final upgrade = save();
      final last = save(); // Both waiters wake when the sample commits.
      await unlock();
      await first;
      await history.entered.future;
      expect(history.entries.single.partialHash16Mb, isNull);
      expect(history.writes, hasLength(2));
      position = finalAt;
      history.release.complete();
      await Future.wait([upgrade, last]);
      await expectSingle(finalAt);
      expect(history.writes.map((e) => (e.episodeKey, e.lastPosition)), [
        (ep1, sample), (ep1, upgradeAt), (resolved.episodeKey, finalAt),
      ]);
    });

    test('close during identity resolution saves the retiring item after the blocked sample', () async {
      final resolver = _DeferredIdentity();
      backend = _Backend();
      player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(), danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(), identityResolver: resolver,
        historyStore: history, settingsStore: AppSettingsStore(persistToDisk: false),
      );
      addTearDown(player.dispose);
      await player.initialize();
      await player.ensureHistoryLoaded();
      final opening = player.openMediaItem(item);
      final session = player.streamPlaybackSession;
      await streamFixtures.wait(() => session.isOpen);
      final unlock = await blockHistory();
      void publish(Duration at) => publishLocalVideo(player, backend.currentState.copyWith(position: at));
      publish(sample);
      final first = player.playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
      expect(history.writes.single.lastPosition, sample);
      expect(history.entries, isEmpty);
      publish(upgradeAt);
      resolver.result.complete(resolved);
      await streamFixtures.wait(() => session.currentIdentity == resolved);
      publish(finalAt);
      final close = player.closeCurrentMedia();
      await unlock();
      await first;
      await opening;
      await close;
      expect(player.currentItem, isNull);
      await expectSingle(finalAt);
    });

    group('unresolved progress ownership', () {
      late _DeferredIdentity resolver;
      late _SeekRecordingBackend recorder;
      late Future<void> opening;
      var elapsed = 0;

      Future<void> start({bool catalog = false}) async {
        elapsed = 0;
        resolver = _DeferredIdentity();
        recorder = _SeekRecordingBackend();
        player = VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig, playerBackend: recorder,
          qualityEngine: ControlCenterFakeQualityEngine(), danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: ControlCenterFakeMediaProvider(), identityResolver: resolver,
          catalogRepository: catalog ? db : null, watchElapsedMs: () => elapsed,
          historyStore: history, settingsStore: AppSettingsStore(persistToDisk: false),
        );
        addTearDown(player.dispose);
        await player.initialize();
        await player.ensureHistoryLoaded();
        opening = player.openMediaItem(item);
        await streamFixtures.wait(() => player.streamPlaybackSession.isOpen);
      }

      void publish(Duration at) =>
          publishLocalVideo(player, recorder.currentState.copyWith(position: at));

      test('switch episodes while series preferences wait keeps the committed sample', () async {
        await start(catalog: true);
        publish(sample);
        await player.playbackQueueCoordinator.persistCurrentWatchProgress(force: false);
        final initial = (await db.readSnapshot((view) => view.watchHistory())).single;
        expect((initial.lastPositionMs, initial.metadata['partialHash16Mb']), (41, null));
        final unlock = await blockHistory();
        final session = player.streamPlaybackSession;
        final firstGeneration = session.generation;
        publish(upgradeAt);
        resolver.result.complete(resolved);
        await streamFixtures.wait(() => session.currentIdentity == resolved);
        publish(finalAt);
        final next = player.openMediaItem(episode(paths[1]));
        await streamFixtures.wait(() => session.generation > firstGeneration);
        expect(history.writes, hasLength(1));
        await unlock();
        await Future.wait([opening, next]);
        expect(player.currentItem?.locator, paths[1]);
        final rows = await db.readSnapshot((view) => view.watchHistory());
        final old = rows.where((row) => row.locator == ep1).single;
        expect(old.recordId, initial.recordId);
        expect((old.lastPositionMs, old.metadata['partialHash16Mb']), (finalAt.inMilliseconds, hash));
      });

      test('close during manual quality switch waits for the running periodic save', () async {
        await start();
        publish(sample);
        resolver.result.complete(resolved);
        await opening;
        await expectSingle(sample);
        final progress = player.playbackQueueCoordinator;
        history.blockedLocator = ep1;
        elapsed = five.inMilliseconds;
        publish(five);
        final periodic = progress.persistCurrentWatchProgress(force: false);
        await history.entered.future;
        final width = recorder.widthGate = Completer<void>();
        addTearDown(() {
          if (!width.isCompleted) width.complete();
        });
        final quality = player.switchQualitySlot(1);
        await streamFixtures.wait(() => recorder.widthReads == 1);
        publish(finalAt);
        final close = player.closeCurrentMedia();
        final revision = progress.playlistRevision;
        await streamFixtures.wait(() => progress.playlistRevision > revision);
        expect(player.enhancementCoordinator.pendingManualSwitch, isNotNull);
        history.release.complete();
        await periodic;
        await close;
        width.complete();
        await quality;
        expect(player.currentItem, isNull);
        await expectSingle(finalAt);
        expect(history.writes.map((row) => row.lastPosition), [sample, five, finalAt]);
      });

      for (final (fail, catalog) in [(false, false), (true, false), (false, true), (true, true)]) {
        test('identity during SQLite prewrite keeps playback and upgrades, failure=$fail, catalog=$catalog', () async {
          await start(catalog: catalog);
          final progress = player.playbackQueueCoordinator;
          publish(sample);
          await progress.persistCurrentWatchProgress(force: false);
          final first = history.entries.single;
          expect((first.lastPosition, first.partialHash16Mb), (sample, null));
          if (fail) rejectPeriodicSample();
          final lock = holdCommit();
          elapsed = five.inMilliseconds;
          publish(five);
          final second = progress.persistCurrentWatchProgress(force: false);
          // The SQLite round trip drains the store mutation while its commit is still blocked.
          final stored = (await lock.snapshot).single;
          expect((stored.lastPositionMs, stored.metadata['partialHash16Mb']), (41, null));
          final pending = history.writes.last;
          expect((pending.lastPosition, pending.partialHash16Mb), (five, null));
          expect(pending.lastOpenedAt, isNot(same(first.lastOpenedAt)));
          final preview = history.entries.single;
          expect((preview.lastPosition, preview.partialHash16Mb), (five, null));
          expect(preview.lastOpenedAt, same(pending.lastOpenedAt));
          // A committed-only lookup can still expose T1 while the preview shows T2.
          final visible = history.findByLocator(ep1)!;
          expect(visible.partialHash16Mb, isNull);
          expect(visible.lastPosition == five && identical(visible.lastOpenedAt, pending.lastOpenedAt) ||
              visible.lastPosition == sample && identical(visible.lastOpenedAt, first.lastOpenedAt), isTrue);
          publish(upgradeAt);
          resolver.result.complete(resolved);
          await streamFixtures.wait(() => player.streamPlaybackSession.currentIdentity == resolved);
          expect(history.writes, hasLength(2));
          final result = fail ? expectLater(second, rejectedSample) : second;
          await Future.wait([lock.release(), result, opening]);
          expect(recorder.seeks, isEmpty);
          await expectSingle(upgradeAt);
        });
      }

      for (final catalog in [false, true]) {
        test('identity after SQLite rollback keeps playback and upgrades, catalog=$catalog', () async {
          await start(catalog: catalog);
          final progress = player.playbackQueueCoordinator;
          publish(sample);
          await progress.persistCurrentWatchProgress(force: false);
          rejectPeriodicSample();
          elapsed = five.inMilliseconds;
          publish(five);
          await expectLater(progress.persistCurrentWatchProgress(force: false), rejectedSample);

          // The second write has exited and SQLite still holds the first sample.
          expect(player.streamPlaybackSession.currentIdentity, isNull);
          final first = (await db.readSnapshot((view) => view.watchHistory())).single;
          expect((first.lastPositionMs, first.metadata['partialHash16Mb']), (41, null));
          publish(upgradeAt);
          resolver.result.complete(resolved);
          await opening;

          final saved = (await db.readSnapshot((view) => view.watchHistory())).single;
          expect((saved.recordId, saved.locator), (first.recordId, ep1));
          expect((recorder.seeks.length, saved.lastPositionMs, saved.metadata['partialHash16Mb']),
              (0, upgradeAt.inMilliseconds, hash));
        });
      }

      test('close while series preferences wait preserves the pending first sample', () async {
        await start(catalog: true);
        final progress = player.playbackQueueCoordinator;
        final unlockPreferences = await blockHistory();
        // This mutation reaches SQLite behind the preference read, but ahead of the sample.
        final preceding = history.setManualTitle('preceding', 'Preceding');
        publish(sample);
        final first = progress.persistCurrentWatchProgress(force: false);
        expect(history.writes.single.lastPosition, sample);
        publish(upgradeAt);
        resolver.result.complete(resolved);
        await streamFixtures.wait(() => player.streamPlaybackSession.currentIdentity == resolved);

        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        final lock = db.transaction((_) => release.future);
        publish(finalAt);
        final close = player.closeCurrentMedia();
        final revision = progress.playlistRevision;
        await unlockPreferences();
        // resetInheritance advances the playlist when the queued close starts its final save.
        await streamFixtures.wait(() => progress.playlistRevision > revision);
        expect(history.entries, isEmpty);
        release.complete();
        await Future.wait([lock, preceding, first, opening, close]);
        expect(player.currentItem, isNull);
        await expectSingle(finalAt);
        expect(history.writes.map((e) => (e.episodeKey, e.lastPosition)), [(ep1, sample), (ep1, finalAt)]);
      });

      for (final fail in [false, true]) {
        test('identity arrives during second periodic sample, failure=$fail', () async {
          await start();
          final progress = player.playbackQueueCoordinator;
          publish(sample);
          await progress.persistCurrentWatchProgress(force: false);
          final initial = (await db.readSnapshot((view) => view.watchHistory())).single;
          expect((initial.lastPositionMs, initial.metadata['partialHash16Mb']), (41, null));

          history.blockedLocator = ep1;
          elapsed = five.inMilliseconds;
          publish(five);
          final second = progress.persistCurrentWatchProgress(force: false);
          await history.entered.future;
          expect(history.writes.last.partialHash16Mb, isNull);
          expect(history.writes.last.lastPosition, five);
          publish(upgradeAt);
          resolver.result.complete(resolved);
          await streamFixtures.wait(() => player.streamPlaybackSession.currentIdentity == resolved);
          expect(history.writes, hasLength(2));
          if (fail) {
            final rejected = expectLater(second, throwsStateError);
            history.release.completeError(StateError('second sample failed'));
            await rejected;
          } else {
            history.release.complete();
            await second;
          }
          await opening;
          expect(recorder.seeks, isEmpty);
          await expectSingle(upgradeAt);
        });
      }
    });

    test('failed first write reports its error without poisoning a waiting upgrade', () async {
      history.blockedLocator = ep1;
      final failed = expectLater(save(), throwsStateError);
      await history.entered.future;
      identity = resolved;
      position = upgradeAt;
      final upgrade = save();
      history.release.completeError(StateError('write failed'));
      await failed;
      await upgrade;
      await expectSingle(upgradeAt);
      expect(history.entries.single.episodeKey, resolved.episodeKey);
    });

    test('a failed upgrade leaves the committed sample eligible for the final save', () async {
      await save();
      history.blockedLocator = ep1;
      identity = resolved;
      position = upgradeAt;
      final failed = expectLater(save(), throwsStateError);
      await history.entered.future;
      position = finalAt;
      final last = save();
      history.release.completeError(StateError('upgrade failed'));
      await failed;
      await last;
      await expectSingle(finalAt);
      expect(history.writes.last.episodeKey, ep1);
    });

    for (final failure in ['upsert error', 'advance error', 'advance rejected']) {
      test('$failure grants no ownership even if the exact timestamp is replayed', () async {
        history.blockedLocator = ep1;
        if (failure != 'upsert error') {
          item = MediaItem(
            id: ep1, locator: ep1, displayTitle: ep1, providerId: 'local_file', kind: MediaSourceKind.localFile,
            metadata: const {LocalFileMediaSourceProvider.revisionUnavailableKey: '1'},
          );
        }
        final pending = IOOverrides.runZoned(save, stat: (_) async => stat);
        await history.entered.future;
        final replay = history.writes.single;
        if (failure == 'advance rejected') {
          await history.upsert(replay); // Equal progress forces the ordered advance to return false.
          history.release.complete();
          await pending;
        } else {
          final failed = expectLater(pending, throwsStateError);
          history.release.completeError(StateError('write failed'));
          await failed;
          await history.upsert(replay);
        }
        identity = resolved;
        position = upgradeAt;
        await save();
        final row = (await db.readSnapshot((view) => view.watchHistory())).single;
        expect((row.lastPositionMs, row.metadata['partialHash16Mb']), (sample.inMilliseconds, null));
      });
    }

    test('replaying a failed second timestamp on a fresh row grants no ownership', () async {
      queue.resetInheritance(hadDirectHistory: false);
      await save();
      final allow = rejectPeriodicSample();
      final lock = holdCommit();
      position = five;
      final failed = expectLater(save(), rejectedSample);
      expect((await lock.snapshot).single.lastPositionMs, sample.inMilliseconds);
      final second = history.writes.last;
      expect(history.entries.single.lastOpenedAt, same(second.lastOpenedAt));
      await queue.discardConflictingDirectResume(generation);
      await Future.wait([lock.release(), failed]);
      final cached = history.findByLocator(ep1)!;
      allow();
      await history.upsert(second);
      final replayed = history.findByLocator(ep1)!;
      expect(replayed, isNot(same(second)));
      expect(replayed, isNot(same(cached)));
      expect(replayed.lastOpenedAt, same(second.lastOpenedAt));
      identity = resolved;
      position = upgradeAt;
      await save();
      final replay = (await db.readSnapshot((view) => view.watchHistory())).single;
      expect((replay.lastPositionMs, replay.metadata['partialHash16Mb']), (five.inMilliseconds, null));
    });

    test('failed second save before publication preserves the committed first sample', () async {
      await save();
      final first = history.entries.single;
      history.blockedLocator = ep1;
      position = five;
      final failed = expectLater(save(), throwsStateError);
      await history.entered.future;
      history.release.completeError(StateError('second sample failed'));
      await failed;
      expect(history.findByLocator(ep1)!.lastOpenedAt, same(first.lastOpenedAt));
      identity = resolved;
      position = upgradeAt;
      await save();
      await expectSingle(upgradeAt);
    });

    test('late standalone completion cannot replace the new episode ownership', () async {
      history.blockedLocator = ep1;
      final late = save();
      await history.entered.future;
      generation++;
      queue.onMediaSessionAdvanced();
      item = episode(ep9);
      position = five;
      await save();
      expect(history.entries.single.locator, ep9);
      history.release.complete();
      await late;
      identity = resolved;
      position = upgradeAt;
      await save();
      final rows = await db.readSnapshot((view) => view.watchHistory());
      final fresh = rows.where((row) => row.locator == ep9).single;
      expect((fresh.lastPositionMs, fresh.metadata['partialHash16Mb']), (upgradeAt.inMilliseconds, hash));
      expect(rows.singleWhere((row) => row.locator == ep1).metadata['partialHash16Mb'], isNull);
    });

    test('next generation commits while the old save is gated and drops stale waiters', () async {
      history.blockedLocator = ep1;
      final first = save();
      await history.entered.future;
      identity = resolved;
      final stale = save();
      generation++;
      queue.onMediaSessionAdvanced();
      item = episode(ep9);
      identity = null;
      position = five;
      await save().timeout(const Duration(seconds: 3));
      expect(history.entries.single.locator, ep9);
      history.release.complete();
      await Future.wait([first, stale]);
      expect(history.writes.map((e) => e.locator), [ep1, ep9]);
      expect(history.findByLocator(ep1)!.partialHash16Mb, isNull);
    });
  });

  void observe() {
    errors.clear();
    indices.clear();
    player.toastListenable.addListener(() {
      final toast = player.activeToast;
      if (toast?.kind.name == 'error') errors.add(toast!.title);
    });
    player.queueListenable.addListener(() {
      final index = player.queueListenable.value.currentIndex;
      if (indices.lastOrNull != index) indices.add(index);
    });
  }

  void scenario(String name, Future<void> Function() run, {List<String> failures = const []}) {
    testWidgets(name, (binding) async {
      tester = binding;
      backend = _Backend();
      history = _GatedHistory();
      tenStat = Completer<FileStat>();
      reads.clear();
      g9 = 0;
      var syncReads = 0;
      player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: _Local(history), identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: history, settingsStore: AppSettingsStore(persistToDisk: false),
      );
      final queue = player.playbackQueueCoordinator;
      observe();
      try {
        await player.initialize();
        await player.ensureHistoryLoaded();
        await IOOverrides.runZoned(() async {
          final opening = queue.enqueueLocalPaths(paths, expandFolders: false);
          await tester.pump(five);
          await opening;
          backend.videoAt(const Duration(milliseconds: 1));
          backend.videoAt(const Duration(milliseconds: 41));
          await player.seekTo(Duration.zero);
          backend.videoAt(Duration.zero);
          await queue.persistCurrentWatchProgress(force: true);
          await history.flush();
          expect(history.findByLocator(ep1), isNotNull);
          expect(indices, [0]);
          expect(player.streamPlaybackSession.isOpen, isTrue);
          expect(player.localQueueSnapshot().entries.skip(8).map((e) => queue.needsProbe(e.item)), [true, true]);
          expect(reads, isEmpty);
          await run();
          await tester.pump();
          await history.flush();
          expect(syncReads, 0);
          expect(errors, failures);
          expect(queue.hasPendingQueueTarget, isFalse);
          expect(history.findByLocator(ep1)!.lastPosition, history.blockedLocator == null ? Duration.zero : five);
          if (player.currentItem?.locator != ep9) expect(history.findByLocator(ep9), isNull);
          if (player.currentItem?.locator != ep10) expect(history.findByLocator(ep10), isNull);
        }, stat: (path) {
          if (path == paths[1]) return Future.delayed(five, () => stat);
          if (path == ep9 || path == ep10) reads.add(path);
          return path == ep10 ? tenStat.future : Future.value(stat);
        }, statSync: (_) {
          syncReads++;
          return stat;
        });
      } finally {
        player.dispose();
        for (final gate in [history.release, backend.openGate, backend.widthGate]) {
          if (gate != null && !gate.isCompleted) gate.complete();
        }
        if (!tenStat.isCompleted) tenStat.complete(stat);
        await tester.pump();
      }
    });
  }

  void expectIdle() {
    expect((player.streamPlaybackSession.isOpen, player.currentItem), (false, null));
    for (final state in [player.playbackState, backend.currentState]) {
      expect((state.status, state.currentUri), (PlaybackStatus.idle, null));
    }
  }

  Future<void> progress() async {
    publishLocalVideo(player, backend.currentState.copyWith(position: five));
    await player.playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
    await history.flush();
  }

  void expectLive(String target) {
    expect(player.currentItem!.locator, target);
    expect((player.playbackState.currentUri, backend.currentState.currentUri), (target, target));
    expect(player.streamPlaybackSession.isOpen, isTrue);
  }

  Future<void> published(int index, {bool openedNine = true}) async {
    final target = paths[index];
    expect(backend.opens, [ep1, if (openedNine) ep9, target]);
    expect(indices, [0, index]);
    final queue = player.localQueueSnapshot();
    expect((queue.currentIndex, queue.current!.item.locator), (index, target));
    expectLive(target);
    final revision = player.currentItem!.metadata['localFileRevision'];
    expect(revision, isNotNull);
    await progress();
    final row = history.entries.singleWhere((e) => e.locator == target);
    expect((row.localFileRevision, row.lastPosition), (revision, five));
    expect(reads, [if (g9 > 0) ep9, ep10, if (index == 8) ep9]);
  }

  Future<void> startNine({bool blockWrite = false}) async {
    final session = player.streamPlaybackSession;
    final g1 = session.generation;
    if (blockWrite) {
      await progress();
      expect(history.findByLocator(ep1)!.lastPosition, five);
      history.blockedLocator = ep1;
    } else {
      backend.openGate = Completer<void>();
    }
    nine = player.playLocalQueueIndex(8);
    await tester.pump();
    if (blockWrite) {
      expect(history.entered.isCompleted, isTrue);
      await history.entered.future;
      expect(player.currentItem!.locator, ep1);
    }
    g9 = session.generation;
    expect(g9, greaterThan(g1));
    expect(session.isOpen, isFalse);
    expect(backend.opens, [ep1, if (!blockWrite) ep9]);
    tenDone = false;
    ten = player.playLocalQueueIndex(9).whenComplete(() => tenDone = true);
    await tester.pump();
    expect(reads, [ep9, ep10]);
    expect(player.playbackQueueCoordinator.hasPendingQueueTarget, isTrue);
    expect(session.generation, g9);
  }

  Future<void> handoff() async {
    (backend.openGate ?? history.release).complete();
    await nine;
    expect(backend.opens, [ep1, ep9]);
    expect(backend.stopped, [backend.live.failOpenByUri.containsKey(ep9) ? ep1 : ep9]);
    expectIdle();
    expect(indices, [0]);
    expect(player.streamPlaybackSession.generation, g9);
    expect(player.playbackQueueCoordinator.hasPendingQueueTarget, isTrue);
    expect(errors, isEmpty);
  }

  Future<void> switchQuality({bool releaseTen = false}) async {
    final previous = backend.widthGate;
    backend.widthGate = Completer<void>();
    switching = player.switchQualitySlot(1);
    previous?.complete();
    await tester.pump();
    expect(backend.widthReads, previous == null ? 1 : 2);
    expect(player.busy, isTrue);
    if (!releaseTen) return;
    tenStat.complete(stat);
    await tester.pump();
    expect(player.streamPlaybackSession.generation, g9);
    expect(player.playbackQueueCoordinator.hasPendingQueueTarget, isTrue);
    expect(backend.opens, isNot(contains(ep10)));
    expect(indices, [0]);
  }

  Future<void> finishQuality() async {
    backend.widthGate!.complete();
    await switching;
    await tester.pump();
  }

  for (final (id, reject, early, blockWrite) in [
    ('C01', false, false, true), ('C02', true, false, true),
    ('C03', false, true, true), ('C04', false, true, false),
  ]) {
    scenario('$id Ep10 takes over across ${blockWrite ? "Ep1 write" : "Ep9 open"}', () async {
      if (reject) backend.live.failOpenByUri[ep9] = StateError('rejected');
      await startNine(blockWrite: blockWrite);
      if (!early) await handoff();
      await switchQuality(releaseTen: true);
      await finishQuality();
      if (early) {
        expect(backend.opens, [ep1, if (!blockWrite) ep9]);
        final generation = player.streamPlaybackSession.generation;
        (backend.openGate ?? history.release).complete();
        await nine;
        expect(generation, greaterThan(g9));
      }
      await ten;
      await published(9, openedNine: id != 'C03');
    });
  }

  for (final id in ['C05', 'C06', 'C15']) {
    for (final lateError in [false, true]) {
      scenario('$id reselect Ep9, late Ep10 error=$lateError', () async {
        await startNine();
        await handoff();
        if (id == 'C06') await switchQuality();
        final last = player.playLocalQueueIndex(8);
        if (id != 'C06') await switchQuality();
        await tester.pump();
        await ten;
        expect(reads, [ep9, ep10, if (id != 'C06') ep9]);
        if (id == 'C15') await Future.wait([switching, switchQuality()]);
        expect(player.playbackQueueCoordinator.hasPendingQueueTarget, isTrue);
        expect(backend.opens, [ep1, ep9]);
        expect(indices, [0]);
        await finishQuality();
        await last;
        if (lateError) {
          tenStat.completeError(const FileSystemException('late Ep10'));
        } else {
          tenStat.complete(stat);
        }
        await tester.pump();
        await published(8);
      });
    }
  }

  for (final quality in [false, true]) {
    for (final action in ['close', 'stream', 'dispose']) {
      final id = action == 'close' ? (quality ? 'C07' : 'C08') : 'C11';
      scenario('$id $action during ${quality ? "quality wait" : "probe"}', () async {
        await startNine();
        await handoff();
        if (quality) await switchQuality(releaseTen: true);
        if (action == 'close') {
          await player.closeCurrentMedia();
          expect(backend.stopped, [ep9, null]);
          expectIdle();
        } else if (action == 'dispose') {
          player.dispose();
        } else {
          await player.streamPlaybackSession.selectStream(() => tester.pump());
        }
        expect(player.playbackQueueCoordinator.hasPendingQueueTarget, isFalse);
        if (quality) await finishQuality();
        await tester.pump();
        expect(tenDone, isTrue);
        await ten;
        if (action == 'stream') await player.openMediaItem(liveItem);
        if (!quality) tenStat.complete(stat);
        await tester.pump();
        expect(backend.opens, [ep1, ep9, if (action == 'stream') stream]);
        expect(indices, [0, if (action != 'dispose') -1]);
        expect(reads, [ep9, ep10]);
        if (action == 'stream') {
          expectLive(stream);
          await progress();
          expect(history.findByLocator(stream)!.lastPosition, five);
        }
        if (action == 'close') {
          expectIdle();
          expect(player.localQueueSnapshot().isEmpty, isTrue);
        }
      });
    }
  }

  for (final replace in [false, true]) {
    for (final reject in [false, true]) {
      scenario('${replace ? "C10" : "C09"} revoke queue before Ep9 returns, reject=$reject', () async {
        final queue = player.playbackQueueCoordinator;
        if (reject) backend.live.failOpenByUri[ep9] = StateError('rejected');
        await startNine();
        final old = player.localQueueSnapshot().entries.last.item;
        if (replace) {
          final fresh = paths.map((p) => 'new/$p').toList();
          await queue.setLocalPlaylist(fresh, fresh.first);
        } else {
          queue.clearQueue();
        }
        await ten;
        final replacement = player.localQueueSnapshot();
        if (replace) expect(replacement.entries[9].item, isNot(same(old)));
        backend.openGate!.complete();
        await nine;
        tenStat.complete(stat);
        await tester.pump();
        expect(indices, [0, if (!replace) -1]);
        expect(player.localQueueSnapshot().entries, replacement.entries);
        expect(backend.opens, [ep1, ep9]);
        expect(reads, [ep9, ep10]);
        expect(backend.stopped, [reject ? ep1 : ep9]);
        expectIdle();
      });
    }
  }

  scenario('C12 unreadable Ep10 rejected after handoff', () async {
    backend.live.failOpenByUri[ep10] = StateError('rejected');
    await startNine();
    await handoff();
    tenStat.completeError(FileSystemException('unreadable', ep10));
    await ten;
    expect(backend.opens, [ep1, ep9, ep10]);
    expect(backend.live.openRequests.last.startPosition, Duration.zero);
    expect(backend.stopped, [ep9, null]);
    expect(indices, [0]);
    expect(reads, [ep9, ep10]);
    expectIdle();
  }, failures: ['打开媒体失败']);

  for (final status in [PlaybackStatus.playing, PlaybackStatus.idle, PlaybackStatus.error]) {
    final valid = status == PlaybackStatus.playing;
    scenario('${valid ? "C13" : "C14"} published Ep1 becomes $status during switch', () async {
      await switchQuality();
      ten = player.playLocalQueueIndex(9);
      await tester.pump();
      expect(player.playbackQueueCoordinator.hasPendingQueueTarget, isTrue);
      expect(reads, isEmpty);
      if (!valid) backend.live.emitState(backend.currentState.copyWith(status: status));
      expect(player.playbackState.status, status);
      await finishQuality();
      expect(reads, [if (valid) ep10]);
      tenStat.complete(stat);
      await ten;
      if (valid) {
        await published(9, openedNine: false);
      } else {
        expect(indices, [0]);
        expect(backend.opens, [ep1]);
        expect(player.currentItem!.locator, ep1);
      }
    });
  }

  test('C16 manual next during confirmed online first frame handoff', () async {
    final f = streamFixtures;
    final h = await f.start();
    addTearDown(h.close);
    player = h.controller;
    observe();
    final binding = player.streamPlaybackSession.streamSessionBinding;
    final intent = f.intent(rules: [f.rule(name: 'Alpha Rule', host: 'alpha')]);
    final requests = h.backend.openRequests;
    final first = player.openStreamPlay(intent);
    await f.wait(() => requests.length == 1);
    final attempt = binding.attempt;
    h.server.episodeName = intent.chapters.last.displayTitle;
    h.backend.emitState(f.video(requests.single.uri, const Duration(seconds: 1)));
    expect(binding.hasPendingOpen, isTrue);
    final next = player.playNextLocalEpisode(silent: true);
    expect((binding.attempt, binding.hasPendingOpen), (attempt, true));
    expect(player.playbackQueueCoordinator.hasPendingQueueTarget, isFalse);
    expect((await first).opened, isTrue);
    await f.wait(() => requests.length == 2);
    h.backend.emitState(f.video(requests.last.uri, const Duration(seconds: 1)));
    await next;
    expect(binding.navigationResult.value?.opened, isTrue);
    expect(requests.map((r) => r.uri), [startsWith('http'), startsWith('http')]);
    expect(indices, [0, 1]);
    expect(player.localQueueSnapshot().current!.logicalEpisodeKey, intent.chapters.last.episode);
    expect(player.currentItem!.locator, player.localQueueSnapshot().current!.item.locator);
    expect(player.playbackState.currentUri, requests.last.uri);
    expect(player.streamPlaybackSession.isOpen, isTrue);
    expect(errors, isEmpty);
  });

  for (final (id, queued) in [('C17', true), ('C18', false)]) {
    for (final action in ['clear', 'replace']) {
      for (final reject in [false, true]) {
        final target = queued ? ep10 : ep9;
        scenario('$id $action after $target admission, reject=$reject', () async {
          final session = player.streamPlaybackSession;
          final queue = player.playbackQueueCoordinator;
          final initial = session.generation;
          if (reject) backend.live.failOpenByUri[target] = StateError('rejected');
          if (queued) {
            await startNine();
            await switchQuality(releaseTen: true);
            await finishQuality();
            expect(session.generation, greaterThan(g9));
            expect(tenDone, isFalse);
          } else {
            backend.openGate = Completer<void>();
            nine = player.playLocalQueueIndex(8);
            await tester.pump();
            expect(session.generation, greaterThan(initial));
          }
          final admitted = session.generation, playlist = queue.playlistRevision;
          expect(queue.hasPendingQueueTarget, isFalse);
          expect(backend.opens, [ep1, ep9]);
          expect(backend.openGate!.isCompleted, isFalse);
          expect(session.isOpen, isFalse);
          final replace = action == 'replace';
          final fresh = paths.map((p) => 'new/$p').toList();
          if (replace) {
            await queue.setLocalPlaylist(fresh, fresh.first);
          } else {
            queue.clearQueue();
          }
          final retained = player.localQueueSnapshot();
          expect(retained.entries.map((e) => e.item.locator), replace ? fresh : isEmpty);
          expect(queue.playlistRevision, greaterThan(playlist));
          expect(session.generation, admitted);
          backend.openGate!.complete();
          await nine;
          if (queued) await ten;
          await tester.pump();
          expect(indices, [0, if (!replace) -1]);
          expect(player.localQueueSnapshot().entries, retained.entries);
          expect(reads, [ep9, if (queued) ep10]);
          expect(backend.opens, [ep1, ep9, if (queued) ep10]);
          expect(backend.stopped, [reject ? (queued ? ep9 : ep1) : target]);
          expect(session.generation, admitted);
          expectIdle();
        });
      }
    }
  }

  scenario('C18 clearing the preceding library queue preserves an admitted local batch', () async {
    final queue = player.playbackQueueCoordinator;
    final logical = PlaybackQueueEntry(item: liveItem, logicalEpisodeKey: LogicalEpisodeKey('series', 'ep1'));
    queue.setQueue(PlaybackQueue(entries: [logical], currentIndex: 0), stream);
    expect(queue.isLibraryQueue, isTrue);
    const batch = ['new/a.mkv', 'new/b.mkv'];
    await queue.enqueueLocalPaths(batch, expandFolders: false);
    expect(indices, [0, -1, 0]);
    expect(queue.shouldYieldQueueOpen, isFalse);
    expect(player.localQueueSnapshot().entries.map((e) => e.item.locator), batch);
    expect(backend.opens, [ep1, batch.first]);
    expect(backend.stopped, isEmpty);
    expectLive(batch.first);
    await progress();
    expect(history.findByLocator(batch.first)!.lastPosition, five);
  });

  group('Progress save lifetime', () {
    const end = Duration(minutes: 24);
    const hash = '0123456789abcdef0123456789abcdef';
    const resolved = MediaEpisodeIdentity(
      episodeKey: 'md5-$hash', episodeIndex: 1, partialFileHash16Mb: hash,
      series: MediaIdentity(canonicalId: 'series', title: 'Series'),
    );
    MediaItem episode(String path) => MediaItem(
      id: path, locator: path, displayTitle: path, providerId: 'local_file', kind: MediaSourceKind.localFile,
      metadata: const {'localFileRevision': 'rev1'},
    );

    testWidgets('D1 next episode opens while the active EOF write is held', (tester) async {
      backend = _Backend();
      history = _GatedHistory();
      final provider = ControlCenterFakeMediaProvider();
      player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(), danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: provider, identityResolver: provider, historyStore: history,
        settingsStore: AppSettingsStore(persistToDisk: false),
      );
      try {
        await player.initialize();
        await player.ensureHistoryLoaded();
        await player.openMediaItem(episode(ep1));
        await progress();
        expect(history.findByLocator(ep1)!.lastPosition, five);
        final session = player.streamPlaybackSession;
        final first = session.generation;
        session.events.publish(backend.currentState.copyWith(status: PlaybackStatus.completed, position: end));
        history.blockedLocator = ep1;
        final eof = player.playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
        expect(history.entered.isCompleted, isTrue);
        final next = player.openMediaItem(episode(paths[1]));
        await tester.pump();
        expect(session.generation, greaterThan(first));
        expect(backend.opens, [ep1, paths[1]]);
        await next;
        backend.videoAt(const Duration(milliseconds: 1));
        backend.videoAt(const Duration(milliseconds: 41));
        await player.playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
        await history.flush();
        final second = history.findByLocator(paths[1]);
        expect(second, isNotNull);
        history.release.complete();
        await eof;
        expectLive(paths[1]);
        expect(history.findByLocator(paths[1]), same(second));
        expect(history.writes.where((row) => row.locator == ep1 && row.lastPosition == end), hasLength(1));
        expect(history.findByLocator(ep1)!.lastPosition, end);
      } finally {
        player.dispose();
        if (!history.release.isCompleted) history.release.complete();
      }
    });

    late PlaybackQueueCoordinator queue;
    late PlaybackState state;
    late MediaEpisodeIdentity? identity;
    late int generation, slot;
    void open(PlaybackState initial) {
      history = _GatedHistory();
      final item = episode(ep1);
      state = initial;
      identity = null;
      generation = slot = 1;
      queue = PlaybackQueueCoordinator(
        historyStore: history, mediaProvider: ControlCenterFakeMediaProvider(),
        readItemGeneration: () => 1,
        readSession: () => (
          generation: generation, item: item, identity: identity, open: true, visible: true, playback: state,
        ),
        openMedia: (_, {showToast = true, recent, localQueue}) async {},
        isOpeningBlocked: () => false, hasCurrentMedia: (g) => g == generation,
        attachDroppedFiles: (_, _, _, _) async {}, autoResume: () => true,
        seekToInheritedPosition: (_) async {}, restoreInheritedSlot: (_, _) async {},
        readPersistableSlot: () => slot, onChanged: () {},
      );
      queue.setQueue(const PlaybackQueue.empty(), ep1, fromOpen: true);
      addTearDown(() {
        queue.dispose();
        if (!history.release.isCompleted) history.release.complete();
      });
    }

    Future<void> save() => queue.persistCurrentWatchProgress(force: true);

    for (final ms in [0, 41]) {
      testWidgets('D2 periodic $ms ms sample and forced save settle in the opening Zone', (tester) async {
        final real = (await tester.runAsync(() async => Zone.current))!;
        final sample = Duration(milliseconds: ms);
        open(PlaybackState(status: PlaybackStatus.playing, position: sample));
        real.run(() {
          queue.setQueue(const PlaybackQueue.empty(), ep1);
          queue.maybePersistProgress();
        });
        expect(history.writes.single.lastPosition, sample);
        var done = false;
        final forced = save().whenComplete(() => done = true);
        await tester.pump();
        expect(done, isTrue);
        await forced;
        expect(history.writes.map((row) => row.lastPosition), [sample, sample]);
      });
    }

    for (final dispose in [false, true]) {
      testWidgets('D3 ${dispose ? "dispose" : "retire"} revokes a waiting hash upgrade', (tester) async {
        open(const PlaybackState(position: five, duration: end));
        history.blockedLocator = ep1;
        final first = save();
        expect(history.entered.isCompleted, isTrue);
        identity = resolved;
        var done = false;
        final upgrade = save().whenComplete(() => done = true);
        await tester.pump();
        expect(done, isFalse);
        if (dispose) {
          queue.dispose();
        } else {
          queue.onItemRetired();
        }
        await tester.pump();
        expect(done, isTrue);
        history.release.complete();
        await Future.wait([first, upgrade]);
        // Keep the owner number unchanged to expose any late claim on the unhashed row.
        await save();
        expect(history.writes, hasLength(1));
        expect(history.findByLocator(ep1)!.partialHash16Mb, isNull);
      });
    }

    for (final change in ['position', 'identity', 'slot', 'periodic']) {
      testWidgets('D4 retiring save waits for a distinct write: $change', (tester) async {
        open(const PlaybackState(status: PlaybackStatus.completed, position: end, duration: end));
        history.blockedLocator = ep1;
        final first = queue.persistCurrentWatchProgress(force: change != 'periodic');
        expect(history.entered.isCompleted, isTrue);
        generation++;
        if (change == 'position') state = state.copyWith(position: end - five);
        if (change == 'identity') identity = resolved;
        if (change == 'slot') slot++;
        var done = false;
        final retiring = save().whenComplete(() => done = true);
        await tester.pump();
        expect(done, isFalse);
        expect(history.writes, hasLength(1));
        history.release.complete();
        await Future.wait([first, retiring]);
        expect(history.writes, hasLength(2));
        final saved = history.findByLocator(ep1)!;
        expect((saved.lastPosition, saved.partialHash16Mb, saved.lastSlot),
            (state.position, identity?.partialFileHash16Mb, slot));
        expect(saved.lastOpenedAt, same(history.writes.last.lastOpenedAt));
      });
    }
  });
}
