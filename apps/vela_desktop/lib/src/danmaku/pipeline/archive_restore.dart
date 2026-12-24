import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../danmu_api_sidecar_client.dart';
import '../danmu_search_terms.dart';
import 'archive_storage.dart';
import 'pipeline_models.dart';
import 'timeline_engine.dart';

/// 5-state SWR decision produced after inspecting offline archives.
enum OfflineArchiveRestoreStatus {
  freshComplete,
  staleComplete,
  partial,
  missOrCorrupted,
  allSourcesDisabled,
}

/// Summary of Phase 1 offline archive restoration for an episode.
@immutable
final class OfflineArchiveRestoreDecision {
  const OfflineArchiveRestoreDecision({
    required this.status,
    required this.bindingKey,
    required this.restoredSourceIds,
    required this.freshSourceIds,
    required this.staleSourceIds,
    required this.missingEnabledSourceIds,
    required this.corruptedSourceIds,
    required this.disabledSourceIds,
    required this.needsFirstScreenRemote,
    required this.shouldOpportunisticallyRefresh,
  });

  final OfflineArchiveRestoreStatus status;
  final DanmakuBindingKey bindingKey;
  final Set<String> restoredSourceIds;
  final Set<String> freshSourceIds;
  final Set<String> staleSourceIds;
  final Set<String> missingEnabledSourceIds;
  final Set<String> corruptedSourceIds;
  final Set<String> disabledSourceIds;
  final bool needsFirstScreenRemote;
  final bool shouldOpportunisticallyRefresh;
}

