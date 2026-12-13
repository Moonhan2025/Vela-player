import '../media/media_display_info.dart';
import '../media/media_source.dart';
import 'library_records.dart';

/// Read-only projection over original bindings. Never write the effective ID
/// back over the base association. Rebuild from the journal after a reversion.
final class IdentityResolutionEngine {
  IdentityResolutionEngine(Iterable<IdentityOverride> journal) {
    final ids = <String>{};
    final sequences = <int>{};
    final ordered = journal.toList()
      ..sort((a, b) => a.sequence.compareTo(b.sequence));
    for (final decision in ordered) {
      if (!ids.add(decision.overrideId) || !sequences.add(decision.sequence)) {
        throw ArgumentError('Ambiguous override journal');
      }
      if (decision.revertedAt != null) continue;
      switch (decision.kind) {
        case IdentityOverrideKind.merge:
          _redirects[decision.fromSeriesId] = decision.toSeriesId;
        case IdentityOverrideKind.split:
          _splits[decision.sourceKey!] = decision.toSeriesId;
      }
    }
    // Flatten only the derived index. Keep the journal intact for undo.
    final resolved = <String>{};
    for (final id in _redirects.keys) {
      final path = <String>{};
      var root = id;
      while (_redirects.containsKey(root) && !resolved.contains(root)) {
        if (!path.add(root)) throw ArgumentError('Cyclic series merge');
        root = _redirects[root]!;
      }
      final target = _redirects[root] ?? root;
      for (final member in path) {
        _redirects[member] = target;
        resolved.add(member);
      }
    }
  }

  final _redirects = <String, String>{};
  final _splits = <SourceItemKey, String>{};

  /// Also applies to episodes and history rows without a live source.
  String resolveSeries(String originalId) => _redirects[originalId] ?? originalId;

  /// Supply one current observation per library episode for exact matching.
  /// A rescan can fill an unbound item but cannot replace its persisted key.
  String? resolve(
    SourceItemRef item, {
    IdentityEvidence? observation,
    Iterable<IdentityEvidence> candidates = const [],
  }) {
    final original = _splits[item.key] ?? item.seriesCanonicalId ??
        (observation == null ? null : _match(item, observation, candidates));
    return original == null ? null : resolveSeries(original);
  }

  String? _match(
    SourceItemRef item,
    IdentityEvidence observation,
    Iterable<IdentityEvidence> candidates,
  ) {
    if (observation.sourceKey != item.key) {
      throw ArgumentError('Observation belongs to another item');
    }
    // Do not key candidates by episode object. Two rows can share a const
    // identity yet still constitute an ambiguous match.
    final rows = candidates.toList(growable: false);
    final hit = matchExactMediaEpisode(
      observation.episode,
      rows.map((row) => row.episode),
    );
    if (hit == null) return null;
    final match = rows.firstWhere((row) => identical(row.episode, hit.episode));
    if (!_compatible(observation, match, hit.tier)) return null;
    return hit.episode.series.librarySeriesId ?? hit.episode.series.canonicalId;
  }

  // Even a hash hit must not overrule an explicit contradiction. Filename
  // parsing may veto a match but must never supply missing positive evidence.
  bool _compatible(
    IdentityEvidence a,
    IdentityEvidence b,
    MediaEpisodeMatchTier tier,
  ) {
    final seasons = <int>{};
    for (final row in [a, b]) {
      if (row.isSpecial) return false;
      if (row.seasonNumber case final season?) seasons.add(season);
      for (final title in [row.episode.series.title, row.episode.episodeTitle]) {
        if (title == null) continue;
        final claims = MediaTitleSanitizer.parseFilename(title);
        if (claims.isSpecialOrExtra) return false;
        if (claims.seasonNumber case final season?) seasons.add(season);
      }
    }
    if (seasons.length > 1 || seasons.any((season) => season <= 0)) return false;
    final left = a.episode.series;
    final right = b.episode.series;
    bool conflicts(Object? x, Object? y) => x != null && y != null && x != y;
    return !conflicts(left.bangumiId, right.bangumiId) &&
        !conflicts(left.tmdbId, right.tmdbId) &&
        !conflicts(left.dandanAnimeId, right.dandanAnimeId) &&
        (tier == MediaEpisodeMatchTier.seriesEpisode ||
            !conflicts(left.seriesKey?.trim().toLowerCase(),
                right.seriesKey?.trim().toLowerCase())) &&
        !conflicts(a.episode.episodeNumber, b.episode.episodeNumber) &&
        !left.externalIds.entries.any(
          (entry) => conflicts(entry.value, right.externalIds[entry.key]),
        );
  }
}
