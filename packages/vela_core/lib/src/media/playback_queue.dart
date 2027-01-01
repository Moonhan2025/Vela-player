import 'package:meta/meta.dart';

import '../library/library_records.dart';
import 'episode_feature_filter.dart';
import 'media_source.dart';

/// One immutable entry inside a [PlaybackQueue].
///
/// The playable content is always the canonical [MediaItem] contract; this
/// wrapper only adds Stage 2 seed fields (local path, 16MB partial hash,
/// duration) that future WebDAV / SMB / Emby adapters may fill in without
/// changing the shared media model. No Stage 2 source adapter is implemented
/// here.
@immutable
class PlaybackQueueEntry {
  const PlaybackQueueEntry({
    required this.item,
    this.localPath,
    this.partialFileHash16Mb,
    this.duration,
    this.isNonMainFeatureOverride,
    this.logicalEpisodeKey,
    this.seasonNumber,
    this.episodeNumber,
    this.seriesDisplayTitle,
    this.episodeDisplayTitle,
  });

  final MediaItem item;
  final LogicalEpisodeKey? logicalEpisodeKey;
  final int? seasonNumber;
  final int? episodeNumber;
  final String? seriesDisplayTitle;
  final String? episodeDisplayTitle;

  /// Local file path when the entry was resolved from disk (Stage 2 seed).
  final String? localPath;

  /// 16MB partial file hash used for danmaku/media identity (Stage 2 seed).
  final String? partialFileHash16Mb;

  /// Duration reported by the source, falling back to [MediaItem.duration].
  final Duration? duration;

  final bool? isNonMainFeatureOverride;

  bool get isNonMainFeature =>
      isNonMainFeatureOverride ??
      EpisodeFeatureFilter.isNonMainFeature(localPath ?? item.displayTitle);

  Duration? get effectiveDuration => duration ?? item.duration;
}

/// Immutable playback queue snapshot.
///
/// [currentIndex] is `-1` while nothing is active (an empty queue or a queue
/// that has not started yet); otherwise it points at [current]. Entries are
/// defensively copied into an unmodifiable list, so snapshots can be shared
/// across the UI, controller, and future source adapters without aliasing.
@immutable
class PlaybackQueue {
  factory PlaybackQueue({
    List<PlaybackQueueEntry> entries = const <PlaybackQueueEntry>[],
    int currentIndex = -1,
  }) {
    assert(
      currentIndex >= -1 && currentIndex < entries.length,
      'currentIndex $currentIndex is outside -1..${entries.length - 1}',
    );
    return PlaybackQueue._(
      List<PlaybackQueueEntry>.unmodifiable(entries),
      currentIndex,
    );
  }

  const PlaybackQueue._(this.entries, this.currentIndex);

  /// An empty, not-started queue.
  const PlaybackQueue.empty() : this._(const <PlaybackQueueEntry>[], -1);

  final List<PlaybackQueueEntry> entries;
  final int currentIndex;

  int get length => entries.length;

  bool get isEmpty => entries.isEmpty;

  bool get isNotEmpty => entries.isNotEmpty;

  /// Whether [currentIndex] points at a valid entry.
  bool get hasCurrent => currentIndex >= 0 && currentIndex < entries.length;

  PlaybackQueueEntry? get current => hasCurrent ? entries[currentIndex] : null;

  bool get hasPrevious => hasCurrent && currentIndex > 0;

  PlaybackQueueEntry? get previous =>
      hasPrevious ? entries[currentIndex - 1] : null;

  bool get hasNext => hasCurrent && currentIndex + 1 < entries.length;

  PlaybackQueueEntry? get next => hasNext ? entries[currentIndex + 1] : null;

  int? nextPlayableIndex({bool skipNonMainFeature = false}) =>
      _playableIndex(1, skipNonMainFeature);

  PlaybackQueueEntry? nextPlayable({bool skipNonMainFeature = false}) {
    final index = nextPlayableIndex(skipNonMainFeature: skipNonMainFeature);
    return index == null ? null : entries[index];
  }

