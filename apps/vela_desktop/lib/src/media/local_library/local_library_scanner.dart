import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart'
    show ValueListenable, ValueNotifier, immutable, visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../local_file_media_source_provider.dart';
import 'local_library_path_utils.dart';
import 'local_media_classifier.dart';

@immutable
final class LocalLibraryScanProgress {
  const LocalLibraryScanProgress({
    this.isScanning = false,
    this.activeEndpointId,
    this.activeScanSessionId,
    this.scannedFiles = 0,
    this.updatedFiles = 0,
    this.skippedUnchangedFiles = 0,
    this.missingMarkedFiles = 0,
    this.discoveredDirs = 0,
    this.batchCount = 0,
  });

  final bool isScanning;
  final String? activeEndpointId;
  final String? activeScanSessionId;
  final int scannedFiles;
  final int updatedFiles;
  final int skippedUnchangedFiles;
  final int missingMarkedFiles;
  final int discoveredDirs;
  final int batchCount;
}

@immutable
final class LocalScanResult {
  const LocalScanResult({
    required this.endpointId,
    required this.scanSessionId,
    required this.completed,
    required this.cancelled,
    this.rootUnavailable = false,
    this.scannedFiles = 0,
    this.addedOrUpdatedFiles = 0,
    this.skippedUnchangedFiles = 0,
    this.markedMissingFiles = 0,
    this.affectedSeriesIds = const [],
    this.errorCode,
  });

  final String endpointId;
  final String scanSessionId;
  final bool completed;
  final bool cancelled;
  final bool rootUnavailable;
  final int scannedFiles;
  final int addedOrUpdatedFiles;
  final int skippedUnchangedFiles;
  final int markedMissingFiles;
  final List<String> affectedSeriesIds;
  final String? errorCode;
}

// Throwing inside a catalog transaction rolls back its uncommitted writes.
final class _ScanCancelled implements Exception {
  const _ScanCancelled();
}

/// Resident background-Isolate incremental scanner for local multi-directory
/// library endpoints.
///
/// Guarantees:
/// - Single lazy-spawned resident worker isolate reused across scans.
/// - Full recursive traversal (no 500-file or depth-2 limits).
/// - `followLinks: false` plus canonical path cycle guard (never follows
///   Windows NTFS Junctions or symlinks).
/// - Zero 16 MiB partial hashing and zero video content reads during scan.
/// - Deterministic overlapping-root deduplication without false `missing` marks.
/// - Allowlisted metadata writes only via `LibraryCatalogTransaction`.
class LocalLibraryScanner {
  LocalLibraryScanner({
    required this.repository,
    int batchSize = 100,
    Set<String>? supportedExtensions,
    this.workerBatchDelay,
  }) : assert(batchSize > 0),
       _batchSize = batchSize,
       _extensions = Set<String>.unmodifiable(
         (supportedExtensions ?? LocalFileMediaSourceProvider.videoExtensions)
             .map((e) => e.toLowerCase()),
       );

  final LibraryCatalogRepository repository;
  final int _batchSize;
  final Set<String> _extensions;
  final Duration? workerBatchDelay;

  final _progressNotifier = ValueNotifier<LocalLibraryScanProgress>(
    const LocalLibraryScanProgress(),
  );
  final _affectedSeriesController = StreamController<List<String>>.broadcast();
  final _endpointQueues = <String, Future<void>>{};
  final _activeJobsByEndpoint = <String, int>{};
  final _activeJobEndpoints = <int, String>{};
  final _cancelledJobs = <int>{};
  final _worker = _LocalScanWorkerHost();

  int _nextJobId = 1;
  bool _disposed = false;
  Future<void>? _disposing;

  ValueListenable<LocalLibraryScanProgress> get progressNotifier =>
      _progressNotifier;

  Stream<List<String>> get affectedSeriesStream =>
      _affectedSeriesController.stream;

  @visibleForTesting
  int get workerSpawnCount => _worker.spawnCount;

  @visibleForTesting
  bool get isWorkerRunning => _worker.isRunning;

