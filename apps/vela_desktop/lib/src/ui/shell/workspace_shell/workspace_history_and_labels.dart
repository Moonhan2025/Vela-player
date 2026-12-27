import 'dart:async';
import 'dart:io';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../../config/index.dart' show VelaNetworkSettingsStore;
import '../../../media/bangumi/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../../workspace/workspace.dart';

/// Reconciles legacy history, online favorites and local episode identities.
final class WorkspaceHistory {
  WorkspaceHistory({
    required this.controller, required this.isDisposed, required this.catalog,
    required this.sources, required this.libraryItems, required this.endpoints,
    required this.refresh, required this.onRecovered, this.discoveryCache, this.offlineData,
  });

  final VelaPlayerController Function() controller;
  final bool Function() isDisposed;
  final WorkspaceCatalogData? Function() catalog;
  final Iterable<MapEntry<String, List<SourceItemRef>>> Function() sources;
  final List<WorkspaceSeriesCardModel> Function() libraryItems;
  final MediaSourceEndpoint? Function(String) endpoints;
  final Future<void> Function() refresh;
  final ValueChanged<WorkspaceCatalogData> onRecovered;
  final BangumiDiscoveryCache? discoveryCache;
  final BangumiDataFallbackClient? offlineData;
  List<StreamFavorite> _streamFavorites = const <StreamFavorite>[];
  StreamHistoryTitles? _historyTitles;
  Map<int, BangumiSubjectCandidate> _onlineSubjects = const {};

  Future<void> restoreTitles([List<StreamFavorite>? favorites]) async {
    if (favorites != null) _streamFavorites = favorites;
    final resolver = _historyTitles ??= StreamHistoryTitles(
      controller().historyStore,
      discovery: discoveryCache ?? BangumiDiscoveryCache.instance,
      offline: offlineData ?? BangumiDataFallbackClient.shared,
      client: controller().streamPlaybackSession.streamSubjectClient,
    );
    final result = await resolver.restore(
      favorites: _streamFavorites,
      // The continue shelf shows at most six distinct works.
      visibleCoverIds: controller().recentWatch.map((e) => e.streamSubjectId)
          .whereType<int>().toSet().take(6).toSet(),
      library: catalog()?.allSeries ?? const [],
      onRecovered: (subject) {
        final data = catalog();
        if (!isDisposed() && data != null && identical(_historyTitles, resolver)) {
          _onlineSubjects = Map.unmodifiable({..._onlineSubjects, subject.id: subject});
          onRecovered(data);
        }
      },
    );
    if (!isDisposed() && identical(_historyTitles, resolver)) {
      _onlineSubjects = result;
    }
  }

  String? entryTitle(RecentWatchEntry entry) {
    final store = controller().historyStore;
    return streamWorkTitle(store.getManualTitle(entry.episodeKey)) ??
        streamWorkTitle(store.findManualBangumiBindingForEntry(entry)?.displayTitle) ??
        entry.seriesTitle;
  }

  void reset() {
    _historyTitles?.dispose();
    _historyTitles = null;
    _onlineSubjects = const {};
  }

