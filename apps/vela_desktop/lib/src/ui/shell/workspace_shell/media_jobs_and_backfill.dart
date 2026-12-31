import 'dart:async';
import 'dart:io';
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../../media/bangumi/index.dart';
import '../../workspace/workspace.dart';
import 'catalog_projection.dart';
import 'media_and_poster_resolution.dart';
import 'workspace_history_and_labels.dart';
import 'workspace_preferences_and_nav.dart';

/// One scheduler for visible cards, background matching and low-priority scenes.
final class WorkspaceMediaJobs {
  WorkspaceMediaJobs({
    required this.controller, required this.cards, required this.nav, required this.history,
    required this.isDisposed, required this.onChanged, required this.refresh,
    required this.allowRemote, required this.allowFrames, required this.homeLayout,
    required this.heroItems, required this.endpoints, required this.rebuildHero,
    required this.invalidateRefresh, required this.resetWarning,
  }) : _matchGeneration = controller().workspaceLibrary.matchGeneration;

  final VelaPlayerController Function() controller;
  final WorkspaceCatalogProjection cards;
  final WorkspaceNavigation nav;
  final WorkspaceHistory history;
  final bool Function() isDisposed, allowRemote, allowFrames;
  final void Function() onChanged, rebuildHero, invalidateRefresh, resetWarning;
  final Future<void> Function() refresh;
  final HomeLayoutMode Function() homeLayout;
  final List<WorkspaceHeroItem> Function() heroItems;
  final List<WorkspaceSourceEndpointModel> Function() endpoints;
  late final _resolution = WorkspaceMediaResolution(
    controller: controller, cards: cards, history: history,
    isCurrent: (id, token) => !isDisposed() && _running[id] == token,
    generation: () => _matchGeneration, isRetry: _retryCounts.containsKey,
    retryLater: _retryLater, rememberMiss: (id, key) => _lastMissKeys[id] = key,
    withCoverAbort: _withCoverAbort, allowRemote: allowRemote, allowFrames: allowFrames,
  );

  static const int _maxConcurrentRemoteCoverJobs = 4;
  final _lastMissKeys = <String, ({String seriesCanonicalId, String queryFingerprint})>{};
  final _retryCounts = <String, int>{};
  final _retryTimers = <String, Timer>{};

  final _backfilledLocalCoverUrls = <String, String>{};
  final _localCoverBackfillAttempted = <String>{};
  final _localCoverBackfillQueue = <({String canonicalId, String title})>[];
  int _activeLocalCoverBackfills = 0;
  final _pendingRemoteCoverJobs = <String>{};
  final _running = <String, Object>{};
  final _attempted = <String>{};
  int _matchGeneration;
  bool _resetting = false;
  bool _rematchLocal = false;
  Iterator<String>? _backgroundMatches;
  final _activeCoverAborts = <Completer<void>>{};
  int _activeRemoteCoverJobs = 0;
  bool get resetting => _resetting;

  void rebind() {
    _matchGeneration = controller().workspaceLibrary.matchGeneration;
    _invalidateMedia();
  }

  void dispose() {
    _cancelCoverJobs();
    _localCoverBackfillQueue.clear();
    _activeCoverAborts.clear();
  }

  void resetAttempts() => _attempted.clear();

  void changeEpisode(String id, WorkspaceMediaTarget next) {
    if (cards.isEpisodePreview(id)) {
      forgetMedia(id);
    } else {
      _running.remove(id);
      _attempted.remove(id);
    }
    cards.changeEpisode(id, next);
    _sceneAttempts.remove(id);
  }

  ({String seriesCanonicalId, String queryFingerprint})? takeMissKey(String id) =>
      _lastMissKeys.remove(id);

  void scheduleCatalog(WorkspaceCatalogData data) {
    _scheduleChapterGroups(data.allSourceItems);
    scheduleLandingItems();
    _scheduleLocalCoverBackfill(cards.libraryItems);
    if (_rematchLocal && allowRemote() && controller().canInspectRecentBangumi) {
      _rematchLocal = false;
      // Visible cards always take priority. Backfill only metadata for the
      // rest so a reset never starts frame extraction for the whole library.
      _backgroundMatches = [
        for (final card in cards.libraryItems)
          if (card.protocols.contains(MediaSourceProtocol.localDirectory) &&
              !card.isPureSpecialOnly && card.matchStatus == WorkspaceMatchStatus.unmatched)
            card.canonicalId,
      ].iterator;
      _drainMediaJobs();
    }
  }

