import 'package:meta/meta.dart';

import 'identity_data.dart';
import 'offline_index.dart';
import 'title_evidence.dart';

enum ResolutionStatus {
  matched,
  ambiguous,
  wrongSeason,
  wrongEpisode,
  unmatched,
}

@immutable
final class OfflineIdentityResolution {
  OfflineIdentityResolution._(
    this.status,
    this.confidence,
    Iterable<String> evidence, {
    this.subject,
    this.episode,
    this.absoluteEpisode,
  }) : evidence = List.unmodifiable(evidence);
  final ResolutionStatus status;
  final double confidence;
  final List<String> evidence;
  final OfflineSubject? subject;
  final num? episode;
  final int? absoluteEpisode;
}

final class OfflineIdentity {
  const OfflineIdentity(this._index);
  final OfflineIndex _index;

  OfflineIdentityResolution resolve(String input) {
    final q = TitleEvidence.parse(input);
    final trace = <String>[
      'title=${titleKey(q.base)}',
      'feature=${q.feature.name}',
      if (q.year != null) 'year=${q.year}',
      if (q.season != null) 'season=${q.season}',
      if (q.part != null) 'part=${q.part}',
      if (q.episode != null) 'episode=${q.episode}',
    ];
    OfflineIdentityResolution reject(ResolutionStatus status, String why) =>
        OfflineIdentityResolution._(status, 0, [...trace, why]);
    if (q.conflict) {
      return reject(ResolutionStatus.ambiguous, 'conflicting labels');
    }
    final candidates = _index
        .lookup(q.base, year: q.year)
        .where((s) => s.feature == q.feature)
        .toList();
    trace.add('candidates=${candidates.map((s) => s.id).join(",")}');
    if (candidates.isEmpty) {
      return reject(ResolutionStatus.unmatched, 'no exact title/year/type');
    }
    final filtered = candidates
        .where(
          (s) =>
              (q.season == null || s.season == q.season) &&
              (q.part == null || s.part == q.part),
        )
        .toList();
    if (filtered.isEmpty) {
      return reject(ResolutionStatus.wrongSeason, 'season or part absent');
    }
    final keys = filtered.map((e) => e.series).toSet();
    if (keys.length != 1) {
      return reject(ResolutionStatus.ambiguous, 'distinct series');
    }
    final table = _index.table(keys.single)!;
    final n = q.episode;
    var relative = n;
    var row = filtered.singleOrNull;
    if (q.feature == Feature.regular &&
        n != null &&
        n == n.truncate() &&
        q.part == null &&
        q.absoluteLabel) {
      final pos = table.relative(n.toInt());
      final local = filtered.where((e) => e.allows(n)).toList();
      // With a short first season, "S2 第13集" can mean either S2E13
      // or S2E01. An explicit E-label, in contrast, is always relative.
      if (pos != null &&
          pos.relative != n &&
          local.any((e) => e.season == pos.season)) {
        return reject(
          ResolutionStatus.ambiguous,
          'overlapping absolute and local ranges',
        );
      }
      if (pos != null &&
          (q.season == null || q.season == pos.season) &&
          (local.isEmpty || local.every((e) => e.season == pos.season))) {
        row = filtered.where((e) => e.season == pos.season).singleOrNull;
        relative = pos.relative;
        trace.add('absolute=$n -> S${pos.season}E$relative');
      } else if (q.season == null &&
          local.isEmpty &&
          filtered.every((s) => s.count != null)) {
        return reject(ResolutionStatus.wrongEpisode, 'outside proven ranges');
      }
    }
    if (row == null ||
        (q.part == null && row.part != null) ||
        (q.season == null &&
            row.season > 1 &&
            q.year == null &&
            relative == n &&
            q.part == null)) {
      return reject(ResolutionStatus.ambiguous, 'missing season/part evidence');
    }
    if (n != null && n <= 0) {
      return reject(ResolutionStatus.wrongEpisode, 'non-positive episode');
    }
    if (relative != null && !row.allows(relative)) {
      if (row.count == null && row.specials.isEmpty) {
        return reject(ResolutionStatus.ambiguous, 'unknown episode extent');
      }
      return reject(ResolutionStatus.wrongEpisode, 'outside episode set');
    }
    final absolute = relative != null && row.feature == Feature.regular
        ? table.absolute(row.season, relative.toInt())
        : null;
    final score =
        (0.80 +
                (q.year != null ? 0.05 : 0) +
                (q.season != null || q.part != null ? 0.05 : 0) +
                (relative != null ? 0.08 : 0) +
                (absolute != null ? 0.02 : 0))
            .clamp(0.0, 1.0);
    return OfflineIdentityResolution._(
      ResolutionStatus.matched,
      score,
      [
        ...trace,
        'unique=${row.id}',
        if (absolute != null) 'absolute=$absolute',
      ],
      subject: row,
      episode: relative,
      absoluteEpisode: absolute,
    );
  }
}
