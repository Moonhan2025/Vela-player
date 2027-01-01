import 'dart:async';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart';
import '../../../config/index.dart' show VelaNetworkSettingsStore;
import '../../../media/bangumi/index.dart';
import 'catalog_projection.dart';
import 'workspace_history_and_labels.dart';

/// Resolves a job against its original library and token. Every publication
/// rechecks the active job after asynchronous I/O.
final class WorkspaceMediaResolution {
  WorkspaceMediaResolution({
    required this.controller, required this.cards, required this.history,
    required this.isCurrent, required this.generation, required this.isRetry,
    required this.retryLater, required this.rememberMiss, required this.withCoverAbort,
    required this.allowRemote, required this.allowFrames,
  });

  final VelaPlayerController Function() controller;
  final WorkspaceCatalogProjection cards;
  final WorkspaceHistory history;
  final bool Function(String, Object) isCurrent;
  final int Function() generation;
  final bool Function(String) isRetry;
  final void Function(String) retryLater;
  final void Function(String, ({String seriesCanonicalId, String queryFingerprint})) rememberMiss;
  final Future<T?> Function<T>(Future<T> Function(Completer<void>) run) withCoverAbort;
  final bool Function() allowRemote, allowFrames;

  Future<void> resolveMedia(String id, Object token, {required bool background}) async {
    final target = cards.target(id)!;
    final series = cards.record(id)!;
    final sources = cards.sources(id);
    final library = controller().workspaceLibrary;
    bool valid() => isCurrent(id, token) &&
        library.matchGeneration == generation();
    final resolver = library.getCoverResolver(
      libmpvPath: controller().runtimeConfig.resolveLibmpvPath(),
    );
    final path = target.path;
    final episode = target.episode;
    final ms = episode?.durationMs ?? 0;
    final request = LibraryCoverRequest(
      seriesCanonicalId: id, seriesTitle: series.displayTitle,
      localVideoPath: path, mediaDuration: ms > 0 ? Duration(milliseconds: ms) : null,
      allowRemoteFetch: false, allowFrameExtraction: allowFrames(),
    );
    final negative = library.negativeCache;
    Future<File?> frame(bool hero) async {
      final key = (seriesCanonicalId: id,
          queryFingerprint: 'frame-v2:$hero:$path:$ms:${episode?.episodeKey}');
      if (await negative.isMiss(key) || !valid()) return null;
      final result = hero ? await resolver.resolveHeroBackdropFrame(request)
          : await resolver.resolveFrameThumbnail(request);
      if (valid() && result.file == null && allowFrames()) {
        await negative.recordMiss(key);
      }
      return result.file;
    }

    if (background) {
      await _resolvePoster(series, sources, target.manual, path, resolver, valid,
          metadataOnly: true);
      return;
    }

    Future<void> publish(File file, {bool trusted = false, bool Function()? previewValid}) async {
      final type = await LibraryCoverResolver.classifyHeroArtwork(file, official: trusted);
      if (!valid()) return;
      if (previewValid != null && !previewValid()) return;
      cards.publishPoster(id, file, preview: previewValid != null,
          landscape: type.landscape, poster: type.poster);
    }

    if (cards.poster(id) == null || cards.isEpisodePreview(id) || isRetry(id)) {
      final url = target.manual?.bangumiCoverUrl ?? series.coverUri;
      File? local;
      if (url == null && path != null && target.manual == null) {
        local = await resolver.siblingPoster(path);
        if (!valid()) return;
        if (local != null) await publish(local);
      }
      File? file;
      try {
        file = await _resolvePoster(series, sources, target.manual, path, resolver, valid,
          metadataOnly: local != null,
          onPreview: (f) => publish(f, trusted: true));
      } on HttpException {
        if (valid()) retryLater(id);
      }
      if (!valid()) return;
      if (file != null) {
        await publish(file, trusted: p.basename(file.path).startsWith('bgm_'));
      } else if (local == null && allowRemote() &&
          (url ?? cards.record(id)?.coverUri) != null) {
        retryLater(id);
      }
    }
    if (!valid() || cards.heroPoster(id) != null || cards.landscape(id) != null) return;
    // A verified episode poster is a preview only. It must not win over a
    // binding, poison the Bangumi metadata cache or stop later API retries.
    final current = cards.record(id);
    if (path != null && !isStreamRecentLocator(path) && target.manual == null && current != null &&
        current.coverUri == null && !current.externalIds.containsKey('bangumi') &&
        cards.poster(id) == null) {
      final history = controller().historyStore;
      final previous = history.findByLocator(path);
      // A visible, newly scanned TV episode has no playback history yet.
      // Keep this preview request transient. Never invent a watched episode.
      final entry = previous ?? RecentWatchEntry(
        locator: path, displayTitle: series.displayTitle,
        episodeKey: episode?.episodeKey ?? 'series:$id', seriesKey: id,
        lastOpenedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        lastPosition: Duration.zero, duration: Duration.zero,
      );
      if (history.findManualBangumiBindingForEntry(entry) == null) {
        final poster = await library.thumbCache.matchedPoster(
          entry, online: allowRemote(),
          expectedSeason: episode?.seasonNumber,
          allowCatalog: isRetry(id) &&
              sources.any((s) => s.kind == MediaSourceKind.localFile && s.locator == path),
        );
        if (!valid()) return;
        if (poster != null) {
          await publish(poster, previewValid: () {
            final now = history.findByLocator(path) ?? (previous == null ? entry : null);
            final row = cards.record(id);
            return cards.target(id)?.path == path && cards.target(id)?.manual == null &&
                cards.target(id)?.episode?.seasonNumber == episode?.seasonNumber &&
                row != null && row.coverUri == null && !row.externalIds.containsKey('bangumi') &&
                now != null && now.thumbnailSourceKey == entry.thumbnailSourceKey &&
                now.rejectedBangumiSubjectId == null &&
                now.bangumiSubjectId == null && now.bangumiCoverUrl == null &&
                history.findManualBangumiBindingForEntry(now) == null;
          });
          return;
        }
      }
    }
    if (cards.poster(id) == null && cards.thumbnail(id) == null) {
      final cached = await history.lookupCachedHistoryFrame(
        thumbCache: resolver.thumbCache, rootId: id, sources: sources,
        representativeEpisodeKey: episode?.episodeKey,
        representativeLocalVideoPath: path,
      );
      if (!valid()) return;
      if (cached != null) {
        cards.publishFrame(id, cached);
      }
    }

    if (path == null || !valid()) return;
    if (cards.thumbnail(id) == null &&
        cards.poster(id) == null) {
      final thumb = await frame(false);
      if (!valid() || thumb == null) return;
      cards.publishFrame(id, thumb);
    }
  }

