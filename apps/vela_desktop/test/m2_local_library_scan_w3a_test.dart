import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_library/local_library.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

// Keep real SQLite transactions and trigger cancellation at precise boundaries.
final class _ScanRepository extends Fake
    implements LibraryCatalogRepository, LocalLibraryMaintenance {
  _ScanRepository(this.repo, this.onStep);

  final SqliteLibraryRepository repo;
  final Future<void> Function(String step) onStep;
  int transactions = 0;

  @override
  Future<bool> reclassifyLocalLibrary({bool force = false, bool resetAll = false}) async {
    await onStep('maintenance');
    return repo.reclassifyLocalLibrary(force: force, resetAll: resetAll);
  }

  @override
  Future<T> catalogTransaction<T>(Future<T> Function(LibraryCatalogTransaction) write) {
    // The root is empty on rescan, so there are no batch writes between these.
    final step = ++transactions == 1 ? 'snapshot' : 'finish';
    return repo.catalogTransaction((tx) async {
      await onStep('before $step');
      final result = await write(tx);
      await onStep('after $step');
      return result;
    });
  }
}

void main() {
  late Directory tempRoot;
  late Directory mediaRoot;
  late SqliteLibraryRepository repo;
  late LocalLibraryScanner scanner;

  MediaSourceEndpoint localEndpoint(String id, Directory dir, {bool enabled = true}) =>
      MediaSourceEndpoint(
        endpointId: id,
        kind: MediaSourceKind.localFile,
        displayName: id,
        baseUri: Uri.directory(dir.path),
        protocol: MediaSourceProtocol.localDirectory,
        enabled: enabled,
      );

  File writeVideoFile(String path, {String content = 'video-stub'}) {
    final file = File(path);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
    return file;
  }

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('vela_w3a_scan_');
    mediaRoot = Directory(p.join(tempRoot.path, 'media'))..createSync();
    final dataDir = VelaDataDir.resolve({'LOCALAPPDATA': p.join(tempRoot.path, 'data')});
    repo = await SqliteLibraryRepository.open(dataDir);
    scanner = LocalLibraryScanner(repository: repo, batchSize: 50);
  });

  test('scan repairs 249 stale groups on unchanged files, preserves intent and is idempotent', () async {
    final endpoint = localEndpoint('stale', mediaRoot);
    final now = DateTime.utc(2025);
    final later = now.add(const Duration(hours: 1));
    final files = [
      for (var i = 1; i <= 249; i++)
        writeVideoFile(p.join(mediaRoot.path, '作品', 'Show - ${i.toString().padLeft(3, '0')}.mkv')),
    ];
    LocalClassifiedMedia classify(File file) =>
        LocalMediaClassifier.classify(filePath: file.path, rootPath: mediaRoot.path);
    final target = classify(files.first).seriesCanonicalId;
    const oldKey = DanmakuBindingKey(mediaCanonicalId: 'old1', episodeKey: 'ep_old1');
    await repo.m4Transaction((tx) async {
      await tx.putEndpoint(endpoint);
      for (final (index, file) in files.indexed) {
        final item = classify(file);
        final id = 'old${index + 1}';
        await tx.putSeries(LibrarySeriesRecord(canonicalId: id, displayTitle: 'R-1',
            createdAt: now, updatedAt: now, externalIds: {'bangumi': '123'}));
        await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: id, episodeKey: 'ep_$id',
            title: 'fragment', lastPositionMs: 42000, watchedMs: 32000, durationMs: 90000,
            lastWatchedAt: later, revision: 7, updatedAt: later));
        await tx.putSourceItem(SourceItemRef(endpointId: endpoint.endpointId, providerItemId: item.providerItemId,
            locator: item.locator, kind: MediaSourceKind.localFile, seriesCanonicalId: id, episodeKey: 'ep_$id'));
      }
      await tx.putSeries(LibrarySeriesRecord(canonicalId: target, displayTitle: '作品',
          createdAt: now, updatedAt: now));
      await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: target, episodeKey: 's01e01',
          title: 'target', lastPositionMs: 44000, durationMs: 97000, completed: true,
          lastWatchedAt: now, revision: 8, updatedAt: now));
      await tx.setPreference('old1', const SeriesPreference(slotRef: 'keep'));
      await tx.setDisplayOverride('old2', '保留');
      await tx.setManualBangumiBinding('series:old3', ManualBangumiSeriesBinding(
          seriesScopeKey: 'series:old3', bangumiSubjectId: 55, bangumiChineseTitle: '手动',
          updatedAtUtcIso: now.toIso8601String()));
      await tx.setEpisodeBinding(oldKey, DanmakuEpisodeBinding(mediaCanonicalId: 'old1',
          episodeKey: 'ep_old1', episodeId: 23, label: '1', serverUrl: '', serverLabel: '',
          updatedAt: now, isManual: true));
      await tx.setSeriesBinding('old1', DanmakuSeriesBinding(seriesKey: 'old1', bangumiId: 3,
          bangumiTitle: '弹幕', serverUrl: '', serverLabel: '', updatedAt: now, isManual: true));
      await tx.putOfflineIndex(OfflineDanmakuIndexEntry(episode: oldKey, sourceId: 'd',
          sha256: 'a' * 64, byteCount: 10, archivedAt: now, commentCount: 12));
      await tx.putWatch(LibraryWatchRecord(recordId: 'watch', seriesCanonicalId: 'old1', episodeKey: 'ep_old1',
          lastOpenedAt: now, lastPositionMs: 123, durationMs: 1000, displayTitle: 'history'));
    });
    for (var attempt = 0; attempt < 2; attempt++) {
      final scan = await scanner.scanEndpoint(endpoint);
      expect(scan.completed, isTrue);
      if (attempt > 0) expect(scan.skippedUnchangedFiles, 249);
      await repo.readM4Snapshot((v) async {
        expect((await v.series()).map((s) => s.canonicalId), [target]);
        expect((await v.sourceItems()).map((i) => i.seriesCanonicalId).toSet(), {target});
        expect((await v.sourceItems()).length, 249);
        final episodes = await v.allEpisodes();
        expect(episodes.length, 249);
        final e = episodes.singleWhere((row) => row.episodeKey == 's01e01');
        expect((e.lastPositionMs, e.watchedMs, e.durationMs, e.completed, e.revision, e.lastWatchedAt),
            (44000, 32000, 97000, true, 8, later));
        expect((await v.preference(target))?.slotRef, 'keep');
        expect((await v.displayOverrides())[target], '保留');
        final binding = (await v.manualBangumiBindings())['series:$target']!;
        expect((binding.seriesScopeKey, binding.bangumiSubjectId), ('series:$target', 55));
        expect((await v.series()).single.externalIds['bangumi'], '55');
        final key = DanmakuBindingKey(mediaCanonicalId: target, episodeKey: 's01e01');
        expect((await v.episodeBindings()).single.key, key);
        expect((await v.seriesBindings()).single.seriesKey, target);
        expect((await v.offlineIndex(key)).single.commentCount, 12);
        final watch = (await v.watchHistory()).single;
        expect((watch.seriesCanonicalId, watch.episodeKey), (target, 's01e01'));
      });
    }
  });

  tearDown(() async {
    await scanner.dispose();
    await repo.close();
    if (tempRoot.existsSync()) {
      await tempRoot.delete(recursive: true);
    }
  });

  test('B1 groups aliases across batches, keeps specials and isolates sibling folders', () async {
    final endpoint = localEndpoint('local', mediaRoot);
    for (final path in [
      '迷宫饭/Dungeon Meshi 01.mkv',
      '迷宫饭/Season 2/Delicious in Dungeon 02.mkv',
      '迷宫饭/Season 2/特典/01.mkv',
      '别的目录/Dungeon Meshi 01.mkv',
      'Dungeon Meshi 01.mkv',
      'Delicious in Dungeon 02.mkv',
    ]) {
      writeVideoFile(p.join(mediaRoot.path, path));
    }
    await scanner.dispose();
    scanner = LocalLibraryScanner(repository: repo, batchSize: 1);
    final result = await scanner.scanEndpoint(endpoint);
    expect(result.completed, isTrue);
    expect(result.affectedSeriesIds, hasLength(4));
    await repo.readCatalogSnapshot((v) async {
      final rows = await v.series();
      expect(rows, hasLength(4));
      final group = rows.singleWhere((s) => s.displayTitle == '迷宫饭');
      final episodes = await v.episodes(group.canonicalId);
      expect(episodes.map((e) => e.episodeKey),
          unorderedEquals(['s01e01', 's02e02', startsWith('sp_')]));
    });
    expect((await scanner.scanEndpoint(endpoint)).skippedUnchangedFiles, 6);
  });

  test('recursively scans >2 levels and >500 files without truncation and reuses single resident isolate', () async {
    // Build 4-level deep files and 550 total videos (exceeding dropped_folder_scanner's 500/depth-2 caps).
    for (var i = 1; i <= 550; i++) {
      final bucket = (i - 1) ~/ 50;
      final subPath = p.join(
        mediaRoot.path,
        'Year2026',
        'Bucket_$bucket',
        'Frieren',
        'Season 1',
        '[ANi] Frieren - ${i.toString().padLeft(3, '0')}.mkv',
      );
      writeVideoFile(subPath);
    }
    final ep = localEndpoint('local_main', mediaRoot);
    final affectedEvents = <List<String>>[];
    final sub = scanner.affectedSeriesStream.listen(affectedEvents.add);
    addTearDown(sub.cancel);

    final first = await scanner.scanEndpoint(ep);
    expect(first.completed, isTrue);
    expect(first.cancelled, isFalse);
    expect(first.scannedFiles, 550);
    expect(first.addedOrUpdatedFiles, 550);
    expect(first.skippedUnchangedFiles, 0);
    expect(scanner.workerSpawnCount, 1);
    expect(scanner.isWorkerRunning, isTrue);
    expect(affectedEvents, isNotEmpty);

    await repo.readCatalogSnapshot((v) async {
      final items = await v.sourceItems();
      expect(items, hasLength(550));
      final facts = await v.factsForKeys(items.map((e) => e.key));
      expect(facts.values.every((f) => f.availability == SourceItemAvailability.available), isTrue);
    });

    // Second scan reuses the exact same resident isolate and skips unchanged files.
    final second = await scanner.scanEndpoint(ep);
    expect(second.completed, isTrue);
    expect(second.scannedFiles, 550);
    expect(second.addedOrUpdatedFiles, 0);
    expect(second.skippedUnchangedFiles, 550);
    expect(scanner.workerSpawnCount, 1);
  });

  test('does not follow NTFS Junctions or cyclic links on Windows', () async {
    if (!Platform.isWindows) return;
    final insideDir = Directory(p.join(mediaRoot.path, 'Anime'))..createSync();
    final outsideDir = Directory(p.join(tempRoot.path, 'outside'))..createSync();
    writeVideoFile(p.join(insideDir.path, 'ShowA - 01.mkv'));
    writeVideoFile(p.join(outsideDir.path, 'SecretOutside - 01.mkv'));

    final junctionToOutside = p.join(insideDir.path, 'link_outside');
    final junctionLoop = p.join(insideDir.path, 'link_loop');
    final res1 = Process.runSync('cmd', ['/c', 'mklink', '/J', junctionToOutside, outsideDir.path]);
    final res2 = Process.runSync('cmd', ['/c', 'mklink', '/J', junctionLoop, insideDir.path]);
    expect(res1.exitCode, 0);
    expect(res2.exitCode, 0);

    final ep = localEndpoint('local_junc', insideDir);
    final result = await scanner.scanEndpoint(ep);
    expect(result.completed, isTrue);
    expect(result.scannedFiles, 1);

    await repo.readCatalogSnapshot((v) async {
      final items = await v.sourceItems();
      expect(items, hasLength(1));
      expect(items.single.locator, contains('ShowA - 01.mkv'));
    });
  });

  test('deduplicates overlapping parent/child roots without duplicate rows or false missing', () async {
    final parentDir = Directory(p.join(mediaRoot.path, 'Anime'))..createSync();
    final childDir = Directory(p.join(parentDir.path, '2026'))..createSync();
    final siblingPrefixDir = Directory(p.join(mediaRoot.path, 'Anime2'))..createSync();

    final oldFile = writeVideoFile(p.join(parentDir.path, '2025', 'OldShow - 01.mkv'));
    final childFile = writeVideoFile(p.join(childDir.path, 'NewShow - 01.mkv'));
    final siblingFile = writeVideoFile(p.join(siblingPrefixDir.path, 'SiblingShow - 01.mkv'));

    final parentEp = localEndpoint('ep_parent', parentDir);
    final childEp = localEndpoint('ep_child', childDir);
    final siblingEp = localEndpoint('ep_sibling', siblingPrefixDir);

    // Phase 1: Only parent endpoint existed initially and scanned everything.
    final pre = await scanner.scanEndpoint(parentEp);
    expect(pre.completed, isTrue);
    expect(pre.scannedFiles, 2);

    // Phase 2: Child and sibling-prefix endpoints are added; scan all together.
    final results = await scanner.scanEndpoints([parentEp, childEp, siblingEp]);
    expect(results.every((r) => r.completed), isTrue);

    await repo.readCatalogSnapshot((v) async {
      final allItems = await v.sourceItems();
      expect(allItems, hasLength(3));

      final byLocator = {
        for (final item in allItems) localPathKey(item.locator!): item,
      };
      expect(byLocator[localPathKey(oldFile.path)]!.endpointId, 'ep_parent');
      expect(byLocator[localPathKey(childFile.path)]!.endpointId, 'ep_child');
      expect(byLocator[localPathKey(siblingFile.path)]!.endpointId, 'ep_sibling');

      final facts = await v.factsForKeys(allItems.map((i) => i.key));
      for (final item in allItems) {
        expect(facts[item.key]?.availability, SourceItemAvailability.available);
      }
    });

    // Phase 3: Scanning parent alone afterwards must still respect child ownership
    // and never duplicate or mark child files missing.
    final parentAgain = await scanner.scanEndpoint(parentEp);
    expect(parentAgain.completed, isTrue);
    expect(parentAgain.scannedFiles, 1);
    expect(parentAgain.markedMissingFiles, 0);

    await repo.readCatalogSnapshot((v) async {
      final allItems = await v.sourceItems();
      expect(allItems, hasLength(3));
      final facts = await v.factsForKeys(allItems.map((i) => i.key));
      expect(facts.values.every((f) => f.availability == SourceItemAvailability.available), isTrue);
    });
  });

  test('deduplicates two endpoints pointing to the exact same directory', () async {
    writeVideoFile(p.join(mediaRoot.path, 'SameShow - 01.mkv'));
    final epA = localEndpoint('ep_a', mediaRoot);
    final epB = localEndpoint('ep_b', mediaRoot);

    await scanner.scanEndpoints([epB, epA]);
    await repo.readCatalogSnapshot((v) async {
      final items = await v.sourceItems();
      expect(items, hasLength(1));
      expect(items.single.endpointId, 'ep_a');
    });
  });

  test('skips unchanged files without re-emitting series and updates only modified files', () async {
    final ep = localEndpoint('local_inc', mediaRoot);
    final f1 = writeVideoFile(p.join(mediaRoot.path, 'Alpha - 01.mkv'), content: 'aaa');
    final f2 = writeVideoFile(p.join(mediaRoot.path, 'Beta - 01.mkv'), content: 'bbb');

    final emitted = <List<String>>[];
    final sub = scanner.affectedSeriesStream.listen(emitted.add);
    addTearDown(sub.cancel);

    final r1 = await scanner.scanEndpoint(ep);
    expect(r1.addedOrUpdatedFiles, 2);
    expect(emitted.expand((e) => e).toSet(), hasLength(2));
    emitted.clear();

    // Unchanged scan: 0 updates, 2 skipped, no affected series emitted, all stay available.
    final r2 = await scanner.scanEndpoint(ep);
    expect(r2.completed, isTrue);
    expect(r2.addedOrUpdatedFiles, 0);
    expect(r2.skippedUnchangedFiles, 2);
    expect(emitted, isEmpty);

    await repo.readCatalogSnapshot((v) async {
      final items = await v.sourceItems();
      final facts = await v.factsForKeys(items.map((e) => e.key));
      expect(facts.values.every((f) => f.availability == SourceItemAvailability.available), isTrue);
    });

    // Modify f1 only.
    await f1.writeAsString('aaa-updated-length');
    await f1.setLastModified(DateTime.utc(2026, 12, 14, 12, 0));

    final r3 = await scanner.scanEndpoint(ep);
    expect(r3.completed, isTrue);
    expect(r3.addedOrUpdatedFiles, 1);
    expect(r3.skippedUnchangedFiles, 1);
    final updatedSeries = emitted.expand((e) => e).toSet();
    expect(updatedSeries, hasLength(1));

    await repo.readCatalogSnapshot((v) async {
      final items = await v.sourceItems();
      final f2Item = items.singleWhere((i) => i.locator == f2.path.replaceAll('\\', '/'));
      final f1Item = items.singleWhere((i) => i.locator == f1.path.replaceAll('\\', '/'));
      expect(updatedSeries.single, f1Item.seriesCanonicalId);
      final facts = await v.factsForKeys(items.map((e) => e.key));
      expect(facts[f1Item.key]?.fileSizeBytes, 'aaa-updated-length'.length);
      expect(facts[f2Item.key]?.availability, SourceItemAvailability.available);
    });
  });

  test('C2 cancels every already queued scan but leaves an immediate retry alone', () async {
    final ep = localEndpoint('queued', mediaRoot);
    writeVideoFile(p.join(mediaRoot.path, 'Show - 01.mkv'));
    final first = scanner.scanEndpoint(ep);
    final queued = scanner.scanEndpoint(ep);
    final cancel = scanner.cancelEndpoint(ep.endpointId);
    final retry = scanner.scanEndpoint(ep);
    await cancel;
    final results = await Future.wait([first, queued, retry]);
    expect(results.map((r) => r.cancelled), [true, true, false]);
    expect(results.map((r) => r.completed), [false, false, true]);
    expect(results.map((r) => r.addedOrUpdatedFiles), [0, 0, 1]);
    expect(results.map((r) => r.scanSessionId).toSet(), hasLength(3));
    expect(scanner.progressNotifier.value.isScanning, isFalse);
  });

  for (final step in ['maintenance', 'before snapshot', 'after snapshot', 'before finish']) {
    test('C2 cancel at $step preserves unseen files and stops further work', () async {
      final ep = localEndpoint('cancel', mediaRoot);
      final file = writeVideoFile(p.join(mediaRoot.path, 'Show - 01.mkv'));
      expect((await scanner.scanEndpoint(ep)).scannedFiles, 1);
      await file.rename(p.join(tempRoot.path, 'parked.mkv'));
      await scanner.dispose();
      final gated = _ScanRepository(repo, (current) async {
        if (current == step) await scanner.cancelAll();
      });
      scanner = LocalLibraryScanner(repository: gated);
      final result = await scanner.scanEndpoint(ep);
      expect(result.cancelled, isTrue);
      expect(result.completed, isFalse);
      expect(result.markedMissingFiles, 0);
      expect(result.affectedSeriesIds, isEmpty);
      if (step == 'maintenance') expect(gated.transactions, 0);
      if (step != 'before finish') expect(scanner.workerSpawnCount, 0);
      await repo.readCatalogSnapshot((view) async {
        final item = (await view.sourceItems()).single;
        final facts = await view.factsForKeys([item.key]);
        expect(facts[item.key]?.availability, SourceItemAvailability.available);
      });
    });
  }

  test('C2 cancellation queued by the progress listener precedes worker dispatch', () async {
    final ep = localEndpoint('startup', mediaRoot);
    writeVideoFile(p.join(mediaRoot.path, 'Show - 01.mkv'));
    void cancelOnStart() {
      if (scanner.progressNotifier.value.isScanning) {
        scheduleMicrotask(() => scanner.cancelEndpoint(ep.endpointId));
      }
    }

    scanner.progressNotifier.addListener(cancelOnStart);
    final result = await scanner.scanEndpoint(ep);
    scanner.progressNotifier.removeListener(cancelOnStart);
    expect(result.cancelled, isTrue);
    expect(scanner.workerSpawnCount, 0);
    expect((await scanner.scanEndpoint(ep)).addedOrUpdatedFiles, 1);
  });

  test('C2 dispose during maintenance stops queued and pending scans', () async {
    final ep = localEndpoint('dispose', mediaRoot);
    await scanner.dispose();
    final entered = Completer<void>();
    final resume = Completer<void>();
    final gated = _ScanRepository(repo, (step) async {
      if (step == 'maintenance' && !entered.isCompleted) {
        entered.complete();
        await resume.future;
      }
    });
    scanner = LocalLibraryScanner(repository: gated);
    final pending = scanner.scanEndpoint(ep);
    final queued = scanner.scanEndpoint(ep);
    await entered.future;
    final disposing = scanner.dispose();
    resume.complete();
    await disposing;
    expect((await pending).cancelled, isTrue);
    expect((await queued).cancelled, isTrue);
    expect(gated.transactions, 0);
    expect(scanner.workerSpawnCount, 0);
  });

  test('cancelling mid-scan and offline roots never falsely mark items missing; deletion + recovery works', () async {
    final slowScanner = LocalLibraryScanner(
      repository: repo,
      batchSize: 1,
      workerBatchDelay: const Duration(milliseconds: 80),
    );
    addTearDown(slowScanner.dispose);

    final f1 = writeVideoFile(p.join(mediaRoot.path, 'Show - 01.mkv'));
    final f2 = writeVideoFile(p.join(mediaRoot.path, 'Show - 02.mkv'));
    final f3 = writeVideoFile(p.join(mediaRoot.path, 'Show - 03.mkv'));
    final ep = localEndpoint('local_cancel', mediaRoot);

    final initial = await slowScanner.scanEndpoint(ep);
    expect(initial.completed, isTrue);
    expect(initial.scannedFiles, 3);

    // Start a scan and cancel after the first batch commits.
    final firstBatch = Completer<void>();
    final sub = slowScanner.affectedSeriesStream.listen((_) {});
    void onProgress() {
      if (slowScanner.progressNotifier.value.batchCount >= 1 && !firstBatch.isCompleted) {
        firstBatch.complete();
      }
    }
    slowScanner.progressNotifier.addListener(onProgress);
    final scanFuture = slowScanner.scanEndpoint(ep);
    // Because files are unchanged, progress batchCount still increments on batch 1.
    await firstBatch.future;
    await slowScanner.cancelEndpoint('local_cancel');
    slowScanner.progressNotifier.removeListener(onProgress);
    await sub.cancel();

    final cancelledResult = await scanFuture;
    expect(cancelledResult.completed, isFalse);
    expect(cancelledResult.cancelled, isTrue);

    await repo.readCatalogSnapshot((v) async {
      final items = await v.sourceItems();
      final facts = await v.factsForKeys(items.map((e) => e.key));
      expect(facts.values.every((f) => f.availability == SourceItemAvailability.available), isTrue);
    });

    // Simulate offline/unmounted root directory -> must NOT mark missing!
    final offlineDir = Directory(p.join(tempRoot.path, 'media_offline'));
    await mediaRoot.rename(offlineDir.path);
    final offlineResult = await scanner.scanEndpoint(ep);
    expect(offlineResult.completed, isFalse);
    expect(offlineResult.rootUnavailable, isTrue);

    await repo.readCatalogSnapshot((v) async {
      final items = await v.sourceItems();
      final facts = await v.factsForKeys(items.map((e) => e.key));
      expect(facts.values.every((f) => f.availability == SourceItemAvailability.available), isTrue);
    });

    // Bring root back online, genuinely delete f3, and run complete scan -> f3 becomes missing.
    await offlineDir.rename(mediaRoot.path);
    await f3.delete();
    final deletedResult = await scanner.scanEndpoint(ep);
    expect(deletedResult.completed, isTrue);
    expect(deletedResult.markedMissingFiles, 1);

    await repo.readCatalogSnapshot((v) async {
      final items = await v.sourceItems();
      final facts = await v.factsForKeys(items.map((e) => e.key));
      final byLoc = {
        for (final i in items) localPathKey(i.locator!): facts[i.key]!.availability,
      };
      expect(byLoc[localPathKey(f1.path)], SourceItemAvailability.available);
      expect(byLoc[localPathKey(f2.path)], SourceItemAvailability.available);
      expect(byLoc[localPathKey(f3.path)], SourceItemAvailability.missing);
    });

    // Restore f3 and rescan -> f3 recovers to available.
    writeVideoFile(f3.path);
    final recoveredResult = await scanner.scanEndpoint(ep);
    expect(recoveredResult.completed, isTrue);
    expect(recoveredResult.addedOrUpdatedFiles, 1);

    await repo.readCatalogSnapshot((v) async {
      final items = await v.sourceItems();
      final facts = await v.factsForKeys(items.map((e) => e.key));
      expect(facts.values.every((f) => f.availability == SourceItemAvailability.available), isTrue);
    });
  });

  test('M2-R02 & M2-R03: zero 16MiB hash/file reads, preserves progress/preferences/overrides, filters SPs', () async {
    // 1. Static guard: local_library source never references partial hash API.
    final localLibDir = Directory(p.join('lib', 'src', 'media', 'local_library'));
    for (final file in localLibDir.listSync().whereType<File>()) {
      final text = file.readAsStringSync();
      expect(text.contains('computePartial16MbMd5'), isFalse, reason: file.path);
      expect(text.contains('partialFileHash16Mb'), isFalse, reason: file.path);
    }

    // 2. Runtime guard: lock video file exclusively on Windows so any read attempt fails,
    //    and ensure scanning still succeeds with 0 reads!
    final epFile = writeVideoFile(p.join(mediaRoot.path, 'Frieren', '[ANi] Frieren - 01.mkv'));
    final s2File = writeVideoFile(p.join(mediaRoot.path, 'Frieren', 'Season 2', '01.mkv'));
    final spFile = writeVideoFile(p.join(mediaRoot.path, 'Frieren', 'SP', 'NCOP.mkv'));
    final raf = epFile.openSync(mode: FileMode.append);
    try {
      if (Platform.isWindows) {
        raf.lockSync(FileLock.exclusive);
      }

      final classifiedEp1 = LocalMediaClassifier.classify(
        filePath: epFile.path,
        rootPath: mediaRoot.path,
      );
      expect(classifiedEp1.episodeKey, 's01e01');
      expect(LogicalEpisodeKey.isValid(classifiedEp1.seriesCanonicalId, classifiedEp1.episodeKey), isTrue);

      final classifiedS2 = LocalMediaClassifier.classify(
        filePath: s2File.path,
        rootPath: mediaRoot.path,
      );
      expect(classifiedS2.episodeKey, 's02e01');
      expect(classifiedS2.seriesCanonicalId, classifiedEp1.seriesCanonicalId);

      final classifiedSp = LocalMediaClassifier.classify(
        filePath: spFile.path,
        rootPath: mediaRoot.path,
      );
      expect(classifiedSp.isSpecial, isTrue);
      expect(classifiedSp.episodeNumber, isNull);
      expect(classifiedSp.episodeKey, startsWith('sp_'));

      // Seed existing progress, completion, series record, preference, manual override, and Bangumi binding.
      final now = DateTime.utc(2026, 12, 1, 10, 0);
      await repo.catalogTransaction((tx) async {
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: classifiedEp1.seriesCanonicalId,
            displayTitle: '用户定制标题',
            coverUri: 'file:///custom/cover.jpg',
            createdAt: now,
            updatedAt: now,
          ),
        );
        await tx.putEpisode(
          LibraryEpisodeRecord(
            seriesCanonicalId: classifiedEp1.seriesCanonicalId,
            episodeKey: 's01e01',
            title: 'Old Ep 1',
            episodeNumber: 1,
            seasonNumber: 1,
            lastPositionMs: 420000,
            durationMs: 1420000,
            completed: true,
            watchedMs: 400000,
            lastWatchedAt: now,
            revision: 7,
            updatedAt: now,
          ),
        );
        await tx.setPreference(
          classifiedEp1.seriesCanonicalId,
          const SeriesPreference(
            slotRef: 'custom_4x',
            danmakuOffsetMs: -350,
            audioLanguage: 'ja',
          ),
        );
        await tx.setDisplayOverride(classifiedEp1.seriesCanonicalId, '人工覆盖番名');
        await tx.setManualBangumiBinding(
          classifiedEp1.seriesCanonicalId,
          ManualBangumiSeriesBinding(
            seriesScopeKey: classifiedEp1.seriesCanonicalId,
            bangumiSubjectId: 400602,
            bangumiChineseTitle: '葬送的芙莉莲',
            updatedAtUtcIso: now.toIso8601String(),
          ),
        );
      });

      final ep = localEndpoint('local_preserve', mediaRoot);
      final res = await scanner.scanEndpoint(ep);
      expect(res.completed, isTrue);
      expect(res.scannedFiles, 3);

      await repo.readCatalogSnapshot((v) async {
        final series = (await v.series()).singleWhere(
          (s) => s.canonicalId == classifiedEp1.seriesCanonicalId,
        );
        expect(series.displayTitle, '用户定制标题');
        expect(series.coverUri, 'file:///custom/cover.jpg');

        final episodes = await v.episodes(classifiedEp1.seriesCanonicalId);
        final ep1 = episodes.singleWhere((e) => e.episodeKey == 's01e01');
        expect(ep1.lastPositionMs, 420000);
        expect(ep1.completed, isTrue);
        expect(ep1.watchedMs, 400000);
        expect(ep1.lastWatchedAt, now);
        expect(ep1.revision, 7);

        final sp = episodes.singleWhere((e) => e.episodeKey == classifiedSp.episodeKey);
        expect(sp.episodeNumber, isNull);

        final pref = await v.preference(classifiedEp1.seriesCanonicalId);
        expect(pref?.slotRef, 'custom_4x');
        expect(pref?.danmakuOffsetMs, -350);
        expect(pref?.audioLanguage, 'ja');

        expect(await v.displayOverrides(), {classifiedEp1.seriesCanonicalId: '人工覆盖番名'});
        expect((await v.manualBangumiBindings())[classifiedEp1.seriesCanonicalId]?.bangumiSubjectId, 400602);
      });
    } finally {
      if (Platform.isWindows) {
        try {
          raf.unlockSync();
        } catch (_) {}
      }
      raf.closeSync();
    }
  });

  test('same-endpoint calls serialize and weird filenames never crash metadata validation', () async {
    final direct = LocalMediaClassifier.classify(
      filePath: p.join(mediaRoot.path, '100% token=abc http://bad Show - 01.mkv'),
      rootPath: mediaRoot.path,
    );
    expect(direct.episodeKey, 's01e01');
    expect(
      () => EpisodeMetadataPatch(
        seriesCanonicalId: direct.seriesCanonicalId,
        episodeKey: direct.episodeKey,
        title: direct.episodeTitle,
      ),
      returnsNormally,
    );

    writeVideoFile(p.join(mediaRoot.path, '100% token=abc password=xyz Show - 01.mkv'));
    final ep = localEndpoint('local_serial', mediaRoot);

    final results = await Future.wait([
      scanner.scanEndpoint(ep),
      scanner.scanEndpoint(ep),
    ]);
    expect(results.every((r) => r.completed), isTrue);
    expect(scanner.workerSpawnCount, 1);

    await repo.readCatalogSnapshot((v) async {
      final items = await v.sourceItems();
      expect(items, hasLength(1));
    });
  });

  test('dispose cancels in-flight scan cleanly and shuts down resident worker', () async {
    final slowScanner = LocalLibraryScanner(
      repository: repo,
      batchSize: 1,
      workerBatchDelay: const Duration(milliseconds: 80),
    );
    writeVideoFile(p.join(mediaRoot.path, 'DisposeShow - 01.mkv'));
    writeVideoFile(p.join(mediaRoot.path, 'DisposeShow - 02.mkv'));
    writeVideoFile(p.join(mediaRoot.path, 'DisposeShow - 03.mkv'));
    final ep = localEndpoint('local_dispose', mediaRoot);

    final firstBatch = Completer<void>();
    void onProgress() {
      if (slowScanner.progressNotifier.value.batchCount >= 1 &&
          !firstBatch.isCompleted) {
        firstBatch.complete();
      }
    }
    slowScanner.progressNotifier.addListener(onProgress);
    final future = slowScanner.scanEndpoint(ep);
    await firstBatch.future;
    slowScanner.progressNotifier.removeListener(onProgress);

    await slowScanner.dispose();
    final result = await future;
    expect(result.cancelled, isTrue);
    expect(result.completed, isFalse);
    expect(slowScanner.isWorkerRunning, isFalse);
    await expectLater(slowScanner.scanEndpoint(ep), throwsStateError);
  });
}
