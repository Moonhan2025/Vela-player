import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../danmaku/danmu_api_sidecar_client.dart';
import '../../danmaku/danmu_search_terms.dart';
import '../../danmaku/danmu_match_service.dart';
import '../../danmaku/danmaku_binding_store.dart';
import '../../danmaku/vela_danmaku_pipeline.dart';
import '../../media/bangumi/index.dart';

import 'session_lifecycle.dart';

/// Matching and binding share the coordinator's original cache. Sidecar
/// catalogue IDs are evidence for comments only, never metadata subject IDs.
final class BindingEvidence {
  BindingEvidence(this._session, this._cachedSubjectYear, this._rememberMatchedPoster);

  final SessionLifecycle _session;
  final int? Function(int)? _cachedSubjectYear;
  final void Function(MediaItem, String)? _rememberMatchedPoster;

  static int? _labelOffset(String label, String? title, int? ordinal) {
    final number = DanmuSearchTerms.episodeEvidence(DanmuSearchTerms.episodeLabel(label, title)).number;
    return number == null || ordinal == null || number == ordinal ? null : number - ordinal;
  }

  /// Stage a calibrated series before publishing the selected comments.
  Future<void> rememberManualSeries({
    required int? providerEpisodeNumber,
    required MediaItem item,
    required MediaEpisodeIdentity? identity,
    required String label,
    required String serverUrl,
    required String serverLabel,
    String? catalogId,
    String? bangumiTitle,
  }) async {
    final key = bindingKeyFor(item, identity);
    if (!key.isValid) return;
    final now = _session.clock();
    final context = searchTitlesFor(item, identity, null);
    if (context.nonMain ||
        DanmuSearchTerms.nonTv(bangumiTitle ?? label) ||
        DanmuSearchTerms.special.hasMatch('$label ${bangumiTitle ?? ''}')) {
      return;
    }
    final sourceNumber =
        context.seasonEpisode ??
        context.absolute ??
        identity?.episodeNumber ??
        MediaTitleSanitizer.parseFilename(matchName(item, identity)).episodeNumber;
    final selected =
        providerEpisodeNumber ??
        DanmuSearchTerms.episodeEvidence(DanmuSearchTerms.episodeLabel(label, bangumiTitle)).number;
    final seriesStore = seriesBindingStore;
    if (sourceNumber == null || (selected != null && selected <= 0)) return;
    if (catalogId != null && catalogId.isNotEmpty && seriesStore != null) {
      final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(matchName(item, identity));
      final seriesKey = bindingSeriesKeyFor(item, identity, fallbackTitle: parsedName.title);
      if (seriesKey.isNotEmpty) {
        final resolvedBangumiTitle = (bangumiTitle ?? '').trim();
        await seriesStore.putSeries(
          DanmakuSeriesBinding(
            seriesKey: seriesKey,
            bangumiId: int.tryParse(catalogId) ?? 0,
            catalogId: catalogId,
            seasonNumber: context.season,
            partNumber: context.part,
            numberingMode: context.seasonEpisode == null ? 'absolute' : 'season',
            startEpisode: sourceNumber,
            labelOffset: _labelOffset(label, bangumiTitle, selected),
            episodeOffset: (selected ?? sourceNumber) - sourceNumber,
            mappingEvidence: 'manual',
            bangumiTitle: resolvedBangumiTitle.isNotEmpty ? resolvedBangumiTitle : label,
            serverUrl: serverUrl,
            serverLabel: serverLabel,
            updatedAt: now,
            isManual: true,
          ),
        );
      }
    }
  }

  Future<void> persistDanmakuBinding(DanmakuEpisodeBinding binding, MediaEpisodeIdentity? identity) {
    final store = _session.bindings;
    if (store is DiskDanmakuBindingStore && identity != null) {
      return store.putWithIdentity(binding, identity);
    }
    return store.put(binding);
  }

