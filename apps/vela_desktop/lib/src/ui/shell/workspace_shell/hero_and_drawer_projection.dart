import 'dart:async';
import 'dart:io';
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../../config/index.dart' show VelaNetworkSettingsStore;
import '../../../media/bangumi/index.dart';
import '../../workspace/workspace.dart';
import '../shell_command_palette_helper.dart';
import 'catalog_projection.dart';
import 'workspace_history_and_labels.dart';
import 'workspace_preferences_and_nav.dart';

final class WorkspacePresentation {
  WorkspacePresentation({
    required this.controller, required this.isDisposed, required this.onChanged,
    required this.cards, required this.nav, required this.catalog, required this.refresh,
    required this.markSeriesVisible, required this.openSubject, required this.allowRemote,
    this.clock, this.onlineDiscoveryHeroLoader, this.discoveryCache,
  });

  final VelaPlayerController Function() controller;
  final bool Function() isDisposed, allowRemote;
  final void Function() onChanged;
  final WorkspaceCatalogProjection cards;
  final WorkspaceNavigation nav;
  final WorkspaceCatalogData? Function() catalog;
  final Future<void> Function() refresh;
  final void Function(Iterable<String>) markSeriesVisible;
  final void Function(BangumiSubjectCandidate) openSubject;
  final DateTime Function()? clock;
  final Future<List<BangumiSubjectCandidate>> Function()? onlineDiscoveryHeroLoader;
  final BangumiDiscoveryCache? discoveryCache;

  List<WorkspaceHeroItem> _onlineHeroItems = const <WorkspaceHeroItem>[];
  bool _onlineHeroLoadStarted = false;
  WorkspaceDrawerModel? _drawerModel;
  List<WorkspaceHeroItem> _heroItems = const <WorkspaceHeroItem>[];
  List<WorkspaceCommandPaletteSeries> _paletteSeries = const [];
  List<WorkspaceCommandPaletteSource> _paletteSources = const [];

  WorkspaceDrawerModel? get drawerModel => _drawerModel;
  List<WorkspaceHeroItem> get heroItems => _heroItems;
  List<WorkspaceCommandPaletteSeries> get paletteSeries => _paletteSeries;
  List<WorkspaceCommandPaletteSource> get paletteSources => _paletteSources;

  void rebuildHero() {
    _heroItems = _buildHeroItems(cards.continueItems, cards.libraryItems);
  }

  void updatePalette(List<WorkspaceSourceEndpointModel> endpoints) {
    updatePaletteSeries();
    _paletteSources = List<WorkspaceCommandPaletteSource>.unmodifiable([
      for (final ep in endpoints)
        WorkspaceCommandPaletteSource(
          endpointId: ep.endpoint.endpointId,
          displayName: ep.endpoint.displayName,
          subtitle: '${ep.effectiveProtocol.displayLabel} · ${ep.seriesCount} 部',
          badge: ep.availability.displayLabel,
        ),
    ]);
  }

  Future<void> loadOnlineHeroFallback() async {
    if (isDisposed() || _onlineHeroLoadStarted) return;
    _onlineHeroLoadStarted = true;
    final network = VelaNetworkSettingsStore.instance;
    if (network.loading) await network.ensureLoaded();
    if (isDisposed() || !network.canRequestBangumi) return;
    final revision = network.revision;
    final policy = BangumiDiscoveryCache.sourcePolicyHash();
    final now = (clock ?? DateTime.now)();
    final injected = onlineDiscoveryHeroLoader;
    if (injected != null) {
      try {
        final subjects = await injected();
        if (!isDisposed() && network.revision == revision && subjects.isNotEmpty) {
          _applyOnlineHeroSubjects(subjects, now);
        }
      } catch (_) {}
      return;
    }
    final cache = discoveryCache ?? BangumiDiscoveryCache.instance;
    final quarter = ((now.month - 1) ~/ 3) + 1;
    final key = 'season:${now.year}-$quarter:20:0';
    try {
      final cached = await cache.readSubjectPage(key, policy: policy);
      if (isDisposed() || revision != network.revision) return;
      if (cached != null && cached.value.items.isNotEmpty) {
        _applyOnlineHeroSubjects(cached.value.items, now);
        if (!cached.isExpiredAt(now)) return;
      }
    } catch (_) {}
    if (!allowRemote()) return;
    final client = HttpBangumiSearchClient();
    try {
      final store = BangumiDiscoveryStore(
        client: client,
        diskCache: cache,
        clock: clock,
      );
      final refresh = await store.refreshCurrentSeason(
        limit: 20,
        offset: 0,
        now: now,
      );
      if (isDisposed() || revision != network.revision) return;
      final items =
          (refresh.attemptedValue ?? refresh.snapshot?.value)?.items ??
          const <BangumiSubjectCandidate>[];
      if (items.isNotEmpty) {
        _applyOnlineHeroSubjects(items, now);
      }
    } catch (_) {
      // Online hero fallback is always fail-open; empty state remains intact.
    } finally {
      client.close();
    }
  }

