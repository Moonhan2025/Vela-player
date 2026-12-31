import 'dart:io';
import 'package:flutter/scheduler.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../../media/bangumi/index.dart' show CoverGradientSpec;
import '../../workspace/workspace.dart';
import 'workspace_history_and_labels.dart';

typedef WorkspaceEndpointCards = ({
  Map<String, List<WorkspaceSeriesCardModel>> series, Map<String, int> episodes,
});

typedef WorkspaceMediaTarget = ({
  ManualBangumiSeriesBinding? manual, LibraryEpisodeRecord? episode, String? path,
});

/// Owns the catalog indices and artwork used for both full and incremental projections.
final class WorkspaceCatalogProjection {
  WorkspaceCatalogProjection(this.isDisposed, this.onMediaChanged);

  final bool Function() isDisposed;
  final void Function(Map<String, WorkspaceSeriesCardModel>, bool metadata, bool activity) onMediaChanged;
  List<WorkspaceContinueCardModel> _continueItems = const [];
  List<WorkspaceSeriesCardModel> _libraryItems = const [];
  int? _frame;
  var _artwork = <String>{};
  var _endpointsById = <String, MediaSourceEndpoint>{};
  var _seriesById = <String, LibrarySeriesRecord>{};
  var _sourcesBySeriesId = <String, List<SourceItemRef>>{};
  final _episodePreviews = <String>{};
  final Map<String, File> _resolvedPosters = <String, File>{};
  final Map<String, File> _resolvedThumbnails = <String, File>{};
  final _targets = <String, WorkspaceMediaTarget>{};
  final _landscapes = <String, File>{};
  final _heroPosters = <String, File>{};
  final _heroFrames = <String, File>{};
  final _matchedAliases = <String, List<String>>{};
  int _seriesCount = 0, _endpointCount = 0, _remoteEndpointCount = 0;

  List<WorkspaceContinueCardModel> get continueItems => _continueItems;
  List<WorkspaceSeriesCardModel> get libraryItems => _libraryItems;
  int get seriesCount => _seriesCount;
  int get endpointCount => _endpointCount;
  int get remoteEndpointCount => _remoteEndpointCount;
  Iterable<MediaSourceEndpoint> get endpoints => _endpointsById.values;
  MediaSourceEndpoint? endpoint(String id) => _endpointsById[id];
  Iterable<LibrarySeriesRecord> get series => _seriesById.values;
  LibrarySeriesRecord? record(String id) => _seriesById[id];
  Iterable<MapEntry<String, List<SourceItemRef>>> get sourceEntries => _sourcesBySeriesId.entries;
  List<SourceItemRef> sources(String id) => _sourcesBySeriesId[id] ?? const [];
  WorkspaceMediaTarget? target(String id) => _targets[id];
  bool isEpisodePreview(String id) => _episodePreviews.contains(id);
  File? poster(String id) => _resolvedPosters[id];
  File? thumbnail(String id) => _resolvedThumbnails[id];
  File? landscape(String id) => _landscapes[id];
  File? heroPoster(String id) => _heroPosters[id];
  File? heroFrame(String id) => _heroFrames[id];

  void clearSeries() => _seriesById.clear();

  void forgetArtwork(String id) {
    _artwork.remove(id);
    _episodePreviews.remove(id);
    _resolvedPosters.remove(id);
    _resolvedThumbnails.remove(id);
    _heroFrames.remove(id);
    _heroPosters.remove(id);
    _landscapes.remove(id);
    _matchedAliases.remove(id);
  }

  void invalidateArtwork() {
    cancelArtwork();
    _targets.clear();
    _episodePreviews.clear();
    _resolvedPosters.clear();
    _resolvedThumbnails.clear();
    _heroFrames.clear();
    _heroPosters.clear();
    _landscapes.clear();
    _matchedAliases.clear();
  }

  void changeEpisode(String id, WorkspaceMediaTarget target) {
    _targets[id] = target;
    _heroFrames.remove(id);
  }

