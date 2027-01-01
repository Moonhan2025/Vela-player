import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../danmaku_parser.dart';
import '../danmu_api_sidecar_client.dart';
import 'archive_refresh.dart';
import 'archive_restore.dart';
import 'archive_storage.dart';
import 'pipeline_models.dart';

import 'source_and_personal.dart';
import 'timeline_engine.dart';

mixin EpisodeLoader on SourceAndPersonal, ArchiveRefresh {
  late final Duration _offlineArchiveTtl;
  late final List<String> Function()? _expectedExternalSourceIdsProvider;

  Duration? _firstTimelinePublishedDuration;

  Duration? get firstTimelinePublishedDuration => _firstTimelinePublishedDuration;

  Iterable<String>? _pendingExpectedSourceIds;

  /// Primes the logical media identity and expected external source IDs for the
  /// upcoming [loadLocalOnly] / [loadForEpisode] call without changing their
  /// backward-compatible method signatures.
  void prepareEpisodeContext({
    DanmakuEpisodeBinding? Function()? bindingForRestore,
    int? subjectId,
    int? releaseYear,
    DateTime? calibratedAt,
    DanmakuBindingKey? personalKey,
    String? mediaCanonicalId,
    Iterable<String>? expectedSourceIds,
  }) {
    prepareBinding(bindingForRestore, subjectId, releaseYear, calibratedAt);
    primePersonalKey(personalKey);

    pendingMediaCanonicalId = mediaCanonicalId;
    _pendingExpectedSourceIds = expectedSourceIds;
  }

  @override
  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
    String? fileNameForMatch,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    Duration? mediaDuration,
    bool querySidecarApi = true,
    DanmuSearchContext? context,
  }) => loadEpisodeWithArchive(
    episodeKey: episodeKey,
    localSidecarPath: localSidecarPath,
    mediaTitle: mediaTitle,
    episodeNumber: episodeNumber,
    heatmapSegments: heatmapSegments,
    fileNameForMatch: fileNameForMatch,
    fileHash16Mb: fileHash16Mb,
    fileSizeBytes: fileSizeBytes,
    mediaDuration: mediaDuration,
    querySidecarApi: querySidecarApi,
    context: context,
  );

  /// Archive-aware variant of [loadForEpisode] that accepts explicit
  /// [mediaCanonicalId] and [expectedSourceIds].
  Future<DanmakuLoadResult> loadEpisodeWithArchive({
    required String episodeKey,
    String? mediaCanonicalId,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
    String? fileNameForMatch,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    Duration? mediaDuration,
    bool querySidecarApi = true,
    DanmuSearchContext? context,
    Iterable<String>? expectedSourceIds,
  }) async {
    final stopwatch = Stopwatch()..start();
    sidecarClient?.cancelDirectRequests();
    final fence = beginLoad();
    final revision = episodeRevision;
    final primedCanonicalId = pendingMediaCanonicalId;
    final primedExpected = _pendingExpectedSourceIds;
    pendingMediaCanonicalId = null;
    _pendingExpectedSourceIds = null;
    final effectiveCanonicalId = normalizeCanonicalId(
      mediaCanonicalId ?? primedCanonicalId,
      episodeKey,
    );
    final restore = await _loadEpisodeFiles(
      revision,
      fence,
      episodeKey,
      effectiveCanonicalId,
      localSidecarPath,
      heatmapSegments,
      mediaDuration,
      expectedSourceIds: expectedSourceIds ?? primedExpected,
    );
    if (!isCurrentLoad(revision, fence)) return discardedLoad(episodeKey);

    await rebuildMergedTimeline();
    if (!isCurrentLoad(revision, fence)) return discardedLoad(episodeKey);
    emitSources();
    _firstTimelinePublishedDuration = stopwatch.elapsed;
    scheduleTouchRestored(restore.touchTargets);

    final decision = restore.decision;
    if (querySidecarApi && decision.needsFirstScreenRemote && canQuerySidecar) {
      await refreshArchiveSources(
        sourceIds: decision.missingEnabledSourceIds,
        isOpportunistic: false,
        fence: fence,
        episodeKey: episodeKey,
        mediaCanonicalId: effectiveCanonicalId,
        fileName: fileNameForMatch ?? mediaTitle ?? episodeKey,
        fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes,
        mediaTitle: mediaTitle,
        episodeNumber: episodeNumber,
        context: context,
        allowSidecarWakeup: true,
      );
      if (isCurrentLoad(revision, fence) &&
          decision.staleSourceIds.isNotEmpty &&
          canQuerySidecar &&
          sidecarClient?.isManagedRunning == true) {
        unawaited(
          refreshArchiveSources(
            sourceIds: decision.staleSourceIds,
            isOpportunistic: true,
            fence: fence,
            episodeKey: episodeKey,
            mediaCanonicalId: effectiveCanonicalId,
            fileName: fileNameForMatch ?? mediaTitle ?? episodeKey,
            fileHash16Mb: fileHash16Mb,
            fileSizeBytes: fileSizeBytes,
            mediaTitle: mediaTitle,
            episodeNumber: episodeNumber,
            context: context,
            allowSidecarWakeup: false,
          ),
        );
      }
    } else if (querySidecarApi && decision.shouldOpportunisticallyRefresh && canQuerySidecar) {
      unawaited(
        refreshArchiveSources(
          sourceIds: decision.staleSourceIds,
          isOpportunistic: true,
          fence: fence,
          episodeKey: episodeKey,
          mediaCanonicalId: effectiveCanonicalId,
          fileName: fileNameForMatch ?? mediaTitle ?? episodeKey,
          fileHash16Mb: fileHash16Mb,
          fileSizeBytes: fileSizeBytes,
          mediaTitle: mediaTitle,
          episodeNumber: episodeNumber,
          context: context,
          allowSidecarWakeup: false,
        ),
      );
    }

    if (!isCurrentLoad(revision, fence)) return discardedLoad(episodeKey);

    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: currentSources,
      totalMergedCount: totalMergedCount,
      densityBuckets: currentDensityBuckets,
    );
  }

  /// Phase 1 of progressive loading: restores local user comments, adjacent
  /// `.xml` / `.json` sidecar, and healthy offline archives in one batch with
  /// zero network I/O and a single timeline rebuild.
  Future<DanmakuLoadResult> loadLocalOnly({
    required String episodeKey,
    String? localSidecarPath,
    int heatmapSegments = 120,
    Duration? mediaDuration,
  }) => loadLocalWithArchive(
    episodeKey: episodeKey,
    localSidecarPath: localSidecarPath,
    heatmapSegments: heatmapSegments,
    mediaDuration: mediaDuration,
  );

  /// Archive-aware Phase 1 loader accepting explicit [mediaCanonicalId] and
  /// [expectedSourceIds].
  Future<DanmakuLoadResult> loadLocalWithArchive({
    required String episodeKey,
    String? mediaCanonicalId,
    String? localSidecarPath,
    int heatmapSegments = 120,
    Duration? mediaDuration,
    Iterable<String>? expectedSourceIds,
  }) async {
    final stopwatch = Stopwatch()..start();
    sidecarClient?.cancelDirectRequests();
    final fence = beginLoad();
    final revision = episodeRevision;
    final primedCanonicalId = pendingMediaCanonicalId;
    final primedExpected = _pendingExpectedSourceIds;
    pendingMediaCanonicalId = null;
    _pendingExpectedSourceIds = null;
    final effectiveCanonicalId = normalizeCanonicalId(
      mediaCanonicalId ?? primedCanonicalId,
      episodeKey,
    );
    final restore = await _loadEpisodeFiles(
      revision,
      fence,
      episodeKey,
      effectiveCanonicalId,
      localSidecarPath,
      heatmapSegments,
      mediaDuration,
      expectedSourceIds: expectedSourceIds ?? primedExpected,
    );
    if (!isCurrentLoad(revision, fence)) return discardedLoad(episodeKey);
    await rebuildMergedTimeline();
    if (!isCurrentLoad(revision, fence)) return discardedLoad(episodeKey);
    emitSources();
    _firstTimelinePublishedDuration = stopwatch.elapsed;
    scheduleTouchRestored(restore.touchTargets);

    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: currentSources,
      totalMergedCount: totalMergedCount,
      densityBuckets: currentDensityBuckets,
    );
  }

  Future<
    ({
      OfflineArchiveRestoreDecision decision,
      List<({DanmakuBindingKey episode, String sourceId})> touchTargets,
    })
  >
  _loadEpisodeFiles(
    int revision,
    DanmakuVersionFence fence,
    String episodeKey,
    String mediaCanonicalId,
    String? localSidecarPath,
    int heatmapSegments,
    Duration? mediaDuration, {
    Iterable<String>? expectedSourceIds,
  }) async {
    final bindingKey = DanmakuBindingKey(
      mediaCanonicalId: mediaCanonicalId,
      episodeKey: episodeKey,
    );
    OfflineArchiveRestoreDecision emptyDecision() => OfflineArchiveRestoreDecision(
      status: OfflineArchiveRestoreStatus.missOrCorrupted,
      bindingKey: bindingKey,
      restoredSourceIds: const <String>{},
      freshSourceIds: const <String>{},
      staleSourceIds: const <String>{},
      missingEnabledSourceIds: const <String>{},
      corruptedSourceIds: const <String>{},
      disabledSourceIds: const <String>{},
      needsFirstScreenRemote: false,
      shouldOpportunisticallyRefresh: false,
    );

    if (disposed) {
      return (
        decision: emptyDecision(),
        touchTargets: const <({DanmakuBindingKey episode, String sourceId})>[],
      );
    }

    if (changesPersonalKey(bindingKey)) clearTimeline();
    clearSources();
    selectEpisode(episodeKey, mediaCanonicalId);
    resetArchiveSession();
    resetDecision();
    _firstTimelinePublishedDuration = null;
    this.heatmapSegments = heatmapSegments;
    resetMatch();

    if (mediaDuration != null && mediaDuration > Duration.zero) {
      this.mediaDuration = mediaDuration;
    }

    // Legacy archive aliases must never select the personal namespace.
    final personal = takePersonalKey(bindingKey);
    final writes = personalWrites;
    if (writes != null) await writes;
    final anonymousOrdinal =
        personal.mediaCanonicalId == personal.episodeKey &&
        RegExp(r'^s[0-9]+e[0-9]+$', caseSensitive: false).hasMatch(personal.episodeKey);
    if (!anonymousOrdinal && isCurrentEpisode(revision)) {
      final result = await loadUserDanmakuFile(personal, revision);
      if (isCurrentEpisode(revision)) commitPersonalRead(result);
    }

    if (!isCurrentLoad(revision, fence)) {
      return (
        decision: emptyDecision(),
        touchTargets: const <({DanmakuBindingKey episode, String sourceId})>[],
      );
    }

    // 2. Load adjacent `.xml` / `.json` sidecar if present.
    if (localSidecarPath != null && localSidecarPath.isNotEmpty) {
      await _loadLocalFileSource(
        localSidecarPath,
        revision: revision,
        fence: fence,
        sourceId: 'local_sidecar',
        providerName: '本地弹幕文件',
      );
      if (!isCurrentLoad(revision, fence)) {
        return (
          decision: emptyDecision(),
          touchTargets: const <({DanmakuBindingKey episode, String sourceId})>[],
        );
      }
    }

    // 3. Batch-restore offline archive entries before any network decision.
    final archive = offlineArchive;
    final restoredIds = <String>{};
    final freshIds = <String>{};
    final staleIds = <String>{};
    final corruptedIds = <String>{};
    final disabledIds = <String>{};
    final touchTargets = <({DanmakuBindingKey episode, String sourceId})>[];

    if (archive != null && bindingKey.isValid && mediaCanonicalId.isNotEmpty) {
      final entries = await safeListArchive(archive, bindingKey);
      if (!isCurrentLoad(revision, fence)) {
        return (
          decision: emptyDecision(),
          touchTargets: const <({DanmakuBindingKey episode, String sourceId})>[],
        );
      }
      final now = clock();
      // Validate a supplement against the restored primary, regardless of
      // the order returned by the index (including LRU order).
      for (final entry in [
        ...entries.where((e) => e.sourceId != pipelineSupplementalSourceId),
        ...entries.where((e) => e.sourceId == pipelineSupplementalSourceId),
      ]) {
        if (entry.sourceId == pipelineSupplementalSourceId &&
            (primaryFingerprint == null || entry.bindingFingerprint != primaryFingerprint)) {
          continue;
        }
        if (!isSourceEnabled(entry.sourceId)) {
          disabledIds.add(entry.sourceId);
          continue;
        }
        final decoded = await readAndDecodeArchiveEntry(archive, entry);
        if (!isCurrentLoad(revision, fence)) {
          return (
            decision: emptyDecision(),
            touchTargets: const <({DanmakuBindingKey episode, String sourceId})>[],
          );
        }
        if (decoded == null || decoded.comments.isEmpty) {
          corruptedIds.add(entry.sourceId);
          continue;
        }
        if (!validPrimary(entry, decoded)) continue;
        applyRestoredArchiveBucket(entry, decoded);
        restoredIds.add(entry.sourceId);

        rememberEntry(entry);

        touchTargets.add((episode: bindingKey, sourceId: entry.sourceId));
        if (entry.isStaleAt(now, ttl: _offlineArchiveTtl)) {
          staleIds.add(entry.sourceId);
        } else {
          freshIds.add(entry.sourceId);
        }
      }
    } else {
      restoreCachedRemote(bindingKey, revision, fence);
    }

    final expectedAll = _resolveExpectedExternalSourceIds(expectedSourceIds);
    final expectedEnabled = <String>{};
    for (final id in expectedAll) {
      if (isSourceEnabled(id)) {
        expectedEnabled.add(id);
      } else {
        disabledIds.add(id);
      }
    }

    final decision = decideRestore(
      bindingKey: bindingKey,
      restoredIds: restoredIds,
      freshIds: freshIds,
      staleIds: staleIds,
      corruptedIds: corruptedIds,
      disabledIds: disabledIds,
      expectedEnabled: expectedEnabled,
      canRemote: canQuerySidecar,
      managedRunning: sidecarClient?.isManagedRunning == true,
    );

    return (decision: decision, touchTargets: touchTargets);
  }

  Set<String> _resolveExpectedExternalSourceIds(Iterable<String>? expectedSourceIds) {
    if (expectedSourceIds != null) {
      return <String>{
        for (final id in expectedSourceIds)
          if (id.trim().isNotEmpty) id.trim(),
      };
    }
    final provider = _expectedExternalSourceIdsProvider;
    if (provider != null) {
      return <String>{
        for (final id in provider())
          if (id.trim().isNotEmpty) id.trim(),
      };
    }
    if (canQuerySidecar || hasSidecarClient || hasSourceState('danmu_api')) {
      return const <String>{'danmu_api'};
    }
    return const <String>{};
  }

  /// Attaches an arbitrary local `.xml` or `.json` danmaku file on top of
  /// currently loaded sources (e.g. via drag-and-drop or manual import).
  Future<DanmakuSourceInfo?> attachLocalDanmakuFile(String filePath) async {
    final revision = episodeRevision;
    final fence = currentFence;
    final sourceId = 'file_${p.basename(filePath)}_${filePath.hashCode.abs()}';
    await _loadLocalFileSource(
      filePath,
      revision: revision,
      fence: fence,
      sourceId: sourceId,
      providerName: '导入弹幕',
    );
    if (!isCurrentLoad(revision, fence)) return null;
    await rebuildMergedTimeline();
    if (!isCurrentLoad(revision, fence)) return null;
    emitSources();
    return source(sourceId)?.info;
  }

  Future<void> _loadLocalFileSource(
    String filePath, {
    required int revision,
    required DanmakuVersionFence fence,
    required String sourceId,
    required String providerName,
  }) async {
    final file = File(filePath);
    try {
      if (!isCurrentLoad(revision, fence)) return;
      final bytes = await file.readAsBytes();
      if (!isCurrentLoad(revision, fence)) return;
      final parsed = await DanmakuParser.parseBytes(
        bytes,
        sourceId: sourceId,
        xml: p.extension(filePath).toLowerCase() != '.json',
      );
      if (!isCurrentLoad(revision, fence) || parsed.isEmpty) return;

      installLocalSource(sourceId, providerName, p.basename(filePath), parsed);
    } catch (_) {
      // A missing or malformed local file must not block other sources.
    }
  }
}

extension EpisodeAccess on EpisodeLoader {
  void configureLoader(Duration ttl, List<String> Function()? expectedIds) {
    _offlineArchiveTtl = ttl;
    _expectedExternalSourceIdsProvider = expectedIds;
  }

  void resetEpisode() {
    resetPersonalKeys();
    selectEpisode(null, null);
    resetArchiveSession();
    resetDecision();
    _firstTimelinePublishedDuration = null;
  }
}
