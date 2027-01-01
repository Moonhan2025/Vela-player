part of 'media_source_endpoint.dart';

enum SourceItemAvailability {
  unknown, available, offline, missing, authenticationRequired, disabled,
}

/// Stored descriptions and fetch handles contain IDs, never request URLs.
/// Resolve them within the adapter's credential callback at fetch time.
@immutable
final class RemoteSubtitleTrack {
  RemoteSubtitleTrack({
    required this.trackId,
    required this.format,
    this.language,
    this.label,
    this.isForced = false,
  }) {
    validateSourceMetadata([trackId, format, language, label]);
  }

  final String trackId;
  final String format;
  final String? language;
  final String? label;
  final bool isForced;
}

@immutable
final class SubtitleFetchDescriptor {
  SubtitleFetchDescriptor({
    required this.sourceKey,
    required this.track,
    required this.requiresAuthentication,
    this.version,
  }) {
    validateSourceMetadata([sourceKey.endpointId, sourceKey.providerItemId, version]);
  }

  final SourceItemKey sourceKey;
  final RemoteSubtitleTrack track;
  final bool requiresAuthentication;
  final String? version;
}

@immutable
final class SourceItemFacts {
  SourceItemFacts({
    required this.sourceKey,
    this.availability = SourceItemAvailability.unknown,
    this.container,
    this.videoWidth,
    this.videoHeight,
    this.bitrateBps,
    this.resolutionHint,
    this.fileSizeBytes,
    this.modifiedAt,
    this.etag,
    this.directPlay,
    this.seasonNumber,
    this.episodeNumber,
    Iterable<RemoteSubtitleTrack> subtitles = const [],
  }) : subtitles = List.unmodifiable(subtitles) {
    validateSourceMetadata([
      sourceKey.endpointId, sourceKey.providerItemId, container, resolutionHint, etag,
    ]);
    if ([videoWidth, videoHeight, bitrateBps, fileSizeBytes, seasonNumber, episodeNumber]
        .whereType<int>().any((n) => n < 0)) {
      throw ArgumentError('Invalid source dimensions or metadata');
    }
  }

  final SourceItemKey sourceKey;
  final SourceItemAvailability availability;
  final String? container;
  final int? videoWidth;
  final int? videoHeight;
  final int? bitrateBps;
  final String? resolutionHint;
  final int? fileSizeBytes;
  final DateTime? modifiedAt;
  final String? etag;

  /// A discovery hint only. Adapters must still verify the actual play request.
  final bool? directPlay;
  final int? seasonNumber;
  final int? episodeNumber;
  final List<RemoteSubtitleTrack> subtitles;
}

void validateSourceMetadata(Iterable<String?> values, {String? publicLocator}) {
  if (publicLocator != null) {
    final uri = Uri.tryParse(publicLocator);
    if (uri == null || uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
        MediaSourceEndpoint._unsafeText(publicLocator)) {
      throw const FormatException('Invalid public locator');
    }
  }
  for (final value in values.whereType<String>()) {
    if (value.trim().isEmpty || MediaSourceEndpoint._unsafeText(value, forbidUrl: true)) {
      throw const FormatException('Invalid source metadata');
    }
  }
}
