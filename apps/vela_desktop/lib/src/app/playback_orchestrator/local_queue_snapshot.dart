import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart';
import '../../media/bangumi/index.dart';
import '../stream_discovery/session_models.dart';

// Only discovered rows carry numbering. Explicit playlists retain their order.
String? automaticEpisodeIssue(PlaybackQueueEntry from, PlaybackQueueEntry to) {
  if (from.isNonMainFeature || to.isNonMainFeature) return null;
  final a = from.episodeNumber, b = to.episodeNumber;
  if (a == null || b == null || a < 1 || b < 1) return null;
  final season = from.seasonNumber ?? 1, next = to.seasonNumber ?? 1;
  if (next == season && b == a + 1) return null;
  if (next == season + 1 && (b == 1 || b == a + 1)) return null;
  if (next == season && b > a + 1) return '缺少第 ${a + 1} 集，请手动选集';
  return '季集顺序不连续，请手动选集';
}

// Only a matching structured queue entry can supply the series name.
StreamWatchTitles? queueWatchTitles(PlaybackQueueEntry? queued, MediaItem item) {
  if (parseStreamRecentLocator(item.locator) == null) return null;
  return StreamWatchTitles(
    seriesTitle: queued?.item.locator == item.locator
        ? streamWorkTitle(queued?.seriesDisplayTitle)
        : null,
    episodeTitle: item.episodeIdentity?.episodeTitle ?? item.displayTitle,
  );
}

String? localQueueTitle(PlaybackQueueEntry? entry) {
  if (entry?.logicalEpisodeKey != null) return entry!.item.displayTitle;
  final path = entry?.localPath;
  return path == null ? entry?.item.displayTitle : p.basenameWithoutExtension(path);
}

bool retainsLocalTarget(PlaybackQueue queue, int from, int target, PlaybackQueueEntry original) =>
    queue.currentIndex == from && target < queue.length &&
    identical(queue.entries[target].item, original.item) &&
    queue.entries[target].logicalEpisodeKey == original.logicalEpisodeKey;

PlaybackQueue selectLocalLocator(PlaybackQueue queue, String locator) {
  // Preserve case-sensitive stream locators. Only local files use path keys.
  var index = queue.entries.indexWhere((entry) => entry.item.locator == locator);
  if (index < 0) {
    final key = localQueuePathKey(locator);
    index = queue.entries.indexWhere((entry) =>
        entry.item.kind == MediaSourceKind.localFile &&
        localQueuePathKey(entry.localPath ?? entry.item.locator) == key);
  }
  return index < 0 ? const PlaybackQueue.empty() : queue.jumpTo(index);
}

/// A target replacement is a candidate until the backend accepts the open.
/// Ordinary history refreshes retain the item even when its duration changes.
PlaybackQueue refreshLocalQueue(
  PlaybackQueue source,
  LocalWatchHistoryStore history, {
  int? target,
  MediaItem? replacement,
  MediaItem? changed,
}) {
  if (source.isEmpty || source.current?.logicalEpisodeKey != null) return source;
  final changedKey = changed == null ? null : localQueuePathKey(changed.locator);
  List<PlaybackQueueEntry>? updated;
  for (final (index, entry) in source.entries.indexed) {
    if (target != null && index != target) continue;
    var item = replacement ?? entry.item;
    final path = entry.localPath;
    if (item.kind != MediaSourceKind.localFile || path == null && replacement == null) continue;
    if (changedKey != null && localQueuePathKey(path ?? item.locator) != changedKey) continue;
    final revision = item.metadata['localFileRevision'];
    final row = history.findByLocator(path ?? item.locator, fileRevision: revision);
    final exact = revision != null && row?.localFileRevision == revision;
    final duration = revision == null || exact ? row?.duration : null;
    // A compatible legacy row may have supplied a duration without version evidence.
    if (replacement != null && revision != null && !exact && item.duration != null) {
      item = MediaItem(
        id: item.id,
        providerId: item.providerId,
        kind: item.kind,
        displayTitle: item.displayTitle,
        locator: item.locator,
        episodeIdentity: item.episodeIdentity,
        metadata: item.metadata,
      );
    }
    if (replacement == null && duration == entry.duration) continue;
    updated ??= source.entries.toList();
    updated[index] = PlaybackQueueEntry(
      item: item,
      localPath: path,
      duration: duration,
      partialFileHash16Mb: replacement == null
          ? entry.partialFileHash16Mb
          : item.episodeIdentity?.partialFileHash16Mb ?? (exact ? row?.partialHash16Mb : null),
      isNonMainFeatureOverride: entry.isNonMainFeatureOverride,
      logicalEpisodeKey: entry.logicalEpisodeKey,
      seasonNumber: entry.seasonNumber,
      episodeNumber: entry.episodeNumber,
      seriesDisplayTitle: entry.seriesDisplayTitle,
      episodeDisplayTitle: entry.episodeDisplayTitle,
    );
  }
  return updated == null ? source : PlaybackQueue(entries: updated, currentIndex: target ?? source.currentIndex);
}
