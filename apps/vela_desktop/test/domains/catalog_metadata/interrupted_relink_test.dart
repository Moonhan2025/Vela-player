import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/local_library/local_library.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

import '../../control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

final class _Fixture {
  _Fixture._({
    required this.temp,
    required this.root,
    required this.data,
    required this.db,
    required this.ep1File,
    required this.ep2File,
    required this.movedEp1File,
    required this.oldEp1,
    required this.oldEp2,
    required this.ep1Key,
    required this.ep2Key,
    required this.ep1At,
  });

  final Directory temp;
  final Directory root;
  final VelaDataDir data;
  final SqliteLibraryRepository db;
  final File ep1File;
  final File ep2File;
  final File movedEp1File;
  final SourceItemRef oldEp1;
  final SourceItemRef oldEp2;
  final LogicalEpisodeKey ep1Key;
  final LogicalEpisodeKey ep2Key;
  final DateTime ep1At;

  static const int resumePositionMs = 42000;

  static Future<_Fixture> createSeeded() async {
    final temp = await Directory.systemTemp.createTemp('v133-b01-');
    addTearDown(() => temp.delete(recursive: true));
    final root = Directory(p.join(temp.path, 'media'))..createSync();
    final data = VelaDataDir.resolve({'LOCALAPPDATA': p.join(temp.path, 'data')});
    final db = await SqliteLibraryRepository.open(data);
    addTearDown(db.close);
    await db.transaction(
      (tx) => tx.putEndpoint(
        MediaSourceEndpoint(
          endpointId: 'disk',
          kind: MediaSourceKind.localFile,
          displayName: 'disk',
          baseUri: Uri.directory(root.path),
          protocol: MediaSourceProtocol.localDirectory,
        ),
      ),
    );
    final ep1File = File(p.join(root.path, 'Orbit', 'Orbit - 01.mkv'))
      ..parent.createSync()
      ..writeAsStringSync('orbit-episode-one-content');
    final ep2File = File(p.join(root.path, 'Orbit', 'Orbit - 02.mkv'))
      ..writeAsStringSync('orbit-episode-two-content-different-size');
    final movedEp1File = File(p.join(root.path, 'Comet', 'Comet - 01.mkv'));

    final (player, backend, _, setElapsed) = await _openPlayer(db, data);
    expect((await player.workspaceLibrary.scanEndpoint('disk')).succeeded, isTrue);

    final sources = await db.readSnapshot((v) => v.sourceItems());
    final oldEp1 = sources.singleWhere((s) => p.equals(s.locator!, ep1File.path));
    final oldEp2 = sources.singleWhere((s) => p.equals(s.locator!, ep2File.path));
    final ep1Key = LogicalEpisodeKey(oldEp1.seriesCanonicalId!, oldEp1.episodeKey!);
    final ep2Key = LogicalEpisodeKey(oldEp2.seriesCanonicalId!, oldEp2.episodeKey!);

    expect((await player.openLogicalEpisode(ep1Key)).succeeded, isTrue);
    expect(p.equals(backend.openRequests.single.uri, ep1File.path), isTrue);
    backend.emitState(
      backend.currentState.copyWith(
        tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
        position: const Duration(milliseconds: 40),
      ),
    );
    setElapsed(resumePositionMs);
    backend.emitState(
      backend.currentState.copyWith(
        position: const Duration(milliseconds: resumePositionMs),
      ),
    );
    expect(player.multiSourcePlayback.isCurrentWatchEligible, isTrue);
    await player.closeCurrentMedia();
    final ep1At = (await player.workspaceLibrary.lastOpened(ep1Key))!;
    player.dispose();

    return _Fixture._(
      temp: temp,
      root: root,
      data: data,
      db: db,
      ep1File: ep1File,
      ep2File: ep2File,
      movedEp1File: movedEp1File,
      oldEp1: oldEp1,
      oldEp2: oldEp2,
      ep1Key: ep1Key,
      ep2Key: ep2Key,
      ep1At: ep1At,
    );
  }

