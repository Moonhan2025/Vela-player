import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../media/bangumi_search_client.dart';
import '../media/local_file_media_source_provider.dart';
import '../ui/vela_toast.dart';
import 'stream_discovery/session_models.dart';

/// Owns display metadata and the matching work shared by playback and home.
class DisplayInfoCoordinator {
  DisplayInfoCoordinator({
    required LocalWatchHistoryStore historyStore,
    required this._readMedia,
    this._onBackfill,
    this._readGeneration,
    this._submitDisplay,
    this._correctSubject,
    this._invalidateBindings,
    this._onChanged,
    this._publishToast,
    BangumiSearchClient? searchClient,
    BangumiTitleMatcher? titleMatcher,
  }) : _historyStore = historyStore,
       _bangumiSearchClient = searchClient,
       _canSearchBangumi = searchClient != null || titleMatcher != null,
       _titleMatcher = titleMatcher ??
           BangumiTitleMatcher(
             client: searchClient ?? const _SilentBangumiSearchClient(),
             overrideStore: historyStore,
             manualBindingStore: historyStore,
           );

  final LocalWatchHistoryStore _historyStore;
  final ({MediaItem? item, MediaEpisodeIdentity? identity}) Function() _readMedia;
  final void Function(MediaDisplayInfo info, String rawPath)? _onBackfill;
  final int Function()? _readGeneration;
  final void Function(int, MediaDisplayInfo, String)? _submitDisplay;
  final void Function(int, int?)? _correctSubject;
  final BangumiSearchClient? _bangumiSearchClient;
  final bool _canSearchBangumi;
  final BangumiTitleMatcher _titleMatcher;
  int _revision = 0;
  bool _disposed = false;

  final ValueNotifier<Map<String, MediaDisplayInfo>> _displayInfo =
      ValueNotifier<Map<String, MediaDisplayInfo>>(
    const <String, MediaDisplayInfo>{},
  );

  /// identityKey -> raw local path, registered when an item is opened or a
  /// queue entry becomes visible. Used by manual rename and as a staleness
  /// guard for in-flight lookups after close.
  final Map<String, String> _displayRawPaths = <String, String>{};
  final Set<String> _displayResolveRequested = <String>{};

  /// Immutable display metadata keyed by episode identity.
  ValueListenable<Map<String, MediaDisplayInfo>> get displayInfoListenable =>
      _displayInfo;

  bool get canInspectRecentBangumi => !_disposed && _canSearchBangumi;

  /// Reuses the playback matcher's series cache and serial queue for home cards.
  Future<MediaDisplayInfo?> resolveRecentDisplayInfo(
    RecentWatchEntry entry, {
    Completer<void>? coverInspection,
  }) async {
    if (!canInspectRecentBangumi || isStreamRecentLocator(entry.locator)) return null;
    return _titleMatcher.resolve(
      identityKey: entry.episodeKey,
      rawPathOrFileName: entry.locator,
      seriesFolderKey: seriesFolderKeyFor(entry.locator),
      excludedSubjectId: entry.rejectedBangumiSubjectId,
      coverInspection: coverInspection,
    );
  }

  Future<BangumiSubjectLookup?> lookupRecentBangumiSubject(
    int id, {
    required Future<void> abortTrigger,
  }) async {
    final client = _bangumiSearchClient;
    if (_disposed || client is! HttpBangumiSearchClient) return null;
    return client.lookupAnimeSubject(id, abortTrigger: abortTrigger);
  }