  /// Legacy local entries are joined by exact path only. Ambiguous paths
  /// remain independent. No guesses by title, no mutation of resume state.
  Future<List<({String title, String detail, DateTime at, VoidCallback open})>>
      historyRows() async {
    final result = <String, ({String title, String detail, DateTime at, VoidCallback open})>{};
    final library = controller().workspaceLibrary;
    final openedAt = await library.openedSnapshot();
    final paths = <String, Set<LogicalEpisodeKey>>{};
    if (catalog() == null) await refresh();
    if (controller().recentWatch.any((e) => e.streamSubjectId != null && e.seriesTitle == null)) {
      await restoreTitles();
    }
    final data = catalog();
    final legacy = controller().recentWatch;
    final exact = <LogicalEpisodeKey, RecentWatchEntry>{};
    final names = {for (final card in libraryItems()) card.canonicalId: card.title};
    for (final entry in sources()) {
      for (final source in entry.value) {
        if (source.kind != MediaSourceKind.localFile || source.locator == null ||
            source.episodeKey == null || !LogicalEpisodeKey.isValid(entry.key, source.episodeKey!)) {
          continue;
        }
        (paths[normalizeTitleLocator(source.locator!)] ??= {}).add(
            LogicalEpisodeKey(entry.key, source.episodeKey!));
      }
    }
    for (final item in legacy) {
      if (isStreamRecentLocator(item.locator)) {
        final parsed = parseStreamRecentLocator(item.locator);
        if (parsed == null || parsed.episodeKey != item.episodeKey) continue;
        final id = item.streamSubjectId;
        final subject = _onlineSubjects[id];
        final title = entryTitle(item) ?? (subject == null ? null : streamSubjectTitle(subject)) ??
            (id != null ? 'Bangumi #$id' : parsed.seriesId);
        final number = item.episodeNumber;
        final detail = [
          if (number != null && number > 0 && (number != 1 || subject?.episodeCount != 1))
            '第 $number 集',
          if (item.episodeTitle.isNotEmpty && item.episodeTitle != title) item.episodeTitle,
          if (item.duration > Duration.zero) '${(item.progress * 100).round()}%',
        ].join(' · ');
        result[item.locator] = (title: title, detail: detail, at: item.lastOpenedAt,
          open: () => unawaited(controller().openRecentEntry(item)));
        continue;
      }
      final path = normalizeTitleLocator(item.locator);
      final key = paths[path]?.singleOrNull;
      if (key != null) {
        exact.putIfAbsent(key, () => item);
      } else if (p.isAbsolute(item.locator)) {
        result[path] = (title: item.bangumiChineseTitle ?? item.displayTitle,
          detail: '本地视频', at: item.lastOpenedAt,
          open: () => unawaited(controller().openRecentEntry(item)));
      }
    }
    if (data != null) {
      for (final entry in data.episodesByResolvedSeries.entries) {
        for (final ep in entry.value) {
          if (!LogicalEpisodeKey.isValid(entry.key, ep.episodeKey)) continue;
          final key = LogicalEpisodeKey(entry.key, ep.episodeKey);
          final old = exact[key];
          final dates = [ep.lastWatchedAt, old?.lastOpenedAt, openedAt(key)]
              .whereType<DateTime>().toList()..sort();
          if (dates.isEmpty) continue;
          final n = ep.episodeNumber;
          final season = ep.seasonNumber;
          final detail = n == null ? ep.title :
              '${season == null ? '' : '第 $season 季 · '}第 $n 集';
          result['${entry.key.length}:${entry.key}${ep.episodeKey}'] = (
            title: names[entry.key] ?? ep.title, detail: detail, at: dates.last,
            open: () => unawaited(controller().openLogicalEpisode(key,
              legacyBookmark: ep.lastWatchedAt == null && old != null && old.lastPosition > Duration.zero
                ? (positionMs: old.lastPosition.inMilliseconds, at: old.lastOpenedAt) : null)));
        }
      }
    }
    return result.values.toList()..sort((a,b) => b.at.compareTo(a.at));
  }