  int? previousPlayableIndex({bool skipNonMainFeature = false}) =>
      _playableIndex(-1, skipNonMainFeature);

  PlaybackQueueEntry? previousPlayable({bool skipNonMainFeature = false}) {
    final index = previousPlayableIndex(skipNonMainFeature: skipNonMainFeature);
    return index == null ? null : entries[index];
  }

  int? _playableIndex(int direction, bool skipNonMainFeature) {
    if (!hasCurrent) return null;
    for (var index = currentIndex + direction;
        index >= 0 && index < entries.length;
        index += direction) {
      if (!skipNonMainFeature || !entries[index].isNonMainFeature) return index;
    }
    return null;
  }

  /// Appends local entries in arrival order and preserves the active index.
  ///
  /// [pathKey] supplies platform-specific locator equality. Blank paths and
  /// keys are ignored. Existing entries and the first entry for each new key
  /// retain their original metadata.
  PlaybackQueue mergeLocalFiles(
    Iterable<PlaybackQueueEntry> incoming, {
    required String Function(String path) pathKey,
  }) {
    String? keyFor(PlaybackQueueEntry entry) {
      final path = entry.localPath;
      if (entry.item.kind != MediaSourceKind.localFile ||
          path == null ||
          path.trim().isEmpty) {
        return null;
      }
      final key = pathKey(path);
      return key.trim().isEmpty ? null : key;
    }

    final knownPaths = entries.map(keyFor).nonNulls.toSet();
    final added = <PlaybackQueueEntry>[];
    for (final entry in incoming) {
      final key = keyFor(entry);
      if (key != null && knownPaths.add(key)) added.add(entry);
    }
    return added.isEmpty
        ? this
        : PlaybackQueue(
            entries: [...entries, ...added],
            currentIndex: currentIndex,
          );
  }

  /// Returns a new snapshot pointing at [index].
  ///
  /// Throws a [RangeError] when [index] is outside `0..length-1`; an empty
  /// queue can never be selected.
  PlaybackQueue jumpTo(int index) {
    if (index < 0 || index >= entries.length) {
      throw RangeError.range(index, 0, entries.length - 1, 'index');
    }
    return PlaybackQueue(entries: entries, currentIndex: index);
  }
}

/// Why the active queue entry stopped playing.
enum PlaybackEndReason {
  /// Reached the natural end of the media.
  completed,

  /// Playback failed (decoder, network source, or backend error).
  error,

  /// Explicitly stopped by the user or the shell.
  stopped,
}

/// Immutable terminal state for the currently active queue entry.
///
/// [completed] derives [next] and [canAutoAdvance] from the queue snapshot, so
/// callers never have to duplicate the "last episode" boundary logic. [error]
/// and [stopped] default to no auto-advance; a future Stage 2 policy can build
/// a custom state with `canAutoAdvance` when needed.
@immutable
class PlaybackEndState {
  const PlaybackEndState({
    required this.reason,
    this.canAutoAdvance = false,
    this.next,
    this.message = '',
  });

  factory PlaybackEndState.completed({
    required PlaybackQueue queue,
    bool skipNonMainFeature = false,
    String message = '',
  }) {
    final next = queue.nextPlayable(skipNonMainFeature: skipNonMainFeature);
    return PlaybackEndState(
      reason: PlaybackEndReason.completed,
      canAutoAdvance: next != null,
      next: next,
      message: message,
    );
  }

  factory PlaybackEndState.error({String message = ''}) {
    return PlaybackEndState(reason: PlaybackEndReason.error, message: message);
  }

  factory PlaybackEndState.stopped({String message = ''}) {
    return PlaybackEndState(
      reason: PlaybackEndReason.stopped,
      message: message,
    );
  }

  final PlaybackEndReason reason;

  /// Whether the caller should open [next] automatically.
  final bool canAutoAdvance;

  /// Entry following the one that just ended, if any.
  final PlaybackQueueEntry? next;

  /// Human-readable diagnostic, empty when none.
  final String message;
}