  Future<LocalScanResult> scanEndpoint(
    MediaSourceEndpoint endpoint, {
    Iterable<MediaSourceEndpoint> knownEndpoints = const [],
  }) {
    if (_disposed) {
      return Future<LocalScanResult>.error(
        StateError('LocalLibraryScanner has been disposed'),
      );
    }
    if (endpoint.kind != MediaSourceKind.localFile ||
        endpoint.baseUri.scheme.toLowerCase() != 'file') {
      return Future<LocalScanResult>.error(
        ArgumentError('Endpoint ${endpoint.endpointId} is not a local directory'),
      );
    }
    // Register synchronously, even while an earlier scan owns the endpoint.
    // Cancellation only applies to jobs already submitted, never to a retry.
    final jobId = _nextJobId++;
    final scanSessionId =
        'scan_${jobId}_${DateTime.now().microsecondsSinceEpoch}';
    final endpointId = endpoint.endpointId;
    _activeJobEndpoints[jobId] = endpointId;
    final previous = _endpointQueues[endpointId] ?? Future<void>.value();
    final completer = Completer<LocalScanResult>();
    late final Future<void> chained;
    chained = previous.then((_) async {
      try {
        final result = await _runEndpointScan(
          endpoint,
          jobId: jobId,
          scanSessionId: scanSessionId,
          knownEndpoints: knownEndpoints,
        );
        completer.complete(result);
      } on _ScanCancelled {
        completer.complete(LocalScanResult(
          endpointId: endpointId,
          scanSessionId: scanSessionId,
          completed: false,
          cancelled: true,
        ));
      } catch (error, stack) {
        completer.completeError(error, stack);
      } finally {
        _activeJobEndpoints.remove(jobId);
        _cancelledJobs.remove(jobId);
        if (identical(_endpointQueues[endpointId], chained)) {
          _endpointQueues.remove(endpointId);
        }
      }
    });
    _endpointQueues[endpointId] = chained;
    return completer.future;
  }

  Future<List<LocalScanResult>> scanEndpoints(
    Iterable<MediaSourceEndpoint> endpoints,
  ) async {
    if (_disposed) {
      throw StateError('LocalLibraryScanner has been disposed');
    }
    final localEndpoints = endpoints
        .where(
          (e) =>
              e.kind == MediaSourceKind.localFile &&
              e.baseUri.scheme.toLowerCase() == 'file',
        )
        .toList(growable: false);
    if (localEndpoints.isEmpty) return const <LocalScanResult>[];
    final results = <LocalScanResult>[];
    for (final endpoint in localEndpoints) {
      if (_disposed) break;
      results.add(
        await scanEndpoint(endpoint, knownEndpoints: localEndpoints),
      );
    }
    return List<LocalScanResult>.unmodifiable(results);
  }

  Future<void> cancelEndpoint(String endpointId) async {
    for (final entry in _activeJobEndpoints.entries) {
      if (entry.value == endpointId) _cancelJob(entry.key);
    }
  }

  Future<void> cancelAll() async {
    for (final jobId in _activeJobEndpoints.keys) {
      _cancelJob(jobId);
    }
  }

  void _cancelJob(int jobId) {
    if (_cancelledJobs.add(jobId)) _worker.cancelJob(jobId);
  }