  bool _conflictingYear(DanmuSearchContext context) {
    final id = context.bangumiId;
    if (!context.online || id == null || context.year == null) return false;
    final cached = _cachedSubjectYear?.call(id);
    return cached != null && cached != context.year;
  }

  DanmakuSeriesBinding? seriesFor(String key, DanmuSearchContext titles) {
    final store = seriesBindingStore;
    if (store == null) return null;
    final binding = store.getSeries(key, seasonNumber: titles.season, partNumber: titles.part) ?? store.getSeries(key);
    if (binding == null ||
        (binding.seasonNumber != null && binding.seasonNumber != titles.season) ||
        (binding.partNumber != null && binding.partNumber != titles.part)) {
      return null;
    }
    if (!binding.isManual &&
        (_conflictingYear(titles) || !DanmuSearchTerms.yearCompatible(binding.bangumiTitle, titles.year))) {
      return null;
    }
    return binding;
  }

  DanmakuSeriesBindingStore? get seriesBindingStore {
    final store = _session.bindings;
    if (store case final DanmakuSeriesBindingStore seriesStore) {
      return seriesStore;
    }
    return null;
  }

  Future<void> persistAutoDanmakuBindings({
    required MediaItem item,
    required MediaEpisodeIdentity? identity,
    required DanmakuBindingKey bindingKey,
    required String fallbackTitle,
    required DanmuMatchFetchResult matched,
    required int generation,
  }) async {
    if (_session.disposed ||
        _session.item?.locator != item.locator ||
        generation != _session.autoLoad.currentGeneration) {
      return;
    }
    if (_session.bindings.get(bindingKey)?.isManual == true) return;
    final now = DateTime.now();
    Future<void>? episodeWrite;
    try {
      if (bindingKey.isValid && _session.bindings.get(bindingKey)?.isManual != true) {
        final binding = DanmakuEpisodeBinding(
          mediaCanonicalId: bindingKey.mediaCanonicalId,
          episodeKey: bindingKey.episodeKey,
          episodeId: matched.episodeId,
          sidecarSessionId: matched.sidecarSessionId,
          catalogId: matched.catalogId ?? matched.bangumiId?.toString(),
          bangumiTitle: matched.bangumiTitle,
          providerEpisodeNumber: matched.providerEpisodeNumber,
          label: matched.label,
          serverUrl: matched.serverUrl,
          serverLabel: matched.serverLabel,
          updatedAt: now,
        );
        final poster = matched.posterHintUrl;
        if (matched.trusted && poster != null && item.kind == MediaSourceKind.localFile) {
          _rememberMatchedPoster?.call(item, poster);
        }
        episodeWrite = persistDanmakuBinding(binding, identity).catchError((Object _) {});
      }
      final seriesStore = seriesBindingStore;
      if (matched is! VerifiedSeriesMatch) return;
      final context = searchTitlesFor(item, identity, null);
      if (context.nonMain || _conflictingYear(context)) return;
      final catalogId = matched.catalogId ?? matched.bangumiId?.toString();
      if (catalogId != null && catalogId.isNotEmpty && seriesStore != null) {
        // Metadata can arrive while a match is in flight. Store both
        // bindings under the namespace that initiated this request.
        final seriesKey = identity != null && bindingKey.isValid
            ? bindingKey.mediaCanonicalId.toLowerCase()
            : seriesKeyFor(item, identity, fallbackTitle: fallbackTitle);
        if (seriesKey.isNotEmpty && seriesFor(seriesKey, context)?.isManual != true) {
          final resolvedTitle = (matched.bangumiTitle ?? '').trim();
          await seriesStore.putSeries(
            DanmakuSeriesBinding(
              seriesKey: seriesKey,
              bangumiId: matched.bangumiId ?? 0,
              catalogId: catalogId,
              seasonNumber: context.season,
              partNumber: context.part,
              numberingMode: context.seasonEpisode == null ? 'absolute' : 'season',
              episodeOffset:
                  matched.offset +
                  ((context.absolute ?? context.seasonEpisode ?? 0) - (context.seasonEpisode ?? context.absolute ?? 0)),
              labelOffset: _labelOffset(
                matched.label,
                matched.bangumiTitle,
                (context.absolute ?? context.seasonEpisode ?? identity?.episodeNumber ?? 0) + matched.offset,
              ),
              mappingEvidence: 'verifiedCatalogue',
              bangumiTitle: resolvedTitle.isNotEmpty ? resolvedTitle : matched.label,
              serverUrl: matched.serverUrl,
              serverLabel: matched.serverLabel,
              updatedAt: now,
              isManual: false,
            ),
          );
        }
      }
    } catch (_) {
      // Cache persistence is best-effort.
    } finally {
      await episodeWrite;
    }
  }

