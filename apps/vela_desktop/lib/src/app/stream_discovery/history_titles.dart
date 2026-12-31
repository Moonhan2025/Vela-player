import 'dart:async';
import 'dart:convert';

import 'package:path/path.dart' as p;

import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart';
import '../../quality/network_settings.dart';
import '../../storage/index.dart';
import '../playback_orchestrator/workspace_catalog_and_sources.dart' show WorkspaceCatalogData;
import '../workspace_library_coordinator.dart' show WorkspaceLibraryCoordinator;
import 'session_models.dart';

BangumiSubjectCandidate? streamFavoriteSubject(StreamFavorite favorite) {
  final id = streamWorkSubjectId(favorite.workId);
  if (id == null || favorite.chapterKey.isNotEmpty) return null;
  final payload = favorite.payload;
  for (final key in ['bangumiId', 'id']) {
    if (payload[key] != null && payload[key].toString() != '$id') return null;
  }
  if (payload['type'] != null && payload['type'] != 2) return null;
  final name =
      streamWorkTitle(payload['name']) ?? streamWorkTitle(favorite.label);
  final chinese = streamWorkTitle(payload['nameCn']);
  final aliases = payload['aliases'];
  return BangumiSubjectCandidate(
    id: id,
    name: name ?? '',
    nameCn: chinese ?? '',
    episodeCount: switch (payload['episodeCount']) {
      int n => n,
      _ => null,
    },
    aliases: aliases is List
        ? aliases.map(streamWorkTitle).whereType<String>().toList()
        : const [],
    coverUrl: switch (payload['coverUrl']) {
      String url => url.trim(),
      _ => null,
    },
  );
}

/// Scope concurrent requests to the same configured Bangumi endpoint.
/// Cancelling a view detaches only that subscriber from the shared lookup.
final _details = <(String, int, int, bool), Future<BangumiSubjectDetail?>>{};

Future<BangumiSubjectDetail?> streamSubjectDetail(
  HttpBangumiSearchClient client,
  int id, {
  Future<void>? abortTrigger,
  bool titleOnly = false,
}) {
  final key = (client.baseUrl, VelaNetworkSettingsStore.instance.revision, id, titleOnly);
  final flight = _details.putIfAbsent(key, () async {
    try {
      if (titleOnly) {
        // The lightweight response retains the API's subject type.
        final lookup = await client.lookupAnimeSubject(id);
        final row = lookup.subject;
        if (lookup.invalid ||
            row == null ||
            row.id != id ||
            row.type != 2 ||
            key.$2 != VelaNetworkSettingsStore.instance.revision ||
            streamSubjectTitle(row) == null) {
          return null;
        }
        return BangumiSubjectDetail(
          subjectId: id,
          name: row.name,
          nameCn: row.nameCn,
          aliases: row.aliases,
          coverUrl: row.coverUrl,
          eps: row.episodeCount ?? 0,
        );
      }
      final detail = await client.fetchSubjectDetail(id);
      return detail?.subjectId == id &&
              key.$2 == VelaNetworkSettingsStore.instance.revision
          ? detail
          : null;
    } catch (_) {
      return null;
    } finally {
      _details.remove(key);
    }
  });
  return abortTrigger == null
      ? flight
      : Future.any([flight, abortTrigger.then((_) => null)]);
}

typedef HistoryEpisodeRow = ({
  String rowKey, String? workId, int? season, String episodeKey, int? episodeNumber,
  bool online, String? locator, List<SourceItemRef> sources, int? revision, String? sourceRevision,
  String title, String detail, String rawQuery, DateTime at, int? positionMs, int? durationMs,
  bool? completed, String? disabledReason, Future<void> Function()? open,
});