  Future<SourceItemRef> moveAndInterruptScan() async {
    movedEp1File.parent.createSync(recursive: true);
    ep1File.renameSync(movedEp1File.path);

    final scanner = LocalLibraryScanner(
      repository: db,
      batchSize: 1,
      workerBatchDelay: const Duration(milliseconds: 400),
      verifyMovedFile: LocalFileMediaSourceProvider.computePartial16MbMd5,
    );
    final coordinator = WorkspaceLibraryCoordinator(
      catalogRepository: db,
      dataDir: data,
      localScanner: scanner,
    );
    final movedCommitted = Completer<void>();
    final sub = scanner.affectedSeriesStream.listen((ids) {
      if (ids.contains(oldEp1.seriesCanonicalId) && !movedCommitted.isCompleted) {
        movedCommitted.complete();
      }
    });
    final scanFuture = coordinator.scanEndpoint('disk');
    await movedCommitted.future;
    await coordinator.cancelEndpointScan('disk');
    final interrupted = await scanFuture;
    await sub.cancel();
    await coordinator.dispose();
    await scanner.dispose();

    expect(interrupted.succeeded, isFalse);
    expect(interrupted.cancelled, isTrue);

    final newEp1 = await db.readCatalogSnapshot((v) async {
      final items = await v.sourceItems();
      final moved = items.singleWhere((s) => p.equals(s.locator!, movedEp1File.path));
      final facts = await v.factsForKeys([oldEp1.key, moved.key]);
      expect(facts[oldEp1.key]?.availability, SourceItemAvailability.available);
      expect(facts[moved.key]?.availability, SourceItemAvailability.available);
      final ev = await v.evidence(moved.key);
      expect(ev.any((e) => e.origin == 'local_relink'), isTrue);
      return moved;
    });

    final coldProof = await _coldResumeProof();
    expect(coldProof?.sourceKey, oldEp1.key);
    expect(coldProof?.positionMs, resumePositionMs);
    return newEp1;
  }

  Future<LegacyLocalResumeProof?> _coldResumeProof() async {
    final cold = WorkspaceLibraryCoordinator(catalogRepository: db, dataDir: data);
    try {
      return await cold.resolveLegacyLocalResumeSource(ep1Key);
    } finally {
      await cold.dispose();
    }
  }