/// Keeps a single primary identity and its associated supplemental pool.
mixin ArchiveRestore on TimelineEngine, ArchiveStorage {
  int? _lastMatchedEpisodeId;
  String _lastMatchedLabel = '';
  String _lastMatchedServerUrl = '';
  String _lastMatchedServerLabel = '';
  int? _lastMatchedBangumiId;
  String? _lastMatchedBangumiTitle;
  DanmakuEpisodeBinding? Function()? _bindingForRestore;
  int? _subjectId;
  int? _releaseYear;
  DateTime? _calibratedAt;
  bool _trustedPrimary = true;
  OfflineArchiveRestoreDecision? _lastRestoreDecision;
  ({DanmakuBindingKey key, DanmuMatchFetchResult result})? _cachedRemote;

  /// Episode id resolved by the last automatic sidecar match, if any. Used to
  /// drive the classic mpv-OSD renderer with an already-verified identity.
  int? get lastMatchedEpisodeId => _lastMatchedEpisodeId;

  String get lastMatchedLabel => _lastMatchedLabel;

  /// Endpoint that owns [lastMatchedEpisodeId]; required to re-fetch or to
  /// drive the classic mpv renderer.
  String get lastMatchedServerUrl => _lastMatchedServerUrl;

  String get lastMatchedServerLabel => _lastMatchedServerLabel;

  int? get lastMatchedBangumiId => _lastMatchedBangumiId;

  String? get lastMatchedBangumiTitle => _lastMatchedBangumiTitle;

  OfflineArchiveRestoreDecision? get lastRestoreDecision => _lastRestoreDecision;

  Future<void> invalidateRemoteArchives({
    required Set<DanmakuBindingKey> keys,
    required bool Function(DanmakuBindingKey) includes,
    required bool Function(DanmakuBindingKey) protected,
    bool includeManual = false,
  }) async {
    final archive = offlineArchive;
    final active = DanmakuBindingKey(
      mediaCanonicalId: activeMediaCanonicalId ?? '',
      episodeKey: activeEpisodeKey ?? '',
    );
    bool selected(DanmakuBindingKey key) =>
        (keys.contains(key) || includes(key)) && !protected(key);
    final cached = _cachedRemote;
    final cachedSelected = cached != null && selected(cached.key);
    if (cachedSelected) _cachedRemote = null;
    if ((selected(active) || (!active.isValid && cachedSelected)) &&
        source('danmu_api')?.platformId == null) {
      removeSource('danmu_api');
      removeSource(pipelineSupplementalSourceId);
      forgetEntry('danmu_api');
      forgetEntry(pipelineSupplementalSourceId);
      _lastMatchedEpisodeId = null;
      _lastMatchedBangumiId = null;
      _lastMatchedBangumiTitle = null;
      _lastRestoreDecision = null;
      await rebuildMergedTimeline();
      emitSources();
    }
    if (archive == null) return;
    // An install already inside the archive's write lock must finish first.
    await waitForWrites();
    final entries = archive is OfflineDanmakuArchiveManagement
        ? await archive.listAllEntries()
        : [
            for (final key in {...keys, if (active.isValid) active})
              if (selected(key)) ...await archive.list(key),
          ];
    final keep = {
      for (final entry in entries)
        if (entry.sourceId == 'danmu_api' &&
            (entry.providerKey.isNotEmpty ||
                (!includeManual && entry.bindingFingerprint == 'manual')))
          entry.episode,
    };
    for (final entry in entries) {
      if ((entry.sourceId == 'danmu_api' || entry.sourceId == pipelineSupplementalSourceId) &&
          !keep.contains(entry.episode) &&
          selected(entry.episode)) {
        await archive.remove(entry.episode, entry.sourceId);
      }
    }
  }

  DanmuMatchFetchResult? get activeRemotePool {
    final primary = source('danmu_api');
    if (primary == null || !primary.info.enabled || primaryFingerprint == null) {
      return null;
    }
    return DanmuMatchFetchResult(
      trusted: _trustedPrimary,
      label: _lastMatchedLabel,
      episodeId: _lastMatchedEpisodeId!,
      comments: List.unmodifiable(primary.rawComments),
      serverUrl: _lastMatchedServerUrl,
      serverLabel: _lastMatchedServerLabel,
      bangumiId: _lastMatchedBangumiId,
      bangumiTitle: _lastMatchedBangumiTitle,
    );
  }

  /// Attach a second verified episode match without changing the binding.
  /// True includes candidates that require explicit user opt-in.
  Future<bool> applySupplementalComments({
    required String episodeKey,
    required DanmuMatchFetchResult result,
    required DanmakuVersionFence expectedFence,
  }) async {
    final fingerprint = primaryFingerprint;
    final previous = source(pipelineSupplementalSourceId);
    if (!matchesFence(expectedFence) ||
        activeEpisodeKey != episodeKey ||
        fingerprint == null ||
        source('danmu_api')?.info.enabled != true ||
        result.episodeId <= 0 ||
        result.serverUrl.trim().isEmpty ||
        (result.serverUrl == _lastMatchedServerUrl && result.episodeId == _lastMatchedEpisodeId) ||
        result.comments.isEmpty ||
        (previous != null &&
            (previous.info.enabled ||
                previous.manualEnabled != null ||
                previous.manualOffsetMs != null ||
                previous.rawComments.length >= result.comments.length))) {
      return false;
    }
    // Different endpoints may emit identical local IDs.
    final comments = [
      for (final c in result.comments)
        DanmakuComment(
          id: '$pipelineSupplementalSourceId:${c.id}',
          sourceId: pipelineSupplementalSourceId,
          timestamp: c.timestamp,
          text: c.text,
          mode: c.mode,
          colorArgb: c.colorArgb,
          fontSize: c.fontSize,
          isSelf: c.isSelf,
        ),
    ];
    await applyRemoteArchiveComments(
      episodeKey: episodeKey,
      expectedFence: expectedFence,
      sourceId: pipelineSupplementalSourceId,
      persistToArchive: _trustedPrimary,
      canonicalTargetKey: fingerprint,
      comments: comments,
      label: result.label,
      serverUrl: result.serverUrl,
      serverLabel: result.serverLabel,
      episodeId: result.episodeId,
      bangumiId: result.bangumiId,
      bangumiTitle: result.bangumiTitle,
    );
    return matchesFence(expectedFence) && fingerprint == primaryFingerprint;
  }

  /// Phase 2 of progressive loading: merges a remote comment pool into the
  /// timeline that phase 1 already published.
  ///
  /// Only the `danmu_api` source bucket is replaced; local sources stay
  /// untouched. `timelineRevision` still increments exactly once through
  /// [this.rebuildMergedTimeline], which is what `DanmakuCanvasOverlay` relies on
  /// to sync incrementally instead of rebuilding its painter.
  Future<DanmakuLoadResult> applyRemoteComments({
    required String episodeKey,
    required List<DanmakuComment> comments,
    required String label,
    required String serverUrl,
    required String serverLabel,
    int? episodeId,
    int? bangumiId,
    String? bangumiTitle,
    String sourceId = 'danmu_api',
  }) => applyRemoteArchiveComments(
    episodeKey: episodeKey,
    comments: comments,
    label: label,
    serverUrl: serverUrl,
    serverLabel: serverLabel,
    episodeId: episodeId,
    bangumiId: bangumiId,
    bangumiTitle: bangumiTitle,
    sourceId: sourceId,
  );

  /// Fenced and archive-persisting variant of [applyRemoteComments].
  Future<DanmakuLoadResult> applyRemoteArchiveComments({
    required String episodeKey,
    required List<DanmakuComment> comments,
    required String label,
    required String serverUrl,
    required String serverLabel,
    int? episodeId,
    int? bangumiId,
    String? bangumiTitle,
    String sourceId = 'danmu_api',
    String? mediaCanonicalId,
    DanmakuVersionFence? expectedFence,
    String? platformId,
    String? canonicalTargetKey,
    bool persistToArchive = true,
    bool manualBinding = false,
  }) async {
    if (disposed) return discardedLoad(episodeKey);
    if (expectedFence != null && !matchesFence(expectedFence)) {
      return discardedLoad(episodeKey);
    }
    if (comments.isNotEmpty) {
      final effectiveCanonicalId = normalizeCanonicalId(
        mediaCanonicalId ?? activeMediaCanonicalId,
        episodeKey,
      );
      if (!isSourceEnabled(sourceId)) {
        return discardedLoad(episodeKey);
      }
      final primaryChanged =
          sourceId == 'danmu_api' &&
          hasSource('danmu_api') &&
          (episodeId != _lastMatchedEpisodeId || serverUrl != _lastMatchedServerUrl);
      if (primaryChanged || (manualBinding && expectedFence == null)) {
        // Reject supplementary work started for the previous primary.
        advanceBindingRevision();
      }
      final fence = currentFence;
      final resetSupplement =
          sourceId == 'danmu_api' &&
          (manualBinding || (primaryChanged && hasSource(pipelineSupplementalSourceId)));
      if (resetSupplement) {
        removeSource(pipelineSupplementalSourceId);
        forgetEntry(pipelineSupplementalSourceId);
      }
      if (sourceId == 'danmu_api') {
        if (episodeId != null) forgetEntry(sourceId);
        _trustedPrimary = persistToArchive;
        if (!persistToArchive) _cachedRemote = null;
      }
      if (sourceId == 'danmu_api' && episodeId != null && persistToArchive) {
        cacheAndSetRemote(
          DanmakuBindingKey(mediaCanonicalId: effectiveCanonicalId, episodeKey: episodeKey),
          DanmuMatchFetchResult(
            label: label,
            episodeId: episodeId,
            comments: List<DanmakuComment>.unmodifiable(comments),
            serverUrl: serverUrl,
            serverLabel: serverLabel,
            bangumiId: bangumiId,
            bangumiTitle: bangumiTitle,
          ),
        );
      } else {
        _setRemoteComments(
          comments: comments,
          label: label,
          serverUrl: serverUrl,
          serverLabel: serverLabel,
          episodeId: episodeId,
          bangumiId: bangumiId,
          bangumiTitle: bangumiTitle,
          sourceId: sourceId,
          platformId: platformId,
          canonicalTargetKey: canonicalTargetKey,
        );
      }
      await rebuildMergedTimeline();
      if (!matchesFence(fence)) return discardedLoad(episodeKey);
      emitSources();
      if (persistToArchive) {
        if (resetSupplement && matchesFence(fence)) {
          try {
            await offlineArchive?.remove(
              DanmakuBindingKey(mediaCanonicalId: effectiveCanonicalId, episodeKey: episodeKey),
              pipelineSupplementalSourceId,
            );
          } catch (_) {
            // A different primary fingerprint also blocks stale restoration.
          }
        }
        final manual = manualBinding || _bindingForRestore?.call()?.isManual == true;
        final write = archiveCommentsIfCurrent(
          fence: fence,
          mediaCanonicalId: effectiveCanonicalId,
          episodeKey: episodeKey,
          sourceId: sourceId,
          rawComments: comments,
          providerName: 'danmu_api',
          label: label,
          serverUrl: serverUrl,
          serverLabel: serverLabel,
          episodeId: episodeId,
          bangumiId: bangumiId,
          bangumiTitle: bangumiTitle,
          platformId: platformId,
          canonicalTargetKey:
              canonicalTargetKey ??
              (sourceId != 'danmu_api'
                  ? null
                  : manual
                  ? 'manual'
                  : 'auto:${_subjectId ?? ""}:${_releaseYear ?? ""}'),
        );
        trackWrite(write);
        try {
          await write;
        } finally {
          finishWrite(write);
        }
      }
    }
    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: currentSources,
      totalMergedCount: totalMergedCount,
      densityBuckets: currentDensityBuckets,
    );
  }

  void _setRemoteComments({
    required List<DanmakuComment> comments,
    required String label,
    required String serverUrl,
    required String serverLabel,
    required int? episodeId,
    required int? bangumiId,
    required String? bangumiTitle,
    required String sourceId,
    String? platformId,
    String? canonicalTargetKey,
  }) {
    if (sourceId == 'danmu_api') {
      _lastMatchedEpisodeId = episodeId;
      _lastMatchedLabel = label;
      _lastMatchedServerUrl = serverUrl;
      _lastMatchedServerLabel = serverLabel;
      _lastMatchedBangumiId = bangumiId;
      _lastMatchedBangumiTitle = bangumiTitle;
    }
    final previous = source(sourceId);
    installSource(
      DanmakuSourceBucket(
        info: DanmakuSourceInfo(
          sourceId: sourceId,
          providerName: 'danmu_api',
          label: label,
          commentCount: comments.length,
          enabled: previous?.info.enabled ?? isSourceEnabled(sourceId),
        ),
        rawComments: List<DanmakuComment>.of(comments),
        platformId: platformId,
        canonicalTargetKey: canonicalTargetKey,
      )..manualOffsetMs = previous?.manualOffsetMs,
    );
  }
}

