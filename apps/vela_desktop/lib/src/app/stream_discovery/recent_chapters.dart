part of 'playback_session_runtime.dart';

bool _streamRecentHasSeriesCore(RecentWatchEntry entry) =>
    entry.seriesTitle != null;

/// History may be sparse. Only an authoritative catalogue can supply season ordinals.
List<StreamPlayChapter> buildStreamRecentChapters(
  Iterable<RecentWatchEntry> history,
  RecentWatchEntry entry,
  LogicalEpisodeKey selected, {
  ({List<String> aliases, String? title, int? season})? metadata,
  BangumiEpisodeCatalog? catalog,
  BangumiSubjectDetail? subjectDetail,
  int? subjectEpisodeCount,
  StreamEpisodeCatalog? cachedCatalog,
  String? resumePreferredRuleId,
}) {
  final candidates = <RecentWatchEntry>[];
  final seenLocators = <String>{};
  void addCandidate(RecentWatchEntry candidate) {
    if (!seenLocators.add(candidate.locator)) return;
    final parsed = parseStreamRecentLocator(candidate.locator);
    if (parsed == null || parsed.seriesId != selected.resolvedSeriesId) {
      return;
    }
    if (candidate.hasStreamIdentityConflict || candidate.streamSubjectId != entry.streamSubjectId) return;
    candidates.add(candidate);
  }

  addCandidate(entry);
  for (final item in history) {
    addCandidate(item);
  }
  final subjectId = entry.streamSubjectId;
  final detail = subjectDetail?.subjectId == subjectId ? subjectDetail : null;
  final subject = detail == null ? null : BangumiSubjectCandidate(
      id: detail.subjectId, name: detail.name, nameCn: detail.nameCn, aliases: detail.aliases);
  final entries = catalog?.episodes;
  final cached = cachedCatalog ?? (entries is StreamEpisodeCatalog ? entries : null);
  final cachedSubject = subjectId != null && cached?.subject?.id == subjectId ? cached?.subject : null;
  final counts = [subjectEpisodeCount, cachedSubject?.episodeCount, detail?.eps].nonNulls.where((n) => n > 0);
  final authoritative = counts.isEmpty ? null : counts.reduce((a, b) => a > b ? a : b);
  final storedTitles = candidates.map((item) => item.seriesTitle).whereType<String>();
  final official = [detail?.nameCn, detail?.name].whereType<String>()
      .map(streamWorkTitle).whereType<String>();
  final aliases = expandStreamSearchAliases([
    ...official, ...?detail?.aliases, ...?metadata?.aliases,
    if (official.isEmpty) ...storedTitles,
  ].map(streamWorkTitle));
  final provisional = provisionalEpisode(selected.resolvedSeriesId, selected.episodeKey);
  final season =
      provisional?.season ??
      (subject == null ? null : streamSubjectSeason(subject)) ??
      metadata?.season ??
      (official.isEmpty ? storedTitles.map(MediaTitleSanitizer.extractSeasonHint)
          .whereType<int>().firstOrNull : null);
  final rows = StreamEpisodeCatalog.fromCatalog(catalog, subjectId: subjectId ?? 0, season: season);
  final alignment = rows.alignment;
  final byKey = {
    if (subjectId != null)
      for (final row in rows) streamWorkChapterKey(subjectId, row.externalId): row,
  };
  final year = streamSubjectYear(detail) ?? StreamLocalBinding.verifiedYear(cached, subjectId);
  final seriesTitle = official.firstOrNull ?? streamWorkTitle(metadata?.title) ??
      storedTitles.firstOrNull ?? '';
  // Catalogue order is the same order used by the detail page. Sparse
  // history can enrich a row but cannot establish a successor.
  final historyByKey = {for (final item in candidates.reversed) item.episodeKey: item};
  final trusted = subjectId != null && byKey.containsKey(selected.episodeKey) &&
      byKey.length == rows.length && rows.every((row) => row.externalId > 0) &&
      catalog!.isComplete && catalog.issue == null &&
      (catalog.expectedTotal == null || catalog.expectedTotal == rows.length);
  final chapters = <StreamPlayChapter>[];
  for (final key in trusted ? byKey.keys : [selected.episodeKey]) {
    final candidate = historyByKey[key];
    final episode = LogicalEpisodeKey(selected.resolvedSeriesId, key);
    final row = byKey[key];
    final title = streamWorkTitle(row?.title) ?? candidate?.episodeTitle ??
        row?.displayNumber ?? key;
    final kind = row != null && row.type != 0 ? StreamEpisodeKind.special :
        provisional?.movie == true || detail?.isMovie == true && (authoritative ?? 1) == 1 ? StreamEpisodeKind.movie : StreamEpisodeKind.episode;
    final absolute = alignment.absoluteEpisodeNumbers[row?.externalId];
    final ordinal = alignment.seasonEpisodeNumbers[row?.externalId];
    final episodeNumber = kind == StreamEpisodeKind.movie
        ? null
        : absolute ?? provisional?.number ?? candidate?.episodeNumber;
    chapters.add(
      StreamPlayChapter(
        episode: episode,
        subjectId: subjectId,
        subjectEpisodeCount: provisional?.movie == true ? 1 : authoritative,
        catalogComplete: row != null && alignment.catalogComplete,
        year: year,
        originalTitle: streamWorkTitle(detail?.name),
        absoluteEpisodeNumber: absolute,
        seasonEpisodeNumber: ordinal,
        resumePreferredRuleId: episode == selected ? resumePreferredRuleId : null,
        query: StreamEpisodeQuery(
          aliases: aliases,
          seasonNumber: season,
          kind: kind,
          singleFeature: provisional?.movie == true || trusted && row?.type == 0 &&
              rows.where((e) => e.type == 0).length == 1 && authoritative == 1,
          episodeNumber: episodeNumber,
          seasonEpisodeNumber: ordinal == episodeNumber ? null : ordinal,
          year: int.tryParse(year ?? ''),
          episodeTitle: title,
          segmentPart: StreamSegmentPart.none,
        ),
        displayTitle: title,
        seriesTitle: seriesTitle,
        seasonNumber: season,
        episodeNumber: episodeNumber,
        isNonMainFeature: kind == StreamEpisodeKind.special,
        duration: candidate != null && candidate.duration > Duration.zero ? candidate.duration : null,
      ),
    );
  }
  return List<StreamPlayChapter>.unmodifiable(chapters);
}