  static Future<(VelaPlayerController, MultiSourceTestBackend, int Function(), void Function(int))>
      _openPlayer(
    SqliteLibraryRepository db,
    VelaDataDir data, {
    bool trackReads = false,
  }) async {
    var reads = 0;
    var elapsed = 0;
    final scanner = LocalLibraryScanner(
      repository: db,
      verifyMovedFile: (path) {
        if (trackReads) reads++;
        return LocalFileMediaSourceProvider.computePartial16MbMd5(path);
      },
    );
    final backend = MultiSourceTestBackend();
    final history = LocalWatchHistoryStore(repository: db);
    final local = LocalFileMediaSourceProvider(historyStore: history);
    final player = VelaPlayerController(
      playerBackend: backend,
      runtimeConfig: kTestRuntimeConfig,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: local,
      identityResolver: local,
      historyStore: history,
      settingsStore: AppSettingsStore(persistToDisk: false),
      catalogRepository: db,
      credentialStore: MemoryCredentialStore(),
      dataDir: data,
      localScanner: scanner,
      watchElapsedMs: () => elapsed,
    );
    await player.initialize();
    addTearDown(() async {
      player.dispose();
      await scanner.dispose();
    });
    return (player, backend, () => reads, (int value) => elapsed = value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('control group: complete rescan recovers moved episode to 42s', () async {
    final fx = await _Fixture.createSeeded();
    fx.movedEp1File.parent.createSync(recursive: true);
    fx.ep1File.renameSync(fx.movedEp1File.path);

    final (player, backend, reads, _) = await _Fixture._openPlayer(
      fx.db,
      fx.data,
      trackReads: true,
    );
    final scan = await player.workspaceLibrary.scanEndpoint('disk');
    expect(scan.succeeded, isTrue);
    expect(scan.relinked, 1);
    expect(reads(), 1);
    expect((await player.openLogicalEpisode(fx.ep1Key)).succeeded, isTrue);
    expect(p.equals(backend.openRequests.last.uri, fx.movedEp1File.path), isTrue);
    expect(
      backend.openRequests.last.startPosition.inMilliseconds,
      _Fixture.resumePositionMs,
    );
    await player.closeCurrentMedia();
  });

  test('interrupted move rescan recovers bookmark on cold reopen and stays idempotent', () async {
    final fx = await _Fixture.createSeeded();
    final ep2Before = await fx.db.readCatalogSnapshot((v) async {
      final ep = (await v.episodes(fx.ep2Key.resolvedSeriesId))
          .singleWhere((e) => e.episodeKey == fx.ep2Key.episodeKey);
      final fact = (await v.factsForKeys([fx.oldEp2.key]))[fx.oldEp2.key];
      return (ep, fact);
    });

    final moved = await fx.moveAndInterruptScan();

    final (player, backend, reads, _) = await _Fixture._openPlayer(
      fx.db,
      fx.data,
      trackReads: true,
    );
    final first = await player.workspaceLibrary.scanEndpoint('disk');
    expect(first.succeeded, isTrue);
    expect(first.relinked, 1);
    expect(reads(), 1);

    final proof1 = await fx._coldResumeProof();
    expect(proof1?.sourceKey, moved.key);
    expect(proof1?.positionMs, _Fixture.resumePositionMs);

    expect((await player.openLogicalEpisode(fx.ep1Key)).succeeded, isTrue);
    expect(p.equals(backend.openRequests.last.uri, fx.movedEp1File.path), isTrue);
    expect(
      backend.openRequests.last.startPosition.inMilliseconds,
      _Fixture.resumePositionMs,
    );
    await player.closeCurrentMedia();

    final ep2After = await fx.db.readCatalogSnapshot((v) async {
      final ep = (await v.episodes(fx.ep2Key.resolvedSeriesId))
          .singleWhere((e) => e.episodeKey == fx.ep2Key.episodeKey);
      final fact = (await v.factsForKeys([fx.oldEp2.key]))[fx.oldEp2.key];
      return (ep, fact);
    });
    expect(ep2After.$1.lastPositionMs, ep2Before.$1.lastPositionMs);
    expect(ep2After.$1.revision, ep2Before.$1.revision);
    expect(ep2After.$2?.availability, ep2Before.$2?.availability);
    expect(ep2After.$2?.fileSizeBytes, ep2Before.$2?.fileSizeBytes);
    expect(await player.workspaceLibrary.lastOpened(fx.ep2Key), isNull);

    // Second complete rescan must be completely idempotent with 0 extra hashes.
    final second = await player.workspaceLibrary.scanEndpoint('disk');
    expect(second.succeeded, isTrue);
    expect(second.relinked, 0);
    expect(reads(), 1);

    final proof2 = await fx._coldResumeProof();
    expect(proof2?.sourceKey, moved.key);
    expect(proof2?.positionMs, _Fixture.resumePositionMs);
  });

  test('old file reappearing before second scan vetoes recovery', () async {
    final fx = await _Fixture.createSeeded();
    await fx.moveAndInterruptScan();
    fx.movedEp1File.copySync(fx.ep1File.path);

    final (player, _, reads, _) = await _Fixture._openPlayer(
      fx.db,
      fx.data,
      trackReads: true,
    );
    final scan = await player.workspaceLibrary.scanEndpoint('disk');
    expect(scan.succeeded, isTrue);
    expect(scan.relinked, 0);
    expect(reads(), 0);
    expect((await fx._coldResumeProof())?.sourceKey, fx.oldEp1.key);
    expect((await fx._coldResumeProof())?.positionMs, _Fixture.resumePositionMs);
  });

  test('multiple identical copies before second scan keep original bookmark', () async {
    final fx = await _Fixture.createSeeded();
    await fx.moveAndInterruptScan();
    fx.movedEp1File.copySync(p.join(fx.movedEp1File.parent.path, 'Copy - 01.mkv'));

    final (player, _, _, _) = await _Fixture._openPlayer(fx.db, fx.data);
    final scan = await player.workspaceLibrary.scanEndpoint('disk');
    expect(scan.succeeded, isTrue);
    expect((await fx._coldResumeProof())?.sourceKey, fx.oldEp1.key);
    expect((await fx._coldResumeProof())?.positionMs, _Fixture.resumePositionMs);
  });

  test('same size different content file vetoes recovery', () async {
    final fx = await _Fixture.createSeeded();
    await fx.moveAndInterruptScan();
    final originalSize = fx.movedEp1File.lengthSync();
    final originalMtime = fx.movedEp1File.lastModifiedSync();
    fx.movedEp1File.writeAsStringSync('X' * originalSize);
    fx.movedEp1File.setLastModifiedSync(originalMtime);

    final (player, _, reads, _) = await _Fixture._openPlayer(
      fx.db,
      fx.data,
      trackReads: true,
    );
    final scan = await player.workspaceLibrary.scanEndpoint('disk');
    expect(scan.succeeded, isTrue);
    expect(scan.relinked, 0);
    expect(reads(), 1);
    expect((await fx._coldResumeProof())?.sourceKey, fx.oldEp1.key);
    expect((await fx._coldResumeProof())?.positionMs, _Fixture.resumePositionMs);
  });

  test('episode revision change prevents relocating stale bookmark', () async {
    final fx = await _Fixture.createSeeded();
    await fx.moveAndInterruptScan();
    await fx.db.transaction((tx) async {
      final ep = (await tx.episodes(fx.ep1Key.resolvedSeriesId))
          .singleWhere((e) => e.episodeKey == fx.ep1Key.episodeKey);
      await tx.putEpisode(
        LibraryEpisodeRecord(
          seriesCanonicalId: ep.seriesCanonicalId,
          episodeKey: ep.episodeKey,
          title: ep.title,
          seasonNumber: ep.seasonNumber,
          episodeNumber: ep.episodeNumber,
          lastPositionMs: ep.lastPositionMs,
          durationMs: ep.durationMs,
          watchedMs: ep.watchedMs,
          completed: ep.completed,
          lastWatchedAt: ep.lastWatchedAt,
          revision: ep.revision + 1,
          updatedAt: DateTime.now().toUtc(),
        ),
      );
    });

    final (player, _, _, _) = await _Fixture._openPlayer(fx.db, fx.data);
    final scan = await player.workspaceLibrary.scanEndpoint('disk');
    expect(scan.succeeded, isTrue);
    expect((await fx._coldResumeProof())?.sourceKey, fx.oldEp1.key);
  });

  test('active manual split override vetoes recovery', () async {
    final fx = await _Fixture.createSeeded();
    final moved = await fx.moveAndInterruptScan();
    await fx.db.transaction((tx) async {
      await tx.appendOverride(
        IdentityOverride(
          overrideId: 'manual-split-1',
          sequence: 1,
          kind: IdentityOverrideKind.split,
          fromSeriesId: moved.seriesCanonicalId!,
          toSeriesId: 'local_series_split_target',
          sourceKey: moved.key,
          createdAt: DateTime.now().toUtc(),
        ),
      );
    });

    final (player, _, reads, _) = await _Fixture._openPlayer(
      fx.db,
      fx.data,
      trackReads: true,
    );
    final scan = await player.workspaceLibrary.scanEndpoint('disk');
    expect(scan.succeeded, isTrue);
    expect(scan.relinked, 0);
    expect(reads(), 0);
    expect((await fx._coldResumeProof())?.sourceKey, fx.oldEp1.key);
    expect(await player.workspaceLibrary.lastOpened(fx.ep1Key), fx.ep1At);
  });

  test('active manual split override on old source also vetoes recovery', () async {
    final fx = await _Fixture.createSeeded();
    await fx.moveAndInterruptScan();
    await fx.db.transaction((tx) async {
      await tx.appendOverride(
        IdentityOverride(
          overrideId: 'manual-split-old',
          sequence: 1,
          kind: IdentityOverrideKind.split,
          fromSeriesId: fx.oldEp1.seriesCanonicalId!,
          toSeriesId: 'local_series_split_target',
          sourceKey: fx.oldEp1.key,
          createdAt: DateTime.now().toUtc(),
        ),
      );
    });

    final (player, _, reads, _) = await _Fixture._openPlayer(
      fx.db,
      fx.data,
      trackReads: true,
    );
    final scan = await player.workspaceLibrary.scanEndpoint('disk');
    expect(scan.succeeded, isTrue);
    expect(scan.relinked, 0);
    expect(reads(), 0);
    expect(await player.workspaceLibrary.lastOpened(fx.ep1Key), fx.ep1At);
  });

  test('new user bookmark on moved source skips recovery without hashing', () async {
    final fx = await _Fixture.createSeeded();
    final moved = await fx.moveAndInterruptScan();
    final movedFacts = await fx.db.readCatalogSnapshot(
      (v) async => (await v.factsForKeys([moved.key]))[moved.key]!,
    );
    final newerAt = fx.ep1At.add(const Duration(seconds: 10));

    final (player, _, reads, _) = await _Fixture._openPlayer(
      fx.db,
      fx.data,
      trackReads: true,
    );
    await player.workspaceLibrary.loadRecentOpens();
    await player.workspaceLibrary.recordOpened(
      fx.ep1Key,
      newerAt,
      positionMs: 12000,
      durationMs: 120000,
      revision: player.workspaceLibrary.bookmarkRevision(fx.ep1Key),
      source: moved.key,
      sourceFacts: movedFacts,
    );

    final scan = await player.workspaceLibrary.scanEndpoint('disk');
    expect(scan.succeeded, isTrue);
    expect(scan.relinked, 0);
    expect(reads(), 0);
    expect(await player.workspaceLibrary.lastOpened(fx.ep1Key), newerAt);
    expect((await fx._coldResumeProof())?.sourceKey, moved.key);
    expect((await fx._coldResumeProof())?.positionMs, 12000);
  });

  test('recent_opens.json write failure keeps original bookmark and recovers on retry', () async {
    final fx = await _Fixture.createSeeded();
    final moved = await fx.moveAndInterruptScan();
    final blocker = Directory(fx.data.child('recent_opens.json.tmp'))..createSync();

    final (player, backend, reads, _) = await _Fixture._openPlayer(
      fx.db,
      fx.data,
      trackReads: true,
    );
    final failed = await player.workspaceLibrary.scanEndpoint('disk');
    expect(failed.succeeded, isFalse);
    expect(failed.message, contains('未能保存'));
    expect(reads(), 1);
    expect((await fx._coldResumeProof())?.sourceKey, fx.oldEp1.key);
    expect((await fx._coldResumeProof())?.positionMs, _Fixture.resumePositionMs);

    blocker.deleteSync();
    final retried = await player.workspaceLibrary.scanEndpoint('disk');
    expect(retried.succeeded, isTrue);
    expect(retried.relinked, 1);
    expect(reads(), 2);

    final proof = await fx._coldResumeProof();
    expect(proof?.sourceKey, moved.key);
    expect(proof?.positionMs, _Fixture.resumePositionMs);
    expect((await player.openLogicalEpisode(fx.ep1Key)).succeeded, isTrue);
    expect(p.equals(backend.openRequests.last.uri, fx.movedEp1File.path), isTrue);
    expect(
      backend.openRequests.last.startPosition.inMilliseconds,
      _Fixture.resumePositionMs,
    );
    await player.closeCurrentMedia();
  });
}