  String? backfilledCover(String id) => _backfilledLocalCoverUrls[id];

  void _scheduleLocalCoverBackfill(List<WorkspaceSeriesCardModel> cards) {
    if (isDisposed() || !allowRemote()) return;
    for (final card in cards) {
      if (card.isOnlineOnly ||
          card.posterFile != null ||
          (card.remoteCoverUrl?.trim().isNotEmpty ?? false)) {
        continue;
      }
      final title = card.title.trim();
      if (title.isEmpty) continue;
      if (!_localCoverBackfillAttempted.add(card.canonicalId)) continue;
      _localCoverBackfillQueue.add((canonicalId: card.canonicalId, title: title));
    }
    _pumpLocalCoverBackfillQueue();
  }

  void _pumpLocalCoverBackfillQueue() {
    if (isDisposed() || !allowRemote()) return;
    while (_activeLocalCoverBackfills < 2 && _localCoverBackfillQueue.isNotEmpty) {
      final job = _localCoverBackfillQueue.removeAt(0);
      _activeLocalCoverBackfills++;
      unawaited(_runLocalCoverBackfillJob(job));
    }
  }

  Future<void> _runLocalCoverBackfillJob(
    ({String canonicalId, String title}) job,
  ) async {
    final abort = Completer<void>();
    _activeCoverAborts.add(abort);
    final client = HttpBangumiSearchClient();
    try {
      final results = await client.searchAnime(
        job.title,
        abortTrigger: abort.future,
      );
      if (isDisposed() || results.isEmpty) return;
      String? coverUrl;
      for (final candidate in results) {
        if (WorkspaceCatalogProjection.isHttpCoverUrl(candidate.coverUrl)) {
          coverUrl = candidate.coverUrl!.trim();
          break;
        }
        if (candidate.id > 0) {
          coverUrl = bangumiSubjectLargeCoverUrl(candidate.id);
          break;
        }
      }
      if (coverUrl == null) return;
      _backfilledLocalCoverUrls[job.canonicalId] = coverUrl;
      // Search results are artwork hints only. Only a confirmed binding
      // may change where clicking the card navigates.
      _applyBackfilledLocalCover(job.canonicalId, coverUrl);
    } catch (_) {
      // Fail-open: keep gradient placeholder when offline or unmatched.
    } finally {
      client.close();
      _activeCoverAborts.remove(abort);
      _activeLocalCoverBackfills = (_activeLocalCoverBackfills - 1).clamp(0, 2);
      if (!isDisposed()) {
        _pumpLocalCoverBackfillQueue();
      }
    }
  }

  void _applyBackfilledLocalCover(
    String canonicalId,
    String coverUrl,
  ) {
    if (isDisposed()) return;
    var changed = false;
    final updatedLibrary = <WorkspaceSeriesCardModel>[];
    for (final card in cards.libraryItems) {
      if (card.canonicalId == canonicalId &&
          card.posterFile == null &&
          (card.remoteCoverUrl?.trim().isEmpty ?? true)) {
        changed = true;
        updatedLibrary.add(
          WorkspaceSeriesCardModel(
            canonicalId: card.canonicalId,
            title: card.title,
            episodeCount: card.episodeCount,
            action: card.action,
            originalTitle: card.originalTitle,
            alternateTitles: card.alternateTitles,
            isPureSpecialOnly: card.isPureSpecialOnly,
            matchStatus: card.matchStatus,
            hasCover: true,
            isMovie: card.isMovie,
            seasonCount: card.seasonCount,
            mediaType: card.mediaType,
            movieYearOrDuration: card.movieYearOrDuration,
            protocols: card.protocols,
            posterFile: card.posterFile,
            remoteCoverUrl: coverUrl,
            discoverySubject: card.discoverySubject,
            isOnlineOnly: card.isOnlineOnly,
            fallbackThumbnailFile: card.fallbackThumbnailFile,
            gradientPlaceholder: card.gradientPlaceholder,
            originalResolutionLabel: card.originalResolutionLabel,
            enhancementStatusLabel: card.enhancementStatusLabel,
            lastWatchedAt: card.lastWatchedAt,
            addedAt: card.addedAt,
          ),
        );
      } else {
        updatedLibrary.add(card);
      }
    }
    final updatedContinue = <WorkspaceContinueCardModel>[];
    for (final card in cards.continueItems) {
      if (card.seriesCanonicalId == canonicalId &&
          card.posterFile == null &&
          (card.remoteCoverUrl?.trim().isEmpty ?? true)) {
        changed = true;
        updatedContinue.add(
          WorkspaceContinueCardModel(
            seriesCanonicalId: card.seriesCanonicalId,
            title: card.title,
            action: card.action,
            thumbnailFile: card.thumbnailFile,
            posterFile: card.posterFile,
            remoteCoverUrl: coverUrl,
            discoverySubject: card.discoverySubject,
            isOnlineOnly: card.isOnlineOnly,
            gradientPlaceholder: card.gradientPlaceholder,
            originalResolutionLabel: card.originalResolutionLabel,
            enhancementStatusLabel: card.enhancementStatusLabel,
            sourceLabel: card.sourceLabel, onlineRecent: card.onlineRecent,
          ),
        );
      } else {
        updatedContinue.add(card);
      }
    }
    if (!changed) return;
    cards.replaceCoverCards(updatedLibrary, updatedContinue);
    rebuildHero();
    onChanged();
  }