extension _RecentPlayback on PlaybackSession {
  Future<void> _openStreamRecentEntry(RecentWatchEntry entry) async {
    if (_disposed || enhancementCoordinator.busy || shutdown.updating || shutdown.closing) return;
    _launchRevision++;
    final parsed = parseStreamRecentLocator(entry.locator);
    if (parsed == null || entry.hasStreamIdentityConflict) {
      _reportStreamRecentFailure('最近观看记录无效，无法继续在线播放');
      return;
    }
    final episode = LogicalEpisodeKey(parsed.seriesId, parsed.episodeKey);
    final current = _beginRecentOpen();
    final repo = await _resolveStreamRecentRepository(current);
    if (!current()) return;
    if (repo == null) {
      _reportStreamRecentFailure('没有可用的在线播放来源，请先在播放来源设置中启用规则');
      return;
    }
    final snapshot = await _readStreamRecentRuleSnapshot(repo, current);
    if (!current()) return;
    final rules = <CompiledStreamRule>[
      for (final source in snapshot.enabledSources)
        if (source.compiled.compatible && (source.compiled.playReady || source.compiled.requiresWebview)) source.compiled,
    ];
    if (rules.isEmpty) {
      _reportStreamRecentFailure('没有可用的在线播放来源，请先在播放来源设置中启用规则');
      return;
    }
    final subjectId = entry.streamSubjectId;
    final store = _recentCatalogs;
    final cached = subjectId == null ? null :
        StreamLocalBinding(workspaceLibrary: workspaceLibraryCoordinator).cachedCatalog(subjectId);
    BangumiEpisodeCatalog? catalog = subjectId == null ? null : store?.readEpisodeCatalog(subjectId)?.value;
    bool coversSelected(BangumiEpisodeCatalog? value) => subjectId != null &&
        value != null && value.subjectId == subjectId && value.isComplete && value.issue == null &&
        (value.expectedTotal == null || value.expectedTotal == value.episodes.length) &&
        value.episodes.any((row) => streamWorkChapterKey(subjectId, row.externalId) == episode.episodeKey);
    if (!coversSelected(catalog) && subjectId != null && cached != null &&
        cached.alignment.catalogComplete && (cached.subject == null || cached.subject!.id == subjectId)) {
      catalog = BangumiEpisodeCatalog(subjectId: subjectId, episodes: cached,
          status: BangumiFetchStatus.complete, issue: null);
    }
    BangumiSubjectDetail? detail;
    final fetchCatalog = store != null && subjectId != null;
    if (fetchCatalog && (!coversSelected(catalog) || entry.seriesTitle == null)) {
      final abort = Completer<void>();
      try {
        await Future.wait([
          if (!coversSelected(catalog))
            store.refreshEpisodeCatalog(subjectId, abortTrigger: abort.future).then((refresh) {
              if (!current()) return;
              final attempted = refresh.attemptedValue;
              catalog = coversSelected(attempted) ? attempted : refresh.snapshot?.value ?? attempted ?? catalog;
            }),
          streamSubjectDetail(store.client, subjectId, abortTrigger: abort.future).then((value) {
            if (current() && value?.subjectId == subjectId) detail = value;
          }),
        ]).timeout(const Duration(seconds: 2));
      } catch (_) {
        // History remains playable offline, without guessed numbering.
      } finally {
        if (!abort.isCompleted) abort.complete();
      }
    }
    if (!current()) return;
    String? preferredRule;
    try {
      final progress = await repo.readStreamContinueProgress(episode);
      if (!current()) return;
      final endpoint = progress?.sourceEndpointId;
      if (endpoint != null && endpoint.startsWith('stream-rule:') && !progress!.completed && progress.positionMs > 0) {
        preferredRule = endpoint.substring('stream-rule:'.length);
      }
    } catch (_) {
      if (!current()) return;
    }
    final subject = cached?.subject;
    final metadata = subject != null && subject.id == subjectId
        ? (aliases: subject.aliases, title: streamSubjectTitle(subject),
            season: cached!.alignment.targetSeasonNumber, count: subject.episodeCount)
        : fetchCatalog ? null : await _resolveStreamRecentSubjectMetadata(entry, episode, current);
    if (!current()) return;
    final chapters = buildStreamRecentChapters(
      playbackQueueCoordinator.historyStore.entries,
      entry,
      episode,
      metadata: metadata == null ? null :
          (aliases: metadata.aliases, title: metadata.title, season: metadata.season),
      subjectEpisodeCount: metadata?.count,
      cachedCatalog: cached,
      subjectDetail: detail,
      catalog: catalog,
      resumePreferredRuleId: preferredRule,
    );
    final selected = chapters.where((chapter) => chapter.episode == episode).firstOrNull;
    if (selected == null) {
      _reportStreamRecentFailure('未找到对应的完整章节，无法继续在线播放');
      return;
    }
    final intent = StreamPlayIntent(
      workId: episode.resolvedSeriesId,
      sourceMode: StreamSourceMode.localFirst,
      chapters: chapters,
      selectedEpisode: selected.episode,
      rules: rules,
      autoSelectSource: snapshot.autoSelectSource,
      explicitNearbyAttempt: false,
      automatic: false,
      isPlaying: false,
      startPositionMs: null,
      recentResumeGuard: _guardStreamRecentVersion,
      onVerifiedPlayback: _recordStreamRecentVerifiedPlayback,
    );
    await openStreamPlay(intent);
  }

