import '../media/media_display_info.dart';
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
    this.manualSource,
    this.lastSource,
    this.previousSource,
    this.preferQuality = false,
  }) : facts = Map.unmodifiable(facts),
       disabledEndpoints = Set.unmodifiable(disabledEndpoints),
       failed = Set.unmodifiable(failed);

  final IdentityResolutionEngine identity;
  final Map<SourceItemKey, SourceItemFacts> facts;
  final Set<String> disabledEndpoints;
  final Set<SourceItemKey> failed;
  final SourceItemKey? manualSource;
  final SourceItemKey? lastSource;
  final SourceItemRef? previousSource;
  final bool preferQuality;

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
          failed.contains(item.key) ||
          !seen.add(item.key)) {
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
      if (fact?.directPlay == false) continue;
      if (item.kind == MediaSourceKind.localFile) {
        local.add(item);
      } else {
        (availability == SourceItemAvailability.available ? remote : unverified)
            .add(item);
      }
    }
    final ready = [...local, ...remote];
    final prior = previousSource;
    final continuity =
        prior != null &&
        identity.resolve(prior) == episode.resolvedSeriesId &&
        failed.isEmpty &&
        (lastSource == null || ready.any((s) => s.key == lastSource));
    if (ready.length > 1 && (preferQuality || continuity)) {
      final previous = continuity ? _edition(prior) : null;
      final scores =
          [
            for (final (index, source) in ready.indexed)
              (index: index, score: _rank(source, previous)),
          ]..sort((a, b) {
            for (var i = 0; i < a.score.length; i++) {
              final diff = b.score[i].compareTo(a.score[i]);
              if (diff != 0) return diff;
            }
            return a.index.compareTo(b.index);
          });
      final original = ready.toList();
      ready.setAll(0, scores.map((s) => original[s.index]));
    }
    void promote(SourceItemKey? key) {
      if (key == null) return;
      final index = ready.indexWhere((s) => s.key == key);
      if (index > 0) ready.insert(0, ready.removeAt(index));
    }

    if (!preferQuality) promote(lastSource);
    ready.addAll(unverified);
    promote(manualSource);
    return List.unmodifiable(ready);
  }

  // Filename claims are tie breakers, never evidence of episode identity.
  static ({String? group, FilenameMediaClaims claims}) _edition(
    SourceItemRef item,
  ) {
    final name = (item.locator ?? '').split(RegExp(r'[/\\]')).last;
    final group = RegExp(r'^\[([^\]]{2,48})\]').firstMatch(name)?[1];
    return (
      group: group?.trim().toLowerCase(),
      claims: MediaTitleSanitizer.parseFilename(name),
    );
  }

  List<int> _rank(
    SourceItemRef item,
    ({String? group, FilenameMediaClaims claims})? prior,
  ) {
    final edition = _edition(item);
    final claims = edition.claims;
    final fact = facts[item.key];
    final resolution = fact?.resolutionHint ?? claims.claimedResolution ?? '';
    final height =
        fact?.videoHeight ??
        int.tryParse(
          RegExp(r'(\d{3,4})[pPiI]?$').firstMatch(resolution)?[1] ?? '',
        ) ??
        0;
    return [
      if (preferQuality) ...[
        height,
        fact?.bitrateBps ?? 0,
        if (claims.claimedSource?.startsWith('BD') == true) 1 else 0,
        if (claims.claimedVideoCodec == 'HEVC' ||
            claims.claimedVideoCodec == 'AV1')
          1
        else
          0,
        if (claims.claimedHdr != null) 1 else 0,
      ],
      if (prior != null) ...[
        if (prior.group != null && prior.group == edition.group) 1 else 0,
        if (prior.claims.claimedSource != null &&
            prior.claims.claimedSource == claims.claimedSource)
          1
        else
          0,
      ],
    ];
  }
}
