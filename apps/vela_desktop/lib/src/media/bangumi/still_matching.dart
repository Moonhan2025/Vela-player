import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../bangumi_series_graph.dart';
import '../episode_still_cache.dart';
import 'catalog_models.dart';
import 'proxy_transport.dart';
import 'request_transport.dart';

const _aniListQuery = r'''
    query ($title: String) {
      Page(perPage: 10) {
        media(search: $title, type: ANIME) {
          id idMal seasonYear startDate { year month day } format episodes status synonyms
          title { native romaji english }
        }
      }
    }
  ''';

// Keep the spaced-number rule in step with stream workSeasons. The
// catalogue has work titles, never filenames or chapter labels here.
final _spacedSeason = RegExp(r'\s+([1-9]\d?)$');
final _partOrVolume = RegExp(
  r'(?<![a-z0-9])(part|cour|vol)\s*[._-]?\s*([0-9]+|[ivx]+)\b',
  caseSensitive: false,
);
final _remake = RegExp(r'重[制製]版?|新版|リメイク|\bremake\b', caseSensitive: false);

int? stillSeason(String title) {
  final text = MediaTitleSanitizer.normalizeTitleSymbols(title).trim();
  final base = text.replaceAll(_partOrVolume, '').trim();
  final explicit = seriesSeason(base);
  if (explicit != null) return explicit;
  final suffix = _spacedSeason.firstMatch(base);
  if (suffix == null || !RegExp(r'\p{L}', unicode: true).hasMatch(base.substring(0, suffix.start))) {
    return null;
  }
  final evidence = TitleEvidence.parse(base);
  if (evidence.part != null || evidence.feature != Feature.regular) return null;
  return int.parse(suffix[1]!);
}

// Only an explicitly numbered primary may expand to the same named season.
// An unqualified family alias is not evidence of an installment.
Iterable<String> stillSeasonAliases(Iterable<String> primary, int? season) sync* {
  if (season == null || season <= 1) return;
  for (final title in primary) {
    if (stillSeason(title) != season) continue;
    for (final alias in AnimeAliasCatalog.aliasesFor(title)) {
      if (stillSeason(alias) == season) yield alias;
    }
  }
}

typedef StillEdition = ({int? part, Feature? kind, bool remake});

StillEdition? stillEdition(Iterable<String> titles) {
  final parts = <int>{};
  final kinds = <Feature>{};
  var remake = false;
  for (final title in titles) {
    // Preserve every part until TitleEvidence has checked for conflicts.
    // Volume numbers describe packaging rather than split cours.
    final text = MediaTitleSanitizer.normalizeTitleSymbols(title)
        .replaceAll('Ⅱ', 'II').replaceAll('Ⅲ', 'III')
        .replaceAllMapped(_partOrVolume, (m) =>
            m[1]!.toLowerCase() == 'vol' ? ' ' : ' ${m[1]} ${m[2]} ');
    final parsed = TitleEvidence.parse(text);
    if (parsed.conflict) return null;
    if (parsed.part case final number?) parts.add(number);
    if (parsed.feature != Feature.regular) kinds.add(parsed.feature);
    remake = remake || _remake.hasMatch(title);
  }
  if (parts.length > 1 || kinds.length > 1) return null;
  return (part: parts.singleOrNull, kind: kinds.singleOrNull, remake: remake);
}

String _seasonTitle(String title) {
  final text = MediaTitleSanitizer.normalizeTitleSymbols(title).replaceAll('Ⅱ', 'II').replaceAll('Ⅲ', 'III');
  // Normalize the season before a split cour, never the cour number.
  final part = _partOrVolume.firstMatch(text);
  final stem = part == null ? text : text.substring(0, part.start).trimRight();
  final number = stillSeason(stem);
  if (number == null) return text;
  final normalized = stem.replaceFirst(
    RegExp(
      r'(?:第\s*[一二三四五六七八九十0-9]+\s*[季期]|\b(?:s|season\s*)\d+|\b\d+(?:st|nd|rd|th)\s+season|[ .-](?:I{1,3}|IV|VI{0,3}|IX|X)|\s+[1-9]\d?)$',
      caseSensitive: false,
    ),
    ' S$number',
  );
  return part == null ? normalized : '$normalized ${text.substring(part.start)}';
}

String normalizeStillTitle(String raw) => DanmakuTextConverter.convert(
  _seasonTitle(raw),
  DanmakuScriptMode.toSimplified,
).toLowerCase().replaceAll(RegExp(r'[\s\u3000\-_:：·・!！?？,，。.~～「」『』()（）\[\]]+'), '');