extension RestoreAccess on ArchiveRestore {
  void prepareBinding(
    DanmakuEpisodeBinding? Function()? bindingForRestore,
    int? subjectId,
    int? releaseYear,
    DateTime? calibratedAt,
  ) {
    _bindingForRestore = bindingForRestore;
    _subjectId = subjectId;
    _releaseYear = releaseYear;
    _calibratedAt = calibratedAt;
  }

  void resetMatch() {
    _lastMatchedEpisodeId = null;
    _lastMatchedLabel = '';
    _lastMatchedServerUrl = '';
    _lastMatchedServerLabel = '';
    _lastMatchedBangumiId = null;
    _lastMatchedBangumiTitle = null;
  }

  void clearTimeline() {
    clearSources();
    resetMatch();
    clearPublishedTimeline();
  }

  void discardCachedRemote() => _cachedRemote = null;
  void resetDecision() => _lastRestoreDecision = null;
  void restoreCachedRemote(DanmakuBindingKey bindingKey, int revision, DanmakuVersionFence fence) {
    final cached = _cachedRemote;
    if (isCurrentLoad(revision, fence) &&
        lowMemoryMode == true &&
        cached != null &&
        cached.key == bindingKey &&
        isSourceEnabled('danmu_api')) {
      cacheAndSetRemote(bindingKey, cached.result);
    }
  }