  void forgetMedia(String id) {
    _retryTimers.remove(id)?.cancel();
    _retryCounts.remove(id);
    _running.remove(id);
    _pendingRemoteCoverJobs.remove(id);
    _attempted.remove(id);
    _sceneAttempts.remove(id);
    cards.forgetArtwork(id);
  }

  void _retryLater(String id) {
    if (isDisposed() || _retryTimers.containsKey(id) || (_retryCounts[id] ?? 0) >= 2) return;
    final count = _retryCounts[id] = (_retryCounts[id] ?? 0) + 1;
    _retryTimers[id] = Timer(Duration(seconds: 25 * count), () {
      _retryTimers.remove(id);
      if (isDisposed() || cards.target(id) == null) return;
      _attempted.remove(id);
      markSeriesVisible([id]);
    });
  }

  void _cancelCoverJobs() {
    for (final t in _retryTimers.values) { t.cancel(); }
    _retryTimers.clear();
    _retryCounts.clear();
    _lastMissKeys.clear();
    for (final abort in _activeCoverAborts.toList()) {
      if (!abort.isCompleted) abort.complete();
    }
    _pendingRemoteCoverJobs.clear();
    _backgroundMatches = null;
  }

  void _invalidateMedia() {
    _cancelCoverJobs();
    _running.clear();
    _attempted.clear();
    _sceneAttempts.clear();
    cards.invalidateArtwork();
  }

  Future<void> resetAutoMatchedMetadata() async {
    if (isDisposed() || _resetting) return;
    _resetting = true;
    invalidateRefresh();
    _invalidateMedia();
    try {
      await controller().workspaceLibrary.resetAutoMatchedMetadata();
    } catch (_) {
      if (!isDisposed()) controller().pushToast('自动匹配未能完全重置，请重试');
    } finally {
      _resetting = false;
      if (!isDisposed()) {
        syncMatchGeneration();
        await refresh();
      }
    }
  }

  void syncMatchGeneration() {
    final generation = controller().workspaceLibrary.matchGeneration;
    if (generation == _matchGeneration) return;
    _matchGeneration = generation;
    _invalidateMedia();
    _chapterTried.clear();
    _rematchLocal = true;
    resetWarning();
    controller().displayInfoCoordinator.onManualBangumiBindingChanged();
  }

  final _chapterPending = <String>{};
  final _chapterTried = <String>{};