Future<({int id, int? count, bool finished})?> resolveAniListId(
  BangumiRequests requests,
  String original,
  Set<String> candidates,
  Set<String> names,
  Set<String> primaryTitles,
  StillEdition target,
  int? targetSeason,
  DateTime? premiere,
  int? year,
  int? count,
  String? format,
  BangumiAbortWatcher watcher,
  Future<void>? abortTrigger,
) async {
  final scores = <int, ({int score, int? count, bool finished})>{};
  var unavailable = false;
  final season = targetSeason;
  final primaryNames = primaryTitles.map(normalizeStillTitle).toSet()..remove('');
  for (final query in candidates.take(8)) {
    if (await watcher.settled()) return null;
    final request = http.AbortableRequest('POST', Uri.https('graphql.anilist.co'), abortTrigger: abortTrigger)
      ..headers['Content-Type'] = 'application/json; charset=utf-8'
      ..body = jsonEncode({
        'query': _aniListQuery,
        'variables': {'title': query},
      });
    Object? body;
    try {
      body = await requests.stillJson(request);
    } on FormatException {
      unavailable = true;
      continue;
    }
    if (body is Map && body['errors'] != null) {
      unavailable = true;
      continue;
    }
    if (body case {'data': {'Page': {'media': final List<Object?> media}}}) {
      var exactNative = false;
      final confident = <int>{};
      for (final item in media) {
        if (item is! Map || item['id'] is! int) continue;
        final id = item['id'] as int;
        final titles = item['title'];
        final aliases = item['synonyms'];
        final start = item['startDate'];
        final aired = item['seasonYear'] ?? (start is Map ? start['year'] : null);
        final type = item['format'];
        const separate = {'MOVIE', 'MUSIC', 'SPECIAL', 'OVA'};
        if (id <= 0 ||
            (type != format && type != null && (separate.contains(type) || separate.contains(format)))) {
          continue;
        }
        final eps = item['episodes'] is int ? item['episodes'] as int : null;
        final finished = item['status'] == 'FINISHED';
        bool matches(Iterable<Object?> values) =>
            values.whereType<String>().map(normalizeStillTitle).any(names.contains);
        final primary = titles is Map && matches(titles.values);
        if (!primary && !(aliases is List && matches(aliases))) continue;
        // Synonyms may establish the spelling, but cannot contradict the
        // edition, part or season on an authoritative title.
        final labels = titles is Map ? titles.values.whereType<String>() : const <String>[];
        final declared = labels.map(stillSeason).nonNulls.toSet();
        // A shared unnumbered title cannot select a numbered sequel,
        // and a later season requires independent evidence on both sides.
        if (declared.any((other) => other != (season ?? 1)) ||
            ((season ?? 1) > 1 && declared.isEmpty)) {
          continue;
        }
        if (stillEdition(labels) != target) continue;
        final sameYear = year != null && aired == year;
        final sameCount = count != null && count > 0 && eps == count;
        var proximity = 0;
        if ((premiere, start) case (DateTime first, {'year': int y, 'month': int m, 'day': int d})) {
          final gap = DateTime.utc(y, m, d).difference(first).inDays.abs();
          proximity = gap <= 1
              ? 3
              : gap <= 14
              ? 2
              : gap <= 45
              ? 1
              : -2;
        }
        if (year != null &&
            aired is int &&
            !sameYear &&
            ((year - aired).abs() > 1 || proximity <= 0 || !sameCount)) {
          continue;
        }
        if (count != null && count > 0 && eps != null && (count - eps).abs() > 1 && proximity <= 0) {
          continue;
        }
        if (!primary && !sameYear && !sameCount && proximity <= 0) continue;
        final score =
            (primary ? 6 : 4) +
            (sameYear ? 4 : 0) +
            (sameCount ? 3 : 0) +
            (format != null && type == format ? 1 : 0) +
            proximity;
        if (score >= 6) {
          scores[id] = (score: score, count: eps, finished: finished);
          if (query == original && titles is Map && titles['native'] == original) {
            exactNative = true;
          }
          const tv = {'TV', 'ONA', 'TV_SHORT'};
          final compatible = format == null || type == format || (tv.contains(format) && tv.contains(type));
          if (primary &&
              compatible &&
              sameYear &&
              score >= 13 &&
              (sameCount || proximity == 3) &&
              titles.values.whereType<String>().map(normalizeStillTitle).any(primaryNames.contains) &&
              (season == null || declared.contains(season))) {
            confident.add(id);
          }
        }
      }
      final originalEarlyStop = exactNative && scores.length == 1;
      final highConfidenceEarlyStop = confident.any(
        (id) => scores.entries.every((e) => e.key == id || scores[id]!.score - e.value.score >= 2),
      );
      if (originalEarlyStop || highConfidenceEarlyStop) break;
    } else {
      unavailable = true;
    }
  }
  if (scores.isEmpty) {
    if (unavailable) throw const FormatException('AniList unavailable');
    return null;
  }
  final best = scores.entries.reduce((a, b) => a.value.score > b.value.score ? a : b);
  if (scores.entries.any((e) => e.key != best.key && best.value.score - e.value.score < 2)) {
    throw const FormatException('Ambiguous AniList identity');
  }
  return (id: best.key, count: best.value.count, finished: best.value.finished);
}