  void publishPoster(String id, File file, {required bool preview,
      required bool landscape, required bool poster}) {
    if (preview) {
      _episodePreviews.add(id);
    } else if (_episodePreviews.remove(id)) {
      _heroPosters.remove(id);
      _landscapes.remove(id);
    }
    _resolvedPosters[id] = file;
    if (landscape) _landscapes[id] = file;
    if (poster) _heroPosters[id] = file;
    if (landscape) _heroFrames.remove(id);
    _resolvedThumbnails.remove(id);
    scheduleArtwork(id);
  }

  void publishFrame(String id, File file, {bool hero = false}) {
    (hero ? _heroFrames : _resolvedThumbnails)[id] = file;
    scheduleArtwork(id);
  }

  void publishMetadata(String id, LibrarySeriesRecord series, {List<String>? aliases}) {
    _seriesById[id] = series;
    if (aliases != null) _matchedAliases[id] = aliases;
    if (aliases == null) return scheduleArtwork(id);
    _publish({id}, metadataChanged: true);
  }

  void replaceCoverCards(List<WorkspaceSeriesCardModel> library, List<WorkspaceContinueCardModel> resume) {
    _libraryItems = List.unmodifiable(library);
    _continueItems = List.unmodifiable(resume);
  }

  final _serialFolders = <String>{};
  bool _isMediaRoot(String dir) => p.dirname(dir) == dir ||
      RegExp(r'^(?:动漫|番剧|电影|动画|动画电影|anime|movies|tv shows|videos)$', caseSensitive: false)
        .hasMatch(p.basename(dir)) ||
      _endpointsById.values.any((e) => e.baseUri.scheme == 'file' &&
          p.equals(e.baseUri.toFilePath(), dir));

  WorkspaceMediaType _category(LibrarySeriesRecord series, bool film, bool extras) {
    final sources = _sourcesBySeriesId[series.canonicalId] ?? [];
    final paths = sources.where((s) => s.kind == MediaSourceKind.localFile &&
        !(s.episodeKey ?? '').startsWith('sp')).map((s) => s.locator).whereType<String>();
    var related = false;
    if (film && paths.isNotEmpty) {
      var dir = p.dirname(paths.first);
      for (var i = 0; i < 4 && !_isMediaRoot(dir); i++) {
        if (_serialFolders.contains(p.normalize(dir).toLowerCase()) &&
            p.basename(dir) != series.displayTitle) {
          related = true;
          break;
        }
        dir = p.dirname(dir);
      }
    }
    return WorkspaceMediaType.classify(series.displayTitle, paths,
      film: film, onlyExtras: extras, related: related,
      animationMatch: series.externalIds.containsKey('bangumi'),
      filmSet: !film && paths.length > 1 && series.coverUri != null &&
          !series.externalIds.containsKey('bangumi') &&
          series.externalIds.containsKey('_vela_auto_bangumi_v1'));
  }

