part of 'playback_session_runtime.dart';

String _streamRecentSeriesCore(String? raw) {
  final text = raw?.trim() ?? '';
  if (text.isEmpty) return '';
  final claims = MediaTitleSanitizer.parseFilename(text);
  var working = claims.cleanSeriesTitle.trim().isNotEmpty ? claims.cleanSeriesTitle.trim() : text;
  working = working.replaceAll(RegExp(r'\b(?:episode|ep)\s*[._-]?\s*\d{1,4}\b', caseSensitive: false), ' ');
  working = working.replaceAll(RegExp(r'第\s*(?:\d{1,4}|[零〇一二两三四五六七八九十百]+)\s*[话話集回]'), ' ');
  while (true) {
    final base = stripStreamSeasonBaseAlias(working);
    if (base == null || base == working) break;
    working = base;
  }
  return working.replaceAll(RegExp(r'[\s._\-–—·:：()\[\]【】]+'), ' ').trim();
}

bool _streamRecentHasSeriesCore(RecentWatchEntry entry) {
  for (final raw in <String?>[entry.bangumiChineseTitle, entry.homeTitle, entry.titleClaims.cleanSeriesTitle, entry.displayTitle]) {
    if (_streamRecentSeriesCore(raw).isNotEmpty) return true;
  }
  return false;
}

List<String> _streamRecentAliases(RecentWatchEntry entry, Iterable<RecentWatchEntry> sameSeries) {
  final rawAliases = <String?>[];
  void addTitle(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return;
    rawAliases.add(trimmed);
    final clean = MediaTitleSanitizer.parseFilename(trimmed).cleanSeriesTitle.trim();
    if (clean.isNotEmpty) rawAliases.add(clean);
  }

  for (final item in <RecentWatchEntry>[entry, ...sameSeries]) {
    addTitle(item.bangumiChineseTitle);
    addTitle(item.homeTitle);
    addTitle(item.titleClaims.cleanSeriesTitle);
    addTitle(item.displayTitle);
  }
  var aliases = expandStreamSearchAliases(rawAliases);
  if (aliases.isEmpty) {
    aliases = expandStreamSearchAliases(<String?>[entry.displayTitle, entry.episodeKey]);
  }
  return aliases;
}

int? _streamRecentSeason(RecentWatchEntry entry, Iterable<RecentWatchEntry> sameSeries) {
  final sources = <RecentWatchEntry>[entry, ...sameSeries];
  for (final item in sources) {
    final season = item.titleClaims.seasonNumber;
    if (season != null && season > 0) return season;
  }
  for (final item in sources) {
    for (final raw in <String?>[item.bangumiChineseTitle, item.homeTitle, item.displayTitle]) {
      final text = raw?.trim();
      if (text == null || text.isEmpty) continue;
      final season = MediaTitleSanitizer.extractSeasonHint(text);
      if (season != null && season > 0) return season;
    }
  }
  return null;
}

String _streamRecentSeriesTitle(RecentWatchEntry entry, Iterable<RecentWatchEntry> sameSeries, List<String> aliases) {
  for (final item in <RecentWatchEntry>[entry, ...sameSeries]) {
    final chinese = item.bangumiChineseTitle?.trim();
    if (chinese != null && chinese.isNotEmpty) return chinese;
    final clean = item.titleClaims.cleanSeriesTitle.trim();
    if (clean.isNotEmpty) return clean;
    final home = item.homeTitle.trim();
    if (home.isNotEmpty) return home;
  }
  if (aliases.isNotEmpty) return aliases.first;
  return entry.episodeKey;
}

StreamEpisodeKind _streamRecentEpisodeKind(FilenameMediaClaims claims, String title) {
  if (RegExp(r'总集|回顾|recap', caseSensitive: false).hasMatch(title)) {
    return StreamEpisodeKind.recap;
  }
  if (RegExp(r'\b(?:ova|oad)\b', caseSensitive: false).hasMatch(title) ||
      RegExp(r'特典|番外').hasMatch(title) ||
      claims.isSpecialOrExtra) {
    return StreamEpisodeKind.ova;
  }
  if (RegExp(r'剧场版|电影|全片').hasMatch(title) || claims.isMovieHint) {
    return StreamEpisodeKind.movie;
  }
  return StreamEpisodeKind.episode;
}