  Future<void> showHistory(BuildContext context) async {
    final rows = await historyRows();
    if (isDisposed() || !context.mounted) return;
    final play = await showDialog<VoidCallback>(context: context, builder: (ctx) {
      final tokens = VelaAppearanceScope.of(context);
      return Dialog(backgroundColor: tokens.surfaceColor, child: SizedBox(
        width: 510, height: 550, child: Column(children: [
          ListTile(leading: Icon(Icons.history_rounded, color: tokens.accentColor),
            title: const Text('观看历史', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600)),
            trailing: IconButton(tooltip: '关闭', onPressed: () => Navigator.pop(ctx),
              icon: const Icon(Icons.close, color: Colors.white70))),
          Divider(height: 1, color: tokens.hairlineBorderColor),
          Expanded(child: rows.isEmpty
              ? const Center(child: Text('暂无观看历史', style: controlCenterSecondaryText))
              : ListView.builder(itemCount: rows.length, itemBuilder: (_, i) {
                  final row = rows[i];
                  final t = row.at.toLocal();
                  String pad(int n) => n.toString().padLeft(2, '0');
                  return ListTile(
                    leading: const Icon(Icons.play_circle_outline, color: Colors.white60),
                    title: Text(row.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: controlCenterSettingLabel),
                    subtitle: Text(row.detail, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: controlCenterSecondaryText),
                    trailing: Text('${t.year}-${pad(t.month)}-${pad(t.day)}  ${pad(t.hour)}:${pad(t.minute)}',
                        style: controlCenterSecondaryText),
                    onTap: () => Navigator.pop(ctx, row.open));
                })),
        ])));
    });
    if (!isDisposed() && context.mounted) play?.call();
  }

  static String _normalizeOnlineTitleKey(String raw) => raw
      .trim()
      .toLowerCase()
      .replaceAll(RegExp(r'[\s\-_·:：!！?？,，.。/\\()（）\[\]【】「」『』]+'), '');

  void mergeOnlineEntries({
    required Map<String, LibrarySeriesRecord> rootRecords,
    required Map<String, ManualBangumiSeriesBinding> manualBindings,
    required Map<String, ManualBangumiSeriesBinding> historyBindings,
    required List<WorkspaceSeriesCardModel> seriesList,
    required List<({WorkspaceContinueCardModel card, DateTime? watchedAt})>
    continueList,
  }) {
    final recents = controller().recentWatch;
    if (_streamFavorites.isEmpty && !recents.any((e) => isStreamRecentLocator(e.locator))) return;

    // Build local deduplication indices (prefer local when local files exist).
    final localBangumiIds = <int>{};
    final localTitleKeys = <String>{};
    for (final series in rootRecords.values) {
      final bgmRaw = series.externalIds['bangumi'];
      final bgmId = bgmRaw != null ? int.tryParse(bgmRaw.trim()) : null;
      if (bgmId != null && bgmId > 0) {
        localBangumiIds.add(bgmId);
        continue;
      }
      final titleKey = _normalizeOnlineTitleKey(series.displayTitle);
      if (titleKey.isNotEmpty) localTitleKeys.add(titleKey);
      final origKey = _normalizeOnlineTitleKey(series.originalTitle ?? '');
      if (origKey.isNotEmpty) localTitleKeys.add(origKey);
    }
    for (final binding in <ManualBangumiSeriesBinding>[
      ...manualBindings.values,
      ...historyBindings.values,
    ]) {
      if (binding.bangumiSubjectId > 0) {
        localBangumiIds.add(binding.bangumiSubjectId);
      }
    }
    for (final card in seriesList) {
      if (card.discoverySubject != null) continue;
      for (final title in card.searchTitles) {
        final key = _normalizeOnlineTitleKey(title);
        if (key.isNotEmpty) localTitleKeys.add(key);
      }
    }

    // 1. Index online favorites by canonical key (`bangumi:<id>`).
    final favByKey = <String, ({StreamFavorite fav, BangumiSubjectCandidate subject})>{};
    for (final fav in _streamFavorites) {
      final subject = streamFavoriteSubject(fav);
      if (subject == null) continue;
      favByKey['bangumi:${subject.id}'] = (fav: fav, subject: subject);
    }

    // 2. Index latest online watch progress (`vela-stream://...`) by canonical key.
    final recentByKey = <String, RecentWatchEntry>{};
    for (final entry in recents) {
      if (!entry.locator.startsWith(kStreamRecentLocatorPrefix)) continue;
      final parsed = parseStreamRecentLocator(entry.locator);
      if (parsed == null || parsed.episodeKey != entry.episodeKey) continue;
      // Legacy opaque chapters can display their own stored name, but
      // cannot donate a title or authorize automatic repairs.
      final legacyId = streamWorkSubjectId(parsed.seriesId);
      final id = entry.streamSubjectId ??
          (!parsed.episodeKey.startsWith('bangumi:') && entry.bangumiSubjectId == legacyId
              ? legacyId : null);
      final key = id == null ? 'stream:${parsed.seriesId}' : 'bangumi:$id';
      final prev = recentByKey[key];
      if (prev == null || entry.lastOpenedAt.isAfter(prev.lastOpenedAt)) {
        recentByKey[key] = entry;
      }
    }

    final allKeys = <String>{...favByKey.keys, ...recentByKey.keys};
    for (final key in allKeys) {
      final favPair = favByKey[key];
      final recent = recentByKey[key];
      final subjectId = streamWorkSubjectId(key);
      final resolved = _onlineSubjects[subjectId] ?? favPair?.subject;
      final title = (recent == null ? null : entryTitle(recent)) ??
          (resolved == null ? null : streamSubjectTitle(resolved));
      final rawTitle = title ?? (subjectId == null ? key : 'Bangumi #$subjectId');

      // Deduplicate against local library (local always wins).
      if (subjectId != null && localBangumiIds.contains(subjectId)) continue;
      final normTitle = _normalizeOnlineTitleKey(rawTitle);
      if (recent == null && normTitle.isNotEmpty && localTitleKeys.contains(normTitle)) continue;
      if (recent == null && favPair != null) {
        final origNorm = _normalizeOnlineTitleKey(favPair.subject.name);
        if (origNorm.isNotEmpty && localTitleKeys.contains(origNorm)) continue;
      }

      final rawCoverUrl =
          resolved?.coverUrl?.trim() ??
          recent?.bangumiCoverUrl?.trim();
      final coverUrl = VelaNetworkSettingsStore.instance.allowedCover((rawCoverUrl != null && rawCoverUrl.isNotEmpty)
          ? rawCoverUrl
          : (subjectId != null && subjectId > 0 ? bangumiSubjectLargeCoverUrl(subjectId) : null));
      final candidate = BangumiSubjectCandidate(
        id: subjectId ?? 0,
        name: streamWorkTitle(resolved?.name) ?? title ?? '',
        nameCn: title ?? '',
        coverUrl: coverUrl,
        aliases: resolved?.aliases.map(streamWorkTitle).whereType<String>().toList() ?? const [],
        episodeCount: resolved?.episodeCount,
        score: resolved?.score, rank: resolved?.rank,
      );

      double? progress;
      String? actionLabel;
      if (recent != null) {
        if (recent.duration.inMilliseconds > 0 &&
            recent.lastPosition.inMilliseconds > 0) {
          progress = (recent.lastPosition.inMilliseconds /
                  recent.duration.inMilliseconds)
              .clamp(0.0, 1.0);
        }
        final epNum = recent.episodeNumber;
        actionLabel = epNum != null && epNum > 0
            ? '继续观看 第 $epNum 集'
            : '继续观看';
      }

      final action = SeriesPlaybackAction.online(
        state: recent != null
            ? SeriesPlaybackState.watching
            : SeriesPlaybackState.unwatched,
        label: actionLabel,
        progress: progress,
        startPositionMs: recent?.lastPosition.inMilliseconds ?? 0,
      );
      final gradient = CoverGradientSpec.fromTitle(
        rawTitle,
        fallbackKey: key,
      );

      seriesList.add(
        WorkspaceSeriesCardModel(
          canonicalId: key,
          title: rawTitle,
          originalTitle: candidate.name,
          alternateTitles: candidate.aliases,
          episodeCount: candidate.episodeCount ?? 0,
          action: action,
          remoteCoverUrl: coverUrl,
          discoverySubject: candidate,
          isOnlineOnly: true,
          matchStatus: subjectId != null && subjectId > 0
              ? WorkspaceMatchStatus.matched
              : WorkspaceMatchStatus.unmatched,
          gradientPlaceholder: gradient,
          lastWatchedAt: recent?.lastOpenedAt,
          addedAt: favPair?.fav.createdAt ?? recent?.lastOpenedAt,
        ),
      );

      if (recent != null) {
        continueList.add((
          card: WorkspaceContinueCardModel(
            seriesCanonicalId: key,
            title: rawTitle,
            action: action,
            remoteCoverUrl: coverUrl,
            discoverySubject: candidate,
            isOnlineOnly: true,
            gradientPlaceholder: gradient,
            sourceLabel: '在线',
          ),
          watchedAt: recent.lastOpenedAt,
        ));
      }
    }
  }

  Future<File?> lookupCachedHistoryFrame({
    required RecentThumbCache thumbCache,
    required String rootId,
    required List<SourceItemRef> sources,
    required String? representativeEpisodeKey,
    required String? representativeLocalVideoPath,
  }) async {
    final normalizedRep = representativeLocalVideoPath == null
        ? null
        : normalizeTitleLocator(representativeLocalVideoPath);
    final sourceLocators = <String>{
      for (final s in sources)
        if (s.locator != null) normalizeTitleLocator(s.locator!),
    };
    final keysToTry = <String>[];
    for (final entry in controller().historyStore.entries) {
      if (isStreamRecentLocator(entry.locator)) continue;
      final thumbKey = entry.thumbnailKey;
      if (thumbKey == null) continue;
      final entryLoc = normalizeTitleLocator(entry.locator);
      final matchesRep =
          (normalizedRep != null && entryLoc == normalizedRep) ||
          (entry.seriesKey == rootId && representativeEpisodeKey != null &&
              entry.episodeKey == representativeEpisodeKey);
      if (matchesRep) {
        keysToTry.insert(0, thumbKey);
      } else if (entry.seriesKey == rootId ||
          sourceLocators.contains(entryLoc)) {
        keysToTry.add(thumbKey);
      }
    }
    for (final key in keysToTry) {
      final file = await thumbCache.lookupUsableCover(key);
      if (file != null && await LibraryCoverResolver.isUsableHistoryFrame(file)) {
        return file;
      }
    }
    return null;
  }

  ({String? coverUrl, int? bangumiId}) findCachedBangumiHint({
    required LibrarySeriesRecord series,
    required List<SourceItemRef> sources,
  }) {
    final displayMap = controller().displayInfoListenable.value;
    final normalizedLocators = <String>{
      for (final s in sources)
        if (s.locator?.trim().isNotEmpty == true) normalizeTitleLocator(s.locator!),
    };
    // displayIdentityKeyFor may itself return a bare episode key. Never
    // consult it here. Prefer exact scopes over an inferred folder match.
    for (final key in ['series:${series.canonicalId}', ...normalizedLocators]) {
      final info = displayMap[key];
      final url = MediaDisplayInfo.normalizeCoverUrl(info?.coverUrl);
      if (url != null) return (coverUrl: url, bangumiId: info?.bangumiSubjectId);
    }

    for (final entry in controller().historyStore.entries) {
      if (isStreamRecentLocator(entry.locator)) continue;
      final url = MediaDisplayInfo.normalizeCoverUrl(entry.bangumiCoverUrl);
      if (url == null) continue;
      final entryLoc = normalizeTitleLocator(entry.locator);
      if (entry.seriesKey == series.canonicalId || normalizedLocators.contains(entryLoc)) {
        return (coverUrl: url, bangumiId: entry.bangumiSubjectId);
      }
    }
    // A shared scan root is never a series folder. Require the scanner to
    // independently assign the historical file to this very same series.
    final roots = <String, String>{};
    for (final source in sources) {
      final locator = source.locator;
      final uri = endpoints(source.endpointId)?.baseUri;
      if (source.kind != MediaSourceKind.localFile || locator == null ||
          uri == null || !uri.isScheme('file')) {
        continue;
      }
      final root = p.normalize(uri.toFilePath());
      final folder = p.dirname(p.normalize(locator));
      if (p.isWithin(root, folder)) roots[normalizeTitleLocator(folder)] = root;
    }
    if (roots.isNotEmpty) {
      for (final entry in controller().historyStore.entries) {
        if (isStreamRecentLocator(entry.locator)) continue;
        final root = roots[normalizeTitleLocator(p.dirname(p.normalize(entry.locator)))];
        final url = MediaDisplayInfo.normalizeCoverUrl(entry.bangumiCoverUrl);
        if (root == null || url == null ||
            (entry.seriesKey != null && entry.seriesKey != series.canonicalId)) {
          continue;
        }
        final inferred = LocalMediaClassifier.classify(filePath: entry.locator, rootPath: root);
        if (inferred.seriesCanonicalId == series.canonicalId) {
          return (coverUrl: url, bangumiId: entry.bangumiSubjectId);
        }
      }
    }
    return const (coverUrl: null, bangumiId: null);
  }

  String? formatEnhancementLabel(SeriesPreference? pref) {
    final slotRef = pref?.slotRef;
    if (slotRef == '0') return null;
    if (slotRef != null && slotRef.isNotEmpty) return '超分';
    if (controller().enhancementStatus.value.enabled &&
        controller().activeSlot > 0) {
      return '超分';
    }
    return null;
  }
}

