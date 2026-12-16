import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/local_library/local_library.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;
import 'm2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('library playback creates its own evidence for a later move', () async {
    final temp = await Directory.systemTemp.createTemp('v101-library-open-');
    addTearDown(() => temp.delete(recursive: true));
    final root = Directory(p.join(temp.path, 'media'))..createSync();
    final source = File(p.join(root.path, 'Orbit', 'Orbit - 01.mkv'));
    source.parent.createSync();
    source.writeAsStringSync('library-media-fixture');
    final data = VelaDataDir.resolve({'LOCALAPPDATA': p.join(temp.path, 'data')});
    final db = await SqliteLibraryRepository.open(data);
    addTearDown(db.close);
    await db.transaction((tx) => tx.putEndpoint(MediaSourceEndpoint(
      endpointId: 'disk',
      kind: MediaSourceKind.localFile,
      displayName: 'disk',
      baseUri: Uri.directory(root.path),
      protocol: MediaSourceProtocol.localDirectory,
    )));
    final backend = MultiSourceTestBackend();
    final history = LocalWatchHistoryStore(repository: db);
    final local = LocalFileMediaSourceProvider(historyStore: history);
    var elapsed = 0;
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
      watchElapsedMs: () => elapsed,
    );
    addTearDown(player.dispose);
    await player.initialize();
    final library = player.workspaceLibrary;
    expect((await library.scanEndpoint('disk')).succeeded, isTrue);
    final old = await db.readSnapshot((view) async {
      expect(await view.watchHistory(), isEmpty);
      return (await view.sourceItems()).single;
    });
    final key = LogicalEpisodeKey(old.seriesCanonicalId!, old.episodeKey!);
    expect((await player.openLogicalEpisode(key)).succeeded, isTrue);
    expect(player.multiSourcePlayback.activeLogicalEpisode, key);
    expect(p.equals(backend.openRequests.single.uri, old.locator!), isTrue);
    elapsed = 30000;
    backend.emitState(backend.currentState.copyWith(
      position: const Duration(seconds: 30),
    ));
    expect(player.multiSourcePlayback.isCurrentWatchEligible, isTrue);
    await player.closeCurrentMedia();
    // Derive the expectation only after the production admission and save.
    final digest = await LocalFileMediaSourceProvider.computePartial16MbMd5(
      source.path,
    );
    expect(digest, isNotNull);
    final watch = await db.readSnapshot((v) async => (await v.watchHistory()).single);
    expect(watch.metadata['partialHash16Mb'], digest);
    expect(watch.episodeKey, key.episodeKey);
    final moved = File(p.join(root.path, 'Comet', 'Comet - 01.mkv'));
    moved.parent.createSync();
    source.renameSync(moved.path);
    final scan = await library.scanEndpoint('disk');
    expect(scan.succeeded, isTrue);
    expect(scan.relinked, 1);
    await db.readCatalogSnapshot((v) async {
      final replacement = (await v.sourceItems()).singleWhere((s) => s.key != old.key);
      expect(replacement.seriesCanonicalId, old.seriesCanonicalId);
      expect(replacement.episodeKey, key.episodeKey);
      expect((await v.evidence(replacement.key)).single.origin, 'local_relink');
      expect((await v.episodes(key.resolvedSeriesId)).single.lastPositionMs, elapsed);
    });
    expect((await player.openLogicalEpisode(key)).succeeded, isTrue);
    expect(p.equals(backend.openRequests.last.uri, moved.path), isTrue);
    await player.closeCurrentMedia();
  });

  group('scanner with existing history', _seededRelinkCases);
}