  Future<void> dispose() => _disposing ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    await cancelAll();
    final pending = _endpointQueues.values.toList(growable: false);
    for (final future in pending) {
      try {
        await future;
      } catch (_) {}
    }
    await _worker.dispose();
    await _affectedSeriesController.close();
    _progressNotifier.dispose();
  }

  Future<LocalScanResult> _runEndpointScan(
    MediaSourceEndpoint endpoint, {
    required int jobId,
    required String scanSessionId,
    required Iterable<MediaSourceEndpoint> knownEndpoints,
  }) async {
    bool isCancelled() => _disposed || _cancelledJobs.contains(jobId);
    void checkCancelled() {
      if (isCancelled()) throw const _ScanCancelled();
    }

    // Recheck after waiting for the repository queue and before commit.
    Future<T> transaction<T>(Future<T> Function(LibraryCatalogTransaction) write) =>
        repository.catalogTransaction((tx) async {
          checkCancelled();
          final result = await write(tx);
          checkCancelled();
          return result;
        });

    checkCancelled();
    if (!endpoint.enabled) {
      return LocalScanResult(
        endpointId: endpoint.endpointId,
        scanSessionId: scanSessionId,
        completed: false,
        cancelled: false,
        errorCode: 'endpoint_disabled',
      );
    }

    // Do this before taking the incremental scan snapshot. In particular an
    // unchanged file may still have a pre-upgrade series and episode key.
    final maintenance = repository;
    if (maintenance is LocalLibraryMaintenance) {
      await (maintenance as LocalLibraryMaintenance).reclassifyLocalLibrary(force: true);
      checkCancelled();
    }
    final snapshotState = await transaction((tx) async {
      final dbEndpoints = await tx.endpoints();
      final byId = <String, MediaSourceEndpoint>{
        for (final ep in dbEndpoints) ep.endpointId: ep,
        for (final ep in knownEndpoints) ep.endpointId: ep,
        endpoint.endpointId: endpoint,
      };
      if (!dbEndpoints.any((e) => e.endpointId == endpoint.endpointId)) {
        checkCancelled();
        await tx.putEndpoint(endpoint);
      }
      final existingRefs = (await tx.sourceItems())
          .where((s) => s.endpointId == endpoint.endpointId)
          .toList(growable: false);
      final existingFacts = await tx.factsForKeys(existingRefs.map((r) => r.key));
      final existingSeriesIds = (await tx.series())
          .map((s) => s.canonicalId)
          .toSet();
      final identityEngine = IdentityResolutionEngine(await tx.overrides());
      return (
        allEndpoints: byId.values.toList(growable: false),
        existingRefs: existingRefs,
        existingFacts: existingFacts,
        existingSeriesIds: existingSeriesIds,
        identityEngine: identityEngine,
      );
    });

    checkCancelled();
    final ownershipMap = resolveLocalRootOwnership(snapshotState.allEndpoints);
    final ownership = ownershipMap[endpoint.endpointId];
    if (ownership == null) {
      return LocalScanResult(
        endpointId: endpoint.endpointId,
        scanSessionId: scanSessionId,
        completed: false,
        cancelled: false,
        rootUnavailable: true,
        errorCode: 'invalid_root',
      );
    }

    final existingById = <String, SourceItemRef>{
      for (final ref in snapshotState.existingRefs) ref.providerItemId: ref,
    };
    final existingFacts = snapshotState.existingFacts;
    final knownSeriesIds = snapshotState.existingSeriesIds;
    final identityEngine = snapshotState.identityEngine;

    if (!ownership.ownsRoot) {
      // Another enabled endpoint with the identical root wins deterministically;
      // prune any superseded rows here so neither marks the other's files missing.
      await transaction((tx) async {
        for (final ref in existingById.values) {
          final loc = ref.locator;
          if (loc != null && ownership.isDelegatedToOther(localPathKey(loc))) {
            await tx.removeSourceItem(ref.key);
          }
        }
        checkCancelled();
        await tx.finishScan(
          LibraryScanCompletion(
            endpointId: endpoint.endpointId,
            scanSessionId: scanSessionId,
            finishedAt: DateTime.now().toUtc(),
            complete: true,
            cancelled: false,
          ),
        );
      });
      return LocalScanResult(
        endpointId: endpoint.endpointId,
        scanSessionId: scanSessionId,
        completed: true,
        cancelled: false,
      );
    }

    _activeJobsByEndpoint[endpoint.endpointId] = jobId;
    _updateProgress(
      LocalLibraryScanProgress(
        isScanning: true,
        activeEndpointId: endpoint.endpointId,
        activeScanSessionId: scanSessionId,
      ),
    );

    final seenProviderItemIds = <String>{};
    final allAffectedSeries = <String>{};
    var scannedFiles = 0;
    var addedOrUpdated = 0;
    var skippedUnchanged = 0;
    var markedMissing = 0;
    var batchCount = 0;
    var cancelled = false;
    var rootUnavailable = false;
    String? errorCode;

    LocalScanResult incompleteResult() => LocalScanResult(
      endpointId: endpoint.endpointId,
      scanSessionId: scanSessionId,
      completed: false,
      cancelled: cancelled,
      rootUnavailable: rootUnavailable,
      scannedFiles: scannedFiles,
      addedOrUpdatedFiles: addedOrUpdated,
      skippedUnchangedFiles: skippedUnchanged,
      affectedSeriesIds: List<String>.unmodifiable(allAffectedSeries),
      errorCode: errorCode,
    );

    try {
      final jobStream = _worker.runScanJob(
        _ScanJobRequest(
          jobId: jobId,
          rootPath: ownership.rootPath,
          excludedChildRootKeys: ownership.excludedChildRootKeys,
          extensions: _extensions.toList(growable: false),
          batchSize: _batchSize,
          batchDelayMs: workerBatchDelay?.inMilliseconds ?? 0,
        ),
        checkCancelled: checkCancelled,
      );

      await for (final event in jobStream) {
        if (isCancelled()) {
          cancelled = true;
          _worker.cancelJob(jobId);
          break;
        }
        switch (event) {
          case _ScanBatchMsg():
            if (event.entries.isEmpty) continue;
            final batchAffected = <String>{};
            var batchSkipped = 0;
            await transaction((tx) async {
              final batchItems = <LibraryScanItem>[];
              final newSeries = <LibrarySeriesRecord>[];
              final now = DateTime.now().toUtc();

              for (final dto in event.entries) {
                seenProviderItemIds.add(dto.providerItemId);
                final existingRef = existingById[dto.providerItemId];
                final key = (
                  endpointId: endpoint.endpointId,
                  providerItemId: dto.providerItemId,
                );
                final existingFact = existingFacts[key];
                final modifiedUtc = DateTime.fromMillisecondsSinceEpoch(
                  dto.modifiedMs,
                  isUtc: true,
                );

                final isUnchanged =
                    existingRef != null &&
                    existingRef.seriesCanonicalId != null &&
                    existingRef.episodeKey != null &&
                    existingFact != null &&
                    existingFact.availability ==
                        SourceItemAvailability.available &&
                    existingFact.fileSizeBytes == dto.sizeBytes &&
                    existingFact.modifiedAt?.millisecondsSinceEpoch ==
                        dto.modifiedMs &&
                    existingRef.locator == dto.locator;

                if (isUnchanged) {
                  batchSkipped++;
                  // Stamp last_seen_scan_id without re-parsing or touching
                  // library_episodes / library_series metadata.
                  batchItems.add((
                    item: SourceItemRef(
                      endpointId: endpoint.endpointId,
                      providerItemId: dto.providerItemId,
                      kind: MediaSourceKind.localFile,
                      locator: dto.locator,
                      seriesCanonicalId: existingRef.seriesCanonicalId,
                      episodeKey: existingRef.episodeKey,
                    ),
                    facts: existingFact,
                    metadata: null,
                  ));
                  continue;
                }

                final effectiveSeriesId =
                    existingRef?.seriesCanonicalId ?? dto.seriesCanonicalId;
                final effectiveEpisodeKey =
                    (existingRef?.seriesCanonicalId == null ||
                            existingRef?.seriesCanonicalId == effectiveSeriesId)
                        ? (existingRef?.episodeKey ?? dto.episodeKey)
                        : dto.episodeKey;

                if (knownSeriesIds.add(effectiveSeriesId)) {
                  newSeries.add(
                    LibrarySeriesRecord(
                      canonicalId: effectiveSeriesId,
                      displayTitle: dto.seriesDisplayTitle,
                      createdAt: now,
                      updatedAt: now,
                    ),
                  );
                }

                final itemRef = SourceItemRef(
                  endpointId: endpoint.endpointId,
                  providerItemId: dto.providerItemId,
                  kind: MediaSourceKind.localFile,
                  locator: dto.locator,
                  seriesCanonicalId: effectiveSeriesId,
                  episodeKey: effectiveEpisodeKey,
                );
                final chapter = effectiveSeriesId.startsWith('local_series_arc_')
                    ? RegExp(r'^s(\d+)e(\d+)$').firstMatch(effectiveEpisodeKey) : null;
                final season = chapter == null ? dto.seasonNumber : int.parse(chapter[1]!);
                final number = chapter == null ? dto.episodeNumber : int.parse(chapter[2]!);
                final facts = SourceItemFacts(
                  sourceKey: key,
                  availability: SourceItemAvailability.available,
                  container: dto.container,
                  resolutionHint: dto.resolutionHint,
                  fileSizeBytes: dto.sizeBytes,
                  modifiedAt: modifiedUtc,
                  directPlay: true,
                  seasonNumber: season,
                  episodeNumber: number,
                );
                final patch = _buildSafeMetadataPatch(
                  seriesCanonicalId: effectiveSeriesId,
                  episodeKey: effectiveEpisodeKey,
                  title: dto.episodeTitle,
                  seasonNumber: season,
                  episodeNumber: number,
                );

                batchItems.add((item: itemRef, facts: facts, metadata: patch));
                final resolvedSeriesId = identityEngine.resolveSeries(
                  effectiveSeriesId,
                );
                batchAffected.add(resolvedSeriesId);
              }

              for (final series in newSeries) {
                checkCancelled();
                await tx.putSeries(series);
              }
              checkCancelled();
              await tx.applyScanBatch(
                LibraryScanBatch(
                  endpointId: endpoint.endpointId,
                  scanSessionId: scanSessionId,
                  items: batchItems,
                ),
              );
            });

            batchCount++;
            scannedFiles = event.scannedFiles;
            skippedUnchanged += batchSkipped;
            addedOrUpdated += event.entries.length - batchSkipped;
            if (batchAffected.isNotEmpty) {
              allAffectedSeries.addAll(batchAffected);
              _emitAffectedSeries(batchAffected.toList(growable: false));
            }
            _updateProgress(
              LocalLibraryScanProgress(
                isScanning: true,
                activeEndpointId: endpoint.endpointId,
                activeScanSessionId: scanSessionId,
                scannedFiles: scannedFiles,
                updatedFiles: addedOrUpdated,
                skippedUnchangedFiles: skippedUnchanged,
                discoveredDirs: event.scannedDirs,
                batchCount: batchCount,
              ),
            );
          case _ScanCompletedMsg():
            if (event.totalFiles > scannedFiles) {
              scannedFiles = event.totalFiles;
            }
            cancelled = event.cancelled || isCancelled();
            rootUnavailable = event.rootUnavailable;
            errorCode = event.errorCode;
        }
      }

      if (isCancelled()) {
        cancelled = true;
      }

      if (cancelled || rootUnavailable) {
        await _safeFinishScan(
          LibraryScanCompletion(
            endpointId: endpoint.endpointId,
            scanSessionId: scanSessionId,
            finishedAt: DateTime.now().toUtc(),
            complete: false,
            cancelled: cancelled,
          ),
        );
        return incompleteResult();
      }

      final missingAffected = <String>{};
      await transaction((tx) async {
        for (final ref in existingById.values) {
          if (seenProviderItemIds.contains(ref.providerItemId)) continue;
          final loc = ref.locator;
          if (loc != null && ownership.isDelegatedToOther(localPathKey(loc))) {
            await tx.removeSourceItem(ref.key);
            continue;
          }
          final prevFact = existingFacts[ref.key];
          if (prevFact == null ||
              prevFact.availability != SourceItemAvailability.missing) {
            markedMissing++;
            if (ref.seriesCanonicalId != null) {
              final resolvedId = identityEngine.resolveSeries(
                ref.seriesCanonicalId!,
              );
              missingAffected.add(resolvedId);
            }
          }
        }
        checkCancelled();
        await tx.finishScan(
          LibraryScanCompletion(
            endpointId: endpoint.endpointId,
            scanSessionId: scanSessionId,
            finishedAt: DateTime.now().toUtc(),
            complete: true,
            cancelled: false,
          ),
        );
      });

      if (missingAffected.isNotEmpty) {
        allAffectedSeries.addAll(missingAffected);
        _emitAffectedSeries(missingAffected.toList(growable: false));
      }

      return LocalScanResult(
        endpointId: endpoint.endpointId,
        scanSessionId: scanSessionId,
        completed: true,
        cancelled: false,
        scannedFiles: scannedFiles,
        addedOrUpdatedFiles: addedOrUpdated,
        skippedUnchangedFiles: skippedUnchanged,
        markedMissingFiles: markedMissing,
        affectedSeriesIds: List<String>.unmodifiable(allAffectedSeries),
      );
    } on _ScanCancelled {
      cancelled = true;
      markedMissing = 0;
      return incompleteResult();
    } finally {
      _activeJobsByEndpoint.remove(endpoint.endpointId);
      _updateProgress(
        LocalLibraryScanProgress(
          isScanning: _activeJobsByEndpoint.isNotEmpty,
          scannedFiles: scannedFiles,
          updatedFiles: addedOrUpdated,
          skippedUnchangedFiles: skippedUnchanged,
          missingMarkedFiles: markedMissing,
          batchCount: batchCount,
        ),
      );
    }
  }

  EpisodeMetadataPatch _buildSafeMetadataPatch({
    required String seriesCanonicalId,
    required String episodeKey,
    required String title,
    required int? seasonNumber,
    required int? episodeNumber,
  }) {
    try {
      return EpisodeMetadataPatch(
        seriesCanonicalId: seriesCanonicalId,
        episodeKey: episodeKey,
        title: title,
        seasonNumber: seasonNumber,
        episodeNumber: episodeNumber,
      );
    } on FormatException {
      return EpisodeMetadataPatch(
        seriesCanonicalId: seriesCanonicalId,
        episodeKey: episodeKey,
        title: episodeNumber != null ? '第 $episodeNumber 集' : '正片',
        seasonNumber: seasonNumber,
        episodeNumber: episodeNumber,
      );
    }
  }

  Future<void> _safeFinishScan(LibraryScanCompletion completion) async {
    try {
      await repository.catalogTransaction((tx) => tx.finishScan(completion));
    } on StateError {
      // Repository may already be closed during teardown.
    }
  }

  void _updateProgress(LocalLibraryScanProgress value) {
    if (!_disposed) {
      _progressNotifier.value = value;
    }
  }

  void _emitAffectedSeries(List<String> seriesIds) {
    if (!_disposed && !_affectedSeriesController.isClosed) {
      _affectedSeriesController.add(List<String>.unmodifiable(seriesIds));
    }
  }
}