  void _applyOnlineHeroSubjects(
    List<BangumiSubjectCandidate> subjects,
    DateTime now,
  ) {
    (discoveryCache ?? BangumiDiscoveryCache.instance).rememberSubjects(subjects);
    final quarter = ((now.month - 1) ~/ 3) + 1;
    final seasonName = switch (quarter) {
      1 => '冬',
      2 => '春',
      3 => '夏',
      _ => '秋',
    };
    final seasonLabel = '${now.year} 年 $seasonName季新番';
    final built = <WorkspaceHeroItem>[];
    final seenIds = <int>{};
    for (final subject in subjects) {
      if (subject.id <= 0 || !seenIds.add(subject.id)) continue;
      final title = streamSubjectTitle(subject);
      if (title == null) continue;
      final episodeCount = subject.episodeCount ?? 0;
      final status = episodeCount > 0 ? '共 $episodeCount 集' : '当季热播';
      built.add(
        WorkspaceHeroItem(
          seriesCanonicalId: 'bangumi:${subject.id}',
          title: title,
          statusText: '$seasonLabel · $status',
          primaryButtonLabel: '查看与播放',
          remoteCoverUrl: subject.coverUrl,
          discoverySubject: subject,
          isOnlineOnly: true,
          gradientPlaceholder: CoverGradientSpec.fromTitle(
            title,
            fallbackKey: 'bangumi:${subject.id}',
          ),
        ),
      );
      if (built.length >= 4) break;
    }
    _onlineHeroItems = List<WorkspaceHeroItem>.unmodifiable(built);
    final nextHero = _buildHeroItems(cards.continueItems, cards.libraryItems);
    if (!identical(nextHero, _heroItems)) {
      _heroItems = nextHero;
      if (nav.selectedHeroIndex >= _heroItems.length) {
        nav.resetHero();
      }
      onChanged();
    }
  }

  void updatePaletteSeries() {
    _paletteSeries = List<WorkspaceCommandPaletteSeries>.unmodifiable([
      for (final s in cards.libraryItems)
        WorkspaceCommandPaletteSeries(
          canonicalId: s.canonicalId,
          title: s.title,
          subtitle: s.librarySubtitle,
          keywords: s.searchTitles,
          badge: s.protocols.isEmpty ? null : s.protocols.map((p) => p.shortLabel).join(' / '),
        ),
    ]);
  }

  List<WorkspaceHeroItem> _buildHeroItems(
    List<WorkspaceContinueCardModel> continueCards,
    List<WorkspaceSeriesCardModel> libraryCards,
  ) {
    final items = <WorkspaceHeroItem>[];
    final previews = <String>{};
    for (final s in selectHero(libraryCards, continueCards.firstOrNull?.seriesCanonicalId, cards)) {
      final buttonLabel = s.action.hasUnwatchedGap ? '手动选集' : s.isOnlineOnly
          ? (s.action.state == SeriesPlaybackState.watching ? '继续观看' : '查看与播放')
          : switch (s.action.state) {
              SeriesPlaybackState.watching => '继续播放',
              SeriesPlaybackState.upNext => '播放下一集',
              SeriesPlaybackState.completed => '查看详情',
              SeriesPlaybackState.unavailable => '暂不可播',
              _ => '立即播放',
            };
      items.add(
        WorkspaceHeroItem(
          seriesCanonicalId: s.canonicalId,
          title: s.title,
          statusText: s.action.hasUnwatchedGap ? '缺少第 ${s.action.skippedGapFromEpisode} 集' : s.action.label ?? s.librarySubtitle,
          primaryButtonLabel: buttonLabel,
          action: s.action,
          officialLandscapeBackdropFile: cards.landscape(s.canonicalId),
          highResPosterFile: cards.heroPoster(s.canonicalId),
          qualifiedVideoFrameFile: cards.heroFrame(s.canonicalId),
          remoteCoverUrl: s.remoteCoverUrl,
          discoverySubject: s.discoverySubject,
          isOnlineOnly: s.isOnlineOnly,
          switcherThumbFile: [
            cards.landscape(s.canonicalId), cards.heroFrame(s.canonicalId),
            cards.heroPoster(s.canonicalId), s.posterFile, s.fallbackThumbnailFile,
          ].whereType<File>().where((f) => previews.add(f.path)).firstOrNull,
          gradientPlaceholder: s.gradientPlaceholder,
        ),
      );
    }

    return items.isEmpty ? _onlineHeroItems : List.unmodifiable(items);
  }

