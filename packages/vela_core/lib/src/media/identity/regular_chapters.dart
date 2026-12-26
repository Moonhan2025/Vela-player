import 'dart:convert';

import '../../library/episode_alignment.dart';
import 'model.dart';

List<Chapter> projectRegularChapters(
  Iterable<CatalogEpisode> catalog, {
  required String platform,
  required bool complete,
  required bool absolute,
}) {
  final rows = catalog.toList();
  if (platform.trim().isEmpty || rows.any((r) => r.kind != 0)) {
    throw const FormatException('Regular chapters from one platform required');
  }
  final proof = EpisodeAlignment(catalog: rows, isCatalogComplete: complete);
  if (!proof.catalogComplete ||
      (!absolute && proof.absoluteEpisodeNumbers.values.first != 1)) {
    throw const FormatException('Unproven or inconsistent chapter numbering');
  }
  return List.unmodifiable([
    for (final e in proof.seasonEpisodeNumbers.entries)
      Chapter(
        jsonEncode([platform, e.key]),
        e.value,
        absolute: absolute ? proof.absoluteEpisodeNumbers[e.key] : null,
        ids: {platform: e.key.toString()},
        numbers: {platform: proof.absoluteEpisodeNumbers[e.key]!},
      ),
  ]);
}
