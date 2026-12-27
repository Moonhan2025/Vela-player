import 'dart:async';

import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart';
import '../../quality/network_settings.dart';
import '../../storage/index.dart';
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

/// One workspace snapshot. All durable changes go through the existing
/// ordered compare-and-replace in LocalWatchHistoryStore.
final class StreamHistoryTitles {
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