  /// Searches Bangumi anime subjects using a privacy-sanitized keyword.
  /// Never sends local directory paths to Bangumi.
  Future<List<BangumiSubjectCandidate>> searchBangumiAnime(
    String keyword, {
    Future<void>? abortTrigger,
  }) async {
    if (_disposed) return const <BangumiSubjectCandidate>[];
    final client = _bangumiSearchClient;
    if (client == null) return const <BangumiSubjectCandidate>[];
    final trimmed = keyword.trim();
    if (trimmed.isEmpty) return const <BangumiSubjectCandidate>[];
    final stripped = (trimmed.contains('\\') ||
            trimmed.startsWith('/') ||
            RegExp(r'^[A-Za-z]:').hasMatch(trimmed))
        ? MediaTitleSanitizer.parseFilename(trimmed).cleanSeriesTitle
        : trimmed;
    final cleanQuery = MediaTitleSanitizer.sanitizeForNetworkQuery(stripped);
    if (cleanQuery.isEmpty) return const <BangumiSubjectCandidate>[];
    if (client is AbortableBangumiSearchClient) {
      return client.searchAnime(cleanQuery, abortTrigger: abortTrigger);
    }
    return client.searchAnime(cleanQuery);
  }

  /// Clears Bangumi matcher series cache and refreshes primed entries after a
  /// manual Bangumi binding is applied or removed.
  void onManualBangumiBindingChanged() {
    if (_disposed) return;
    _titleMatcher.clearSeriesCache();
    if (_displayRawPaths.isEmpty) return;
    final next = Map<String, MediaDisplayInfo>.of(_displayInfo.value);
    var changed = false;
    for (final entry in _displayRawPaths.entries) {
      final refreshed = _titleMatcher.resolveImmediate(
        identityKey: entry.key,
        rawPathOrFileName: entry.value,
        seriesFolderKey: seriesFolderKeyFor(entry.value),
      );
      if (next[entry.key] != refreshed) {
        next[entry.key] = refreshed;
        changed = true;
      }
    }
    if (changed) {
      _displayInfo.value = Map<String, MediaDisplayInfo>.unmodifiable(next);
    }
  }

  /// Stable display key for a raw local path: persisted episodeKey when the
  /// history knows the file, otherwise the normalized locator.
  String displayIdentityKeyFor(String rawPath) {
    final recent = _historyStore.findByLocator(rawPath);
    final key = recent?.episodeKey;
    if (key != null && key.isNotEmpty) return key;
    return normalizeLocator(rawPath);
  }

  /// Resolves the raw local path behind [identityKey] when the open-time
  /// priming map has no entry: first the currently open item (its resolved
  /// episodeKey or its display key), then persisted watch history.
  String? _lookupRawPathForIdentityKey(String identityKey) {
    final (item: item, identity: identity) = _readMedia();
    if (item != null) {
      final locator = item.locator.trim();
      if (locator.isNotEmpty &&
          (identity?.episodeKey == identityKey ||
              displayIdentityKeyFor(locator) == identityKey)) {
        return locator;
      }
    }
    for (final entry in _historyStore.entries) {
      if (entry.episodeKey == identityKey && entry.locator.trim().isNotEmpty) {
        return entry.locator.trim();
      }
    }
    return null;
  }

  /// Persists (null/empty = restore default) a user manual display title and
  /// refreshes [displayInfoListenable] without rebuilding the stage tree.
  Future<void> setManualMediaDisplayTitle(
    String identityKey,
    String? customTitle,
  ) async {
    if (_disposed || identityKey.isEmpty) return;
    var rawPath = _displayRawPaths[identityKey];
    // Not primed under this key yet (rename issued right after an episodeKey
    // was learned, a drawer entry, or a resumed session): recover the raw
    // path from the open item / persisted history so the rename refreshes the
    // UI immediately instead of only persisting for the next open.
    rawPath ??= _lookupRawPathForIdentityKey(identityKey);
    if (rawPath == null) {
      // Item neither opened nor visible yet: persist only; the override
      // applies the next time the item is resolved.
      await _historyStore.setManualTitle(identityKey, customTitle);
      return;
    }
    _displayRawPaths[identityKey] = rawPath;
    final revision = _revision;
    final folderKey = seriesFolderKeyFor(rawPath);
    final info = await _titleMatcher.setManualTitle(
      identityKey: identityKey,
      rawPathOrFileName: rawPath,
      customTitle: customTitle,
      seriesFolderKey: folderKey,
    );
    if (!_isCurrentRequest(revision, identityKey, rawPath)) return;
    _putDisplayInfo(info);
    final cleared = customTitle == null || customTitle.trim().isEmpty;
    if (cleared &&
        info.source == DisplayTitleSource.filenameFallback &&
        !info.isSpecialOrExtra) {
      // Restored default may still resolve to a Bangumi title in background.
      unawaited(_backfillDisplayInfo(identityKey, rawPath, folderKey));
    }
  }