/// One workspace snapshot. All durable changes go through the existing
/// ordered compare-and-replace in LocalWatchHistoryStore.
final class StreamHistoryTitles {
  /// Take one read-only snapshot. No title lookup, write or network request.
  /// A logical row keeps all sources, never infers a preferred one from order.
  static Future<List<HistoryEpisodeRow>> projectRows({
    required WorkspaceLibraryCoordinator library,
    required WorkspaceCatalogData? catalog,
    required List<RecentWatchEntry> recents,
    required Map<String, String> names,
    required Map<int, BangumiSubjectCandidate> subjects,
    required String? Function(RecentWatchEntry) entryTitle,
    required Future<void> Function(RecentWatchEntry) openRecent,
    required Future<void> Function(LogicalEpisodeKey, RecentWatchEntry?) openLogical,
    required bool Function() current,
  }) async {
    final catalogRevision = library.catalogRevisionListenable.value;
    final openedAt = await library.openedSnapshot();
    if (!current()) return const [];
    final rows = <HistoryEpisodeRow>[];
    final paths = <String, Set<LogicalEpisodeKey>>{};
    final byEpisode = <LogicalEpisodeKey, List<SourceItemRef>>{};
    final engine = IdentityResolutionEngine(catalog?.overrides ?? const []);
    final endpoints = {for (final e in catalog?.endpoints ?? const <MediaSourceEndpoint>[])
      if (e.enabled) e.endpointId};
    final selection = SourceSelectionPolicy(identity: engine, facts: catalog?.facts ?? const {});
    // A library play can also leave a locator-only watch. Require one
    // observation and one owner of the exact, case-sensitive public URL.
    final remote = <String, RecentWatchEntry?>{};
    final claimed = <String>{};
    final mirrored = <String>{};
    for (final item in recents) {
      final url = item.locator;
      if (url.startsWith('https://') || url.startsWith('http://')) {
        remote[url] = remote.containsKey(url) ? null : item;
      }
    }
    for (final source in catalog?.allSourceItems ?? const <SourceItemRef>[]) {
      final path = source.locator;
      if (path != null && remote[path] != null && !claimed.add(path)) remote[path] = null;
      final root = engine.resolve(source);
      final key = source.episodeKey;
      if (root == null || key == null || !LogicalEpisodeKey.isValid(root, key)) continue;
      final logical = LogicalEpisodeKey(root, key);
      (byEpisode[logical] ??= []).add(source);
      if (source.kind == MediaSourceKind.localFile && path != null && p.isAbsolute(path)) {
        (paths[localPathKey(path)] ??= {}).add(logical);
      }
    }

    // Reuse the existing asynchronous existence check to identify a file.
    // Only inspect paths needed by this snapshot, once per path.
    final inspected = <String, Future<String?>>{};
    Future<String?> revisionFor(String? path) {
      if (path == null || !p.isAbsolute(path)) return Future.value();
      return inspected.putIfAbsent(path,
          () => LocalFileMediaSourceProvider.localFileRevisionForAsync(path));
    }

    Future<bool> unchanged(RecentWatchEntry item) async {
      if (!current()) return false;
      final live = await LocalFileMediaSourceProvider.localFileRevisionForAsync(item.locator);
      return live != null && live == item.localFileRevision && current() &&
          library.catalogRevisionListenable.value == catalogRevision;
    }

    final localCounts = <String, int>{};
    for (final item in recents) {
      if (p.isAbsolute(item.locator)) {
        localCounts.update(localPathKey(item.locator), (n) => n + 1, ifAbsent: () => 1);
      }
    }
    final exact = <LogicalEpisodeKey, RecentWatchEntry>{};
    for (final item in recents) {
      if (!current()) return const [];
      final online = isStreamRecentLocator(item.locator);
      final parsed = parseStreamRecentLocator(item.locator);
      final live = online ? null : await revisionFor(item.locator);
      final replaced = item.localFileRevision != null && item.localFileRevision != live;
      if (catalog != null && !online && live != null && live == item.localFileRevision &&
          !item.locator.replaceAll(r'\', '/').startsWith('//')) {
        final path = localPathKey(item.locator);
        final key = paths[path]?.singleOrNull;
        final ref = byEpisode[key]?.singleOrNull;
        // An edition-specific bookmark cannot be carried into an action
        // that may open a different edit or a re-bound work.
        if (key != null && ref != null && localCounts[path] == 1 &&
            ref.seriesCanonicalId == key.resolvedSeriesId &&
            endpoints.contains(ref.endpointId) && item.episodeKey == key.episodeKey &&
            item.seriesKey == key.resolvedSeriesId && (item.episodeNumber ?? 0) > 0 &&
            catalog.episodesByResolvedSeries[key.resolvedSeriesId]?.where(
              (e) => e.episodeKey == key.episodeKey && e.episodeNumber == item.episodeNumber,
            ).singleOrNull != null) {
          exact[key] = item;
          continue;
        }
      }
      final id = item.streamSubjectId;
      final subject = subjects[id];
      final title = online
          ? entryTitle(item) ?? (subject == null ? null : streamSubjectTitle(subject)) ??
              (id != null ? 'Bangumi #$id' : parsed?.seriesId ?? item.displayTitle)
          : item.bangumiChineseTitle ?? item.displayTitle;
      final number = item.episodeNumber;
      final valid = online ? !item.hasStreamIdentityConflict : live != null && !replaced;
      final remoteOnly = !valid && !online && remote.containsKey(item.locator);
      final detail = online ? [
        if (number != null && number > 0 && (number != 1 || subject?.episodeCount != 1))
          '第 $number 集',
        if (item.episodeTitle.isNotEmpty && item.episodeTitle != title) item.episodeTitle,
        if (item.duration > Duration.zero) '${(item.progress * 100).round()}%',
      ].join(' · ') : remoteOnly ? '远程记录' : '本地视频';
      rows.add((
        rowKey: jsonEncode([online ? 'stream' : 'file', item.locator, item.episodeKey, item.localFileRevision, item.normalizedStrongVersionKey]),
        workId: online ? parsed?.seriesId : item.seriesKey,
        season: parsed == null ? null : provisionalEpisode(parsed.seriesId, item.episodeKey)?.season,
        episodeKey: item.episodeKey, episodeNumber: number, online: online,
        locator: item.locator, sources: const <SourceItemRef>[],
        revision: null, sourceRevision: item.localFileRevision,
        title: title, detail: detail, rawQuery: item.displayTitle,
        at: item.lastOpenedAt, positionMs: item.lastPosition.inMilliseconds,
        durationMs: item.duration > Duration.zero ? item.duration.inMilliseconds : null,
        completed: null, disabledReason: valid ? null : online ? '在线记录身份不符' :
            remoteOnly ? '远程记录无法直接续播' : '本地文件不可用',
        open: valid ? () async {
          if (!online && item.localFileRevision != null && !await unchanged(item)) return;
          if (current()) await openRecent(item);
        } : null,
      ));
    }
    if (catalog != null) {
      for (final entry in catalog.episodesByResolvedSeries.entries) {
        for (final ep in entry.value) {
          if (!current()) return const [];
          if (!LogicalEpisodeKey.isValid(entry.key, ep.episodeKey)) continue;
          final key = LogicalEpisodeKey(entry.key, ep.episodeKey);
          final old = exact[key];
          final dates = [ep.lastWatchedAt, old?.lastOpenedAt, openedAt(key)]
              .whereType<DateTime>().toList()..sort();
          if (dates.isEmpty) continue;
          final resume = library.resumeEpisode(ep);
          final legacy = ep.lastWatchedAt == null && old != null &&
              old.lastPosition > Duration.zero ? old : null;
          final position = resume.lastWatchedAt != null ? resume.lastPositionMs :
              old?.lastPosition.inMilliseconds;
          final duration = resume.durationMs > 0 ? resume.durationMs : old?.duration.inMilliseconds;
          final n = ep.episodeNumber;
          final season = ep.seasonNumber;
          final refs = List<SourceItemRef>.unmodifiable(byEpisode[key] ?? const []);
          final bookmarkRevision = library.bookmarkRevision(key);
          var valid = false;
          String? sourceRevision;
          for (final ref in selection.candidates(key, refs)) {
            if (!current()) return const [];
            if (!endpoints.contains(ref.endpointId) ||
                (position ?? 0) > 0 && !library.matchesBookmark(key, ref, catalog.facts[ref.key])) {
              continue;
            }
            if (ref.kind == MediaSourceKind.privateCloud && (position ?? 0) > 0 && !resume.completed &&
                bookmarkRevision != null && bookmarkRevision != ep.revision) {
              continue;
            }
            if (ref.kind == MediaSourceKind.localFile) {
              final live = await revisionFor(ref.locator);
              if (live == null) continue;
              if (refs.length == 1 && paths[localPathKey(ref.locator!)]?.length == 1) {
                sourceRevision = live;
              }
            }
            valid = true;
            break;
          }
          final source = refs.singleOrNull;
          final item = remote[source?.locator];
          if (valid && bookmarkRevision == ep.revision && source != null &&
              source.kind == MediaSourceKind.privateCloud && item != null &&
              source.seriesCanonicalId == entry.key && item.seriesKey == entry.key &&
              item.episodeKey == ep.episodeKey && n != null && n > 0 && item.episodeNumber == n &&
              item.localFileRevision == null && item.partialHash16Mb == null && item.strongVersionKey == null &&
              ep.lastWatchedAt != null && ep.revision > 0 && ep.lastPositionMs > 0 &&
              ep.durationMs >= ep.lastPositionMs && ep.lastPositionMs == position && ep.durationMs == duration &&
              item.lastPosition.inMilliseconds == position && item.duration.inMilliseconds == duration) {
            final endpoint = catalog.endpoints.where((e) => e.endpointId == source.endpointId).singleOrNull;
            final facts = catalog.facts[source.key];
            final uri = Uri.tryParse(item.locator);
            // The candidate already matched with its facts. A bookmark that
            // also accepts a bare source key does not prove this edition.
            if (endpoint?.kind == MediaSourceKind.privateCloud && endpoint?.protocol != null &&
                uri != null && uri.host.isNotEmpty && uri.userInfo.isEmpty && !uri.hasQuery && !uri.hasFragment &&
                facts != null && facts.availability == SourceItemAvailability.available &&
                (facts.seasonNumber == null || facts.seasonNumber == season) &&
                (facts.episodeNumber == null || facts.episodeNumber == n) &&
                !library.matchesBookmark(key, source, null)) {
              mirrored.add(item.locator);
            }
          }
          rows.add((
            rowKey: jsonEncode(['episode', entry.key, season, ep.episodeKey]),
            workId: entry.key, season: season, episodeKey: ep.episodeKey, episodeNumber: n,
            online: false, locator: refs.singleOrNull?.locator,
            sources: refs, revision: ep.revision, sourceRevision: sourceRevision,
            title: names[entry.key] ?? ep.title,
            detail: n == null ? ep.title : '${season == null ? '' : '第 $season 季 · '}第 $n 集',
            rawQuery: [ep.title, ?old?.displayTitle, for (final ref in refs)
              if (ref.kind == MediaSourceKind.localFile && ref.locator != null)
                p.basename(ref.locator!)].join(' '),
            at: dates.last, positionMs: position, durationMs: (duration ?? 0) > 0 ? duration : null,
            completed: resume.lastWatchedAt == null ? null : resume.completed,
            disabledReason: valid ? null : (position ?? 0) > 0 && refs.isNotEmpty ? '原版本不可用，请重新选源' : '暂无可用片源',
            open: valid ? () async {
              if (legacy != null && !await unchanged(legacy)) return;
              if (current() && library.catalogRevisionListenable.value == catalogRevision) {
                await openLogical(key, legacy);
              }
            } : null,
          ));
        }
      }
    }
    // Keep the catalog row (including its own bookmark and open action)
    // intact. Never import a server URL as a legacy local bookmark.
    if (mirrored.isNotEmpty) {
      rows.removeWhere((row) => row.revision == null && mirrored.contains(row.locator));
    }
    rows.sort((a, b) {
      final byDate = b.at.compareTo(a.at);
      return byDate != 0 ? byDate : a.rowKey.compareTo(b.rowKey);
    });
    return current() ? List.unmodifiable(rows) : const [];
  }

  StreamHistoryTitles(
    this.store, {
    required this.discovery,
    required this.offline,
    this.client,
  });
  final LocalWatchHistoryStore store;
  final BangumiDiscoveryCache discovery;
  final BangumiDataFallbackClient offline;
  final HttpBangumiSearchClient? client;
  final _known = <int, BangumiSubjectCandidate>{};
  final _retryAfter = <int, DateTime>{};
  final _pending = <int, List<RecentWatchEntry>>{};
  int _running = 0;
  bool _disposed = false;

  void dispose() {
    _disposed = true;
    _pending.clear();
  }

  bool _canRepair(RecentWatchEntry entry) =>
      (entry.rejectedBangumiSubjectId == null || entry.hasSweepRejection) &&
      store.getManualTitle(entry.episodeKey) == null &&
      store.findManualBangumiBindingForEntry(entry) == null;

  Future<bool> _write(
    RecentWatchEntry entry,
    BangumiSubjectCandidate match,
  ) async {
    final id = entry.streamSubjectId;
    final title = entry.seriesTitle ?? streamSubjectTitle(match);
    if (_disposed || id != match.id || title == null || match.type != 2) {
      return false;
    }
    final current = store.findByLocator(entry.locator);
    if (current == null ||
        current.streamSubjectId != id ||
        current.versionToken != entry.versionToken ||
        current.normalizedStrongVersionKey !=
            entry.normalizedStrongVersionKey ||
        !_canRepair(current)) {
      return false;
    }
    final reset = entry.hasSweepRejection;
    final updated = await store.updateRecentBangumi(
      entry,
      subjectId: id,
      chineseTitle: title,
      coverUrl: entry.bangumiCoverUrl ?? match.coverUrl,
      failureReason: reset ? null : entry.failureReason,
      retryCount: reset ? 0 : entry.retryCount,
      nextRetryAt: reset ? null : entry.nextRetryAt,
    );
    return updated != null;
  }

  Future<Map<int, BangumiSubjectCandidate>> restore({
    required Iterable<StreamFavorite> favorites,
    required Iterable<LibrarySeriesRecord> library,
    required void Function(BangumiSubjectCandidate) onRecovered,
    Set<int> visibleCoverIds = const {},
  }) async {
    final missingCovers = <int, RecentWatchEntry>{};
    final groups = <int, List<RecentWatchEntry>>{};
    final stored = <int, BangumiSubjectCandidate>{};
    for (final entry in store.entries) {
      final id = entry.streamSubjectId;
      if (id == null || !_canRepair(entry)) continue;
      if (entry.seriesTitle != null) {
        final previous = _known[id];
        stored[id] ??=
            previous != null &&
                streamSubjectTitle(previous) == entry.seriesTitle
            ? previous
            : entry.streamSubject(id, coverUrl: entry.bangumiCoverUrl);
        if (entry.bangumiSubjectId == id && !entry.hasSweepRejection) {
          // Playback can persist a valid title without the poster URL.
          // Prefer the newest episode and reuse an exact sibling's artwork.
          if (visibleCoverIds.contains(id) &&
              MediaDisplayInfo.normalizeCoverUrl(stored[id]?.coverUrl) == null) {
            final cover = MediaDisplayInfo.normalizeCoverUrl(entry.bangumiCoverUrl);
            if (cover != null) {
              stored[id] = (missingCovers[id] ?? entry).streamSubject(id, coverUrl: cover);
              missingCovers.remove(id);
            } else {
              missingCovers.putIfAbsent(id, () => entry);
            }
          }
          continue;
        }
      }
      (groups[id] ??= []).add(entry);
    }
    if (groups.isEmpty && missingCovers.isEmpty) return Map.unmodifiable(stored);
    final matches = <int, BangumiSubjectCandidate>{};
    void add(BangumiSubjectCandidate? item) {
      if (item != null &&
          item.type == 2 &&
          groups.containsKey(item.id) &&
          streamSubjectTitle(item) != null) {
        matches.putIfAbsent(item.id, () => item);
      }
    }

    final cached = await discovery.offlineSubjects();
    for (final id in groups.keys) {
      add(cached[id]);
    }
    final favoriteCovers = <int, String>{};
    for (final fav in favorites) {
      final subject = streamFavoriteSubject(fav);
      add(subject);
      if (subject == null || !missingCovers.containsKey(subject.id)) continue;
      final cover = MediaDisplayInfo.normalizeCoverUrl(subject.coverUrl);
      if (cover != null) favoriteCovers[subject.id] = cover;
    }
    for (final series in library) {
      final id = streamWorkSubjectId(
        'bangumi:${series.externalIds['bangumi']}',
      );
      if (id != null && groups.containsKey(id)) {
        add(
          BangumiSubjectCandidate(
            id: id,
            name: series.originalTitle ?? '',
            nameCn: series.displayTitle,
          ),
        );
      }
    }
    stored.values.forEach(add);
    if (matches.length < groups.length) {
      final index = await offline.offlineSubjects();
      for (final id in groups.keys) {
        add(index[id]);
      }
    }
    for (final group in groups.entries) {
      if (_disposed) break;
      final subject = matches[group.key];
      if (subject == null) {
        if (client != null &&
            _retryAfter[group.key]?.isAfter(DateTime.now()) != true) {
          _pending[group.key] = group.value;
        }
        continue;
      }
      for (final entry in group.value) {
        await _write(entry, subject);
      }
    }
    for (final MapEntry(key: id, value: entry) in missingCovers.entries) {
      if (_disposed) break;
      final url = MediaDisplayInfo.normalizeCoverUrl(cached[id]?.coverUrl) ??
          favoriteCovers[id];
      if (url != null) {
        final subject = entry.streamSubject(id, coverUrl: url);
        if (await _write(entry, subject)) matches[id] = subject;
      } else if (client != null &&
          VelaNetworkSettingsStore.instance.canRequestBangumi &&
          !_pending.containsKey(id) &&
          _retryAfter[id]?.isAfter(DateTime.now()) != true) {
        _pending[id] = [entry];
      }
    }
    while (_running < 2 && _pending.isNotEmpty && !_disposed) {
      unawaited(_drain(onRecovered));
    }
    _known.addAll(matches);
    return Map.unmodifiable({...stored, ...matches});
  }

  Future<void> _drain(
    void Function(BangumiSubjectCandidate) onRecovered,
  ) async {
    _running++;
    try {
      while (!_disposed && _pending.isNotEmpty) {
        final id = _pending.keys.first;
        final entries = _pending.remove(id)!;
        _retryAfter[id] = DateTime.now().add(const Duration(minutes: 5));
        try {
          // A missing poster only needs the subject row. Title recovery
          // still shares the full detail request with an opening work.
          final coverOnly = entries.every((e) =>
              e.seriesTitle != null && e.bangumiSubjectId == id && !e.hasSweepRejection);
          final detail = await streamSubjectDetail(client!, id, titleOnly: coverOnly);
          if (detail == null || _disposed) continue;
          if (coverOnly && VelaNetworkSettingsStore.instance.allowedCover(detail.coverUrl) == null) {
            continue;
          }
          final subject = BangumiSubjectCandidate(
            id: id,
            name: detail.name,
            nameCn: detail.nameCn,
            aliases: detail.aliases,
            coverUrl: detail.coverUrl,
            episodeCount: detail.isMovie
                ? 1
                : (detail.eps > 0 ? detail.eps : null),
          );
          if (streamSubjectTitle(subject) == null) continue;
          discovery.rememberSubjects([subject]);
          var changed = false;
          for (final entry in entries) {
            if (await _write(entry, subject)) changed = true;
          }
          if (changed && !_disposed) {
            _known[id] = subject;
            onRecovered(subject);
          }
        } catch (_) {
          // Offline, timeout or invalid response: never retire a structured ID.
        }
      }
    } finally {
      _running--;
    }
  }
}