  WorkspaceEndpointCards apply(WorkspaceCatalogData data, {
    required VelaPlayerController controller,
    required WorkspaceHistory history,
    required void Function(String) forgetMedia,
    required void Function() resetAttempts,
    required String? Function(String) backfilledCover,
  }) {
    cancelArtwork();
    final engine = IdentityResolutionEngine(data.overrides);
    _endpointsById = {for (final ep in data.endpoints) ep.endpointId: ep};
    final disabledEndpoints = <String>{
      for (final ep in data.endpoints)
        if (!ep.enabled) ep.endpointId,
    };

    final aliases = <String, Set<String>>{};
    final rootRecords = <String, LibrarySeriesRecord>{};
    for (final s in data.allSeries) {
      final rootId = engine.resolveSeries(s.canonicalId);
      (aliases[rootId] ??= {}).addAll([
        s.displayTitle, ?s.originalTitle,
        for (final entry in s.externalIds.entries)
          if (entry.key.toLowerCase().startsWith('alias')) entry.value,
      ]);
      if (s.canonicalId == rootId || !rootRecords.containsKey(rootId)) {
        rootRecords[rootId] = s;
      }
    }
    for (final old in _seriesById.entries) {
      final next = rootRecords[old.key];
      if (next == null || next.coverUri != old.value.coverUri ||
          next.externalIds['bangumi'] != old.value.externalIds['bangumi'] ||
          next.displayTitle != old.value.displayTitle) {
        forgetMedia(old.key);
      }
    }
    _seriesById = rootRecords;

    final sourcesByRoot = <String, List<SourceItemRef>>{};
    for (final item in data.allSourceItems) {
      final resolvedId = engine.resolve(item);
      if (resolvedId == null) continue;
      sourcesByRoot
          .putIfAbsent(resolvedId, () => <SourceItemRef>[])
          .add(item);
    }
    _sourcesBySeriesId = sourcesByRoot;

    final continueList = <({WorkspaceContinueCardModel card, DateTime? watchedAt})>[];
    final seriesList = <WorkspaceSeriesCardModel>[];
    final seriesByEndpoint = <String, List<WorkspaceSeriesCardModel>>{};
    final episodesByEndpoint = <String, int>{};

    // An animation film under an existing TV series folder has a franchise
    // link. The same broad media root alone is never evidence of a link.
    _serialFolders.clear();
    for (final entry in sourcesByRoot.entries) {
      if ((data.episodesByResolvedSeries[entry.key] ?? []).where((e) =>
          (e.episodeNumber ?? 0) > 0).take(2).length < 2) { continue; }
      for (final source in entry.value) {
        if (source.kind != MediaSourceKind.localFile || source.locator == null) continue;
        var dir = p.dirname(source.locator!);
        for (var depth = 0; depth < 4; depth++) {
          if (_isMediaRoot(dir)) break;
          _serialFolders.add(p.normalize(dir).toLowerCase());
          dir = p.dirname(dir);
        }
      }
    }
    final historyBindings = controller.historyStore.manualBangumiBindings;
    final selection = SourceSelectionPolicy(
      identity: engine,
      facts: data.facts,
      disabledEndpoints: disabledEndpoints,
    );
    final previous = Map.of(_targets);
    _targets.clear();
    resetAttempts();
    for (final entry in rootRecords.entries) {
      final rootId = entry.key;
      final series = entry.value;
      final sources = sourcesByRoot[rootId] ?? const <SourceItemRef>[];
      if (sources.isEmpty &&
          series.externalIds[WorkspaceLibraryCoordinator.splitTargetKey] == '1') {
        continue;
      }
      final episodes = controller.workspaceLibrary.resumeProjection(
          data.episodesByResolvedSeries[rootId] ?? const <LibraryEpisodeRecord>[]);
      final isMovie = SeriesPlaybackActionResolver.inferIsMovie(
        episodes: episodes, seriesTitle: series.displayTitle,
      );

      final action = SeriesPlaybackActionResolver.resolve(
        resolvedSeriesId: rootId,
        episodes: episodes,
        sources: sources,
        isMovie: isMovie,
        selection: selection,
      );

      final protocols = <MediaSourceProtocol>{};
      final endpointIds = <String>{};
      for (final s in sources) {
        endpointIds.add(s.endpointId);
        final ep = _endpointsById[s.endpointId];
        if (ep != null) {
          protocols.add(effectiveProtocol(ep));
        } else if (s.kind == MediaSourceKind.localFile) {
          protocols.add(MediaSourceProtocol.localDirectory);
        }
      }

      DateTime? lastWatchedAt;
      for (final ep in episodes) {
        final t = ep.lastWatchedAt;
        if (t != null && (lastWatchedAt == null || t.isAfter(lastWatchedAt))) {
          lastWatchedAt = t;
        }
      }

      final preferredCandidate = action.candidates.isNotEmpty
          ? action.candidates.first
          : (sources.isNotEmpty ? sources.first : null);
      final preferredFacts = preferredCandidate != null
          ? data.facts[preferredCandidate.key]
          : null;
      final originalRes = formatResolutionLabel(preferredFacts);
      final pref = data.preferencesByResolvedSeries[rootId];
      final enhLabel = history.formatEnhancementLabel(pref);
      final repEpisode = action.episode ?? episodes.firstOrNull;
      final repSource = pickRepresentativeLocalSource(
        sources: sources,
        representativeEpisode: repEpisode,
        preferredCandidate: preferredCandidate,
      );
      final manualBinding = findWorkspaceManualBinding(
        data.manualBindings, series: series, sources: sources,
      ) ?? findWorkspaceManualBinding(
        historyBindings, series: series, sources: sources,
      );
      final old = previous[rootId];
      if (old != null &&
          (old.episode?.episodeKey != repEpisode?.episodeKey ||
           old.path != repSource?.locator ||
           old.manual?.bangumiSubjectId != manualBinding?.bangumiSubjectId)) {
        forgetMedia(rootId);
      }
      final posterFile = _resolvedPosters[rootId];
      final thumbnailFile = _resolvedThumbnails[rootId];
      final gradient = CoverGradientSpec.fromTitle(
        series.displayTitle,
        fallbackKey: rootId,
      );

      final names = aliases[rootId]!
        ..addAll(_matchedAliases[rootId] ?? const [])
        ..addAll([
          for (final ref in sources)
            if (ref.kind == MediaSourceKind.localFile && ref.locator != null)
              MediaTitleSanitizer.stripDirectory(ref.locator!),
        ])
        ..remove(series.displayTitle)
        ..remove(series.originalTitle);
      final featureCount = episodes.where((e) =>
          !e.episodeKey.startsWith('sp_') && !e.episodeKey.startsWith('sp-')).length;
      final seasons = episodes.where((e) => !e.episodeKey.startsWith('sp'))
          .map((e) => e.seasonNumber).whereType<int>().where((n) => n > 0).toSet();
      final shelfName = manualBinding == null
          ? WorkspaceMediaType.seriesName(series.displayTitle, seasons.length) : series.displayTitle;
      final bgmSubjectId =
          manualBinding?.bangumiSubjectId ??
          int.tryParse(series.externalIds['bangumi']?.trim() ?? '');
      final resolvedRemoteCoverUrl = _resolveLocalRemoteCoverUrl(
        backfilled: backfilledCover(rootId),
        bgmSubjectId: bgmSubjectId,
        manualCoverUrl: manualBinding?.bangumiCoverUrl,
        seriesCoverUri: series.coverUri,
      );
      final localDiscoverySubject =
          bgmSubjectId != null && bgmSubjectId > 0
          ? BangumiSubjectCandidate(
              id: bgmSubjectId,
              name: (manualBinding?.bangumiOriginalTitle ?? series.originalTitle ?? shelfName).trim(),
              nameCn: (manualBinding?.bangumiChineseTitle ?? shelfName).trim(),
              coverUrl: resolvedRemoteCoverUrl ??
                  manualBinding?.bangumiCoverUrl ??
                  series.coverUri,
              episodeCount: featureCount == 0 ? episodes.length : featureCount,
            )
          : null;
      final card = WorkspaceSeriesCardModel(
        seasonCount: seasons.length,
        mediaType: _category(series, isMovie, episodes.isNotEmpty && featureCount == 0),
        originalTitle: series.originalTitle,
        alternateTitles: names,
        isPureSpecialOnly: episodes.isNotEmpty && featureCount == 0,
        matchStatus: manualBinding != null ? WorkspaceMatchStatus.manual :
            (series.externalIds['bangumi']?.isNotEmpty == true
                ? WorkspaceMatchStatus.matched : WorkspaceMatchStatus.unmatched),
        hasCover: resolvedRemoteCoverUrl != null ||
            (manualBinding?.bangumiCoverUrl ?? series.coverUri)?.trim().isNotEmpty == true,
        canonicalId: rootId,
        title: shelfName,
        episodeCount: featureCount == 0 ? episodes.length : featureCount,
        isMovie: isMovie,
        action: action,
        protocols: protocols,
        posterFile: posterFile,
        remoteCoverUrl: resolvedRemoteCoverUrl,
        discoverySubject: localDiscoverySubject,
        fallbackThumbnailFile: thumbnailFile,
        gradientPlaceholder: gradient,
        originalResolutionLabel: originalRes,
        enhancementStatusLabel: enhLabel,
        lastWatchedAt: lastWatchedAt,
        addedAt: series.createdAt,
      );
      seriesList.add(card);
      for (final epId in endpointIds) {
        seriesByEndpoint
            .putIfAbsent(epId, () => <WorkspaceSeriesCardModel>[])
            .add(card);
      }

      if (action.showInContinueWatching) {
        final ep = preferredCandidate != null
            ? _endpointsById[preferredCandidate.endpointId]
            : null;
        continueList.add((
          card: WorkspaceContinueCardModel(
            seriesCanonicalId: rootId,
            title: shelfName,
            action: action,
            posterFile: posterFile,
            remoteCoverUrl: resolvedRemoteCoverUrl,
            discoverySubject: localDiscoverySubject,
            gradientPlaceholder: gradient,
            originalResolutionLabel: originalRes,
            enhancementStatusLabel: enhLabel,
            sourceLabel: ep?.displayName,
          ),
          watchedAt: lastWatchedAt ?? series.updatedAt,
        ));
      }

      _targets[rootId] = (
        manual: manualBinding, episode: repEpisode, path: repSource?.locator,
      );
    }

    for (final item in data.allSourceItems) {
      episodesByEndpoint[item.endpointId] =
          (episodesByEndpoint[item.endpointId] ?? 0) + 1;
    }

    history.mergeOnlineEntries(
      rootRecords: rootRecords,
      manualBindings: data.manualBindings,
      historyBindings: historyBindings,
      seriesList: seriesList,
      continueList: continueList,
    );

    continueList.sort(
      (a, b) => (b.watchedAt ?? DateTime.fromMillisecondsSinceEpoch(0))
          .compareTo(a.watchedAt ?? DateTime.fromMillisecondsSinceEpoch(0)),
    );
    seriesList.sort(WorkspaceSeriesCardModel.compareActivity);

    _continueItems = List<WorkspaceContinueCardModel>.unmodifiable(
      continueList.map((e) => e.card),
    );
    _libraryItems = List.unmodifiable({
      for (final item in seriesList) item.canonicalId: item,
    }.values);
    _seriesCount = seriesList.length;
    _endpointCount = data.endpoints.length;
    _remoteEndpointCount = data.endpoints
        .where((ep) => effectiveProtocol(ep).isNetwork)
        .length;
    return (series: seriesByEndpoint, episodes: episodesByEndpoint);
  }