  Future<DanmuMatchFetchResult?> fetchBinding(
    VelaDanmakuPipeline pipeline,
    DanmakuEpisodeBinding binding,
    DanmuMatchRun execution,
    Duration budget,
  ) async {
    final client = pipeline.sidecarLifecycle;
    if (client is DanmuApiSidecarClient) {
      return client.fetchBinding(binding, execution: execution, budget: budget);
    }
    // Non-sidecar backends own their own (stable) identifier namespace.
    final comments = await pipeline.fetchSidecarComments(
      binding.episodeId,
      execution: execution,
      serverUrl: binding.serverUrl,
      timeoutOverride: budget,
    );
    return DanmuMatchFetchResult(
      label: binding.label,
      episodeId: binding.episodeId,
      comments: comments,
      serverUrl: binding.serverUrl,
      serverLabel: binding.serverLabel,
    );
  }

  ({DanmakuSeriesBinding binding, int target})? mappedSeries(
    String key,
    DanmuSearchContext context,
    int? episodeNumber,
  ) {
    if (episodeNumber == null || episodeNumber <= 0 || key.isEmpty) return null;
    final binding = seriesFor(key, context);
    if (binding == null || binding.isExpired(_session.clock())) return null;
    final target = context.mapped(binding, episodeNumber);
    return target == null ? null : (binding: binding, target: target);
  }