  bool validPrimary(OfflineDanmakuIndexEntry entry, DecodedArchiveBucket body) {
    if (entry.sourceId != 'danmu_api' || entry.providerKey.isNotEmpty) return true;
    final bound = _bindingForRestore?.call();
    // New handles may differ after restart. Only accept a replacement with
    // the same endpoint and complete episode label, never a numeric collision.
    if (bound != null &&
        (bound.serverUrl != body.serverUrl ||
            (bound.episodeId != body.episodeId &&
                (bound.bangumiTitle == null || bound.label != body.label)) ||
            (bound.bangumiTitle != null &&
                body.bangumiTitle != null &&
                !DanmuSearchTerms.sameCatalogue(bound.bangumiTitle!, body.bangumiTitle!)))) {
      return false;
    }
    if (bound?.isManual == true) return true;
    final calibration = _calibratedAt;
    if (calibration != null && entry.archivedAt.isBefore(calibration)) return false;
    if (_bindingForRestore != null && entry.bindingFingerprint == 'manual') return false;
    final fingerprint = entry.bindingFingerprint.split(':');
    if (fingerprint.length == 3 && fingerprint.first == 'auto') {
      final subject = int.tryParse(fingerprint[1]);
      final year = int.tryParse(fingerprint[2]);
      if (_subjectId != null && subject != null && subject != _subjectId) return false;
      if (_releaseYear != null && year != null && year != _releaseYear) return false;
    }
    return DanmuSearchTerms.yearCompatible(
      body.bangumiTitle ?? body.label.split(' · ').first,
      _releaseYear,
    );
  }