  Future<SqliteLibraryRepository?> _resolveStreamRecentRepository([bool Function()? current]) async {
    final direct = workspaceLibraryCoordinator.currentRepository;
    if (direct is SqliteLibraryRepository) return direct;
    try {
      final ensured = await workspaceLibraryCoordinator.ensureRepository();
      if (ensured is SqliteLibraryRepository) return ensured;
    } catch (_) {}
    if (current?.call() == false) return null;
    try {
      final resolved = await library?.resolveRepository();
      if (resolved is SqliteLibraryRepository) return resolved;
    } catch (_) {}
    return null;
  }

  Future<StreamRuleBindingSnapshot> _readStreamRecentRuleSnapshot(SqliteLibraryRepository repo, bool Function() current) async {
    try {
      final latest = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
      if (!current() || latest == null) return StreamRuleBindingSnapshot.empty();
      return StreamRuleBindingSnapshot.parseSnapshot(jsonEncode(latest.rules));
    } catch (_) {
      return StreamRuleBindingSnapshot.empty();
    }
  }

  Future<({List<String> aliases, String? title, int? season, int? count})?> _resolveStreamRecentSubjectMetadata(
    RecentWatchEntry entry,
    LogicalEpisodeKey episode,
    bool Function() current,
  ) async {
    if (!displayInfoCoordinator.canInspectRecentBangumi) return null;
    var hasSeriesCore = _streamRecentHasSeriesCore(entry);
    if (!hasSeriesCore) {
      for (final other in playbackQueueCoordinator.historyStore.entries) {
        final parsed = parseStreamRecentLocator(other.locator);
        if (parsed == null || parsed.seriesId != episode.resolvedSeriesId || other.streamSubjectId != entry.streamSubjectId) {
          continue;
        }
        if (_streamRecentHasSeriesCore(other)) {
          hasSeriesCore = true;
          break;
        }
      }
    }
    if (hasSeriesCore) return null;
    final subjectId = entry.streamSubjectId;
    if (subjectId == null) return null;
    final abort = Completer<void>();
    try {
      final lookup = await displayInfoCoordinator
          .lookupRecentBangumiSubject(subjectId, abortTrigger: abort.future)
          .timeout(
            const Duration(seconds: 2),
            onTimeout: () {
              if (!abort.isCompleted) abort.complete();
              return null;
            },
          );
      if (!current()) return null;
      final subject = lookup?.subject;
      if (subject == null || subject.id != subjectId) return null;
      final rawNames = <String?>[subject.nameCn, subject.name, ...subject.aliases];
      final names = expandStreamSearchAliases(rawNames);
      if (names.isEmpty) return null;
      final subjectTitle = subject.nameCn.trim().isNotEmpty
          ? subject.nameCn.trim()
          : subject.name.trim().isNotEmpty
          ? subject.name.trim()
          : names.last;
      return (
        aliases: names,
        title: subjectTitle,
        count: subject.episodeCount,
        season: MediaTitleSanitizer.extractSeasonHint(rawNames.whereType<String>().join(' ')),
      );
    } catch (_) {
      if (!abort.isCompleted) abort.complete();
      return null;
    }
  }