// Re-project cached rows on every catalogue change. A date can move a
// picture across numbers only when it identifies both episodes uniquely.
Map<int, String> alignStills(
  Map<int, EpisodeStillRow> rows,
  Map<int, DateTime?> dates,
  int? finishedCount, {
  required List<DateTime> rawDates,
  required bool continuous,
  required bool sameSeason,
  required int? expected,
  required int? targetSeason,
}) {
  final absolute = dates is EpisodeStillTargets ? dates.absolute : const <int, int>{};
  // Numbering evidence belongs to the raw directory, including missing
  // images. Establish the barrier before projecting usable pictures.
  int? divergence;
  for (final n in {...dates.keys, ...absolute.keys}) {
    final row = rows[n];
    if (row != null &&
        ((row.absoluteEpisodeNumber != null &&
                absolute[n] != null &&
                row.absoluteEpisodeNumber != absolute[n]) ||
            (row.episodeNumber != null && row.episodeNumber != n))) {
      if (divergence == null || n < divergence) divergence = n;
    }
  }
  // Missing pictures are not missing episodes when the entire numbered
  // season is present and independently confirmed on both sides.
  final exactSeason = sameSeason && targetSeason != null && dates.length == finishedCount &&
      rows.length == finishedCount && dates.keys.every((n) {
        final row = rows[n];
        return row != null && row.seasonNumber == targetSeason && row.episodeNumber == n &&
            (row.absoluteEpisodeNumber == null || row.absoluteEpisodeNumber == (absolute[n] ?? n));
      });
  rows = Map.of(rows)..removeWhere((_, row) => row.url.isEmpty);
  int? previous;
  for (final key in rows.keys.toList()..sort()) {
    final number = rows[key]!.absoluteEpisodeNumber;
    if (number == null) continue;
    if (previous != null && number <= previous) return const {};
    previous = number;
  }
  bool absoluteAgrees(int key, int n) {
    final number = rows[key]!.absoluteEpisodeNumber;
    return number == null || absolute[n] == null || absolute[n] == number;
  }

  // Recompute coverage for each projection, including old cached snapshots.
  // Raw API keys can include trailers or placeholders for another season.
  bool inRange(int n) =>
      finishedCount == null ||
      (dates.length == finishedCount ? dates.containsKey(n) : n > 0 && n <= finishedCount);
  bool compatible(int key, int n) {
    final row = rows[key]!;
    return absoluteAgrees(key, n) &&
        (targetSeason == null || row.seasonNumber == null || row.seasonNumber == targetSeason) &&
        (row.episodeNumber == null || row.episodeNumber == n);
  }

  final localRows = <int>{
    for (final entry in rows.entries)
      if (inRange(entry.key) &&
          compatible(entry.key, entry.key) &&
          (entry.value.absoluteEpisodeNumber == null ||
              entry.value.absoluteEpisodeNumber == (absolute[entry.key] ?? entry.key)))
        entry.key,
  };
  final short = !exactSeason && finishedCount != null && localRows.length < finishedCount;
  if (dates.isEmpty) {
    if (short) return const {};
    return Map.unmodifiable({
      for (final n in localRows)
        if (compatible(n, n)) n: rows[n]!.url,
    });
  }
  final result = <int, String>{};
  final used = <int>{};
  int day(DateTime d) =>
      DateTime.utc(d.year, d.month, d.day).millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
  // Zero marks a non-unique bucket, including bulk releases.
  Map<int, int> index(Map<int, DateTime?> input) {
    final buckets = <int, int>{};
    input.forEach((n, date) {
      if (date != null) {
        buckets.update(day(date), (_) => 0, ifAbsent: () => n);
      }
    });
    return buckets;
  }

  int? unique(Map<int, int> buckets, int center) {
    int? hit;
    for (var d = center - 1; d <= center + 1; d++) {
      final n = buckets[d];
      if (n == null) continue;
      if (n <= 0 || hit != null) return null;
      hit = n;
    }
    return hit;
  }

  // A single raw row starts without an eligible image (-1). Only a
  // retained row can supply its key. Repeated dates stay ambiguous (0).
  final source = <int, int>{};
  for (final date in rawDates) {
    source.update(day(date), (_) => 0, ifAbsent: () => -1);
  }
  rows.forEach((n, row) {
    final date = row.date;
    if (date != null && source[day(date)] == -1) source[day(date)] = n;
  });
  final target = index(dates);
  // Learn stable web/TV offsets from corresponding episode numbers.
  final votes = <int, int>{};
  var paired = 0;
  for (final entry in dates.entries) {
    final direct = rows[entry.key]?.date;
    if (direct == null || entry.value == null) continue;
    paired++;
    final delta = day(direct) - day(entry.value!);
    if (delta.abs() <= 14) votes[delta] = (votes[delta] ?? 0) + 1;
  }
  final shift =
      votes.entries
          .where(
            (e) =>
                e.value >= 3 &&
                e.value * 5 >= paired * 4 &&
                rows.length == dates.length &&
                paired == dates.length,
          )
          .firstOrNull
          ?.key ??
      0;
  for (final n in dates.keys) {
    final date = dates[n];
    if (date == null) continue;
    final center = day(date) + shift;
    final direct = rows[n]?.date;
    final key = unique(source, center);
    if (key != null &&
        rows.containsKey(key) &&
        compatible(key, n) &&
        unique(target, day(rows[key]!.date!) - shift) == n) {
      used.add(key);
      result[n] = rows[key]!.url;
    }
    if ((result.containsKey(n) && key != n) || (direct != null && (day(direct) - center).abs() > 14)) {
      if (divergence == null || n < divergence) divergence = n;
    }
  }
  // Apply at most one translation to complete, independently anchored runs.
  if (continuous &&
      shift == 0 &&
      rows.length >= 2 &&
      rows.length == expected &&
      dates.length == rows.length &&
      dates.keys.every((n) => n > 0)) {
    final a = rows.keys.toList()..sort();
    final b = dates.keys.toList()..sort();
    final delta = b.first - a.first;
    if (delta != 0 && a.last - a.first == a.length - 1 && b.last - b.first == b.length - 1) {
      var anchors = 0;
      // Both structured sequences must advance by one with the API keys.
      // For a cumulative target, the source may carry local episode numbers.
      final offsets = <int>{};
      final absoluteOffsets = <int>{};
      for (final key in a) {
        final row = rows[key]!;
        if (row.episodeNumber case final number?) offsets.add(number - key);
        if (row.absoluteEpisodeNumber case final number?) absoluteOffsets.add(number - key);
      }
      var conflict =
          a.any((key) => !absoluteAgrees(key, key + delta)) ||
          offsets.length > 1 ||
          absoluteOffsets.length > 1 ||
          (offsets.isNotEmpty && offsets.single != delta && !(a.first == 1 && offsets.single == 0)) ||
          a.any(
            (key) =>
                targetSeason != null &&
                rows[key]!.seasonNumber != null &&
                rows[key]!.seasonNumber != targetSeason,
          );
      for (final n in b) {
        final targetDate = dates[n];
        if (targetDate == null) continue;
        final center = day(targetDate);
        final key = unique(source, center);
        if (key != null && rows.containsKey(key) && unique(target, day(rows[key]!.date!)) == n) {
          if (key + delta != n) conflict = true;
          anchors++;
        }
        final mapped = rows[n - delta]?.date;
        if (mapped != null && (day(mapped) - center).abs() > 14) conflict = true;
      }
      final structured = sameSeason && (a.first == 1 || b.first == 1);
      if (!conflict && (structured || anchors >= 2)) {
        return Map.unmodifiable({for (final n in b) n: rows[n - delta]!.url});
      }
    }
  }
  // A finished shorter sequence may omit an inserted episode anywhere.
  // Without a date anchor, the numeric suffix cannot identify that cut.
  if (short) {
    // An isolated foreign row inside an otherwise numbered season is
    // a hole, not a renumbered short run. Keep only its proven prefix.
    if (localRows.contains(finishedCount)) {
      for (var n = 1; n <= finishedCount; n++) {
        if (!localRows.contains(n) ||
            rows[n]!.episodeNumber != n ||
            !compatible(n, n) ||
            (divergence != null && n >= divergence)) {
          break;
        }
        if (!used.contains(n)) result.putIfAbsent(n, () => rows[n]!.url);
      }
    }
    return Map.unmodifiable(result);
  }
  for (final n in dates.keys) {
    final row = rows[n];
    if (row == null || !compatible(n, n) || used.contains(n) || result.containsKey(n)) continue;
    if (divergence != null &&
        n >= divergence &&
        !(absolute[n] != null && row.absoluteEpisodeNumber == absolute[n])) {
      continue;
    }
    result[n] = row.url;
  }
  return Map.unmodifiable(result);
}