  void applyRestoredArchiveBucket(OfflineDanmakuIndexEntry entry, DecodedArchiveBucket decoded) {
    final sourceId = entry.sourceId;
    if (sourceId == 'danmu_api') {
      _trustedPrimary = true;
      _lastMatchedEpisodeId = decoded.episodeId;
      _lastMatchedLabel = decoded.label;
      _lastMatchedServerUrl = decoded.serverUrl;
      _lastMatchedServerLabel = decoded.serverLabel;
      _lastMatchedBangumiId = decoded.bangumiId;
      _lastMatchedBangumiTitle = decoded.bangumiTitle;
    }
    final previous = source(sourceId);
    installSource(
      DanmakuSourceBucket(
        info: DanmakuSourceInfo(
          sourceId: sourceId,
          providerName: decoded.providerName.isNotEmpty
              ? decoded.providerName
              : (decoded.platformId?.isNotEmpty == true ? decoded.platformId! : 'danmu_api'),
          label: decoded.label.isNotEmpty ? decoded.label : sourceId,
          commentCount: decoded.comments.length,
          enabled: isSourceEnabled(sourceId),
        ),
        rawComments: List<DanmakuComment>.of(decoded.comments),
        platformId: decoded.platformId ?? (entry.providerKey.isNotEmpty ? entry.providerKey : null),
        canonicalTargetKey:
            decoded.canonicalTargetKey ??
            (entry.bindingFingerprint.isNotEmpty ? entry.bindingFingerprint : null),
      )..manualOffsetMs = previous?.manualOffsetMs,
    );
  }

  void scheduleTouchRestored(List<({DanmakuBindingKey episode, String sourceId})> targets) {
    if (targets.isEmpty) return;
    final archive = offlineArchive;
    if (archive is! OfflineDanmakuArchiveManagement) return;
    final now = clock();
    unawaited(archive.touch(targets, now).then<void>((_) {}, onError: (Object _) {}));
  }

