import '../media/media_source.dart';
import 'identity_resolution_engine.dart';
import 'library_records.dart';
import 'media_source_endpoint.dart';

/// Build from one snapshot. Preserve input order within a priority tier.
/// Supply failed keys for this viewing session only, never persist them.
final class SourceSelectionPolicy {
  SourceSelectionPolicy({
    required this.identity,
    Map<SourceItemKey, SourceItemFacts> facts = const {},
    Set<String> disabledEndpoints = const {},
    Set<SourceItemKey> failed = const {},
  }) : facts = Map.unmodifiable(facts),
       disabledEndpoints = Set.unmodifiable(disabledEndpoints),
       failed = Set.unmodifiable(failed);

  final IdentityResolutionEngine identity;
  final Map<SourceItemKey, SourceItemFacts> facts;
  final Set<String> disabledEndpoints;
  final Set<SourceItemKey> failed;

  List<SourceItemRef> candidates(
    LogicalEpisodeKey episode,
    Iterable<SourceItemRef> items,
  ) {
    final local = <SourceItemRef>[];
    final remote = <SourceItemRef>[];
    final unverified = <SourceItemRef>[];
    final seen = <SourceItemKey>{};
    for (final item in items) {
      if (item.episodeKey != episode.episodeKey ||
          identity.resolve(item) != episode.resolvedSeriesId ||
          disabledEndpoints.contains(item.endpointId) ||
          failed.contains(item.key) || !seen.add(item.key)) {
        continue;
      }
      final fact = facts[item.key];
      if (fact != null && fact.sourceKey != item.key) {
        throw ArgumentError('Mismatched source facts');
      }
      final availability = fact?.availability ?? SourceItemAvailability.unknown;
      if (availability != SourceItemAvailability.available &&
          availability != SourceItemAvailability.unknown) {
        continue;
      }
      if (item.kind == MediaSourceKind.localFile) {
        local.add(item);
      } else if (fact?.directPlay != false) {
        (availability == SourceItemAvailability.available ? remote : unverified).add(item);
      }
    }
    return List.unmodifiable([...local, ...remote, ...unverified]);
  }
}