String bangumiSubjectLargeCoverUrl(int subjectId) =>
    '${VelaNetworkSettingsStore.instance.value.effectiveBangumiBaseUrl}/v0/subjects/$subjectId/image?type=large';

String normalizeTitleLocator(String locator) =>
    locator.trim().replaceAll('\\', '/').toLowerCase();

MediaSourceProtocol effectiveProtocol(MediaSourceEndpoint ep) =>
    ep.protocol ??
    (ep.kind == MediaSourceKind.localFile
        ? MediaSourceProtocol.localDirectory
        : MediaSourceProtocol.webdav);

String? formatResolutionLabel(SourceItemFacts? facts) {
  if (facts == null) return null;
  final hint = facts.resolutionHint?.trim();
  if (hint != null && hint.isNotEmpty) return hint;
  final height = facts.videoHeight;
  if (height == null || height <= 0) return null;
  if (height >= 2160) return '4K';
  if (height >= 1080) return '1080p';
  if (height >= 720) return '720p';
  return '${height}p';
}


String versionLabel(SourceItemRef source, String summary) {
  final path = source.locator;
  if (source.kind != MediaSourceKind.localFile || path == null || path.contains('://')) {
    return summary;
  }
  final file = p.basename(path);
  final parent = p.basename(p.dirname(path));
  final root = p.rootPrefix(path);
  return [
    summary,
    if (parent.isNotEmpty && parent != '.' && !root.contains(parent) &&
        parent.toLowerCase() != Platform.environment['USERNAME']?.toLowerCase()) parent,
    file,
  ].join(' · ');
}