  static bool isHttpCoverUrl(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    return uri != null && (uri.scheme == 'https' || uri.scheme == 'http') && uri.host.isNotEmpty;
  }

  String? _resolveLocalRemoteCoverUrl({
    required String? backfilled,
    required int? bgmSubjectId,
    required String? manualCoverUrl,
    required String? seriesCoverUri,
  }) {
    for (final candidate in [manualCoverUrl, seriesCoverUri, backfilled]) {
      if (isHttpCoverUrl(candidate)) return candidate!.trim();
    }
    if (bgmSubjectId != null && bgmSubjectId > 0) {
      return bangumiSubjectLargeCoverUrl(bgmSubjectId);
    }
    return null;
  }

  void cancelArtwork() {
    if (_frame case final id?) SchedulerBinding.instance.cancelFrameCallbackWithId(id);
    _frame = null;
    _artwork.clear();
  }

  void scheduleArtwork([String? id]) {
    if (isDisposed()) return;
    if (id != null) _artwork.add(id);
    _frame ??= SchedulerBinding.instance.scheduleFrameCallback((_) => flushArtwork());
  }

  void flushArtwork() {
    if (_frame == null) return;
    final batch = _artwork;
    _artwork = {};
    cancelArtwork();
    _publish(batch);
  }

  void applyResolvedSeriesMedia(String id, {required SeriesPlaybackAction activity, DateTime? watched}) =>
      _publish({id}, activity: activity, watched: watched);