  void _scheduleChapterGroups(Iterable<SourceItemRef> items) {
    final library = controller().workspaceLibrary;
    final repo = library.currentRepository;
    if (!allowRemote() || !controller().canInspectRecentBangumi ||
        repo is! ChapterGroupMaintenance ||
        controller().multiSourcePlayback.activeLogicalEpisode != null) { return; }
    for (final group in LocalMediaClassifier.chapterGroups(items)) {
      final refs = group.arcs.values.expand((list) => list);
      final ids = refs.map((s) => s.seriesCanonicalId!).toSet();
      final generation = _matchGeneration;
      bool valid() => !isDisposed() && !_resetting && generation == library.matchGeneration &&
          controller().multiSourcePlayback.activeLogicalEpisode == null &&
          ids.every((id) => (cards.target(id) != null) && cards.target(id)?.manual == null &&
              cards.record(id)?.externalIds['bangumi'] == null);
      final attempt = '$generation:${refs.map((s) => s.providerItemId).join(',')}';
      if (!valid() || !_chapterTried.add(attempt)) continue;
      _chapterPending.addAll(ids);
      unawaited(() async {
        var merged = false;
        try {
          final candidates = await _withCoverAbort((a) =>
              controller().searchBangumiAnime(group.title, abortTrigger: a.future));
          if (!valid() || candidates == null) return;
          final verified = <(BangumiSubjectCandidate, int, List<ChapterMove>)>[];
          for (final candidate in candidates) {
            final season = MediaTitleSanitizer.extractSeasonHint(candidate.nameCn) ??
                MediaTitleSanitizer.extractSeasonHint(candidate.name);
            if (season == null || (candidate.episodeCount != null &&
                candidate.episodeCount! < refs.where((s) => !s.episodeKey!.startsWith('sp_')).length) ||
                BangumiTitleMatcher.scoreCandidate(cleanQuery: group.title,
                  querySeasonNumber: season, candidate: candidate) < .9) { continue; }
            final episodes = await _withCoverAbort((a) => library.episodeTitles(candidate.id, a.future));
            if (!valid() || episodes == null || episodes.isEmpty) return;
            final moves = LocalMediaClassifier.mapChapters(group.arcs, episodes);
            if (moves != null) verified.add((candidate, season, moves));
          }
          if (verified.length != 1 || !valid()) return;
          final (subject, season, moves) = verified.single;
          merged = await (repo as ChapterGroupMaintenance).applyChapterGroup(
              moves: moves, season: season, valid: valid, subject: subject.id,
              title: subject.nameCn.isEmpty ? subject.name : subject.nameCn,
              original: subject.name, poster: subject.coverUrl);
          if (merged && !isDisposed()) {
            await refresh();
            markSeriesVisible(cards.series.where((s) =>
                s.canonicalId.startsWith('local_series_arc_') &&
                s.externalIds['bangumi'] == '${subject.id}').map((s) => s.canonicalId));
          }
        } on HttpException {
          // Keep the donors unbound until the next refresh can check the episode list.
          _chapterTried.remove(attempt);
        } catch (_) {
          // Concurrent edits leave the original cards intact.
        } finally {
          _chapterPending.removeAll(ids);
          if (!merged && valid() && _chapterTried.contains(attempt)) markSeriesVisible(ids);
          _drainMediaJobs();
        }
      }());
    }
  }

  final _sceneAttempts = <String>{};
  bool _sceneBusy = false;

  // A single low priority decoder, separate from the four cover jobs.
  void resumeHomeMedia() {
    // Playback can supply a poster after the shelf already chose a frame.
    final cache = controller().workspaceLibrary.thumbCache;
    _attempted.removeWhere((id) {
      final target = cards.target(id);
      final path = target?.path;
      if (path == null || target?.manual != null || cards.poster(id) != null) return false;
      final entry = controller().historyStore.findByLocator(path);
      return entry != null && cache.hasMatchedPoster(entry);
    });
    scheduleLandingItems();
  }

  void scheduleScenes() {
    if (isDisposed() || _resetting || _sceneBusy || !allowFrames() ||
        _pendingRemoteCoverJobs.isNotEmpty ||
        nav.activeTab != WorkspaceTab.home || controller().mediaVisible ||
        homeLayout() != HomeLayoutMode.cinemaFocus) { return; }
    for (final item in heroItems()) {
      final id = item.seriesCanonicalId;
      final target = cards.target(id);
      final path = target?.path;
      if (path == null || cards.landscape(id) != null || cards.heroFrame(id) != null ||
          !_attempted.contains(id) || _running.containsKey(id) || !_sceneAttempts.add(id)) { continue; }
      _sceneBusy = true;
      final resolver = controller().workspaceLibrary.getCoverResolver(
        libmpvPath: controller().runtimeConfig.resolveLibmpvPath());
      final episode = target?.episode;
      unawaited(() async {
        try {
          final result = await resolver.resolveHeroBackdropFrame(LibraryCoverRequest(
            seriesCanonicalId: id, seriesTitle: item.title, localVideoPath: path,
            mediaDuration: Duration(milliseconds: episode?.durationMs ?? 0),
            allowRemoteFetch: false, allowFrameExtraction: true));
          if (!isDisposed() && result.file != null && cards.target(id)?.path == path &&
              cards.landscape(id) == null && _sceneAttempts.contains(id)) {
            cards.publishFrame(id, result.file!, hero: true);
          }
        } catch (_) {
          // Keep the poster when the decoder or media is unavailable.
        } finally {
          _sceneBusy = false;
          scheduleScenes();
        }
      }());
      break;
    }
  }