void _seededRelinkCases() {
  late Directory temp, root;
  late SqliteLibraryRepository db;
  late LocalLibraryScanner scanner;
  late MediaSourceEndpoint endpoint;
  late File original;
  late SourceItemRef old;
  var reads = 0;
  Future<void> Function()? onVerify;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('v101-relink-');
    root = Directory(p.join(temp.path, 'media'))..createSync();
    db = await SqliteLibraryRepository.open(
      VelaDataDir.resolve({'LOCALAPPDATA': p.join(temp.path, 'data')}),
    );
    reads = 0;
    onVerify = null;
    scanner = LocalLibraryScanner(
      repository: db,
      verifyMovedFile: (path) async {
        reads++;
        await onVerify?.call();
        return LocalFileMediaSourceProvider.computePartial16MbMd5(path);
      },
    );
    endpoint = MediaSourceEndpoint(
      endpointId: 'disk',
      kind: MediaSourceKind.localFile,
      displayName: 'disk',
      baseUri: Uri.directory(root.path),
      protocol: MediaSourceProtocol.localDirectory,
    );
    original = File(p.join(root.path, 'Orbit', 'Orbit - 01.mkv'));
    original.parent.createSync();
    original.writeAsStringSync('content-one');
    expect((await scanner.scanEndpoint(endpoint)).completed, isTrue);
    expect(reads, 0);
    final hash = await LocalFileMediaSourceProvider.computePartial16MbMd5(
      original.path,
    );
    old = await db.readSnapshot((v) async => (await v.sourceItems()).single);
    await db.transaction((tx) async {
      await tx.putWatch(
        LibraryWatchRecord(
          recordId: 'history',
          sourceKey: old.key,
          seriesCanonicalId: old.seriesCanonicalId,
          episodeKey: old.episodeKey,
          locator: original.path,
          lastOpenedAt: DateTime.now(),
          lastPositionMs: 42000,
          durationMs: 100000,
          displayTitle: 'Orbit - 01',
          metadata: {'partialHash16Mb': hash!},
        ),
      );
      await tx.putEpisode(
        LibraryEpisodeRecord(
          seriesCanonicalId: old.seriesCanonicalId!,
          episodeKey: old.episodeKey!,
          title: 'manual title',
          updatedAt: DateTime.now(),
          durationMs: 100000,
          lastPositionMs: 42000,
          watchedMs: 35000,
          episodeNumber: 1,
          seasonNumber: 1,
        ),
      );
      await tx.setPreference(
        old.seriesCanonicalId!,
        const SeriesPreference(slotRef: 'slot'),
      );
      final key = DanmakuBindingKey(
        mediaCanonicalId: old.seriesCanonicalId!,
        episodeKey: old.episodeKey!,
      );
      await tx.setEpisodeBinding(
        key,
        DanmakuEpisodeBinding(
          mediaCanonicalId: key.mediaCanonicalId,
          episodeKey: key.episodeKey,
          episodeId: 91,
          label: '1',
          serverUrl: '',
          serverLabel: '',
          updatedAt: DateTime.now(),
          isManual: true,
        ),
      );
    });
  });
  tearDown(() async {
    await scanner.dispose();
    await db.close();
    await temp.delete(recursive: true);
  });
  String destination(String title) {
    final dir = Directory(p.join(root.path, 'Comet'))..createSync();
    return p.join(dir.path, title);
  }

  test('moved verified file preserves logical progress, manual binding and history across scans', () async {
    expect((await scanner.scanEndpoint(endpoint)).skippedUnchangedFiles, 1);
    expect(reads, 0);
    original.renameSync(destination('Comet - 01.mkv'));
    final scan = await scanner.scanEndpoint(endpoint);
    expect(scan.completed, isTrue);
    expect(scan.relinkedFiles, 1);
    expect((await scanner.scanEndpoint(endpoint)).skippedUnchangedFiles, 1);
    expect(reads, 1);
    await db.readCatalogSnapshot((v) async {
      final items = await v.sourceItems();
      final moved = items.singleWhere((s) => s.key != old.key);
      expect(moved.seriesCanonicalId, old.seriesCanonicalId);
      expect(moved.episodeKey, old.episodeKey);
      final facts = await v.factsForKeys(items.map((s) => s.key));
      expect(facts[old.key]?.availability, SourceItemAvailability.missing);
      expect(facts[moved.key]?.availability, SourceItemAvailability.available);
      final episode = (await v.episodes(old.seriesCanonicalId!)).single;
      expect(
        (episode.lastPositionMs, episode.watchedMs, episode.title),
        (42000, 35000, 'manual title'),
      );
      expect((await v.watchHistory()).single.lastPositionMs, 42000);
      expect((await v.preference(old.seriesCanonicalId!))?.slotRef, 'slot');
      expect((await v.episodeBindings()).single.isManual, isTrue);
      expect((await v.evidence(moved.key)).single.origin, 'local_relink');
    });
  });
  test(
    'same size different content and contradictory episode stay unlinked',
    () async {
      original.renameSync(destination('Comet - 02.mkv'));
      File(destination('Comet - 01.mkv')).writeAsStringSync('content-two');
      final result = await scanner.scanEndpoint(endpoint);
      expect(result.completed, isTrue);
      expect(result.relinkedFiles, 0);
      expect(result.relinkReviewFiles, greaterThan(0));
      await db.readSnapshot((v) async {
        for (final s in await v.sourceItems()) {
          if (s.key != old.key) {
            expect(s.seriesCanonicalId, isNot(old.seriesCanonicalId));
          }
        }
      });
    },
  );
  test(
    'a different cut of the same episode requires timeline review',
    () async {
      original.deleteSync();
      final replacement = File(
        p.join(original.parent.path, 'Orbit - 01 [BDRip].mkv'),
      );
      replacement.writeAsStringSync('re-encoded different cut');
      final result = await scanner.scanEndpoint(endpoint);
      expect(result.completed, isTrue);
      expect(result.relinkedFiles, 0);
      expect(result.relinkReviewFiles, 1);
      expect(reads, 0);
      await db.readSnapshot((v) async {
        final episode = (await v.episodes(old.seriesCanonicalId!)).single;
        expect(
          (episode.title, episode.lastPositionMs),
          ('manual title', 42000),
        );
        final replacementItem = (await v.sourceItems()).singleWhere(
          (s) => s.key != old.key,
        );
        expect(await v.evidence(replacementItem.key), isEmpty);
      });
    },
  );

  test(
    'no hash sweep for an offline root, reconnect or unrelated files',
    () async {
      final offline = root.renameSync(p.join(temp.path, 'disconnected'));
      expect((await scanner.scanEndpoint(endpoint)).rootUnavailable, isTrue);
      offline.renameSync(root.path);
      for (var i = 0; i < 10; i++) {
        File(destination('copy-$i.mkv')).writeAsStringSync('content-one');
      }
      expect((await scanner.scanEndpoint(endpoint)).completed, isTrue);
      expect(reads, 0);
    },
  );
  test(
    'an old location that reconnects during confirmation vetoes the move',
    () async {
      final destinationFile = original.renameSync(
        destination('Comet - 01.mkv'),
      );
      onVerify = () async {
        await destinationFile.copy(original.path);
      };
      final result = await scanner.scanEndpoint(endpoint);
      expect(result.completed, isTrue);
      expect(result.relinkedFiles, 0);
      expect(result.relinkReviewFiles, 1);
      expect(reads, 1);
    },
  );
  test(
    'ambiguous history never selects a row or hashes the new file',
    () async {
      await db.transaction((tx) async {
        final prior = (await tx.watchHistory()).single;
        await tx.putWatch(
          LibraryWatchRecord(
            recordId: 'second',
            locator: prior.locator,
            displayTitle: prior.displayTitle,
            lastPositionMs: 2,
            durationMs: 10,
            metadata: prior.metadata,
            lastOpenedAt: DateTime.now(),
          ),
        );
      });
      original.renameSync(destination('Comet - 01.mkv'));
      final result = await scanner.scanEndpoint(endpoint);
      expect(result.completed, isTrue);
      expect(result.relinkedFiles, 0);
      expect(result.relinkReviewFiles, 1);
      expect(reads, 0);
    },
  );
  test('missing source never triggers a full-directory content scan', () async {
    original.deleteSync();
    for (var i = 0; i < 12; i++) {
      final dir = Directory(p.join(root.path, 'Release-$i'))..createSync();
      File(p.join(dir.path, 'Comet - 01.mkv')).writeAsStringSync('content-two');
    }
    final result = await scanner.scanEndpoint(endpoint);
    expect(result.completed, isTrue);
    expect(result.relinkedFiles, 0);
    expect(result.relinkReviewFiles, 12);
    expect(reads, 4);
  });
  test(
    'a new disk can recover a watched item after the old root goes offline',
    () async {
      final drive = Directory(p.join(temp.path, 'drive'))..createSync();
      original.renameSync(p.join(drive.path, 'Celeste - 01.mkv'));
      root.renameSync(p.join(temp.path, 'offline'));
      final second = MediaSourceEndpoint(
        endpointId: 'new-disk',
        kind: MediaSourceKind.localFile,
        displayName: 'new',
        baseUri: Uri.directory(drive.path),
        protocol: MediaSourceProtocol.localDirectory,
      );
      final result = await scanner.scanEndpoint(second);
      expect(result.completed, isTrue);
      expect(result.relinkedFiles, 1);
      await db.readCatalogSnapshot((v) async {
        final items = await v.sourceItems();
        expect(
          items
              .singleWhere((s) => s.endpointId == 'new-disk')
              .seriesCanonicalId,
          old.seriesCanonicalId,
        );
        expect(
          (await v.factsForKeys([old.key]))[old.key]?.availability,
          SourceItemAvailability.available,
        );
        expect((await v.watchHistory()).single.lastPositionMs, 42000);
      });
    },
  );
}
