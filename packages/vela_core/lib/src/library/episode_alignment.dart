/// External identifiers, never list positions, identify catalogue rows.
typedef CatalogEpisode = ({int externalEpisodeId, num rawSort, int kind});

/// [episodeKey] can be a composite logical key when several roots are bound.
typedef LocalEpisode<T> = ({
  T episodeKey,
  int? seasonNumber,
  int? episodeNumber,
  bool isSpecial,
});

/// Validated numbering for one subject. Only regular, gap-free catalogues
/// establish an offset. Direct, unique sort matches also work offline.
final class EpisodeAlignment {
  EpisodeAlignment({
    required Iterable<CatalogEpisode> catalog,
    required bool isCatalogComplete,
    this.targetSeasonNumber,
  }) {
    final ids = <int>{};
    final duplicates = <int>{};
    final byNumber = <int, int>{};
    var valid = isCatalogComplete;
    var count = 0;
    for (final row in catalog) {
      if (row.kind != 0) continue;
      final id = row.externalEpisodeId;
      if (id <= 0 || !ids.add(id)) {
        duplicates.add(id);
        valid = false;
      }
      final sort = row.rawSort;
      if (!sort.isFinite || sort <= 0 || sort != sort.truncate()) {
        valid = false;
        continue;
      }
      count++;
      final number = sort.toInt();
      byNumber[number] = byNumber.containsKey(number) ? 0 : id;
    }
    byNumber.removeWhere((_, id) => id <= 0 || duplicates.contains(id));
    final numbers = byNumber.keys.toList()..sort();
    catalogComplete =
        valid &&
        numbers.isNotEmpty &&
        numbers.length == count &&
        numbers.last - numbers.first + 1 == count;
    _byNumber = Map.unmodifiable(byNumber);
    absoluteEpisodeNumbers = Map.unmodifiable({
      for (final n in numbers) byNumber[n]!: n,
    });
    seasonEpisodeNumbers = Map.unmodifiable({
      if (catalogComplete)
        for (final n in numbers) byNumber[n]!: n - numbers.first + 1,
    });
  }

  final int? targetSeasonNumber;
  late final bool catalogComplete;
  late final Map<int, int> _byNumber;
  late final Map<int, int> absoluteEpisodeNumbers;
  late final Map<int, int> seasonEpisodeNumbers;

  EpisodeMatches<T> match<T>(Iterable<LocalEpisode<T>> local) {
    final files = local.toList();
    final localSeasons = {
      for (final e in files)
        if (!e.isSpecial && e.seasonNumber != null) e.seasonNumber!,
    };
    final laterSeason = (targetSeasonNumber ?? 0) > 1;
    // The scanner defaults unlabelled files to S1 in single-season roots.
    final defaultSeason =
        laterSeason && localSeasons.length == 1 && localSeasons.single == 1;
    final eligible = files
        .where(
          (e) =>
              targetSeasonNumber == null ||
              (e.seasonNumber == null &&
                  !(targetSeasonNumber == 1 && localSeasons.length > 1)) ||
              e.seasonNumber == targetSeasonNumber ||
              (defaultSeason && e.seasonNumber == 1 && !e.isSpecial),
        )
        .toList();
    final regular = eligible.where((e) => !e.isSpecial).toList();
    final size = _byNumber.length;
    // A hole in one season must not make a different season's file unique.
    final mixedSeasons = targetSeasonNumber == null && localSeasons.length > 1;
    // absoluteEpisodeNumbers is built in ascending sort order.
    final first = catalogComplete ? absoluteEpisodeNumbers.values.first : 0;
    final offset = laterSeason && first > 1;
    final disjoint = offset && first > size;
    // Overlapping ranges need evidence for one scheme across the whole season.
    final relative =
        offset &&
        !disjoint &&
        regular.every(
          (e) => (e.episodeNumber ?? 0) > 0 && e.episodeNumber! <= size,
        ) &&
        regular.any((e) => e.episodeNumber! < first);
    final byOrdinal = {
      for (final e in seasonEpisodeNumbers.entries) e.value: e.key,
    };
    final candidates = <int, List<LocalEpisode<T>>>{};
    for (final e in regular) {
      final n = e.episodeNumber;
      final id = n == null && regular.length == 1 && size == 1
          ? _byNumber.values.single
          : relative
          ? byOrdinal[n]
          : _byNumber[n] ?? (disjoint ? byOrdinal[n] : null);
      if (id != null) (candidates[id] ??= []).add(e);
    }
    final forward = <int, List<T>>{};
    final reverse = <T, int>{};
    for (final group in candidates.entries) {
      final seasons = group.value.map((e) => e.seasonNumber).toSet();
      if (mixedSeasons || (targetSeasonNumber == null && seasons.length > 1)) {
        continue;
      }
      final keys = group.value.map((e) => e.episodeKey).toSet();
      forward[group.key] = List.unmodifiable(keys);
      for (final key in keys) {
        reverse[key] = group.key;
      }
    }
    return EpisodeMatches._(
      Map.unmodifiable(forward),
      Map.unmodifiable(reverse),
      List.unmodifiable(
        eligible.map((e) => e.episodeKey).where((k) => !reverse.containsKey(k)),
      ),
    );
  }
}

final class EpisodeMatches<T> {
  const EpisodeMatches._(this.byExternalId, this.byEpisodeKey, this.extras);
  final Map<int, List<T>> byExternalId;
  final Map<T, int> byEpisodeKey;
  final List<T> extras;
}