  Future<String?> _guardStreamRecentVersion(StreamIdentity identity) async {
    final asset = identity.assetRevision;
    if (asset == null || asset.trim().isEmpty) return null;
    final repo = await _resolveStreamRecentRepository();
    if (repo == null) return null;
    try {
      final own = await repo.readStreamProgress(identity);
      if (own != null) return null;
      final existing = await repo.readStreamContinueProgress(identity.episode);
      if (existing == null) return null;
      if (existing.positionMs <= 0 && !existing.completed) return null;
      final oldSource = existing.sourceKey;
      if (oldSource == null || oldSource != identity.sourceKey) return null;
      return '播放版本已变化，无法安全沿用上次断点，请从头播放或重新选择播放来源';
    } catch (_) {
      return null;
    }
  }

  Future<void> _recordStreamRecentVerifiedPlayback(String ruleId, String ruleVersion, Uri _) async {
    final repo = await _resolveStreamRecentRepository();
    if (repo == null) return;
    try {
      await StreamSourceSnapshotBinding(
        repositoryResolver: () async => repo,
        clock: () => _nowUtc(),
      ).recordVerifiedPlayback(ruleId: ruleId, ruleVersion: ruleVersion, playedAt: _nowUtc());
    } catch (_) {}
  }

  void _reportStreamRecentFailure(String message) {
    pushToast('在线播放失败', subtitle: message, kind: VelaToastKind.error);
  }
}
