import 'package:vela_core/vela_core.dart';

import '../danmu_api_sidecar_client.dart';

import 'archive_storage.dart';
import 'pipeline_models.dart';
import 'sidecar_queries.dart';

mixin ArchiveRefresh on SidecarQueries {
  late final ExternalDanmakuSourceFetcher? _externalSourceFetcher;

  final Map<(DanmakuVersionFence, String), Future<bool>> _inFlightSourceFetches = {};
  int _firstScreenRemoteRequestCount = 0;
  int _opportunisticRefreshCount = 0;

  int get firstScreenRemoteRequestCount => _firstScreenRemoteRequestCount;

  int get opportunisticRefreshCount => _opportunisticRefreshCount;

  void recordFirstScreenRemoteRequest() {
    _firstScreenRemoteRequestCount++;
  }

  void recordOpportunisticRefresh() {
    _opportunisticRefreshCount++;
  }

  /// Single-flight background/partial fetch across [sourceIds], guarded by
  /// [fence]. Never overwrites healthy archives on network/parse/empty errors.
  Future<bool> refreshArchiveSources({
    DanmuMatchRun? execution,
    required Set<String> sourceIds,
    required bool isOpportunistic,
    required DanmakuVersionFence fence,
    required String episodeKey,
    required String mediaCanonicalId,
    DanmakuEpisodeBinding? boundEpisode,
    DanmakuSeriesBinding? seriesBinding,
    String? fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String? mediaTitle,
    int? episodeNumber,
    DanmuSearchContext? context,
    Duration? timeoutOverride,
    bool allowSidecarWakeup = false,
  }) async {
    if (sourceIds.isEmpty || !matchesFence(fence)) return false;
    final bindingKey = DanmakuBindingKey(
      mediaCanonicalId: mediaCanonicalId,
      episodeKey: episodeKey,
    );
    final tasks = <Future<bool>>[];
    for (final sourceId in sourceIds) {
      if (!isSourceEnabled(sourceId)) continue;
      if (sourceId == pipelineSupplementalSourceId) continue;
      final flightKey = (fence, '${bindingKey.storageKey}::$sourceId');
      final existing = _inFlightSourceFetches[flightKey];
      if (existing != null) {
        tasks.add(existing);
        continue;
      }
      late final Future<bool> flight;
      flight =
          _refreshSingleArchiveSource(
            execution: execution,
            sourceId: sourceId,
            isOpportunistic: isOpportunistic,
            fence: fence,
            episodeKey: episodeKey,
            mediaCanonicalId: mediaCanonicalId,
            boundEpisode: boundEpisode,
            seriesBinding: seriesBinding,
            fileName: fileName,
            fileHash16Mb: fileHash16Mb,
            fileSizeBytes: fileSizeBytes,
            mediaTitle: mediaTitle,
            episodeNumber: episodeNumber,
            context: context,
            timeoutOverride: timeoutOverride,
            allowSidecarWakeup: allowSidecarWakeup,
          ).catchError((Object _) => false).whenComplete(() {
            if (identical(_inFlightSourceFetches[flightKey], flight)) {
              _inFlightSourceFetches.remove(flightKey);
            }
          });
      _inFlightSourceFetches[flightKey] = flight;
      tasks.add(flight);
    }
    if (tasks.isEmpty) return false;
    final results = await Future.wait(tasks);
    final ok =
        results.every((success) => success) &&
        sessionGeneration == fence.sessionGeneration &&
        !disposed;
    if (ok) recordRefresh(clock());
    return ok;
  }

  Future<bool> _refreshSingleArchiveSource({
    DanmuMatchRun? execution,
    required String sourceId,
    required bool isOpportunistic,
    required DanmakuVersionFence fence,
    required String episodeKey,
    required String mediaCanonicalId,
    DanmakuEpisodeBinding? boundEpisode,
    DanmakuSeriesBinding? seriesBinding,
    String? fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String? mediaTitle,
    int? episodeNumber,
    DanmuSearchContext? context,
    Duration? timeoutOverride,
    bool allowSidecarWakeup = false,
  }) async {
    execution ??= DanmuMatchRun(isCurrent: () => matchesFence(fence));
    final mappedNumber = seriesBinding == null || episodeNumber == null
        ? null
        : context != null
        ? context.mapped(seriesBinding, episodeNumber)
        : seriesBinding.mapEpisode(episodeNumber);
    if (mappedNumber == null) seriesBinding = null;
    // Supplemental matches are scheduled by the session after the primary.
    if (sourceId == pipelineSupplementalSourceId) return false;
    if (!matchesFence(fence) || !isSourceEnabled(sourceId) || !canQuerySidecar) {
      return false;
    }
    final client = sidecarClient;
    if (client == null && _externalSourceFetcher == null) return false;

    if (isOpportunistic) {
      // Opportunistic SWR only runs when the managed sidecar is already alive
      // or an enabled missing source already woke the instance.
      if (client != null && !client.isManagedRunning) {
        return false;
      }
      _opportunisticRefreshCount++;
    } else {
      _firstScreenRemoteRequestCount++;
      if (allowSidecarWakeup && client != null && _externalSourceFetcher == null) {
        final ok = await ensureSidecarAvailable();
        if (!ok || !matchesFence(fence) || !isSourceEnabled(sourceId)) {
          return false;
        }
      }
    }

    DanmuMatchFetchResult? fetched;
    String? directPlatformId;
    String? directTargetKey;
    try {
      final fetcher = _externalSourceFetcher;
      if (fetcher != null && (sourceId != 'danmu_api' || client == null)) {
        fetched = await fetcher(
          sourceId,
          episodeKey: episodeKey,
          mediaCanonicalId: mediaCanonicalId,
          timeoutOverride: timeoutOverride,
        );
      } else if (client != null) {
        final restoredEntry = restoredEntryFor(sourceId);
        final canonicalTargetKey =
            source(sourceId)?.canonicalTargetKey ?? restoredEntry?.bindingFingerprint ?? '';
        final rebuildUrl = rebuildDirectUrl(canonicalTargetKey);
        if (rebuildUrl != null) {
          final direct = await client.fetchCommentsByDirectUrl(
            rebuildUrl,
            sourceId: sourceId,
            timeoutOverride: timeoutOverride,
          );
          if (direct.isSuccess && direct.comments.isNotEmpty) {
            directPlatformId = direct.platformId;
            directTargetKey = direct.canonicalTargetKey;
            fetched = DanmuMatchFetchResult(
              label: (direct.canonicalTargetKey ?? '').isNotEmpty
                  ? '${direct.platformId ?? 'direct'} · ${direct.canonicalTargetKey}'
                  : '${direct.platformId ?? '直链'} 弹幕',
              episodeId: 0,
              comments: direct.comments,
              serverUrl: direct.serverUrl,
              serverLabel: direct.serverLabel,
            );
          }
        } else if (sourceId == 'danmu_api') {
          // A stale archive is evidence for its own endpoint and episode,
          // never permission to change the binding via a fresh title search.
          if (isOpportunistic && boundEpisode == null) {
            final id = lastMatchedEpisodeId;
            if (id == null || id <= 0 || lastMatchedServerUrl.isEmpty) {
              return false;
            }
            boundEpisode = DanmakuEpisodeBinding(
              mediaCanonicalId: mediaCanonicalId,
              episodeKey: episodeKey,
              episodeId: id,
              sidecarSessionId: null,
              catalogId: lastMatchedBangumiId?.toString(),
              bangumiTitle: lastMatchedBangumiTitle,
              label: lastMatchedLabel,
              serverUrl: lastMatchedServerUrl,
              serverLabel: lastMatchedServerLabel,
              updatedAt: restoredEntry?.archivedAt ?? clock(),
            );
          }
          final run = execution;
          Future<DanmuMatchFetchResult?> review(DanmuMatchFetchResult? value) async {
            if (context == null || value == null) return value;
            return reviewAutomaticMatch(
              value,
              context,
              episodeNumber,
              current: () => matchesFence(fence) && run.active,
            );
          }

          if (boundEpisode != null) {
            fetched = await client.fetchBinding(
              boundEpisode,
              execution: execution,
              budget: timeoutOverride,
            );
            if (!boundEpisode.isManual) fetched = await review(fetched);
          }
          if (fetched == null &&
              boundEpisode != null &&
              (isOpportunistic || boundEpisode.isManual || execution.rateLimited)) {
            return false;
          }
          if (fetched == null &&
              seriesBinding != null &&
              episodeNumber != null &&
              episodeNumber > 0) {
            fetched = await client.fetchEpisodeByBangumiId(
              execution: execution,
              sourceId: 'danmu_api',
              bangumiId: seriesBinding.catalogId,
              episodeNumber: mappedNumber!,
              labelOffset: seriesBinding.labelOffset,
              bangumiTitle: seriesBinding.bangumiTitle,
              serverUrl: seriesBinding.serverUrl,
              serverLabel: seriesBinding.serverLabel,
              deadlineOverride: timeoutOverride,
            );
            if (!seriesBinding.isManual) fetched = await review(fetched);
          }
          if (fetched == null &&
              seriesBinding != null &&
              (seriesBinding.isManual || execution.rateLimited)) {
            return false;
          }
          if (fetched == null) {
            fetched = await client.matchAndFetch(
              execution: execution,
              sourceId: 'danmu_api',
              fileName: fileName ?? mediaTitle ?? episodeKey,
              fileHash16Mb: fileHash16Mb,
              fileSizeBytes: fileSizeBytes,
              videoDurationSeconds: matchSeconds(context),
              fallbackTitle: mediaTitle,
              fallbackEpisodeNumber: episodeNumber,
              fallbackSeasonNumber: seasonForEpisode(episodeKey),
              context: context,
              deadlineOverride: timeoutOverride,
            );
            fetched = await review(fetched);
            if (fetched?.trusted != true) return false;
          }
        }
      }
    } catch (_) {
      // Network, timeout, and parse errors never overwrite healthy archives.
      return false;
    }

    if (fetched == null || fetched.comments.isEmpty) {
      // Empty response must never clobber an existing healthy archive.
      return false;
    }
    final existingCount = source(sourceId)?.rawComments.length ?? 0;
    // A user-requested refresh must not replace an existing pool with
    // a partial response. Explicit binding changes use a separate path.
    if (allowSidecarWakeup && sourceId == 'danmu_api' && fetched.comments.length < existingCount) {
      return false;
    }
    if (isOpportunistic &&
        existingCount >= const DanmakuAlignmentConfig().minSourceCount &&
        fetched.comments.length < existingCount) {
      return false;
    }
    if (!matchesFence(fence) || !isSourceEnabled(sourceId) || !canQuerySidecar) {
      return false;
    }

    final applied = await applyRemoteArchiveComments(
      episodeKey: episodeKey,
      mediaCanonicalId: mediaCanonicalId,
      expectedFence: fence,
      manualBinding: boundEpisode?.isManual == true,
      comments: fetched.comments,
      label: fetched.label,
      serverUrl: fetched.serverUrl,
      serverLabel: fetched.serverLabel,
      episodeId: fetched.episodeId > 0 ? fetched.episodeId : null,
      bangumiId: fetched.bangumiId,
      bangumiTitle: fetched.bangumiTitle,
      sourceId: sourceId,
      platformId: directPlatformId,
      canonicalTargetKey: directTargetKey,
    );
    return applied.sources.any((source) => source.sourceId == sourceId && source.commentCount > 0);
  }
}

extension RefreshAccess on ArchiveRefresh {
  void configureFetcher(ExternalDanmakuSourceFetcher? fetcher) => _externalSourceFetcher = fetcher;
}