  Future<DanmuMatchFetchResult?> runSeriesOrTitleDanmakuMatch({
    DanmuMatchRun? execution,
    required VelaDanmakuPipeline pipeline,
    required String seriesKey,
    required String fileName,
    required String? fileHash16Mb,
    required int fileSizeBytes,
    required String mediaTitle,
    required int? episodeNumber,
    required DanmuSearchContext context,
    required Duration budget,
    DanmuApiSidecarClient? preloadClient,
    MediaItem? preloadItem,
    bool Function()? current,
  }) async {
    execution ??= _session.startMatch(current);
    final startedAt = DateTime.now();
    DanmuMatchFetchResult? matched;
    final mapped = mappedSeries(seriesKey, context, episodeNumber);
    if (mapped != null) {
      final seriesBinding = mapped.binding;
      final target = mapped.target;
      final lifecycle = pipeline.sidecarLifecycle;
      final direct = preloadClient ?? (lifecycle is DanmuApiSidecarClient ? lifecycle : null);
      if (!seriesBinding.isManual) {
        DanmuMatchService.guardAutomaticLookup(
          execution,
          context,
          episodeNumber,
          seconds: preloadClient == null ? () => _session.measuredSeconds : null,
        );
      }
      matched = direct != null
          ? await direct.fetchEpisodeByBangumiId(
              execution: execution,
              labelOffset: seriesBinding.labelOffset,
              sourceId: 'danmu_api',
              bangumiId: seriesBinding.catalogId,
              episodeNumber: target,
              bangumiTitle: seriesBinding.bangumiTitle,
              serverUrl: seriesBinding.serverUrl,
              serverLabel: seriesBinding.serverLabel,
              deadlineOverride: budget,
            )
          : await pipeline.fetchSeriesBoundSidecarEpisode(
              execution: execution,
              bangumiId: seriesBinding.bangumiId,
              episodeNumber: target,
              bangumiTitle: seriesBinding.bangumiTitle,
              serverUrl: seriesBinding.serverUrl,
              serverLabel: seriesBinding.serverLabel,
              deadlineOverride: budget,
            );
      if (seriesBinding.isManual) return matched;
      final requiredFeature = context.requiredFeature(episodeNumber);
      if (requiredFeature != null && matched?.verifiedFeature != requiredFeature) matched = null;
      if (execution.rateLimited) return matched;
    }
    if (matched == null || matched.comments.isEmpty) {
      final elapsed = DateTime.now().difference(startedAt);
      final remaining = budget - elapsed;
      if (remaining > Duration.zero) {
        if (!execution.active || current?.call() == false) return null;
        context = context.withBudget(remaining);
        if (preloadClient != null) {
          return preloadClient.matchAndFetch(
            execution: execution,
            sourceId: 'danmu_api',
            fileName: fileName,
            videoDurationSeconds: 0,
            fallbackTitle: mediaTitle,
            fallbackEpisodeNumber: episodeNumber,
            fallbackSeasonNumber: int.tryParse(preloadItem?.metadata['seasonNumber'] ?? ''),
            context: context,
            deadlineOverride: remaining,
          );
        }
        matched = await pipeline.matchSidecarEpisode(
          execution: execution,
          fileName: fileName,
          fileHash16Mb: fileHash16Mb,
          fileSizeBytes: fileSizeBytes,
          fallbackTitle: mediaTitle,
          fallbackEpisodeNumber: episodeNumber,
          context: context,
          deadlineOverride: remaining,
        );
      }
    }
    return matched;
  }
}

int safeFileLengthSync(String path) {
  try {
    final f = File(path);
    if (f.existsSync()) {
      return f.lengthSync();
    }
  } catch (_) {}
  return 0;
}

List<String> extraTitlesFromDisplayInfo(MediaDisplayInfo? info) {
  if (info == null) return const <String>[];
  if (info.source != DisplayTitleSource.bangumiMatched && info.source != DisplayTitleSource.manualOverride) {
    return const <String>[];
  }
  final out = <String>[];
  final seen = <String>{};
  void add(String? raw) {
    final trimmed = (raw ?? '').trim();
    if (trimmed.isEmpty) return;
    if (!seen.add(trimmed.toLowerCase())) return;
    out.add(trimmed);
  }

  add(info.primaryTitle);
  add(info.originalTitle);
  for (final alt in info.alternateTitles) {
    add(alt);
  }
  return List<String>.unmodifiable(out);
}

bool hasMatchedRemoteDanmaku(VelaDanmakuPipeline pipeline) {
  if (pipeline.lastMatchedEpisodeId != null) return true;
  return pipeline.currentSources.any((s) => s.sourceId == 'danmu_api' && s.commentCount > 0);
}

final _onlineLocator = RegExp(r'^(?:vela-stream|https?)://', caseSensitive: false);

bool isOnline(MediaItem item) =>
    item.kind == MediaSourceKind.communityExtension || _onlineLocator.hasMatch(item.locator);

int? subjectIdFor(MediaIdentity series) {
  final raw = series.externalIds['bangumi'] ?? series.canonicalId;
  final digits = RegExp(r'^(?:bangumi:)?([0-9]+)$').firstMatch(raw.trim());
  final id = series.bangumiId ?? int.tryParse(digits?[1] ?? '');
  return id != null && id > 0 ? id : null;
}

