import 'package:meta/meta.dart';

import '../anime_alias_catalog.dart';
import 'identity_data.dart';
import 'title_evidence.dart';

/// A series key must come from a trusted relation, never title similarity.
@immutable
final class OfflineSubject {
  OfflineSubject({
    required this.id,
    required this.series,
    required this.title,
    required this.year,
    this.season = 1,
    this.part,
    this.count,
    this.feature = Feature.regular,
    Iterable<String> aliases = const [],
    Iterable<num> specials = const [],
  }) : aliases = List.unmodifiable(aliases),
       specials = Set.unmodifiable(specials) {
    if (id <= 0 ||
        series.trim().isEmpty ||
        title.trim().isEmpty ||
        season <= 0 ||
        (count ?? 1) <= 0 ||
        (part ?? 1) <= 0) {
      throw ArgumentError('Invalid subject $id');
    }
  }
  final int id, season;
  final int? year, part, count;
  final String series, title;
  final List<String> aliases;
  final Feature feature;
  final Set<num> specials;

  bool allows(num n) => feature == Feature.regular
      ? n >= 1 && n == n.truncate() && count != null && n <= count!
      : specials.isNotEmpty
      ? specials.contains(n)
      : n >= 1 && n == n.truncate() && n <= (count ?? 0);
}

typedef EpisodePosition = ({int season, int relative});

/// Only the gap-free prefix is usable. Split broadcasts require separate
/// verified season totals and cannot be summed from arbitrary subject rows.
final class SeasonTable {
  SeasonTable(Iterable<OfflineSubject> rows) {
    final groups = <int, List<OfflineSubject>>{};
    final keys = <String>{};
    for (final row in rows) {
      if (row.feature != Feature.regular) continue;
      keys.add(row.series);
      (groups[row.season] ??= []).add(row);
    }
    if (keys.length > 1) throw ArgumentError('Mixed series');
    var offset = 0;
    for (var s = 1; groups.containsKey(s); s++) {
      final row = groups[s]!.singleOrNull;
      if (row == null || row.part != null || row.count == null) break;
      _ranges[s] = (offset, offset + row.count!);
      offset += row.count!;
    }
  }
  final _ranges = <int, (int, int)>{};
  int? absolute(int season, int relative) {
    final bounds = _ranges[season];
    if (bounds == null || relative < 1 || bounds.$1 + relative > bounds.$2) {
      return null;
    }
    return bounds.$1 + relative;
  }

  EpisodePosition? relative(int absolute) {
    for (final e in _ranges.entries) {
      if (absolute > e.value.$1 && absolute <= e.value.$2) {
        return (season: e.key, relative: absolute - e.value.$1);
      }
    }
    return null;
  }
}

final class OfflineIndex {
  OfflineIndex(Iterable<OfflineSubject> subjects) {
    final groups = <String, List<OfflineSubject>>{};
    final seen = <int>{};
    for (final row in subjects) {
      if (!seen.add(row.id)) throw ArgumentError('Duplicate subject ${row.id}');
      (groups[row.series] ??= []).add(row);
      final names = {
        row.title,
        ...row.aliases,
        ...AnimeAliasCatalog.aliasesFor(row.title),
      };
      final normalized = names.map(titleKey).toSet();
      for (final family in extraAliases) {
        if (family.map(titleKey).any(normalized.contains)) names.addAll(family);
      }
      for (final name in names) {
        final key = titleKey(name);
        if (key.isEmpty) continue;
        (_byName[key] ??= {}).add(row);
        if (row.year != null) (_byYear[(key, row.year!)] ??= {}).add(row);
      }
    }
    for (final group in groups.entries) {
      _tables[group.key] = SeasonTable(group.value);
    }
  }
  final _byName = <String, Set<OfflineSubject>>{};
  final _byYear = <(String, int), Set<OfflineSubject>>{};
  final _tables = <String, SeasonTable>{};
  SeasonTable? table(String series) => _tables[series];
  List<OfflineSubject> lookup(String title, {int? year}) {
    final key = titleKey(title);
    final rows = year == null ? _byName[key] : _byYear[(key, year)];
    return List.unmodifiable(rows ?? const <OfflineSubject>[]);
  }

  /// Project decoded bangumi-data. The optional verified records supply
  /// season links/counts absent from the published title dataset.
  factory OfflineIndex.fromBangumiData(
    Object? data, {
    Map<int, OfflineSubject> verified = const {},
  }) {
    if (data is! Map || data['items'] is! List) {
      throw const FormatException('Expected bangumi-data items');
    }
    final rows = <int, OfflineSubject>{};
    final verifiedSeries = verified.values.map((s) => s.series).toSet();
    String isolatedSeries(int id) {
      var key = 'bgm:$id';
      while (verifiedSeries.contains(key)) {
        key = '_$key';
      }
      return key;
    }

    for (final item
        in (data['items'] as List<Object?>)
            .whereType<Map<Object?, Object?>>()) {
      final sites = item['sites'];
      if (sites is! List) continue;
      final ids = <int>{
        for (final site in sites.whereType<Map<Object?, Object?>>())
          if (site['site'] == 'bangumi')
            if (int.tryParse('${site['id']}') case final int id)
              if (id > 0 && '$id' == '${site['id']}') id,
      };
      final id = ids.singleOrNull;
      if (id == null) continue;
      final tr = item['titleTranslate'];
      final names = <String>{
        if (item['title'] is String) item['title'] as String,
        if (tr is Map)
          for (final lang in tr.values.whereType<List<Object?>>())
            ...lang.whereType<String>(),
        if (item['aliases'] case final List<Object?> aliases)
          ...aliases.whereType<String>(),
      }..removeWhere((name) => name.trim().isEmpty);
      if (names.isEmpty) continue;
      final known = verified[id];
      if (known != null && known.id != id) {
        throw ArgumentError('Mismatched proof');
      }
      final label = TitleEvidence.parse(names.first);
      final start = '${item['begin']}';
      // Keep the broadcast year in the supplied timezone, including Jan 1.
      final year = DateTime.tryParse(start) == null
          ? null
          : int.tryParse(start.substring(0, 4));
      final previous = rows[id];
      if (previous != null && known == null && previous.year != year) {
        throw FormatException('Conflicting years for $id');
      }
      final feature =
          known?.feature ??
          switch (item['type']) {
            'movie' => Feature.movie,
            'ova' => Feature.ova,
            'oad' => Feature.oad,
            'sp' => Feature.sp,
            _ => label.feature,
          };
      rows[id] = OfflineSubject(
        id: id,
        series: known?.series ?? isolatedSeries(id),
        title: known?.title ?? previous?.title ?? names.first,
        aliases: {
          ...?previous?.aliases,
          ...?known?.aliases,
          ...names,
          if (label.base.isNotEmpty) label.base,
        },
        year: known?.year ?? year,
        season: known?.season ?? label.season ?? 1,
        part: known?.part ?? label.part,
        feature: feature,
        count: known?.count ?? (feature == Feature.movie ? 1 : null),
        specials: known?.specials ?? const [],
      );
    }
    return OfflineIndex(rows.values);
  }
}