// ---------------------------------------------------------------------------
// Resident Worker Isolate Protocol & Host
// ---------------------------------------------------------------------------

final class _ScanJobRequest {
  const _ScanJobRequest({
    required this.jobId,
    required this.rootPath,
    required this.excludedChildRootKeys,
    required this.extensions,
    required this.batchSize,
    required this.batchDelayMs,
  });

  final int jobId;
  final String rootPath;
  final List<String> excludedChildRootKeys;
  final List<String> extensions;
  final int batchSize;
  final int batchDelayMs;
}

final class _CancelJobRequest {
  const _CancelJobRequest(this.jobId);
  final int jobId;
}

final class _StopWorkerRequest {
  const _StopWorkerRequest();
}

final class _WorkerHandshake {
  const _WorkerHandshake(this.commandPort);
  final SendPort commandPort;
}

final class _ScannedFileDto {
  const _ScannedFileDto({
    required this.providerItemId,
    required this.locator,
    required this.sizeBytes,
    required this.modifiedMs,
    required this.seriesCanonicalId,
    required this.seriesDisplayTitle,
    required this.episodeKey,
    required this.episodeTitle,
    required this.isSpecial,
    this.seasonNumber,
    this.episodeNumber,
    this.resolutionHint,
    this.container,
  });

  final String providerItemId;
  final String locator;
  final int sizeBytes;
  final int modifiedMs;
  final String seriesCanonicalId;
  final String seriesDisplayTitle;
  final String episodeKey;
  final String episodeTitle;
  final bool isSpecial;
  final int? seasonNumber;
  final int? episodeNumber;
  final String? resolutionHint;
  final String? container;
}