// A library projection wins over subject-level fallback. Never change the
// stream partition / recent locator just to share comments and preferences.
String seriesIdFor(MediaItem? item, MediaEpisodeIdentity? identity) {
  final series = identity?.series;
  // Library root IDs may be opaque and must remain byte-for-byte stable.
  final library = series?.librarySeriesId?.trim();
  if (library != null && library.isNotEmpty) return library;
  if (series != null) {
    final id = subjectIdFor(series);
    if (id != null) return 'bangumi:$id';
  }
  return _resolvedSeriesId(item, identity);
}

String bindingSeriesKeyFor(MediaItem item, MediaEpisodeIdentity? identity, {required String fallbackTitle}) =>
    identity != null
    ? seriesIdFor(item, identity).toLowerCase()
    : seriesKeyFor(item, identity, fallbackTitle: fallbackTitle);

String digits(int n) => n.toString().padLeft(2, '0');

DanmakuBindingKey bindingKeyFor(MediaItem? item, MediaEpisodeIdentity? identity) {
  final seriesId = seriesIdFor(item, identity);
  final raw = identity?.episodeKey ?? item?.id ?? 'default-session';
  var episode = item?.metadata['danmakuEpisodeKey'] ?? raw;
  final local = int.tryParse(item?.metadata['seasonEpisodeNumber'] ?? '');
  final number = local ?? identity?.episodeNumber;
  if (item != null &&
      number != null &&
      number > 0 &&
      item.metadata['nonMain'] != 'true' &&
      item.metadata['danmakuEpisodeKey'] == null &&
      ((local != null && RegExp(r'^s\d+e\d+$', caseSensitive: false).hasMatch(raw)) ||
          RegExp(r'^bangumi:[0-9]+:ep:[0-9]+$').hasMatch(raw) ||
          (seriesId.startsWith('bangumi:') && (raw.startsWith('md5-') || raw.startsWith('local-'))))) {
    final season =
        int.tryParse(item.metadata['seasonNumber'] ?? '') ??
        (isOnline(item)
            ? null
            : MediaTitleSanitizer.parseFilename(p.basenameWithoutExtension(item.locator)).seasonNumber) ??
        1;
    episode = 's${digits(season)}e${digits(number)}';
  }
  return DanmakuBindingKey(mediaCanonicalId: seriesId, episodeKey: episode);
}

String matchName(MediaItem item, MediaEpisodeIdentity? identity) {
  if (!isOnline(item)) return p.basenameWithoutExtension(item.locator);
  final title = (identity?.series.title ?? item.displayTitle).trim();
  final season = int.tryParse(item.metadata['seasonNumber'] ?? '');
  final number = int.tryParse(item.metadata['seasonEpisodeNumber'] ?? '') ?? identity?.episodeNumber;
  if (number == null || season == null || title.isEmpty) return title;
  return '$title S${digits(season)}E${digits(number)}';
}

