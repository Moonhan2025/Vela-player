import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart' show compareLocalDropPaths;
import '../../media/bangumi/index.dart';
import '../../storage/index.dart';
import '../stream_play/index.dart';
import '../workspace_library_coordinator.dart';
import 'source_admission.dart';
import 'active_playback.dart';

/// Requests may contain leases. Only safe, stable items reach the visible queue.
final class SourceOpenAndQueue {
  SourceOpenAndQueue(
    this._workspaceLibrary,
    this._localMediaProvider,
    this._openWithContext,
    this._nowUtc,
    this._active,
    this._isDisposed,
    this._failed,
  );

  final WorkspaceLibraryCoordinator _workspaceLibrary;
  final LocalFileMediaSourceProvider? _localMediaProvider;
  final PlaybackOpenWithContext _openWithContext;
  final DateTime Function() _nowUtc;
  final ActivePlayback _active;
  final bool Function() _isDisposed;
  final bool Function(LogicalEpisodeKey, SourceItemKey) _failed;

  Future<({MultiSourcePlaybackResult? result, ConnectionReport? failure, bool attempted})> open(
    AdmittedSource target, {
    required bool Function() current,
    required void Function() onAssigned,
    required bool showToast,
    required List<PlaybackQueueEntry> siblings,
    required PlaybackQueue? localCatalogue,
    required SeriesPlaybackAction? action,
    required OnlineCandidate? online,
  }) async {
    final AdmittedSource(
      :plan,
      :candidate,
      :resumeMs,
      :bookmarkMs,
      :partitionIdentity,
      :decision,
      :inheritedCompleted,
      :inheritedRecommendNext,
      :inheritedWatchedMs,
    ) = target;
    final episode = plan.logicalKey;
    final providedRequest = online?.request;
    final providedQueue = online?.queue;
    final providedTitle = online?.title;
    const cancelled = (result: cancelledOpen, failure: null, attempted: false);
    final MediaOpenRequest request;
    if (providedRequest != null) {
      request = MediaOpenRequest(
        uri: providedRequest.uri,
        headers: providedRequest.headers,
        startPosition: Duration(milliseconds: math.max(0, resumeMs)),
        autoPlay: providedRequest.autoPlay,
        externalSubtitles: providedRequest.externalSubtitles,
      );
    } else {
      final resolved = await _resolveCandidateRequest(
        candidate: candidate,
        endpointsById: plan.endpointsById,
        startPositionMs: resumeMs,
      );
      if (!current()) {
        return cancelled;
      }
      if (resolved.request == null) {
        return (result: null, failure: resolved.failure, attempted: false);
      }
      request = resolved.request!;
    }

    final MediaItem item;
    final PlaybackQueue queue;
    if (providedQueue != null) {
      final index = _providedQueueIndex(providedQueue, episode, candidate);
      item = index >= 0
          ? providedQueue[index].item
          : _buildCommunityItem(
              candidate: candidate,
              logicalKey: episode,
              title: providedTitle ?? candidate.providerItemId,
            );
      queue = PlaybackQueue(entries: providedQueue, currentIndex: index);
    } else {
      item = _buildMediaItem(
        candidate: candidate,
        protocol: plan.endpointsById[candidate.endpointId]?.protocol,
        logicalKey: episode,
        series: plan.series,
        episode: plan.episode,
      );
      if (localCatalogue != null) {
        // The player and progress tracker use the actual file identity.
        // Navigation retains the catalogue key, including on a return trip.
        final entries = localCatalogue.entries.toList();
        final row = localCatalogue.current!;
        entries[localCatalogue.currentIndex] = PlaybackQueueEntry(
          item: item,
          localPath: item.locator,
          logicalEpisodeKey: row.logicalEpisodeKey,
          seasonNumber: row.seasonNumber,
          episodeNumber: row.episodeNumber,
          seriesDisplayTitle: row.seriesDisplayTitle,
          episodeDisplayTitle: row.episodeDisplayTitle,
          isNonMainFeatureOverride: row.isNonMainFeature,
        );
        queue = PlaybackQueue(entries: entries, currentIndex: localCatalogue.currentIndex);
      } else {
        final entries = [...siblings, _queueEntry(episode, plan.episode, plan.series, item)];
        mergeSort(entries, compare: _compareQueueEntries);
        queue = PlaybackQueue(
          entries: entries,
          currentIndex: entries.indexWhere((e) => e.logicalEpisodeKey == episode),
        );
      }
    }

    _active.beginOpen(target, request.uri);
    ConnectionReport? failure;
    var opened = false;
    try {
      opened = await _openWithContext(
        item,
        queue: queue,
        isCurrentOperation: current,
        preResolvedRequest: request,
        logicalEpisode: episode,
        sourceRef: candidate,
        startPositionMs: resumeMs,
        preloadedPreference: plan.preference,
        showToast: showToast,
        suppressFailureUi: true,
        onGenerationAssigned: (gen) {
          onAssigned();
          _active.assignGeneration(target, gen);
        },
      );
    } on PlaybackConnectionFailure catch (error) {
      failure = error.report;
      opened = false;
    } catch (_) {
      // Preserve a more specific earlier connection failure.
      opened = false;
    }

    if (!current()) {
      return cancelled;
    }
    if (opened) {
      _active.opened();
      // Community opens are provisional until this generation produces video.
      if (candidate.kind != MediaSourceKind.communityExtension) {
        await _active.commits.writeExactPartition(
          identity: partitionIdentity,
          episode: episode,
          source: candidate,
          positionMs: bookmarkMs,
          durationMs: _active.durationMs,
          watchedMs: _active.trackedEpisode == null ? inheritedWatchedMs : _active.activeWatchedMs,
          completed: inheritedCompleted,
          eof: false,
          recommendNext: inheritedRecommendNext,
          paused: false,
          at: _nowUtc(),
        );
        if (!current()) {
          return cancelled;
        }
        try {
          await _workspaceLibrary.recordOpened(
            episode,
            _nowUtc(),
            positionMs: bookmarkMs,
            durationMs: _active.durationMs,
            revision: plan.episode?.revision,
            source: candidate.key,
          );
        } catch (_) {
          // Read-only data directories must not interrupt playback.
        }
        if (!current()) {
          return cancelled;
        }
      }
      return (
        failure: null,
        attempted: true,
        result: MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.playing,
          action: action,
          logicalEpisode: episode,
          activeSource: candidate,
          admission: decision,
          streamIdentity: partitionIdentity,
        ),
      );
    }
    return (result: null, failure: failure, attempted: true);
  }

  Future<({MediaOpenRequest? request, ConnectionReport? failure})> _resolveCandidateRequest({
    required SourceItemRef candidate,
    required Map<String, MediaSourceEndpoint> endpointsById,
    required int startPositionMs,
  }) async {
    final start = Duration(milliseconds: math.max(0, startPositionMs));
    if (candidate.kind == MediaSourceKind.localFile) {
      final path = _resolveLocalFilePath(candidate);
      if (path == null || !await File(path).exists()) {
        return (request: null, failure: ConnectionReport(status: ConnectionStatus.notFound));
      }
      final subs = _localMediaProvider != null
          ? await _localMediaProvider.findSiblingSubtitles(path)
          : const <String>[];
      return (request: MediaOpenRequest(uri: path, startPosition: start, externalSubtitles: subs), failure: null);
    }

    final endpoint = endpointsById[candidate.endpointId];
    final adapter = endpoint != null
        ? _workspaceLibrary.adapterForEndpoint(endpoint)
        : await _workspaceLibrary.adapterForEndpointId(candidate.endpointId);
    if (adapter == null) {
      return (request: null, failure: ConnectionReport(status: ConnectionStatus.unsupported));
    }
    try {
      final resolved = await adapter.resolveSource(candidate);
      return (
        request: MediaOpenRequest(
          uri: resolved.uri,
          headers: resolved.headers,
          startPosition: start,
          autoPlay: resolved.autoPlay,
          externalSubtitles: resolved.externalSubtitles,
        ),
        failure: null,
      );
    } on PlaybackConnectionFailure catch (error) {
      return (request: null, failure: error.report);
    } on CredentialStoreException {
      return (request: null, failure: ConnectionReport(status: ConnectionStatus.authFailed));
    } catch (_) {
      return (request: null, failure: ConnectionReport(status: ConnectionStatus.unknown));
    }
  }

  static String? _resolveLocalFilePath(SourceItemRef candidate) {
    final raw = candidate.locator?.trim();
    if (raw != null && raw.isNotEmpty) {
      if (raw.startsWith('file://')) {
        try {
          return Uri.parse(raw).toFilePath();
        } catch (_) {
          return null;
        }
      }
      return raw;
    }
    final id = candidate.providerItemId.trim();
    return id.isEmpty ? null : id;
  }

  /// Only project catalog metadata here. Actual file checks, authentication
  /// and failover run when the user selects an episode, never for every row.
  Future<List<PlaybackQueueEntry>> queueSiblings(EpisodePlaybackPlan plan) async {
    final id = plan.logicalKey.resolvedSeriesId;
    final rows = await _workspaceLibrary.episodesForResolvedSeries(id);
    final repo = _workspaceLibrary.currentRepository;
    if (repo == null || _isDisposed()) return const [];
    return repo.readCatalogSnapshot((view) async {
      final overrides = await view.overrides();
      final identity = IdentityResolutionEngine(overrides);
      // sourceItems filters by original series. A merge or split can bring
      // in sources from another series, including sources with the same key.
      final projected = overrides.any((o) => o.revertedAt == null && identity.resolveSeries(o.toSeriesId) == id);
      final sources = await view.sourceItems(seriesCanonicalId: projected ? null : id);
      final grouped = <String, List<SourceItemRef>>{};
      for (final source in sources) {
        final key = source.episodeKey;
        if (key == null || key == plan.logicalKey.episodeKey || identity.resolve(source) != id) {
          continue;
        }
        (grouped[key] ??= []).add(source);
      }
      final selection = SourceSelectionPolicy(
        identity: identity,
        facts: await view.factsForKeys([
          for (final items in grouped.values)
            for (final source in items) source.key,
        ]),
        disabledEndpoints: {
          for (final endpoint in plan.endpointsById.values)
            if (!endpoint.enabled) endpoint.endpointId,
        },
      );
      final entries = <PlaybackQueueEntry>[];
      for (final row in rows) {
        final options = grouped[row.episodeKey];
        if (options == null || !LogicalEpisodeKey.isValid(id, row.episodeKey)) continue;
        final key = LogicalEpisodeKey(id, row.episodeKey);
        final source = selection.candidates(key, options).where((s) => !_failed(key, s.key)).firstOrNull;
        if (source == null) continue;
        final item = _buildMediaItem(
          candidate: source,
          protocol: plan.endpointsById[source.endpointId]?.protocol,
          logicalKey: key,
          series: plan.series,
          episode: row,
        );
        entries.add(_queueEntry(key, row, plan.series, item));
      }
      return entries;
    });
  }

  static int _providedQueueIndex(List<PlaybackQueueEntry> entries, LogicalEpisodeKey episode, SourceItemRef source) {
    var index = entries.indexWhere(
      (entry) =>
          entry.logicalEpisodeKey == episode &&
          entry.item.providerId == source.endpointId &&
          entry.item.id == source.providerItemId,
    );
    if (index >= 0) return index;
    index = entries.indexWhere((entry) => entry.logicalEpisodeKey == episode);
    if (index >= 0) return index;
    return entries.indexWhere(
      (entry) => entry.item.providerId == source.endpointId && entry.item.id == source.providerItemId,
    );
  }

  MediaItem _buildCommunityItem({
    required SourceItemRef candidate,
    required LogicalEpisodeKey logicalKey,
    required String title,
  }) {
    final safeLocator = candidate.locator ?? 'vela-source://${candidate.endpointId}/${candidate.providerItemId}';
    return MediaItem(
      id: candidate.providerItemId,
      providerId: candidate.endpointId,
      kind: candidate.kind,
      displayTitle: title,
      locator: safeLocator,
      episodeIdentity: MediaEpisodeIdentity(
        episodeKey: logicalKey.episodeKey,
        episodeIndex: 1,
        episodeTitle: title,
        series: MediaIdentity(
          canonicalId: logicalKey.resolvedSeriesId,
          librarySeriesId: logicalKey.resolvedSeriesId,
          title: title,
          externalIds: const <String, String>{},
        ),
      ),
    );
  }

  static PlaybackQueueEntry _queueEntry(
    LogicalEpisodeKey key,
    LibraryEpisodeRecord? row,
    LibrarySeriesRecord? series,
    MediaItem item,
  ) => PlaybackQueueEntry(
    item: item,
    logicalEpisodeKey: key,
    seasonNumber: row?.seasonNumber,
    episodeNumber: row?.episodeNumber,
    seriesDisplayTitle: series?.displayTitle,
    episodeDisplayTitle: row?.title,
    localPath: item.kind == MediaSourceKind.localFile ? item.locator : null,
    duration: item.duration,
    isNonMainFeatureOverride: key.episodeKey.startsWith('sp_') || key.episodeKey.startsWith('sp-'),
  );

  static int _compareQueueEntries(PlaybackQueueEntry a, PlaybackQueueEntry b) {
    if (a.isNonMainFeature != b.isNonMainFeature) return a.isNonMainFeature ? 1 : -1;
    final season = (a.seasonNumber ?? 1).compareTo(b.seasonNumber ?? 1);
    if (season != 0) return season;
    final number = (a.episodeNumber ?? 0).compareTo(b.episodeNumber ?? 0);
    if (number != 0 || a.episodeNumber != null) return number;
    if (a.localPath == null || b.localPath == null) {
      if (a.localPath == b.localPath) return 0;
      return a.localPath == null ? 1 : -1;
    }
    return compareLocalDropPaths(a.localPath!, b.localPath!);
  }

  MediaItem _buildMediaItem({
    required MediaSourceProtocol? protocol,
    required SourceItemRef candidate,
    required LogicalEpisodeKey logicalKey,
    required LibrarySeriesRecord? series,
    required LibraryEpisodeRecord? episode,
  }) {
    final seriesTitle = series?.displayTitle ?? '';
    final episodeTitle = episode?.title ?? '';
    final epNum = episode?.episodeNumber;
    final displayTitle = episodeTitle.trim().isNotEmpty
        ? episodeTitle.trim()
        : (seriesTitle.trim().isNotEmpty
              ? (epNum != null ? '$seriesTitle · 第 $epNum 集' : seriesTitle)
              : candidate.providerItemId);
    // Keep persistent locator free of any sensitive query/userinfo/headers.
    final safeLocator = candidate.kind == MediaSourceKind.localFile
        ? (_resolveLocalFilePath(candidate) ?? candidate.providerItemId)
        : (candidate.locator ?? 'vela-source://${candidate.endpointId}/${candidate.providerItemId}');

    final identity = MediaEpisodeIdentity(
      episodeKey: logicalKey.episodeKey,
      episodeIndex: epNum ?? 1,
      episodeNumber: epNum,
      episodeTitle: episodeTitle.trim().isEmpty ? null : episodeTitle,
      series: MediaIdentity(
        canonicalId: logicalKey.resolvedSeriesId,
        librarySeriesId: logicalKey.resolvedSeriesId,
        seriesKey: logicalKey.resolvedSeriesId,
        bangumiId: int.tryParse(series?.externalIds['bangumi'] ?? ''),
        title: seriesTitle.isNotEmpty ? seriesTitle : displayTitle,
        coverUri: series?.coverUri,
        externalIds: series?.externalIds ?? const <String, String>{},
      ),
    );
    return MediaItem(
      id: candidate.providerItemId,
      providerId: candidate.endpointId,
      kind: candidate.kind,
      displayTitle: displayTitle,
      locator: safeLocator,
      duration: (episode?.durationMs ?? 0) > 0 ? Duration(milliseconds: episode!.durationMs) : null,
      episodeIdentity: identity,
      metadata: {
        if (protocol == MediaSourceProtocol.webdav) 'sourceProtocol': protocol!.name,
        'originalTitle': ?series?.originalTitle,
        if (episode?.seasonNumber case final season?) 'seasonNumber': '$season',
        if (epNum != null) 'seasonEpisodeNumber': '$epNum',
        if (series != null)
          for (final pair in series.externalIds.entries)
            if (pair.key.startsWith('alias_auto_')) pair.key: pair.value,
      },
    );
  }
}