sealed class _WorkerEvent {
  const _WorkerEvent(this.jobId);
  final int jobId;
}

final class _ScanBatchMsg extends _WorkerEvent {
  const _ScanBatchMsg(
    super.jobId,
    this.entries,
    this.scannedFiles,
    this.scannedDirs,
  );

  final List<_ScannedFileDto> entries;
  final int scannedFiles;
  final int scannedDirs;
}

final class _ScanCompletedMsg extends _WorkerEvent {
  const _ScanCompletedMsg(
    super.jobId, {
    required this.cancelled,
    required this.rootUnavailable,
    required this.totalFiles,
    required this.totalDirs,
    this.errorCode,
  });

  final bool cancelled;
  final bool rootUnavailable;
  final int totalFiles;
  final int totalDirs;
  final String? errorCode;
}

final class _WorkerStoppedAck {
  const _WorkerStoppedAck();
}

final class _LocalScanWorkerHost {
  ReceivePort? _receivePort;
  ReceivePort? _exitPort;
  ReceivePort? _errorPort;
  SendPort? _commandPort;
  Isolate? _isolate;
  Future<SendPort?>? _spawning;
  Completer<void>? _stopAck;
  final _jobControllers = <int, StreamController<_WorkerEvent>>{};
  int _generation = 0;
  int spawnCount = 0;
  bool _disposed = false;