  void _publish(Set<String> ids, {bool metadataChanged = false,
      SeriesPlaybackAction? activity, DateTime? watched}) {
    if (isDisposed()) return;
    final updates = <String, WorkspaceSeriesCardModel>{};
    WorkspaceSeriesCardModel update(WorkspaceSeriesCardModel card) {
      final rootId = card.canonicalId;
      if (!ids.contains(rootId)) return card;
      final series = _seriesById[rootId];
      if (series == null) return card;
      final matchedId = int.tryParse(series.externalIds['bangumi']?.trim() ?? '');
      return updates[rootId] = WorkspaceSeriesCardModel(
        canonicalId: card.canonicalId,
        title: !metadataChanged || card.matchStatus == WorkspaceMatchStatus.manual ? card.title :
            WorkspaceMediaType.seriesName(series.displayTitle, card.seasonCount),
        seasonCount: card.seasonCount,
        mediaType: !metadataChanged ? card.mediaType : _category(series, card.isMovie, card.isPureSpecialOnly),
        originalTitle: metadataChanged ? series.originalTitle : card.originalTitle,
        alternateTitles: !metadataChanged ? card.alternateTitles : {...card.alternateTitles, ...?_matchedAliases[rootId]},
        isPureSpecialOnly: card.isPureSpecialOnly,
        hasCover: card.hasCover || series.coverUri != null,
        matchStatus: metadataChanged ? WorkspaceMatchStatus.matched : card.matchStatus,
        episodeCount: card.episodeCount,
        isMovie: card.isMovie,
        movieYearOrDuration: card.movieYearOrDuration,
        action: activity ?? card.action,
        protocols: card.protocols,
        posterFile: poster(rootId) ?? card.posterFile,
        fallbackThumbnailFile: thumbnail(rootId) ?? card.fallbackThumbnailFile,
        discoverySubject: metadataChanged && card.matchStatus != WorkspaceMatchStatus.manual &&
                matchedId != null && matchedId > 0
            ? BangumiSubjectCandidate(
                id: matchedId,
                name: series.originalTitle ?? series.displayTitle,
                nameCn: series.displayTitle,
                coverUrl: series.coverUri,
              )
            : card.discoverySubject,
        remoteCoverUrl: card.remoteCoverUrl,
        isOnlineOnly: card.isOnlineOnly,
        gradientPlaceholder: card.gradientPlaceholder,
        originalResolutionLabel: card.originalResolutionLabel,
        enhancementStatusLabel: card.enhancementStatusLabel,
        lastWatchedAt: watched ?? card.lastWatchedAt,
        addedAt: card.addedAt,
      );
    }

    if (ids.isNotEmpty) {
      final next = _libraryItems.map(update).toList();
      if (metadataChanged || activity != null) next.sort(WorkspaceSeriesCardModel.compareActivity);
      _libraryItems = List.unmodifiable(next);
      _continueItems = List.unmodifiable([
        for (final card in activity == null ? _continueItems : const <WorkspaceContinueCardModel>[])
          if (updates[card.seriesCanonicalId] case final item?)
            WorkspaceContinueCardModel(
              seriesCanonicalId: card.seriesCanonicalId, title: item.title, action: card.action,
              posterFile: item.posterFile ?? card.posterFile, thumbnailFile: card.thumbnailFile,
              remoteCoverUrl: card.remoteCoverUrl, discoverySubject: item.discoverySubject,
              isOnlineOnly: card.isOnlineOnly, gradientPlaceholder: card.gradientPlaceholder, onlineRecent: card.onlineRecent,
              originalResolutionLabel: card.originalResolutionLabel,
              enhancementStatusLabel: card.enhancementStatusLabel, sourceLabel: card.sourceLabel,
            )
          else card,
        if (activity != null) for (final card in next)
          if (card.action.showInContinueWatching)
            WorkspaceContinueCardModel(seriesCanonicalId: card.canonicalId,
              title: card.title, action: card.action, posterFile: card.posterFile, isOnlineOnly: card.isOnlineOnly,
              discoverySubject: card.discoverySubject, remoteCoverUrl: card.remoteCoverUrl,
              gradientPlaceholder: card.gradientPlaceholder, originalResolutionLabel: card.originalResolutionLabel,
              onlineRecent: _continueItems.where((c) => c.seriesCanonicalId == card.canonicalId).firstOrNull?.onlineRecent,
              enhancementStatusLabel: card.enhancementStatusLabel,
              sourceLabel: _endpointsById[card.action.candidates.firstOrNull?.endpointId]?.displayName),
      ]);
    }
    onMediaChanged(updates, metadataChanged, activity != null);
  }
}