  Future<File?> _resolvePoster(
    LibrarySeriesRecord series, List<SourceItemRef> sources,
    ManualBangumiSeriesBinding? manual, String? path,
    LibraryCoverResolver resolver, bool Function() valid, {bool metadataOnly = false,
      Future<void> Function(File)? onPreview}
  ) async {
    final id = series.canonicalId;
    final canFetch = allowRemote();
    final claims = path == null ? null : MediaTitleSanitizer.parseFilename(path);
    final season = id.startsWith('local_series_arc_') ? cards.target(id)?.episode?.seasonNumber :
        claims?.seasonNumber ?? cards.target(id)?.episode?.seasonNumber;
    final previousSeason = MediaTitleSanitizer.extractSeasonHint(series.displayTitle) ??
        MediaTitleSanitizer.extractSeasonHint(series.originalTitle ?? '');
    final staleSeason = path != null && manual == null && season != null &&
        (previousSeason != null || !series.externalIds.containsKey('_vela_auto_bangumi_v1') ||
            sources.any((s) => s.episodeKey?.startsWith('s01e') == true)) &&
        !id.startsWith('local_series_arc_') &&
        (previousSeason ?? 1) != season && series.externalIds.containsKey('bangumi');
    final hasStem = BangumiTitleMatcher.canAutoMatch(series.displayTitle) ||
        (claims != null && BangumiTitleMatcher.canAutoMatch(claims.cleanSeriesTitle));
    // Old watch entries can outlive a reset and even a restart. Never
    // resurrect their unverified poster on a classifier-owned card.
    final hint = !id.startsWith('local_series_') && hasStem &&
        manual == null && generation() == 0 && (season ?? 1) == 1 &&
        !staleSeason
        ? history.findCachedBangumiHint(series: series, sources: sources)
        : (coverUrl: null, bangumiId: null);
    final known = staleSeason ? null : int.tryParse(series.externalIds['bangumi'] ?? '');
    final cached = known == null || hint.bangumiId == known ? hint.coverUrl : null;
    Future<File?> fetch(String? uri, String? poster) async {
      final settings = VelaNetworkSettingsStore.instance.value;
      bool allowed(String raw) {
        final url = Uri.tryParse(raw);
        return url != null && settings.allowsBangumiUri(url);
      }

      if (uri != null && !allowed(uri)) uri = null;
      if (poster != null && !allowed(poster)) poster = null;
      if (uri != null && LibraryCoverResolver.posterVariants(uri).length > 1) {
        final variants = LibraryCoverResolver.posterVariants(uri);
        final original = await resolver.thumbCache.lookupUsableCover(
            deriveThumbnailCacheKey(variants.first), bangumi: true);
        if (original != null) return original;
        final old = await resolver.thumbCache.lookupUsableCover(
            deriveThumbnailCacheKey(uri), bangumi: true);
        if (old != null && valid()) {
          if (!canFetch || uri == variants.first) return old;
          await onPreview?.call(old);
        }
        if (!valid()) return null;
        poster = uri;
        uri = null;
      }
      final result = await resolver.resolvePoster(LibraryCoverRequest(
        seriesCanonicalId: id, seriesTitle: series.displayTitle,
        manualCoverUri: uri, remotePosterUrl: poster,
        allowRemoteFetch: canFetch, allowFrameExtraction: false,
      ));
      if (result.file != null && poster != null &&
          LibraryCoverResolver.posterVariants(poster).first != result.uri &&
          canFetch && valid()) { retryLater(id); }
      return result.file;
    }

    final uri = manual?.bangumiCoverUrl ?? (staleSeason ? null : series.coverUri);
    File? file;
    if (!metadataOnly && (uri != null || cached != null)) file = await fetch(uri, cached);
    if (!valid() || manual != null || !canFetch || !controller().canInspectRecentBangumi) {
      return file;
    }
    if (file != null && (series.originalTitle != null ||
        (known == null && hint.bangumiId == null))) {
      return file;
    }

    if (!hasStem || ((known != null || series.externalIds.containsKey('_vela_auto_bangumi_v1'))
        && uri != null)) { return file; }
    final negative = controller().workspaceLibrary.negativeCache;
    final key = (seriesCanonicalId: id,
        queryFingerprint: 'match-v4:$season:${series.displayTitle}:${series.originalTitle}:$path:$known');
    rememberMiss(id, key);
    if (await negative.isMiss(key) || !valid()) return file;
    // A legacy history hint may provide a cached image but isn't evidence
    // for persisting an ID. Resolve the actual release via the matcher.
    final subjectId = known;
    BangumiSubjectCandidate? candidate;
    if (subjectId != null && subjectId > 0) {
      final lookup = await withCoverAbort((abort) =>
          controller().lookupRecentBangumiSubject(subjectId, abortTrigger: abort.future));
      if (!valid()) return null;
      candidate = lookup?.subject;
      if (candidate == null && (file != null || lookup?.invalid == false)) {
        if (file == null) retryLater(id);
        return file;
      }
    }
    // A film collection has no single episode identity. Its representative
    // poster may be cached without changing the title or assigning an ID.
    if (known == null && sources.length >= 2 && sources.length <= 10 &&
        sources.every((s) => s.kind == MediaSourceKind.localFile && s.locator != null)) {
      final cover = await _collectionCover(series, sources, valid);
      if (!valid()) return null;
      final repo = controller().workspaceLibrary.currentRepository;
      if (cover != null && repo is LibraryM4Repository) {
        final saved = await repo.m4Transaction((tx) async {
          if (!valid() || !await tx.patchAutoMatchedSeriesMetadata(
              seriesCanonicalId: id, displayTitle: series.displayTitle,
              coverUri: cover, updatedAt: DateTime.now().toUtc())) { return null; }
          return (await tx.series()).where((s) => s.canonicalId == id).singleOrNull;
        });
        if (saved == null || !valid()) return null;
        cards.publishMetadata(id, saved);
        if (metadataOnly) return null;
        return fetch(null, cover);
      }
    }
    candidate ??= await _resolveBangumiPosterViaMatcher(
      series: series, sources: sources, localVideoPath: path, valid: valid,
      season: season,
      onMiss: () => negative.recordMiss(key),
    );
    if (candidate == null || !valid()) return file;
    await negative.forget(key);
    if (!valid()) return null;
    final matchedId = candidate.id;
    final cn = candidate.nameCn.trim();
    final original = candidate.name.trim();
    final title = cn.isEmpty ? original : cn;
    final url = MediaDisplayInfo.normalizeCoverUrl(candidate.coverUrl);
    final repo = controller().workspaceLibrary.currentRepository;
    if (repo is! LibraryM4Repository || title.isEmpty) return file;
    final now = DateTime.now().toUtc();
    final changed = await repo.m4Transaction((tx) async {
      if (!valid()) return false;
      return tx.patchAutoMatchedSeriesMetadata(
        seriesCanonicalId: id, displayTitle: title, originalTitle: original,
        coverUri: url, bangumiId: matchedId, updatedAt: now,
        aliases: [series.displayTitle, ...candidate!.aliases],
      );
    });
    if (!valid()) return null;
    if (changed) {
      cards.publishMetadata(id, LibrarySeriesRecord(
        canonicalId: id, displayTitle: title,
        originalTitle: original.isEmpty ? series.originalTitle : original,
        coverUri: url ?? series.coverUri,
        externalIds: {...series.externalIds, 'bangumi': '${candidate.id}'},
        createdAt: series.createdAt, updatedAt: now,
      ), aliases: [series.displayTitle, ...candidate.aliases]);
    } else if (known != candidate.id) {
      return file;
    }
    if (metadataOnly || url == null || (file != null && (url == uri || url == cached))) return file;
    return await fetch(null, url) ?? file;
  }