  static List<WorkspaceSeriesCardModel> selectHero(
    List<WorkspaceSeriesCardModel> library, String? first, WorkspaceCatalogProjection cards,
  ) {
    int rank(String id) => id == first ? 4 : cards.landscape(id) != null ? 3 :
        cards.heroFrame(id) != null ? 2 : cards.heroPoster(id) != null ? 1 : 0;
    final epoch = DateTime.fromMillisecondsSinceEpoch(0);
    int compare(WorkspaceSeriesCardModel a, WorkspaceSeriesCardModel b) {
      final cmp = rank(b.canonicalId).compareTo(rank(a.canonicalId));
      if (cmp != 0) return cmp;
      final time = (b.lastWatchedAt ?? b.addedAt ?? epoch)
          .compareTo(a.lastWatchedAt ?? a.addedAt ?? epoch);
      return time != 0 ? time : a.canonicalId.compareTo(b.canonicalId);
    }

    // The previous by-ID map kept the last occurrence of each series.
    final seen = <String>{};
    final top = <WorkspaceSeriesCardModel>[];
    for (final card in library.reversed) {
      if (!seen.add(card.canonicalId)) continue;
      final i = top.indexWhere((other) => compare(card, other) < 0);
      if (i < 0 && top.length == 4) continue;
      top.insert(i < 0 ? top.length : i, card);
      if (top.length > 4) top.removeLast();
    }
    return top;
  }

