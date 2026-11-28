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
    this.tmdbId,
    this.dandanAnimeId,
    this.coverUri,
  });

  final String canonicalId;
  final String title;
  final int? bangumiId;
  final int? tmdbId;
  final int? dandanAnimeId;
  final String? coverUri;
}

/// Episode-level identity used for watch-later resume and danmaku binding.
@immutable
class MediaEpisodeIdentity {
  const MediaEpisodeIdentity({
    required this.episodeKey,
    required this.series,
    required this.episodeIndex,
    this.episodeTitle,
    this.dandanEpisodeId,
    this.partialFileHash16Mb,
  });

  final String episodeKey;
  final MediaIdentity series;
  final int episodeIndex;
  final String? episodeTitle;
  final int? dandanEpisodeId;
  final String? partialFileHash16Mb;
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