DanmuSearchContext searchTitlesFor(MediaItem item, MediaEpisodeIdentity? identity, MediaDisplayInfo? info) {
  final online = isOnline(item);
  final counts = [
    int.tryParse(item.metadata['subjectEpisodeCount'] ?? ''),
    int.tryParse(item.metadata['mainEpisodeCount'] ?? ''),
  ].nonNulls.where((n) => n > 0);
  final count = !online || counts.isEmpty ? null : counts.reduce((a, b) => a > b ? a : b);
  final verified = extraTitlesFromDisplayInfo(info);
  final names = <String>{
    if (online && identity != null) identity.series.title.trim(),
    ...verified,
    if (identity?.series.librarySeriesId != null) identity!.series.title.trim(),
    item.metadata['originalTitle']?.trim() ?? '',
    for (final entry in [...item.metadata.entries, ...?identity?.series.externalIds.entries])
      if (entry.key.startsWith('alias_auto_')) entry.value.trim(),
  };
  try {
    final aliases = jsonDecode(item.metadata['aliases'] ?? '[]');
    if (aliases is List) {
      names.addAll(aliases.whereType<String>().map((s) => s.trim()));
    }
  } on FormatException {
    // A malformed optional alias cannot invalidate the primary title.
  }
  names.remove('');
  final raw = matchName(item, identity);
  final edition = DanmuSearchTerms.edition(identity?.series.title ?? raw);
  final file = MediaTitleSanitizer.parseFilename(raw);
  final part = int.tryParse(item.metadata['partNumber'] ?? '') ?? edition.part;
  final episodeTitle = identity?.episodeTitle ?? item.displayTitle;
  final keySeason = RegExp(r'^s([0-9]+)e[0-9]+$', caseSensitive: false).firstMatch(identity?.episodeKey ?? '')?[1];
  final title = names.firstOrNull ?? identity?.series.title ?? file.cleanSeriesTitle;
  final year = RegExp(r'^\d{4}$').hasMatch(item.metadata['year'] ?? '') ? int.parse(item.metadata['year']!) : null;
  final original = (verified.isEmpty ? null : info?.originalTitle) ?? item.metadata['originalTitle'] ?? '';
  // Partial results require an exact primary or original title. Use the
  // spare exact-title slot only for a curated equivalent, never a search hint.
  final alternate = original.isEmpty || original == title ? AnimeAliasCatalog.alternateFullTitle(title, year) : null;
  if (alternate != null) names.add(title);
  return DanmuSearchContext(
    names,
    title: title,
    originalTitle: alternate ?? original,
    bangumiId: info?.bangumiSubjectId ?? (identity == null ? null : subjectIdFor(identity.series)),
    year: year,
    absolute:
        int.tryParse(item.metadata['absoluteEpisodeNumber'] ?? '') ??
        (online && !item.metadata.containsKey('seasonEpisodeNumber') ? identity?.episodeNumber : null),
    seasonEpisode: int.tryParse(item.metadata['seasonEpisodeNumber'] ?? ''),
    season:
        int.tryParse(item.metadata['seasonNumber'] ?? '') ??
        (part == null ? file.seasonNumber : null) ??
        edition.season ??
        int.tryParse(keySeason ?? ''),
    part: part,
    complete: item.metadata['catalogComplete'] == 'true',
    online: online,
    isMovie: online && item.metadata['isMovie'] == 'true',
    isSpecial: online && item.metadata['isSpecial'] == 'true',
    singleFeature: count == 1 && item.metadata['singleFeature'] == 'true',
    mainEpisodeCount: count,
    nonMain:
        item.metadata['nonMain'] == 'true' ||
        RegExp(r'^sp[_-]', caseSensitive: false).hasMatch(identity?.episodeKey ?? '') ||
        DanmuSearchTerms.special.hasMatch('$episodeTitle $raw'),
    episodeTitle: episodeTitle,
  );
}

String _resolvedSeriesId(MediaItem? item, MediaEpisodeIdentity? identity) {
  final canonical = identity?.series.canonicalId.trim() ?? '';
  if (canonical.isNotEmpty) return canonical;
  final itemId = item?.id.trim() ?? '';
  if (itemId.isNotEmpty) return itemId;
  return 'default-media';
}

bool conflictsWithDisplayInfo(
  DanmuMatchFetchResult active,
  MediaEpisodeIdentity? previous,
  MediaDisplayInfo info,
  DanmuSearchContext context,
) {
  final raw = active.bangumiTitle ?? active.label.split(' · ').first;
  final oldSubject = previous == null ? null : subjectIdFor(previous.series);
  final newSubject = info.bangumiSubjectId;
  return !DanmuSearchTerms.yearCompatible(raw, context.year) ||
      (newSubject != null && oldSubject != null && newSubject != oldSubject) ||
      (newSubject != null &&
          active.bangumiTitle != null &&
          !extraTitlesFromDisplayInfo(info).any(
            (title) => DanmuSearchTerms.similarTitle(
              DanmuSearchTerms.baseTitleOf(title),
              DanmuSearchTerms.baseTitleOf(raw),
              [],
            ),
          ));
}