  Future<void> reloadDrawerModel(String seriesCanonicalId, {bool notify = true}) async {
    if (catalog() == null) await refresh();
    final data = catalog();
    if (data == null || isDisposed() || !nav.isDrawerOpen || nav.drawerSeriesId != seriesCanonicalId) return;
    markSeriesVisible([seriesCanonicalId]);

    WorkspaceDrawerModel? project() {
      final overrides = data.overrides;
      final engine = IdentityResolutionEngine(overrides);
      final resolvedId = engine.resolveSeries(seriesCanonicalId);
      final series = cards.record(resolvedId);
      if (series == null) return null;
      final episodes = [...controller().workspaceLibrary.resumeProjection(
          data.episodesByResolvedSeries[resolvedId] ?? const <LibraryEpisodeRecord>[])]
        ..sort((a, b) {
          final season = (a.seasonNumber ?? 1).compareTo(b.seasonNumber ?? 1);
          return season != 0 ? season :
              (a.episodeNumber ?? 0).compareTo(b.episodeNumber ?? 0);
        });
      final seriesSources = cards.sources(resolvedId);
      final facts = data.facts;
      final endpoints = data.endpoints;
      final endpointMap = {for (final ep in endpoints) ep.endpointId: ep};
      final disabledEndpoints = {
        for (final ep in endpoints)
          if (!ep.enabled) ep.endpointId,
      };

      final isMovie = SeriesPlaybackActionResolver.inferIsMovie(
        episodes: episodes, seriesTitle: series.displayTitle,
      );
      final selection = SourceSelectionPolicy(
        identity: engine, facts: facts, disabledEndpoints: disabledEndpoints,
      );
      final primaryAction = SeriesPlaybackActionResolver.resolve(
        resolvedSeriesId: resolvedId,
        episodes: episodes,
        sources: seriesSources,
        isMovie: isMovie,
        selection: selection,
      );
      final pref = data.preferencesByResolvedSeries[resolvedId] ?? const SeriesPreference();
      final manualBindings = data.manualBindings;
      final seriesBindings = data.seriesBindings;
      final episodeBindings = data.episodeBindings;

      final manualBinding = cards.target(resolvedId)?.manual ?? findWorkspaceManualBinding(
        manualBindings,
        series: series,
        sources: seriesSources,
      );
      final bangumiId =
          manualBinding?.bangumiSubjectId.toString() ??
          series.externalIds['bangumi'];
      final matchStatus = manualBinding != null
          ? WorkspaceMatchStatus.manual
          : (bangumiId != null && bangumiId.isNotEmpty
                ? WorkspaceMatchStatus.matched
                : WorkspaceMatchStatus.unmatched);
      final bangumiLabel = switch (matchStatus) {
        WorkspaceMatchStatus.manual =>
          '已人工修正 · #${manualBinding!.bangumiSubjectId}',
        WorkspaceMatchStatus.matched => '已匹配 Bangumi · #$bangumiId',
        WorkspaceMatchStatus.unmatched => '未匹配 Bangumi',
      };

      final danmakuSourcesCount = _countMatchedDanmaku(
        resolvedId: resolvedId,
        episodes: episodes,
        seriesBindings: seriesBindings,
        episodeBindings: episodeBindings,
      );
      final danmakuSummary = danmakuSourcesCount > 0
          ? '已关联 $danmakuSourcesCount 组弹幕匹配缓存'
          : '暂无已缓存弹幕，将在播放时自动聚合匹配';

      final canRevertMerge = overrides.any(
        (o) =>
            o.revertedAt == null &&
            o.kind == IdentityOverrideKind.merge &&
            (o.toSeriesId == resolvedId || o.fromSeriesId == resolvedId),
      );

      final activeEpKey = controller().multiSourcePlayback.activeLogicalEpisode;
      final availableSources = <WorkspaceDrawerSourceOption>[];
      final seenEndpointIds = <String>{};
      for (final s in seriesSources) {
        if (!seenEndpointIds.add(s.endpointId)) continue;
        final ep = endpointMap[s.endpointId];
        final fact = facts[s.key];
        final proto = ep != null ? effectiveProtocol(ep) : MediaSourceProtocol.localDirectory;
        final summary = formatSourceOptionSummary(fact, proto);
        availableSources.add(
          WorkspaceDrawerSourceOption(
            sourceKey: s.key,
            endpointName: ep?.displayName ?? s.endpointId,
            protocol: proto,
            availability: ep != null && !ep.enabled
                ? SourceItemAvailability.disabled
                : (fact?.availability ?? SourceItemAvailability.available),
            summaryLabel: summary,
            isSelected: nav.drawerSelectedSourceKey == s.key,
          ),
        );
      }

      final sourcesByEpisode = <String, List<SourceItemRef>>{};
      for (final source in seriesSources) {
        if (source.episodeKey case final key?) {
          (sourcesByEpisode[key] ??= []).add(source);
        }
      }
      final playable = {
        for (final row in sourcesByEpisode.entries) if (LogicalEpisodeKey.isValid(resolvedId, row.key))
          for (final source in selection.candidates(LogicalEpisodeKey(resolvedId, row.key), row.value))
            source.key,
      };
      final drawerEpisodes = <WorkspaceDrawerEpisodeModel>[
        for (final ep in episodes)
          WorkspaceDrawerEpisodeModel(
            episodeKey: ep.episodeKey,
            episodeNumber: ep.episodeNumber,
            seasonNumber: ep.seasonNumber,
            title: ep.title.trim().isNotEmpty
                ? ep.title
                : (ep.episodeNumber != null ? '第 ${ep.episodeNumber} 集' : '正片'),
            originalFileName: firstOriginalFileName(sourcesByEpisode[ep.episodeKey] ?? const []),
            durationLabel: ep.durationMs > 0 ? formatDurationClock(Duration(milliseconds: ep.durationMs)) : null,
            progress: ep.durationMs > 0 && ep.lastPositionMs > 0
                ? ep.lastPositionMs / ep.durationMs
                : null,
            completed: ep.completed,
            isCurrent:
                activeEpKey?.resolvedSeriesId == resolvedId &&
                activeEpKey?.episodeKey == ep.episodeKey,
            sources: [
              for (final s in sourcesByEpisode[ep.episodeKey] ?? const <SourceItemRef>[])
                WorkspaceDrawerSourceOption(
                  sourceKey: s.key,
                  endpointName:
                      endpointMap[s.endpointId]?.displayName ?? s.endpointId,
                  protocol: endpointMap[s.endpointId] != null
                      ? effectiveProtocol(endpointMap[s.endpointId]!)
                      : MediaSourceProtocol.localDirectory,
                  availability: playable.contains(s.key)
                      ? facts[s.key]?.availability ?? SourceItemAvailability.available
                      : SourceItemAvailability.disabled,
                  summaryLabel: versionLabel(s, formatSourceOptionSummary(
                    facts[s.key],
                    endpointMap[s.endpointId] != null
                        ? effectiveProtocol(endpointMap[s.endpointId]!)
                        : MediaSourceProtocol.localDirectory,
                  )),
                ),
            ],
          ),
      ];

      final firstNumber = drawerEpisodes.firstOrNull?.episodeNumber;
      final primaryButtonLabel = primaryAction.hasUnwatchedGap
          ? '缺少第 ${primaryAction.skippedGapFromEpisode} 集，请选集' : switch (primaryAction.state) {
        SeriesPlaybackState.watching =>
          '继续播放 ${primaryAction.episode?.episodeNumber != null ? '第 ${primaryAction.episode!.episodeNumber} 集' : ''}',
        SeriesPlaybackState.upNext => primaryAction.episode?.episodeNumber == null
            ? '播放下一集' : '播放第 ${primaryAction.episode!.episodeNumber} 集',
        SeriesPlaybackState.completed =>
          firstNumber != null && firstNumber > 0 ? '重温第 $firstNumber 集' : '重温首项',
        SeriesPlaybackState.movie => '播放电影',
        SeriesPlaybackState.unwatched => primaryAction.episode?.episodeNumber == null
            ? '开始播放' : '从第 ${primaryAction.episode!.episodeNumber} 集播放',
        SeriesPlaybackState.unavailable => '暂不可播',
      };

      final posterFile = cards.poster(resolvedId);
      final thumbnailFile = cards.thumbnail(resolvedId);
      return WorkspaceDrawerModel(
        seriesCanonicalId: resolvedId,
        title: cards.libraryItems.firstWhere((s) => s.canonicalId == resolvedId).title,
        subtitle: cards.libraryItems.where((s) => s.canonicalId == resolvedId)
            .first.librarySubtitle,
        primaryActionLabel: primaryButtonLabel.trim(),
        primaryAction: primaryAction,
        posterFile: posterFile,
        fallbackThumbnailFile: thumbnailFile,
        gradientPlaceholder: CoverGradientSpec.fromTitle(
          series.displayTitle,
          fallbackKey: resolvedId,
        ),
        matchStatus: matchStatus,
        bangumiLabel: bangumiLabel,
        danmakuSummary: danmakuSummary,
        preference: pref,
        availableQualitySlots: [
          for (final slot in controller().qualitySlots)
            WorkspaceQualitySlotOption(
              slotRef: slot.customSlotId ?? '${slot.slotIndex}',
              label: slot.name,
            ),
        ],
        availableAudioLanguages: const <String>['jpn', 'chi', 'eng'],
        availableSubtitleLanguages: const <String>['chi', 'jpn', 'eng'],
        episodes: drawerEpisodes,
        availableSources: availableSources,
        selectedSourceKey:
            nav.drawerSelectedSourceKey ??
            (availableSources.isNotEmpty
                ? availableSources.first.sourceKey
                : null),
        canRevertMerge: canRevertMerge,
      );
    }
    final model = project();

    if (isDisposed() || !nav.isDrawerOpen || nav.drawerSeriesId != seriesCanonicalId) {
      return;
    }
    if (model != null) {
      final subject = cards.libraryItems
          .firstWhere((s) => s.canonicalId == model.seriesCanonicalId)
          .discoverySubject;
      if (subject != null) {
        WorkspaceSeriesDrawer.detailActions[model] =
            () => openSubject(subject);
      }
    }
    _drawerModel = model;
    if (notify) onChanged();
  }

  int _countMatchedDanmaku({
    required String resolvedId,
    required List<LibraryEpisodeRecord> episodes,
    required List<DanmakuSeriesBinding> seriesBindings,
    required List<DanmakuEpisodeBinding> episodeBindings,
  }) {
    final epKeys = {for (final e in episodes) e.episodeKey};
    var count = 0;
    for (final b in seriesBindings) {
      if (b.seriesKey == resolvedId) count++;
    }
    for (final b in episodeBindings) {
      if (epKeys.contains(b.key.episodeKey) ||
          b.key.mediaCanonicalId == resolvedId) {
        count++;
      }
    }
    return count;
  }
}