  void cacheAndSetRemote(DanmakuBindingKey key, DanmuMatchFetchResult result) {
    // Keep one already parsed pool in memory for exact-key offline replay.
    _cachedRemote = (key: key, result: result);
    _setRemoteComments(
      comments: result.comments,
      label: result.label,
      serverUrl: result.serverUrl,
      serverLabel: result.serverLabel,
      episodeId: result.episodeId,
      bangumiId: result.bangumiId,
      bangumiTitle: result.bangumiTitle,
      sourceId: 'danmu_api',
    );
  }

  String? get primaryFingerprint =>
      primaryPoolFingerprint(_lastMatchedServerUrl, _lastMatchedEpisodeId);

  OfflineArchiveRestoreDecision decideRestore({
    required DanmakuBindingKey bindingKey,
    required Set<String> restoredIds,
    required Set<String> freshIds,
    required Set<String> staleIds,
    required Set<String> corruptedIds,
    required Set<String> disabledIds,
    required Set<String> expectedEnabled,
    required bool canRemote,
    required bool managedRunning,
  }) {
    final missingEnabled = expectedEnabled.difference(restoredIds);

    final OfflineArchiveRestoreStatus status;
    final bool needsFirstScreenRemote;
    final bool shouldOpportunisticallyRefresh;
    if (expectedEnabled.isEmpty && restoredIds.isEmpty) {
      status = disabledIds.isNotEmpty
          ? OfflineArchiveRestoreStatus.allSourcesDisabled
          : OfflineArchiveRestoreStatus.missOrCorrupted;
      needsFirstScreenRemote = false;
      shouldOpportunisticallyRefresh = false;
    } else if (missingEnabled.isEmpty && staleIds.isEmpty && restoredIds.isNotEmpty) {
      status = OfflineArchiveRestoreStatus.freshComplete;
      needsFirstScreenRemote = false;
      shouldOpportunisticallyRefresh = false;
    } else if (missingEnabled.isEmpty && staleIds.isNotEmpty) {
      status = OfflineArchiveRestoreStatus.staleComplete;
      needsFirstScreenRemote = false;
      shouldOpportunisticallyRefresh = canRemote && managedRunning;
    } else if (restoredIds.isNotEmpty && missingEnabled.isNotEmpty) {
      status = OfflineArchiveRestoreStatus.partial;
      needsFirstScreenRemote = canRemote;
      shouldOpportunisticallyRefresh = canRemote && staleIds.isNotEmpty && managedRunning;
    } else {
      status = OfflineArchiveRestoreStatus.missOrCorrupted;
      needsFirstScreenRemote = canRemote && missingEnabled.isNotEmpty;
      shouldOpportunisticallyRefresh = false;
    }

    final decision = OfflineArchiveRestoreDecision(
      status: status,
      bindingKey: bindingKey,
      restoredSourceIds: Set<String>.unmodifiable(restoredIds),
      freshSourceIds: Set<String>.unmodifiable(freshIds),
      staleSourceIds: Set<String>.unmodifiable(staleIds),
      missingEnabledSourceIds: Set<String>.unmodifiable(missingEnabled),
      corruptedSourceIds: Set<String>.unmodifiable(corruptedIds),
      disabledSourceIds: Set<String>.unmodifiable(disabledIds),
      needsFirstScreenRemote: needsFirstScreenRemote,
      shouldOpportunisticallyRefresh: shouldOpportunisticallyRefresh,
    );
    _lastRestoreDecision = decision;
    return decision;
  }
}

String? primaryPoolFingerprint(String serverUrl, int? id) {
  if (id == null || id <= 0 || serverUrl.trim().isEmpty) {
    return null;
  }
  return sha256.convert(utf8.encode('$serverUrl#$id')).toString();
}
