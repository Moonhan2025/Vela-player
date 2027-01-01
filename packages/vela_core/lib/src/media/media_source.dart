import 'package:meta/meta.dart';

import '../playback/player_backend.dart';

/// Supported pluggable media source categories (4-in-1 source layer).
enum MediaSourceKind {
  /// Local file system or dragged files matched via 16MB partial hash.
  localFile,

  /// Private cloud / NAS (WebDAV, SMB, Emby, Jellyfin).
  privateCloud,

  /// Official licensed stream links (for example Bilibili / Bahamut).
  officialStream,

  /// Open community extension adapters (compliant user-installed rules only).
  communityExtension,
}

/// Canonical series-level identity used to decouple playback history and
/// danmaku from underlying media files or stream URLs.
@immutable
class MediaIdentity {
  const MediaIdentity({
    required this.canonicalId,
    required this.title,
    this.bangumiId,
    this.seriesKey,
    this.tmdbId,
    this.dandanAnimeId,
    this.coverUri,
    this.externalIds = const <String, String>{},
    this.librarySeriesId,
  });

  final String canonicalId;
  final String title;
  final int? bangumiId;

  /// Explicit identity of one season or installment for exact fallback.
  /// A franchise title or an unresolved filename is insufficient evidence.
  final String? seriesKey;
  final int? tmdbId;
  final int? dandanAnimeId;
  final String? coverUri;

  /// Provider-scoped metadata keys. Pass an immutable map.
  final Map<String, String> externalIds;

  /// Stable library key when this identity has been admitted to the library.
  final String? librarySeriesId;
}

/// Episode-level identity used for watch-later resume and danmaku binding.
@immutable
class MediaEpisodeIdentity {
  const MediaEpisodeIdentity({
    required this.episodeKey,
    required this.series,
    required this.episodeIndex,
    this.episodeNumber,
    this.episodeTitle,
    this.dandanEpisodeId,
    this.partialFileHash16Mb,
  });

  final String episodeKey;
  final MediaIdentity series;
  final int episodeIndex;

  /// Confirmed numbering within the Bangumi subject or explicit series key.
  /// Leave unset when [episodeIndex] is a default or a guessed position.
  final int? episodeNumber;
  final String? episodeTitle;
  final int? dandanEpisodeId;
  final String? partialFileHash16Mb;
}

/// Evidence used by [matchExactMediaEpisode], in descending priority.
enum MediaEpisodeMatchTier { partialHash16Mb, bangumiEpisode, seriesEpisode }

final _partialHash = RegExp(r'^[0-9a-f]{32}$');
final _seriesWhitespace = RegExp(r'\s+', unicode: true);

String? _normalizedPartialHash(String? value) {
  final hash = value?.trim().toLowerCase();
  return hash != null && _partialHash.hasMatch(hash) ? hash : null;
}

String? _normalizedSeriesKey(String? value) {
  if (value == null) return null;
  final halfWidth = String.fromCharCodes(
    value.runes.map(
      (rune) => rune >= 0xff01 && rune <= 0xff5e ? rune - 0xfee0 : rune,
    ),
  ).replaceAll('\u3000', ' ');
  final key = halfWidth.trim().toLowerCase().replaceAll(_seriesWhitespace, ' ');
  return key.isEmpty ? null : key;
}

int? _positive(int? value) => value != null && value > 0 ? value : null;

/// Finds a unique exact match by hash, Bangumi subject/episode, or explicit
/// season-scoped series key/episode. Ambiguity stops the search at that tier.
///
/// A series key shared by multiple Bangumi subjects is unsafe even when its
/// conflicting records have different episode numbers. Pass the full eligible
/// candidate set so that these conflicts are visible.
({MediaEpisodeIdentity episode, MediaEpisodeMatchTier tier})?
matchExactMediaEpisode(
  MediaEpisodeIdentity query,
  Iterable<MediaEpisodeIdentity> candidates,
) {
  final episodes = candidates.toList(growable: false);
  final hash = _normalizedPartialHash(query.partialFileHash16Mb);
  if (hash != null) {
    final matches = episodes
        .where(
          (episode) =>
              _normalizedPartialHash(episode.partialFileHash16Mb) == hash,
        )
        .take(2)
        .toList();
    if (matches.isNotEmpty) {
      return matches.length == 1
          ? (
              episode: matches.single,
              tier: MediaEpisodeMatchTier.partialHash16Mb,
            )
          : null;
    }
  }

  final number = _positive(query.episodeNumber);
  if (number == null) return null;
  final subject = _positive(query.series.bangumiId);
  if (subject != null) {
    final matches = episodes
        .where(
          (episode) =>
              episode.series.bangumiId == subject &&
              episode.episodeNumber == number,
        )
        .take(2)
        .toList();
    if (matches.isNotEmpty) {
      return matches.length == 1
          ? (
              episode: matches.single,
              tier: MediaEpisodeMatchTier.bangumiEpisode,
            )
          : null;
    }
  }

  final seriesKey = _normalizedSeriesKey(query.series.seriesKey);
  if (seriesKey == null) return null;
  final subjects = <int>{?subject};
  MediaEpisodeIdentity? match;
  for (final episode in episodes) {
    if (_normalizedSeriesKey(episode.series.seriesKey) != seriesKey) continue;
    final candidateSubject = _positive(episode.series.bangumiId);
    if (candidateSubject != null) subjects.add(candidateSubject);
    if (subjects.length > 1) return null;

    if (episode.episodeNumber == number) {
      if (match != null) return null;
      match = episode;
    }
  }
  return match == null
      ? null
      : (episode: match, tier: MediaEpisodeMatchTier.seriesEpisode);
}

/// Playable item surfaced by a [MediaSourceProvider].
@immutable
class MediaItem {
  const MediaItem({
    required this.id,
    required this.providerId,
    required this.kind,
    required this.displayTitle,
    required this.locator,
    this.duration,
    this.episodeIdentity,
    this.metadata = const <String, String>{},
  });

  final String id;
  final String providerId;
  final MediaSourceKind kind;
  final String displayTitle;
  final String locator;
  final Duration? duration;
  final MediaEpisodeIdentity? episodeIdentity;
  final Map<String, String> metadata;
}

/// Paginated browse/search output returned by [MediaSourceProvider].
@immutable
class MediaCatalogPage {
  const MediaCatalogPage({
    required this.items,
    this.nextCursor,
    this.hasMore = false,
  });

  final List<MediaItem> items;
  final String? nextCursor;
  final bool hasMore;
}

/// Contract 4A: Pluggable media source adapter.
abstract interface class MediaSourceProvider {
  String get providerId;

  String get displayName;

  MediaSourceKind get kind;

  bool get supportsSearch;

  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  });

  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  });

  /// Resolves a [MediaItem] into a concrete [MediaOpenRequest] containing the
  /// playable URI, headers, and resume offset.
  Future<MediaOpenRequest> resolvePlayable(MediaItem item);
}

/// Contract 4B: Resolves local files or remote items to canonical metadata IDs.
abstract interface class MediaIdentityResolver {
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath);

  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item);
}