  Future<String?> _collectionCover(LibrarySeriesRecord series,
      List<SourceItemRef> sources, bool Function() valid) async {
    final first = sources.where((s) => s.episodeKey == 's01e01').singleOrNull;
    if (first == null || !sources.any((s) => s.episodeKey == 's01e02')) return null;
    final name = p.basenameWithoutExtension(first.locator!);
    final subtitle = RegExp(r'(?:\s|_)(?:Ⅰ|I|1)\s+([^_\[\]]{2,32})$').firstMatch(name)?[1];
    final filmFolder = MediaTitleSanitizer.hasMovieHint(series.displayTitle);
    // A short run of wide film encodes is a hint only. Require a numbered
    // set of single-episode subjects matching the entire local title.
    final wide = sources.every((s) {
      final match = RegExp(r'(\d{3,4})[xX](\d{3,4})').firstMatch(p.basename(s.locator!));
      return match != null && int.parse(match[1]!) > 2 * int.parse(match[2]!);
    });
    if (!(filmFolder && subtitle != null) && !wide && !series.displayTitle.endsWith('电影')) {
      return null;
    }
    final query = MediaTitleSanitizer.sanitizeForNetworkQuery(subtitle ?? series.displayTitle);
    if (!BangumiTitleMatcher.canAutoMatch(query)) return null;
    final options = await withCoverAbort((a) =>
        controller().searchBangumiAnime(query, abortTrigger: a.future));
    if (options == null || !valid()) return null;
    String norm(String value) => MediaTitleSanitizer.normalizeSeriesGroupKey(value)
        .replaceAll(RegExp(r'[^\p{N}\p{L}]', unicode: true), '');
    final stem = norm(series.displayTitle.replaceFirst(RegExp(r'\s*(剧场版|劇場版)$'), ''));
    if (stem.length < 3) return null;
    final movies = options.where((o) => o.episodeCount == 1 &&
        norm(o.nameCn).contains(stem)).toList();
    if (subtitle != null) {
      return movies.where((o) => norm(o.nameCn).endsWith(norm(subtitle)) &&
          RegExp(r'(?:\s|〈)(?:Ⅰ|I|1)\s').hasMatch(o.nameCn)).singleOrNull?.coverUrl;
    }
    const ordinal = ['I','II','III','IV','V','VI','VII','VIII','IX','X'];
    final parts = <BangumiSubjectCandidate>[];
    for (final numeral in ordinal.take(sources.length)) {
      final film = movies.where((o) => RegExp(r'[〈《\s]' + numeral + r'\s')
          .hasMatch(MediaTitleSanitizer.normalizeTitleSymbols(o.nameCn))).singleOrNull;
      if (film == null) return null;
      parts.add(film);
    }
    return parts.first.coverUrl;
  }

