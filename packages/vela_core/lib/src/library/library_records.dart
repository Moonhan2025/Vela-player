import 'package:meta/meta.dart';

import '../media/media_source.dart';

/// Allocated once on admission. Never derive the key from display or source data.
@immutable
final class LibrarySeriesRecord {
  LibrarySeriesRecord({
    required this.canonicalId,
    required this.displayTitle,
    required this.createdAt,
    required this.updatedAt,
    this.originalTitle,
    this.coverUri,
    Map<String, String> externalIds = const {},
  }) : externalIds = Map.unmodifiable(externalIds) {
    if (canonicalId.trim().isEmpty) throw ArgumentError('Missing series ID');
  }

  final String canonicalId;
  final String displayTitle;
  final String? originalTitle;
  final String? coverUri;
  final Map<String, String> externalIds;
  final DateTime createdAt;
  final DateTime updatedAt;

  LibrarySeriesRecord renamed(String title, DateTime at) => LibrarySeriesRecord(
    canonicalId: canonicalId,
    displayTitle: title,
    originalTitle: originalTitle,
    coverUri: coverUri,
    externalIds: externalIds,
    createdAt: createdAt,
    updatedAt: at,
  );
}

@immutable
final class LibraryEpisodeRecord {
  const LibraryEpisodeRecord({
    required this.seriesCanonicalId,
    required this.episodeKey,
    required this.title,
    required this.updatedAt,
    this.episodeNumber,
    this.lastPositionMs = 0,
    this.durationMs = 0,
    this.completed = false,
    this.recommendNext = false,
    this.seasonNumber,
    this.watchedMs,
    this.lastWatchedAt,
    this.revision = 0,
  });

  final String seriesCanonicalId;
  final String episodeKey;

  /// Confirmed, season-local regular number. Unknown episodes and SPs use null.
  final int? episodeNumber;
  final String title;
  final int lastPositionMs;
  final int durationMs;
  final bool completed;

  /// Local resume projection only. Never transmitted as watch completion.
  final bool recommendNext;
  final int? seasonNumber;

  /// Null preserves trusted pre-M2 progress. Scans never refresh watch recency.
  final int? watchedMs;
  final DateTime? lastWatchedAt;
  final int revision;
  final DateTime updatedAt;
}

/// Use the resolved ID and an opaque, season-safe key. Existing v1 rows may
/// still have number-only keys. Disambiguate them before entering M2 playback.
@immutable
final class LogicalEpisodeKey {
  LogicalEpisodeKey(this.resolvedSeriesId, this.episodeKey) {
    if (!isValid(resolvedSeriesId, episodeKey)) {
      throw ArgumentError('Incomplete or ambiguous logical episode');
    }
  }

  final String resolvedSeriesId;
  final String episodeKey;

  static final _number = RegExp(r'^[+-]?\p{Nd}+$', unicode: true);
  static bool isValid(String series, String key) =>
      series.trim().isNotEmpty && key.trim().isNotEmpty && !_number.hasMatch(key.trim());

  @override
  bool operator ==(Object other) => other is LogicalEpisodeKey &&
      resolvedSeriesId == other.resolvedSeriesId && episodeKey == other.episodeKey;

  @override
  int get hashCode => Object.hash(resolvedSeriesId, episodeKey);
}

/// Structural equality avoids collisions between unescaped provider keys.
typedef SourceItemKey = ({String endpointId, String providerItemId});

@immutable
final class SourceItemRef {
  SourceItemRef({
    required this.endpointId,
    required this.providerItemId,
    required this.kind,
    this.locator,
    this.seriesCanonicalId,
    this.episodeKey,
  }) {
    if (endpointId.trim().isEmpty || providerItemId.trim().isEmpty ||
        (seriesCanonicalId?.trim().isEmpty ?? false)) {
      throw ArgumentError('Incomplete source key');
    }
  }

  final String endpointId;
  final String providerItemId;
  final MediaSourceKind kind;

  /// Optional stable path or public locator. Never persist signed playback URLs.
  final String? locator;

  /// Original association, independent of the current manual projection.
  final String? seriesCanonicalId;
  final String? episodeKey;

  SourceItemKey get key => (endpointId: endpointId, providerItemId: providerItemId);
}

/// One observation. Keep provenance and original claims across later scans.
/// The episode carries the 16 MB hash, confirmed numbering and external IDs.
/// Directory and display hints alone are never authoritative.
@immutable
final class IdentityEvidence {
  const IdentityEvidence({
    required this.evidenceId,
    required this.sourceKey,
    required this.origin,
    required this.observedAt,
    required this.episode,
    this.directoryHint,
    this.seasonNumber,
    this.isSpecial = false,
  });

  final String evidenceId;
  final SourceItemKey sourceKey;
  final String origin;
  final DateTime observedAt;
  final MediaEpisodeIdentity episode;
  final String? directoryHint;
  final int? seasonNumber;
  final bool isSpecial;
}

enum IdentityOverrideKind { merge, split }

/// Append-only manual decisions, ordered by a durable sequence, even if clocks
/// tie. Reversion marks the original decision without deleting its provenance.
@immutable
final class IdentityOverride {
  IdentityOverride({
    required this.overrideId,
    required this.sequence,
    required this.kind,
    required this.fromSeriesId,
    required this.toSeriesId,
    required this.createdAt,
    this.sourceKey,
    this.revertedAt,
  }) {
    if (overrideId.trim().isEmpty ||
        fromSeriesId.trim().isEmpty ||
        toSeriesId.trim().isEmpty ||
        fromSeriesId == toSeriesId ||
        (kind == IdentityOverrideKind.split) != (sourceKey != null) ||
        (sourceKey?.endpointId.trim().isEmpty ?? false) ||
        (sourceKey?.providerItemId.trim().isEmpty ?? false) ||
        (revertedAt?.isBefore(createdAt) ?? false)) {
      throw ArgumentError('Invalid identity override');
    }
  }

  final String overrideId;
  final int sequence;
  final IdentityOverrideKind kind;
  final String fromSeriesId;
  final String toSeriesId;
  final SourceItemKey? sourceKey;
  final DateTime createdAt;
  final DateTime? revertedAt;

  IdentityOverride revert(DateTime at) => revertedAt != null
      ? this
      : IdentityOverride(
          overrideId: overrideId,
          sequence: sequence,
          kind: kind,
          fromSeriesId: fromSeriesId,
          toSeriesId: toSeriesId,
          sourceKey: sourceKey,
          createdAt: createdAt,
          revertedAt: at,
        );
}