/// History may be sparse. Only an authoritative catalogue can supply season ordinals.
List<StreamPlayChapter> buildStreamRecentChapters(
  Iterable<RecentWatchEntry> history,
  RecentWatchEntry entry,
  LogicalEpisodeKey selected, {
  ({List<String> aliases, String? title, int? season})? metadata,
  BangumiEpisodeCatalog? catalog,
  BangumiSubjectDetail? subjectDetail,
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
    final episodeKey = candidate.episodeKey.trim();
    if (episodeKey.isNotEmpty && episodeKey != parsed.episodeKey) return;
    candidates.add(candidate);
  }

  addCandidate(entry);
  for (final item in history) {
    addCandidate(item);
  }
  final subjectId = _streamRecentSubjectId(entry, selected);
  final detail = subjectDetail?.subjectId == subjectId ? subjectDetail : null;
  final subject = detail == null ? null : BangumiSubjectCandidate(
      id: detail.subjectId, name: detail.name, nameCn: detail.nameCn, aliases: detail.aliases);
  final storedAliases = _streamRecentAliases(entry, candidates);
  final aliases = expandStreamSearchAliases(<String?>[...?metadata?.aliases, detail?.nameCn, detail?.name, ...?detail?.aliases, ...storedAliases]);
  final season = (subject == null ? null : streamSubjectSeason(subject)) ??
      metadata?.season ?? _streamRecentSeason(entry, candidates);
  final rows = StreamEpisodeCatalog.fromCatalog(catalog, subjectId: subjectId ?? 0, season: season);
  final alignment = rows.alignment;
  final byKey = {
    if (subjectId != null)
      for (final row in rows) streamWorkChapterKey(subjectId, row.externalId): row,
  };
  final year = streamSubjectYear(detail);
  final metadataTitle = metadata?.title?.trim() ??
      ((detail?.nameCn.trim().isNotEmpty ?? false) ? detail!.nameCn.trim() : detail?.name.trim());
  final seriesTitle = metadataTitle != null && metadataTitle.isNotEmpty
      ? metadataTitle
      : _streamRecentSeriesTitle(entry, candidates, aliases);
  final prepared =
      <({LogicalEpisodeKey episode, String title, StreamEpisodeKind kind, int? episodeNumber, RecentWatchEntry candidate})>[];
  final seenEpisodes = <String>{};
  for (final candidate in candidates) {
    final parsed = parseStreamRecentLocator(candidate.locator)!;
    if (!seenEpisodes.add(parsed.episodeKey)) continue;
    final episode = LogicalEpisodeKey(parsed.seriesId, parsed.episodeKey);
    final title = candidate.displayTitle.trim().isNotEmpty ? candidate.displayTitle.trim() : parsed.episodeKey;
    final claims = candidate.titleClaims;
    final kind = _streamRecentEpisodeKind(claims, title);
    final episodeNumber = kind == StreamEpisodeKind.movie ? null : (candidate.episodeNumber ?? claims.episodeNumber);
    prepared.add((episode: episode, title: title, kind: kind, episodeNumber: episodeNumber, candidate: candidate));
  }
  final chapters = <StreamPlayChapter>[];
  for (final item in prepared) {
    final episode = item.episode;
    final title = item.title;
    final row = byKey[episode.episodeKey];
    final kind = row != null && row.type != 0 ? StreamEpisodeKind.special : item.kind;
    final absolute = alignment.absoluteEpisodeNumbers[row?.externalId];
    final ordinal = alignment.seasonEpisodeNumbers[row?.externalId];
    final episodeNumber = absolute ?? item.episodeNumber;
    chapters.add(
      StreamPlayChapter(
        episode: episode,
        subjectId: _streamRecentSubjectId(item.candidate, episode),
        catalogComplete: row != null && alignment.catalogComplete,
        year: year,
        originalTitle: detail?.name.trim(),
        absoluteEpisodeNumber: absolute,
        seasonEpisodeNumber: ordinal,
        resumePreferredRuleId: episode == selected ? resumePreferredRuleId : null,
        query: StreamEpisodeQuery(
          aliases: aliases,
          seasonNumber: season,
          kind: kind,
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
        isNonMainFeature: kind != StreamEpisodeKind.episode,
        duration: item.candidate.duration > Duration.zero ? item.candidate.duration : null,
      ),
    );
  }
  chapters.sort((a, b) {
    final an = a.episodeNumber;
    final bn = b.episodeNumber;
    if (an != null && bn != null && an != bn) return an.compareTo(bn);
    if (an != null && bn == null) return -1;
    if (an == null && bn != null) return 1;
    return a.episode.episodeKey.compareTo(b.episode.episodeKey);
  });
  return List<StreamPlayChapter>.unmodifiable(chapters);
}

int? _streamRecentSubjectId(RecentWatchEntry entry, LogicalEpisodeKey episode) {
  final direct = entry.bangumiSubjectId;
  if (direct != null && direct > 0) return direct;
  final numeric = int.tryParse(episode.resolvedSeriesId);
  if (numeric != null && numeric > 0) return numeric;
  for (final raw in <String?>[entry.seriesKey, episode.resolvedSeriesId, entry.episodeKey]) {
    final match = RegExp(r'^bangumi:(\d+)(?::|$)').firstMatch(raw?.trim() ?? '');
    if (match == null) continue;
    final id = int.tryParse(match.group(1)!);
    if (id != null && id > 0) return id;
  }
  return null;
}

extension _RecentPlayback on PlaybackSession {
  Future<void> _openStreamRecentEntry(RecentWatchEntry entry) async {
    if (_disposed || enhancementCoordinator.busy || shutdown.updating || shutdown.closing) {
      return;
    }
    final parsed = parseStreamRecentLocator(entry.locator);
    final entryEpisode = entry.episodeKey.trim();
    if (parsed == null || (entryEpisode.isNotEmpty && entryEpisode != parsed.episodeKey)) {
      _reportStreamRecentFailure('最近观看记录无效，无法继续在线播放');
      return;
    }
    final episode = LogicalEpisodeKey(parsed.seriesId, parsed.episodeKey);
    final repo = await _resolveStreamRecentRepository();
    if (_disposed) return;
    if (repo == null) {
      _reportStreamRecentFailure('没有可用的在线播放来源，请先在播放来源设置中启用规则');
      return;
    }
    final snapshot = await _readStreamRecentRuleSnapshot(repo);
    if (_disposed) return;
    final rules = <CompiledStreamRule>[
      for (final source in snapshot.enabledSources)
        if (source.compiled.compatible && (source.compiled.playReady || source.compiled.requiresWebview)) source.compiled,
    ];
    if (rules.isEmpty) {
      _reportStreamRecentFailure('没有可用的在线播放来源，请先在播放来源设置中启用规则');
      return;
    }
    final subjectId = _streamRecentSubjectId(entry, episode);
    final store = _recentCatalogs;
    BangumiEpisodeCatalog? catalog;
    BangumiSubjectDetail? detail;
    final fetchCatalog = store != null && subjectId != null && episode.episodeKey.startsWith('bangumi:$subjectId:ep:');
    if (fetchCatalog) {
      final abort = Completer<void>();
      try {
        await Future.wait([
          store.refreshEpisodeCatalog(subjectId, abortTrigger: abort.future).then((refresh) {
            catalog = refresh.snapshot?.value ?? refresh.attemptedValue;
          }),
          store.client.fetchSubjectDetail(subjectId, abortTrigger: abort.future).then((value) {
            if (value?.subjectId == subjectId) detail = value;
          }),
        ]).timeout(const Duration(seconds: 2));
      } catch (_) {
        // History remains playable offline, without guessed numbering.
      } finally {
        if (!abort.isCompleted) abort.complete();
      }
    }
    if (_disposed) return;
    String? preferredRule;
    try {
      final progress = await repo.readStreamContinueProgress(episode);
      final endpoint = progress?.sourceEndpointId;
      if (endpoint != null && endpoint.startsWith('stream-rule:') && !progress!.completed && progress.positionMs > 0) {
        preferredRule = endpoint.substring('stream-rule:'.length);
      }
    } catch (_) {}
    final chapters = buildStreamRecentChapters(
      playbackQueueCoordinator.historyStore.entries,
      entry,
      episode,
      metadata: fetchCatalog ? null : await _resolveStreamRecentSubjectMetadata(entry, episode),
      subjectDetail: detail,
      catalog: catalog,
      resumePreferredRuleId: preferredRule,
    );
    if (_disposed) return;
    StreamPlayChapter? selected;
    for (final chapter in chapters) {
      if (chapter.episode == episode) {
        selected = chapter;
        break;
      }
    }
    if (selected == null) {
      _reportStreamRecentFailure('未找到对应的完整章节，无法继续在线播放');
      return;
    }
    final intent = StreamPlayIntent(
      workId: episode.resolvedSeriesId,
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

  Future<SqliteLibraryRepository?> _resolveStreamRecentRepository() async {
    final direct = workspaceLibraryCoordinator.currentRepository;
    if (direct is SqliteLibraryRepository) return direct;
    try {
      final ensured = await workspaceLibraryCoordinator.ensureRepository();
      if (ensured is SqliteLibraryRepository) return ensured;
    } catch (_) {}
    try {
      final resolved = await library?.resolveRepository();
      if (resolved is SqliteLibraryRepository) return resolved;
    } catch (_) {}
    return null;
  }

  Future<StreamRuleBindingSnapshot> _readStreamRecentRuleSnapshot(SqliteLibraryRepository repo) async {
    try {
      final latest = await repo.latestStreamRuleSnapshot(kStreamSourceSnapshotScopeKey);
      if (latest == null) return StreamRuleBindingSnapshot.empty();
      return StreamRuleBindingSnapshot.parseSnapshot(jsonEncode(latest.rules));
    } catch (_) {
      return StreamRuleBindingSnapshot.empty();
    }
  }

  Future<({List<String> aliases, String? title, int? season})?> _resolveStreamRecentSubjectMetadata(
    RecentWatchEntry entry,
    LogicalEpisodeKey episode,
  ) async {
    if (_disposed || !displayInfoCoordinator.canInspectRecentBangumi) {
      return null;
    }
    var hasSeriesCore = _streamRecentHasSeriesCore(entry);
    if (!hasSeriesCore) {
      for (final other in playbackQueueCoordinator.historyStore.entries) {
        final parsed = parseStreamRecentLocator(other.locator);
        if (parsed == null || parsed.seriesId != episode.resolvedSeriesId) {
          continue;
        }
        if (_streamRecentHasSeriesCore(other)) {
          hasSeriesCore = true;
          break;
        }
      }
    }
    if (hasSeriesCore) return null;
    final subjectId = _streamRecentSubjectId(entry, episode);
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
      final subject = lookup?.subject;
      if (subject == null) return null;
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