  Future<BangumiSubjectCandidate?> _resolveBangumiPosterViaMatcher({
    required LibrarySeriesRecord series,
    required List<SourceItemRef> sources,
    required bool Function() valid,
    required Future<void> Function() onMiss,
    required int? season,
    String? localVideoPath,
  }) async {
    final probes = <String>[];
    final seenQueries = <String>{};
    final folder = localVideoPath == null ? '' : p.basename(p.dirname(localVideoPath));
    final part = RegExp(r'^(?:第([一二三四五六七八九\d]+)部分|(?:part|cour)[ ._-]*(\d+))$',
        caseSensitive: false).firstMatch(folder);
    final partToken = part?[1] ?? part?[2];
    final partNumber = partToken == null ? null : int.tryParse(partToken) ??
        MediaTitleSanitizer.extractSeasonHint('第$partToken季');
    // A later block with no part number could be the second or third cour.
    // Don't cache a first-part poster as the identity for that block.
    if (localVideoPath != null &&
        RegExp(r'^(?:下半(?:部分|段)?|后半(?:部分|段)?)$').hasMatch(folder)) {
      final clean = MediaTitleSanitizer.parseFilename(localVideoPath).cleanSeriesTitle;
      final numbers = <int>{};
      for (final source in sources) {
        if (source.locator == null || p.basename(p.dirname(source.locator!)) != folder) continue;
        final match = RegExp(r'^s(\d+)e(\d+)$').firstMatch(source.episodeKey ?? '');
        if (match != null && int.parse(match[1]!) == season) numbers.add(int.parse(match[2]!));
      }
      if (numbers.isEmpty || !BangumiTitleMatcher.canAutoMatch(clean)) return null;
      final options = await withCoverAbort((a) =>
          controller().searchBangumiAnime(clean, abortTrigger: a.future));
      final confirmed = <BangumiSubjectCandidate>[];
      for (final option in options ?? const <BangumiSubjectCandidate>[]) {
        if (!valid()) return null;
        final forms = [option.name, option.nameCn, ...option.aliases];
        if (!forms.any((s) => RegExp(r'第\d+(?:部分|クール)|\b(?:cour|part)\s*\d+',
            caseSensitive: false).hasMatch(s)) ||
            !forms.any((s) => MediaTitleSanitizer.normalizeSeriesGroupKey(s)
                .startsWith(MediaTitleSanitizer.normalizeSeriesGroupKey(clean))) ||
            !forms.any((s) => MediaTitleSanitizer.extractSeasonHint(s) == season)) {
          continue;
        }
        final episodes = await withCoverAbort((a) =>
            controller().workspaceLibrary.episodeTitles(option.id, a.future));
        if (episodes == null || episodes.isEmpty) {
          if (valid()) retryLater(series.canonicalId);
          return null;
        }
        if (numbers.every(episodes.containsKey)) confirmed.add(option);
      }
      return confirmed.singleOrNull;
    }
    if (localVideoPath != null && sources.length == 1 &&
        MediaTitleSanitizer.hasMovieHint(series.displayTitle)) {
      final parts = p.split(localVideoPath);
      final index = parts.lastIndexWhere((s) => RegExp(r'^(?:剧场版|劇場版|movies?)$',
          caseSensitive: false).hasMatch(s));
      if (index > 0 && index + 2 < parts.length) {
        final subtitle = MediaTitleSanitizer.sanitizeForNetworkQuery(parts[index + 1]);
        final parent = MediaTitleSanitizer.normalizeSeriesGroupKey(parts[index - 1]);
        if (parent.length >= 2 && subtitle.length >= 2 && !subtitle.startsWith('[')) {
          final results = await withCoverAbort((a) =>
              controller().searchBangumiAnime(subtitle, abortTrigger: a.future));
          final movie = results?.where((c) =>
              (c.episodeCount == null || c.episodeCount == 1) &&
              [c.nameCn, c.name, ...c.aliases].any((name) {
                final key = MediaTitleSanitizer.normalizeSeriesGroupKey(name);
                return key.contains(parent) &&
                    key.endsWith(MediaTitleSanitizer.normalizeSeriesGroupKey(subtitle));
              })).singleOrNull;
          if (movie != null) return movie;
        }
      }
    }

    void addProbe(String raw, {required bool isPath}) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty || isStreamRecentLocator(trimmed)) return;
      final claims = MediaTitleSanitizer.parseFilename(trimmed);
      if (isPath && claims.isSpecialOrExtra) return;
      final sanitized = MediaTitleSanitizer.sanitizeForNetworkQuery(
        claims.cleanSeriesTitle,
      );
      if (!BangumiTitleMatcher.canAutoMatch(sanitized)) return;
      if (seenQueries.add(sanitized.toLowerCase())) {
        if (partNumber != null && partNumber > 1) {
          final title = RegExp(r'\b(?:part|cour)\s*\d+\b', caseSensitive: false)
              .hasMatch(sanitized) ? sanitized : '$sanitized Part $partNumber';
          probes.add('$title S${season ?? 1}E01.mkv');
          return;
        }
        // The controller accepts a locator only. Carry the representative
        // season through title-only probes using the existing SxxEyy parser.
        if (season != null && season > 1 && claims.seasonNumber == null) {
          probes.add('$sanitized S${season}E01.mkv');
        } else if (isPath || claims.seasonNumber == null || season == null ||
            claims.seasonNumber == season) {
          probes.add(trimmed);
        }
      }
    }

    if (series.canonicalId.startsWith('local_series_arc_')) {
      addProbe(series.displayTitle, isPath: false);
    }
    if (localVideoPath != null) {
      addProbe(localVideoPath, isPath: true);
    } else {
      for (final s in sources) {
        if (s.kind == MediaSourceKind.localFile && s.locator != null) {
          addProbe(s.locator!, isPath: true);
          if (probes.isNotEmpty) break;
        }
      }
    }
    addProbe(series.displayTitle, isPath: false);
    if (series.originalTitle != null) {
      addProbe(series.originalTitle!, isPath: false);
    }

    var definitive = probes.isNotEmpty;
    for (final probe in probes) {
      if (!valid()) return null;
      final entry = RecentWatchEntry(
        locator: probe,
        displayTitle: series.displayTitle,
        episodeKey: 'series:${series.canonicalId}',
        lastPosition: Duration.zero,
        duration: Duration.zero,
        lastOpenedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
        seriesKey: series.canonicalId,
      );
      final info = await withCoverAbort(
        (abort) => controller().resolveRecentDisplayInfo(
          entry,
          coverInspection: abort,
        ),
      );
      if (!valid() || info == null) return null;
      if (info.source != DisplayTitleSource.bangumiMatched || info.bangumiSubjectId == null) {
        if (info.failureReason != 'no_confident_bangumi_match') definitive = false;
        continue;
      }
      var coverUrl = MediaDisplayInfo.normalizeCoverUrl(info.coverUrl);
      if (coverUrl == null &&
          info.bangumiSubjectId != null &&
          info.bangumiSubjectId! > 0) {
        final lookup = await withCoverAbort(
          (abort) => controller().lookupRecentBangumiSubject(
            info.bangumiSubjectId!,
            abortTrigger: abort.future,
          ),
        );
        coverUrl = MediaDisplayInfo.normalizeCoverUrl(lookup?.subject?.coverUrl);
      }
      return BangumiSubjectCandidate(
        id: info.bangumiSubjectId!, name: info.originalTitle ?? info.primaryTitle,
        nameCn: info.primaryTitle, aliases: info.alternateTitles, coverUrl: coverUrl,
      );
    }
    if (definitive && valid()) await onMiss();
    if (!definitive && valid() && probes.isNotEmpty) retryLater(series.canonicalId);
    return null;
  }
}