  /// Read-only passthrough to the engine property reader (i/T panel).

  void requestDisplayInfoForPaths(List<String> rawPaths) {
    if (_disposed) return;
    for (final raw in rawPaths) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      final key = displayIdentityKeyFor(trimmed);
      if (_displayRawPaths.containsKey(key)) continue;
      prime(trimmed);
    }
  }

  static String normalizeLocator(String rawPath) =>
      rawPath.trim().replaceAll('\\', '/').toLowerCase();

  /// Opaque same-folder cache key (normalized parent directory, lowercased).
  /// Local paths only; never transmitted over the network.
  static String? seriesFolderKeyFor(String rawPath) =>
      LocalWatchHistoryStore.seriesFolderKeyFor(rawPath);

  static String seriesKeyFor(
    MediaItem item,
    MediaEpisodeIdentity? identity, {
    String? fallbackTitle,
  }) {
    final canonical = identity?.series.canonicalId.trim() ?? '';
    if (canonical.isNotEmpty) return canonical.toLowerCase();
    final title = (fallbackTitle ?? '').trim().toLowerCase();
    if (title.isNotEmpty) return title;
    final folder = seriesFolderKeyFor(item.locator);
    if (folder != null && folder.isNotEmpty) return folder;
    return item.id.trim().toLowerCase();
  }

  void _putDisplayInfo(MediaDisplayInfo info) {
    if (_disposed) return;
    final next = Map<String, MediaDisplayInfo>.of(_displayInfo.value);
    next[info.identityKey] = info;
    _displayInfo.value = Map<String, MediaDisplayInfo>.unmodifiable(next);
  }

  void reset() {
    _revision++;
    _displayRawPaths.clear();
    _displayResolveRequested.clear();
    if (_displayInfo.value.isNotEmpty) {
      _displayInfo.value = const <String, MediaDisplayInfo>{};
    }
  }

  /// Synchronous filename/manual/cached snapshot (never blocks open), then an
  /// unawaited serial Bangumi backfill for plain filename fallbacks only.
  ///
  /// Returns the display key that was primed, or null when nothing was primed.
  String? prime(String rawPath, {MediaEpisodeIdentity? identity}) {
    if (_disposed) return null;
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty || isStreamRecentLocator(trimmed)) return null;
    final key = identity?.episodeKey ?? displayIdentityKeyFor(trimmed);
    _displayRawPaths[key] = trimmed;
    final folderKey = seriesFolderKeyFor(trimmed);
    final immediate = _titleMatcher.resolveImmediate(
      identityKey: key,
      rawPathOrFileName: trimmed,
      seriesFolderKey: folderKey,
    );
    _putDisplayInfo(immediate);
    if (immediate.source == DisplayTitleSource.filenameFallback &&
        !immediate.isSpecialOrExtra &&
        _displayResolveRequested.add(key)) {
      unawaited(_backfillDisplayInfo(key, trimmed, folderKey));
    }
    return key;
  }

  /// Re-keys display metadata once `episodeIdentity` became known.
  ///
  /// Opening media can only prime the normalized locator key before identity
  /// resolution finishes, while the queue drawer, rename dialog and danmaku
  /// binding all read `episodeIdentity.episodeKey`. Re-priming under the
  /// resolved key keeps one entry per episode; when the locator key already
  /// resolved a real (non-fallback) title, that result is migrated instead of
  /// being requested from Bangumi again.
  void alignResolvedIdentity(
    MediaItem item,
    MediaEpisodeIdentity? identity,
    String? initialKey,
  ) {
    if (_disposed) return;
    if (identity == null) return;
    final episodeKey = identity.episodeKey.trim();
    if (episodeKey.isEmpty || episodeKey == initialKey) return;

    final previous = initialKey == null ? null : _displayInfo.value[initialKey];
    if (previous != null &&
        previous.source != DisplayTitleSource.filenameFallback) {
      _displayRawPaths[episodeKey] = item.locator.trim();
      _displayResolveRequested.add(episodeKey);
      _putDisplayInfo(
        MediaDisplayInfo(
          identityKey: episodeKey,
          primaryTitle: previous.primaryTitle,
          originalFileName: previous.originalFileName,
          source: previous.source,
          seriesFolderKey: previous.seriesFolderKey,
          bangumiSubjectId: previous.bangumiSubjectId,
          coverUrl: previous.coverUrl,
          originalTitle: previous.originalTitle,
          alternateTitles: previous.alternateTitles,
          confidence: previous.confidence,
          episodeNumber: previous.episodeNumber,
          isSpecialOrExtra: previous.isSpecialOrExtra,
          claims: previous.claims,
        ),
      );
      if (initialKey != null) {
        _displayRawPaths.remove(initialKey);
        _removeDisplayInfo(initialKey);
      }
      return;
    }
    prime(item.locator, identity: identity);
  }

  void _removeDisplayInfo(String identityKey) {
    if (_disposed || !_displayInfo.value.containsKey(identityKey)) return;
    final next = Map<String, MediaDisplayInfo>.of(_displayInfo.value)
      ..remove(identityKey);
    _displayInfo.value = Map<String, MediaDisplayInfo>.unmodifiable(next);
  }

  Future<void> _backfillDisplayInfo(
    String identityKey,
    String rawPath,
    String? folderKey,
  ) async {
    final revision = _revision;
    final generation = _readGeneration?.call();
    final info = await _titleMatcher.resolve(
      identityKey: identityKey,
      rawPathOrFileName: rawPath,
      seriesFolderKey: folderKey,
    );
    if (!_isCurrentRequest(revision, identityKey, rawPath)) return;
    final current = _displayInfo.value[identityKey];
    if (current?.source == DisplayTitleSource.manualOverride &&
        info.source != DisplayTitleSource.manualOverride) {
      // A newer manual rename landed while the lookup ran: never clobber it.
      return;
    }
    final submit = _submitDisplay;
    if (generation != null && submit != null) {
      if (generation != _readGeneration?.call()) return;
      final item = _readMedia().item;
      if (item != null && normalizeLocator(item.locator) == normalizeLocator(rawPath)) {
        submit(generation, info, rawPath);
        return;
      }
    }
    _putDisplayInfo(info);
    if (_isCurrentRequest(revision, identityKey, rawPath)) {
      _onBackfill?.call(info, rawPath);
    }
  }

  bool _isCurrentRequest(int revision, String identityKey, String rawPath) =>
      !_disposed && revision == _revision && _displayRawPaths[identityKey] == rawPath;

  MediaDisplayInfo? infoForItem(
    MediaItem item,
    MediaEpisodeIdentity? identity,
  ) {
    if (isStreamRecentLocator(item.locator)) {
      final recent = _historyStore.findByLocator(item.locator);
      final episode = identity ?? item.episodeIdentity;
      final key = episode?.episodeKey ?? recent?.episodeKey ?? item.locator;
      final manual = _historyStore.getManualTitle(key);
      final title = manual ?? recent?.seriesTitle ??
          streamWorkTitle(episode?.series.title);
      if (title == null) return null;
      return MediaDisplayInfo(
        identityKey: key,
        primaryTitle: title,
        originalFileName: item.displayTitle,
        source: manual != null
            ? DisplayTitleSource.manualOverride
            : DisplayTitleSource.bangumiMatched,
        bangumiSubjectId: recent?.bangumiSubjectId ?? episode?.series.bangumiId,
        episodeNumber: episode?.episodeNumber,
        coverUrl: recent?.bangumiCoverUrl,
      );
    }
    final map = _displayInfo.value;
    final episodeKey = identity?.episodeKey;
    final byEpisode = episodeKey != null ? map[episodeKey] : null;
    if (byEpisode != null &&
        byEpisode.source != DisplayTitleSource.filenameFallback) {
      return byEpisode;
    }
    final displayKey = displayIdentityKeyFor(item.locator);
    final byDisplay = map[displayKey];
    if (byDisplay != null &&
        byDisplay.source != DisplayTitleSource.filenameFallback) {
      return byDisplay;
    }
    final byLocator = map[normalizeLocator(item.locator)];
    if (byLocator != null &&
        byLocator.source != DisplayTitleSource.filenameFallback) {
      return byLocator;
    }
    return byEpisode ?? byDisplay ?? byLocator;
  }

  final Future<int> Function({
    Iterable<String> episodeKeys,
    Iterable<String> seriesKeys,
    int? oldBangumiId,
  })? _invalidateBindings;
  final VoidCallback? _onChanged;
  final void Function(String, {String? subtitle, VelaToastKind kind})? _publishToast;
  final _homeMetadataRevision = ValueNotifier<int>(0);

  ValueListenable<int> get homeMetadataRevisionListenable =>
      _homeMetadataRevision;

  int get homeMetadataRevision => _homeMetadataRevision.value;

  static String openingTitle(MediaItem item) {
    if (isStreamRecentLocator(item.locator)) {
      return streamWorkTitle(item.episodeIdentity?.series.title) ??
          streamWorkTitle(item.displayTitle) ?? '网络媒体';
    }
    final title = item.displayTitle.trim();
    final uri = Uri.tryParse(title);
    if (uri != null && uri.hasAuthority) {
      return uri.pathSegments.isEmpty || uri.pathSegments.last.isEmpty
          ? '网络媒体'
          : uri.pathSegments.last.split(RegExp(r'[?#]')).first;
    }
    return title.split(RegExp(r'[?#]')).first;
  }

  /// Persists a manual series-scoped Bangumi binding for [entry]'s series,
  /// updates all matching series watch-history records, invalidates stale
  /// automatic danmaku bindings, and triggers immediate home cover refresh.
  Future<bool> rebindRecentSeriesBangumi(
    RecentWatchEntry entry,
    BangumiSubjectCandidate candidate,
  ) async {
    if (_disposed || candidate.id <= 0) return false;
    final cn = candidate.nameCn.trim();
    final orig = candidate.name.trim();
    if (cn.isEmpty && orig.isEmpty) return false;
    final scopeKey = LocalWatchHistoryStore.primaryScopeKeyForEntry(entry);
    if (scopeKey.isEmpty) return false;

    final generation = _readGeneration?.call();
    final beforeEntries = _historyStore.entriesInSameSeries(entry);
    final binding = ManualBangumiSeriesBinding(
      seriesScopeKey: scopeKey,
      bangumiSubjectId: candidate.id,
      bangumiChineseTitle: cn,
      bangumiOriginalTitle: orig,
      bangumiCoverUrl: MediaDisplayInfo.normalizeCoverUrl(candidate.coverUrl),
      updatedAtUtcIso: DateTime.now().toUtc().toIso8601String(),
    );
    final changed = await _historyStore.applyManualBangumiBinding(entry, binding);
    _reflectCorrection(generation, changed, candidate.id);
    onManualBangumiBindingChanged();
    await _invalidateSeriesDanmakuBindings(beforeEntries, entry);
    if (_disposed) return false;

    _homeMetadataRevision.value++;
    _onChanged?.call();
    _publishToast?.call(
      '已修正番剧匹配',
      subtitle: binding.displayTitle,
      kind: VelaToastKind.success,
    );
    return true;
  }

  /// Removes any manual series-scoped Bangumi binding for [entry]'s series,
  /// clears cached Bangumi metadata & auto danmaku bindings, and triggers
  /// fresh automatic backfill.
  Future<bool> restoreRecentSeriesAutoBangumi(RecentWatchEntry entry) async {
    if (_disposed) return false;
    final generation = _readGeneration?.call();
    final beforeEntries = _historyStore.entriesInSameSeries(entry);
    final changed = await _historyStore.clearManualBangumiBindingForEntry(entry);
    _reflectCorrection(generation, changed, null);
    onManualBangumiBindingChanged();
    await _invalidateSeriesDanmakuBindings(beforeEntries, entry);
    if (_disposed) return false;

    _homeMetadataRevision.value++;
    _onChanged?.call();
    _publishToast?.call(
      '已恢复自动匹配',
      subtitle: '正在重新匹配番剧信息',
      kind: VelaToastKind.info,
    );
    return true;
  }

  Future<void> _invalidateSeriesDanmakuBindings(
    List<RecentWatchEntry> entries,
    RecentWatchEntry anchor,
  ) async {
    final effectiveEntries =
        entries.isEmpty ? <RecentWatchEntry>[anchor] : entries;
    final folderKey = DisplayInfoCoordinator.seriesFolderKeyFor(anchor.locator);
    final episodeKeys = <String>{
      for (final e in effectiveEntries) ...[
        if (e.episodeKey.trim().isNotEmpty) e.episodeKey.trim(),
        if (e.locator.trim().isNotEmpty) e.locator.trim(),
      ],
    };
    final seriesKeys = <String>{
      if (folderKey != null && folderKey.isNotEmpty) folderKey,
      if (anchor.titleClaims.cleanSeriesTitle.trim().isNotEmpty)
        anchor.titleClaims.cleanSeriesTitle.trim(),
      for (final e in effectiveEntries) ...[
        if (e.seriesKey != null && e.seriesKey!.trim().isNotEmpty)
          e.seriesKey!.trim(),
        if (e.titleClaims.cleanSeriesTitle.trim().isNotEmpty)
          e.titleClaims.cleanSeriesTitle.trim(),
        if (e.bangumiChineseTitle != null &&
            e.bangumiChineseTitle!.trim().isNotEmpty)
          e.bangumiChineseTitle!.trim(),
      ],
    };
    final oldBangumiIds = <int>{
      for (final e in effectiveEntries)
        if (e.bangumiSubjectId != null && e.bangumiSubjectId! > 0)
          e.bangumiSubjectId!,
    };
    await _invalidateBindings?.call(
      episodeKeys: episodeKeys,
      seriesKeys: seriesKeys,
      oldBangumiId: oldBangumiIds.isEmpty ? null : oldBangumiIds.first,
    );
    for (final extraId in oldBangumiIds.skip(1)) {
      await _invalidateBindings?.call(
        oldBangumiId: extraId,
      );
    }
  }

  void _reflectCorrection(int? generation, List<RecentWatchEntry> changed, int? id) {
    if (_disposed || generation == null || generation != _readGeneration?.call()) return;
    final item = _readMedia().item;
    if (item != null && changed.any((entry) =>
        normalizeLocator(entry.locator) == normalizeLocator(item.locator))) {
      _correctSubject?.call(generation, id);
    }
  }

  /// Complete an active lookup only after identity and history have converged.
  void publishBackfill(MediaDisplayInfo info) => _putDisplayInfo(info);

  /// Downstream publication only. Never trigger another lookup or backfill.
  void reflectSubject(MediaItem item, MediaEpisodeIdentity? identity) {
    if (_disposed || identity == null) return;
    final info = infoForItem(item, identity);
    final id = identity.series.bangumiId;
    if (info == null || info.bangumiSubjectId == id) return;
    _putDisplayInfo(info.copyWith(
      bangumiSubjectId: id,
      clearBangumiSubjectId: id == null,
      clearCoverUrl: info.bangumiSubjectId != null,
    ));
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _displayRawPaths.clear();
    _displayResolveRequested.clear();
    _titleMatcher.dispose();
    final searchClient = _bangumiSearchClient;
    if (searchClient is HttpBangumiSearchClient) searchClient.close();
    _homeMetadataRevision.dispose();
    _displayInfo.dispose();
  }
}

/// Offline default: display metadata still works (manual overrides + filename
/// fallback) when no network adapter was injected.
class _SilentBangumiSearchClient implements BangumiSearchClient {
  const _SilentBangumiSearchClient();

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) async =>
      const <BangumiSubjectCandidate>[];
}