  void scheduleLandingItems() {
    scheduleScenes();
    if (nav.activeTab == WorkspaceTab.home) {
      markSeriesVisible([
        for (final h in heroItems()) h.seriesCanonicalId,
        for (final c in cards.continueItems.take(7)) c.seriesCanonicalId,
        if (cards.libraryItems.firstOrNull?.lastWatchedAt != null) cards.libraryItems.first.canonicalId,
        for (final s in WorkspaceSeriesCardModel.recentAdditions(cards.libraryItems).take(14))
          s.canonicalId,
      ]);
    } else if (nav.activeTab == WorkspaceTab.sources) {
      markSeriesVisible([
        for (final ep in endpoints())
          if (ep.endpoint.endpointId == nav.selectedEndpointId)
            for (final s in ep.previewSeries.take(8)) s.canonicalId,
      ]);
    }
  }

  bool get hasPendingMedia =>
      _sceneBusy || _chapterPending.isNotEmpty || _activeRemoteCoverJobs > 0 || _pendingRemoteCoverJobs.isNotEmpty ||
      _backgroundMatches != null;

  void markSeriesVisible(Iterable<String> ids) {
    if (isDisposed() || _resetting) return;
    final visible = <String>{
      for (final id in ids)
        if ((cards.target(id) != null) && !_chapterPending.contains(id) && !_attempted.contains(id)) id,
    };
    if (visible.isEmpty) return;
    final pending = {...visible, ..._pendingRemoteCoverJobs};
    // Leave room for a full desktop viewport and a small prefetch band.
    // Fast scrolling must not enqueue the entire catalog.
    _pendingRemoteCoverJobs
      ..clear()
      ..addAll(pending.take(48));
    _drainMediaJobs();
  }

  void _drainMediaJobs() {
    while (!isDisposed() && !_resetting &&
        _activeRemoteCoverJobs < _maxConcurrentRemoteCoverJobs) {
      final background = _pendingRemoteCoverJobs.isEmpty;
      final String id;
      if (background) {
        final remaining = _backgroundMatches;
        if (remaining == null || !remaining.moveNext()) {
          _backgroundMatches = null;
          break;
        }
        id = remaining.current;
        if (_attempted.contains(id) || _chapterPending.contains(id)) continue;
      } else {
        id = _pendingRemoteCoverJobs.first;
        _pendingRemoteCoverJobs.remove(id);
        if (_running.containsKey(id)) {
          // A background lookup became visible. Finish it before requesting
          // its artwork; starting a second lookup would race its metadata.
          _pendingRemoteCoverJobs.add(id);
          if (_pendingRemoteCoverJobs.every(_running.containsKey)) break;
          continue;
        }
        if (!_attempted.add(id)) continue;
      }
      if (cards.target(id) == null || _running.containsKey(id)) continue;
      final token = Object();
      _running[id] = token;
      _activeRemoteCoverJobs++;
      unawaited(_resolution.resolveMedia(id, token, background: background).catchError((Object error) {
        if (error is HttpException && _running[id] == token) _retryLater(id);
      }).whenComplete(() {
        if (_running[id] == token) _running.remove(id);
        _activeRemoteCoverJobs--;
        scheduleScenes();
        _drainMediaJobs();
      }));
    }
  }

  Future<T?> _withCoverAbort<T>(
    Future<T> Function(Completer<void> abort) run,
  ) async {
    if (isDisposed()) return null;
    final abort = Completer<void>();
    _activeCoverAborts.add(abort);
    try {
      return await run(abort);
    } finally {
      _activeCoverAborts.remove(abort);
      if (!abort.isCompleted) abort.complete();
    }
  }
}