  bool get isRunning => _commandPort != null && !_disposed;

  Stream<_WorkerEvent> runScanJob(
    _ScanJobRequest request, {
    required void Function() checkCancelled,
  }) async* {
    // The async generator starts after progress listeners have had a chance
    // to cancel, and before there is a controller for cancelJob to close.
    checkCancelled();
    final controller = StreamController<_WorkerEvent>();
    _jobControllers[request.jobId] = controller;
    final port = await _ensureWorker();
    if (controller.isClosed) {
      // Cancellation or worker loss while waiting for the handshake.
      yield* controller.stream;
      return;
    }
    if (port == null || _disposed) {
      _jobControllers.remove(request.jobId);
      yield _ScanCompletedMsg(
        request.jobId,
        cancelled: true,
        rootUnavailable: false,
        totalFiles: 0,
        totalDirs: 0,
        errorCode: 'worker_unavailable',
      );
      unawaited(controller.close());
      return;
    }
    port.send(request);
    yield* controller.stream;
  }

  void cancelJob(int jobId) {
    final controller = _jobControllers.remove(jobId);
    if (controller != null && !controller.isClosed) {
      _commandPort?.send(_CancelJobRequest(jobId));
      controller.add(
        _ScanCompletedMsg(
          jobId,
          cancelled: true,
          rootUnavailable: false,
          totalFiles: 0,
          totalDirs: 0,
        ),
      );
      unawaited(controller.close());
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    final port = _commandPort ?? await _spawning;
    if (port != null) {
      final ack = _stopAck ??= Completer<void>();
      try {
        port.send(const _StopWorkerRequest());
        await ack.future.timeout(const Duration(seconds: 2), onTimeout: () {});
      } catch (_) {}
    }
    _cleanup();
  }

  Future<SendPort?> _ensureWorker() {
    if (_disposed) return Future<SendPort?>.value(null);
    if (_commandPort != null) return Future<SendPort?>.value(_commandPort);
    if (_spawning != null) return _spawning!;
    final future = _spawn();
    _spawning = future;
    return future.whenComplete(() {
      if (identical(_spawning, future)) _spawning = null;
    });
  }

  Future<SendPort?> _spawn() async {
    final gen = ++_generation;
    final receivePort = ReceivePort();
    final exitPort = ReceivePort();
    final errorPort = ReceivePort();
    final handshake = Completer<SendPort?>();

    _receivePort = receivePort;
    _exitPort = exitPort;
    _errorPort = errorPort;

    receivePort.listen((Object? message) {
      if (gen != _generation) return;
      if (message is _WorkerHandshake) {
        if (!handshake.isCompleted) handshake.complete(message.commandPort);
      } else if (message is _WorkerStoppedAck) {
        if (_stopAck != null && !_stopAck!.isCompleted) _stopAck!.complete();
      } else if (message is _WorkerEvent) {
        final controller = _jobControllers[message.jobId];
        if (controller != null && !controller.isClosed) {
          controller.add(message);
          if (message is _ScanCompletedMsg) {
            _jobControllers.remove(message.jobId);
            unawaited(controller.close());
          }
        }
      }
    });

    void handleLost() {
      if (!handshake.isCompleted) handshake.complete(null);
      if (_stopAck != null && !_stopAck!.isCompleted) _stopAck!.complete();
      if (gen == _generation) _cleanup();
    }

    exitPort.listen((_) => handleLost());
    errorPort.listen((_) => handleLost());

    try {
      final isolate = await Isolate.spawn<SendPort>(
        _workerMain,
        receivePort.sendPort,
        onExit: exitPort.sendPort,
        onError: errorPort.sendPort,
        errorsAreFatal: true,
        debugName: 'vela_local_library_scanner',
      );
      if (gen != _generation || _disposed) {
        isolate.kill(priority: Isolate.immediate);
        return null;
      }
      _isolate = isolate;
      spawnCount++;
      final port = await handshake.future.timeout(
        const Duration(seconds: 6),
        onTimeout: () => null,
      );
      if (port == null || gen != _generation || _disposed) {
        if (gen == _generation) _cleanup();
        return null;
      }
      _commandPort = port;
      return port;
    } catch (_) {
      if (gen == _generation) _cleanup();
      return null;
    }
  }

  void _cleanup() {
    _generation++;
    _commandPort = null;
    for (final entry in _jobControllers.entries.toList(growable: false)) {
      if (!entry.value.isClosed) {
        entry.value.add(
          _ScanCompletedMsg(
            entry.key,
            cancelled: true,
            rootUnavailable: false,
            totalFiles: 0,
            totalDirs: 0,
            errorCode: 'worker_exited',
          ),
        );
        unawaited(entry.value.close());
      }
    }
    _jobControllers.clear();
    _receivePort?.close();
    _receivePort = null;
    _exitPort?.close();
    _exitPort = null;
    _errorPort?.close();
    _errorPort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
  }

  @pragma('vm:entry-point')
  static void _workerMain(SendPort replyPort) {
    final commandPort = ReceivePort();
    replyPort.send(_WorkerHandshake(commandPort.sendPort));
    final cancelledJobs = <int>{};
    Future<void> jobChain = Future<void>.value();

    commandPort.listen((Object? message) {
      switch (message) {
        case _CancelJobRequest():
          cancelledJobs.add(message.jobId);
        case _StopWorkerRequest():
          jobChain = jobChain.whenComplete(() {
            replyPort.send(const _WorkerStoppedAck());
            commandPort.close();
            Isolate.exit();
          });
        case _ScanJobRequest():
          jobChain = jobChain.then(
            (_) => _executeScanJob(message, replyPort, cancelledJobs),
          );
      }
    });
  }

  static Future<void> _executeScanJob(
    _ScanJobRequest req,
    SendPort replyPort,
    Set<int> cancelledJobs,
  ) async {
    bool isCancelled() => cancelledJobs.contains(req.jobId);

    if (isCancelled()) {
      cancelledJobs.remove(req.jobId);
      replyPort.send(
        _ScanCompletedMsg(
          req.jobId,
          cancelled: true,
          rootUnavailable: false,
          totalFiles: 0,
          totalDirs: 0,
        ),
      );
      return;
    }

    final rootPath = req.rootPath;
    final FileSystemEntityType rootType;
    try {
      rootType = FileSystemEntity.typeSync(rootPath, followLinks: false);
    } on FileSystemException {
      replyPort.send(
        _ScanCompletedMsg(
          req.jobId,
          cancelled: false,
          rootUnavailable: true,
          totalFiles: 0,
          totalDirs: 0,
          errorCode: 'root_stat_failed',
        ),
      );
      return;
    }

    if (rootType != FileSystemEntityType.directory) {
      replyPort.send(
        _ScanCompletedMsg(
          req.jobId,
          cancelled: false,
          rootUnavailable: true,
          totalFiles: 0,
          totalDirs: 0,
          errorCode:
              rootType == FileSystemEntityType.link
                  ? 'root_is_link'
                  : 'root_missing',
        ),
      );
      return;
    }

    final rootKey = localPathKey(rootPath);
    final classifier = LocalMediaClassifier.forRoot(rootPath);
    final extSet = req.extensions.toSet();
    final visitedDirKeys = <String>{rootKey};
    final visitedCanonicalDirs = <String>{_canonicalDirKey(rootPath, rootKey)};
    final seenFileKeys = <String>{};
    final queue = Queue<({Directory dir, bool isRoot})>()
      ..add((dir: Directory(rootPath), isRoot: true));

    final batch = <_ScannedFileDto>[];
    var totalFiles = 0;
    var totalDirs = 0;
    var entriesSinceYield = 0;

    Future<void> flushBatch() async {
      if (batch.isEmpty) return;
      replyPort.send(
        _ScanBatchMsg(
          req.jobId,
          List<_ScannedFileDto>.unmodifiable(batch),
          totalFiles,
          totalDirs,
        ),
      );
      batch.clear();
      if (req.batchDelayMs > 0) {
        await Future<void>.delayed(Duration(milliseconds: req.batchDelayMs));
      }
    }

    while (queue.isNotEmpty) {
      if (isCancelled()) break;
      final current = queue.removeFirst();
      totalDirs++;

      try {
        await for (final entity in current.dir.list(followLinks: false)) {
          if ((++entriesSinceYield & 63) == 0) {
            await Future<void>.delayed(Duration.zero);
          }
          if (isCancelled()) break;

          if (entity is Link) continue;
          final FileSystemEntityType entityType;
          try {
            entityType = FileSystemEntity.typeSync(
              entity.path,
              followLinks: false,
            );
          } on FileSystemException {
            continue;
          }
          if (entityType == FileSystemEntityType.link ||
              entityType == FileSystemEntityType.notFound) {
            continue;
          }

          if (entityType == FileSystemEntityType.directory) {
            final dirKey = localPathKey(entity.path);
            if (_isExcluded(dirKey, req.excludedChildRootKeys)) continue;
            final canonical = _canonicalDirKey(entity.path, dirKey);
            if (!visitedDirKeys.add(dirKey) ||
                !visitedCanonicalDirs.add(canonical)) {
              continue;
            }
            queue.add((dir: Directory(entity.path), isRoot: false));
            continue;
          }

          if (entityType != FileSystemEntityType.file) continue;
          final ext = p.extension(entity.path).toLowerCase();
          if (!extSet.contains(ext)) continue;

          final fileKey = localPathKey(entity.path);
          if (_isExcluded(fileKey, req.excludedChildRootKeys)) continue;
          if (!seenFileKeys.add(fileKey)) continue;

          final FileStat stat;
          try {
            stat = File(entity.path).statSync();
          } on FileSystemException {
            continue;
          }
          if (stat.type != FileSystemEntityType.file) continue;

          final classified = classifier.classifyFile(entity.path);
          totalFiles++;
          batch.add(
            _ScannedFileDto(
              providerItemId: classified.providerItemId,
              locator: classified.locator,
              sizeBytes: stat.size,
              modifiedMs: stat.modified.toUtc().millisecondsSinceEpoch,
              seriesCanonicalId: classified.seriesCanonicalId,
              seriesDisplayTitle: classified.seriesDisplayTitle,
              episodeKey: classified.episodeKey,
              episodeTitle: classified.episodeTitle,
              isSpecial: classified.isSpecial,
              seasonNumber: classified.seasonNumber,
              episodeNumber: classified.episodeNumber,
              resolutionHint: classified.resolutionHint,
              container: classified.container,
            ),
          );

          if (batch.length >= req.batchSize) {
            await flushBatch();
          }
        }
      } on FileSystemException {
        if (current.isRoot) {
          cancelledJobs.remove(req.jobId);
          replyPort.send(
            _ScanCompletedMsg(
              req.jobId,
              cancelled: false,
              rootUnavailable: true,
              totalFiles: 0,
              totalDirs: totalDirs,
              errorCode: 'root_unreadable',
            ),
          );
          return;
        }
      }
    }

    if (isCancelled()) {
      batch.clear();
      cancelledJobs.remove(req.jobId);
      replyPort.send(
        _ScanCompletedMsg(
          req.jobId,
          cancelled: true,
          rootUnavailable: false,
          totalFiles: totalFiles,
          totalDirs: totalDirs,
        ),
      );
      return;
    }

    await flushBatch();
    cancelledJobs.remove(req.jobId);
    replyPort.send(
      _ScanCompletedMsg(
        req.jobId,
        cancelled: false,
        rootUnavailable: false,
        totalFiles: totalFiles,
        totalDirs: totalDirs,
      ),
    );
  }

  static bool _isExcluded(String key, List<String> excludedRootKeys) {
    for (final excluded in excludedRootKeys) {
      if (isSameOrSubPathKey(key, excluded)) return true;
    }
    return false;
  }

  static String _canonicalDirKey(String path, String fallbackKey) {
    try {
      return localPathKey(Directory(path).resolveSymbolicLinksSync());
    } on FileSystemException {
      return fallbackKey;
    }
  }
}