String formatSourceOptionSummary(
  SourceItemFacts? facts,
  MediaSourceProtocol protocol,
) {
  final parts = <String>[
    if (facts != null && formatResolutionLabel(facts) != null)
      formatResolutionLabel(facts)!,
    if (facts?.container != null && facts!.container!.isNotEmpty)
      facts.container!.toUpperCase(),
    if (facts?.fileSizeBytes != null && facts!.fileSizeBytes! > 0)
      '${(facts.fileSizeBytes! / (1024 * 1024)).round()} MB',
    if (protocol == MediaSourceProtocol.emby ||
        protocol == MediaSourceProtocol.jellyfin)
      (facts?.directPlay ?? true) ? 'Direct Play' : '转码回退',
  ];
  return parts.isEmpty ? protocol.displayLabel : parts.join(' · ');
}

String? firstOriginalFileName(Iterable<SourceItemRef> refs) {
  for (final r in refs) {
    final loc = r.locator?.trim();
    if (loc != null && loc.isNotEmpty) {
      return p.basename(loc);
    }
  }
  return null;
}

String formatDurationClock(Duration d) {
  final total = d.inSeconds;
  final h = total ~/ 3600;
  final m = (total % 3600) ~/ 60;
  final s = total % 60;
  if (h > 0) {
    return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
  return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}
