import 'dart:collection';

import 'package:vela_core/vela_core.dart';

/// Project dates and absolute ordinals together without changing the loader
/// signature or applying the catalogue's season offset a second time.
final class EpisodeStillTargets extends UnmodifiableMapView<int, DateTime?> {
  EpisodeStillTargets(Map<int, DateTime?> dates, EpisodeAlignment alignment)
    : absolute = Map.unmodifiable({
        for (final e in alignment.absoluteEpisodeNumbers.entries)
          alignment.seasonEpisodeNumbers[e.key] ?? e.value: e.value,
      }),
      super(Map<int, DateTime?>.unmodifiable(dates));

  final Map<int, int> absolute;
}

typedef BangumiSubjectLookup = ({BangumiSubjectCandidate? subject, String? failureReason, bool invalid});

/// Preserve the identity behind an existing detail projection. Callers that
/// copy or merge the map lose proof and fall back to the subject cover.
final class AlignedEpisodeStills extends UnmodifiableMapView<int, String> {
  AlignedEpisodeStills(super.map, this.subjectId, this.season, this.confirmed);
  final int subjectId, season;
  final Set<int> confirmed;
}

enum BangumiFetchStatus { complete, partial, failed }

enum BangumiFetchIssue {
  configuration,
  cancelled,
  offline,
  httpError,
  invalidArgument,
  invalidPayload,
  totalChanged,
  duplicatePage,
  missingPage,
  pageBudget,
  timeout,
}

/// One episode entry from the full typed Bangumi episode catalogue. [rawSort]
/// and [displayNumber] are kept separate so fractional zero, duplicate sorts
/// and non-main types are neither rounded nor merged.
class BangumiEpisodeEntry {
  const BangumiEpisodeEntry({
    required this.externalId,
    required this.type,
    required this.rawSort,
    required this.displayNumber,
    required this.order,
    required this.title,
    this.airDate,
  });

  final int externalId;
  final int type;
  final num rawSort;
  final String displayNumber;
  final int order;
  final String title;
  final DateTime? airDate;

  static String formatDisplayNumber(int type, num sort) {
    final text = _formatNumber(sort);
    if (type == 0) {
      if (sort == sort.truncate()) {
        final digits = sort.toInt().toString();
        return digits.length < 2 ? '0$digits' : digits;
      }
      return text;
    }
    const prefixes = <int, String>{1: 'SP', 2: 'OP', 3: 'ED', 4: 'PV', 5: 'CM', 6: 'OTH'};
    return '${prefixes[type] ?? 'T$type'}$text';
  }

  static String _formatNumber(num value) {
    if (value == value.truncate()) return value.toInt().toString();
    return value.toString();
  }
}

class BangumiEpisodeCatalog {
  const BangumiEpisodeCatalog({
    required this.subjectId,
    required this.episodes,
    required this.status,
    required this.issue,
    this.httpStatus,
    this.expectedTotal,
    this.fromLegacy = false,
  });

  /// An empty projection says nothing about missing episodes or unknown works.
  List<BangumiEpisodeEntry> episodesInWeek(DateTime anchor) {
    final start = DateTime.utc(anchor.year, anchor.month, anchor.day + 1 - anchor.weekday);
    final end = start.add(const Duration(days: 7));
    final rows = episodes.where((row) {
      final date = row.airDate;
      return date != null && !date.isBefore(start) && date.isBefore(end);
    }).toList()..sort((a, b) {
      final order = a.airDate!.compareTo(b.airDate!);
      return order == 0 ? a.order.compareTo(b.order) : order;
    });
    return List.unmodifiable(rows);
  }

  bool weakerThan(BangumiEpisodeCatalog previous) =>
      fromLegacy &&
      (episodes.length < previous.episodes.length ||
          episodes.where((e) => e.type == 0).length < previous.episodes.where((e) => e.type == 0).length);

  BangumiEpisodeCatalog truncated(int total) => BangumiEpisodeCatalog(
    subjectId: subjectId,
    episodes: episodes,
    status: BangumiFetchStatus.partial,
    issue: BangumiFetchIssue.missingPage,
    expectedTotal: total,
    fromLegacy: true,
  );

  final bool fromLegacy;
  final int subjectId;
  final List<BangumiEpisodeEntry> episodes;
  final BangumiFetchStatus status;
  final BangumiFetchIssue? issue;
  final int? httpStatus;
  final int? expectedTotal;

  bool get isComplete => status == BangumiFetchStatus.complete;
  bool get isPartial => status == BangumiFetchStatus.partial;
  bool get isFailed => status == BangumiFetchStatus.failed;
}

class BangumiSubjectPage {
  const BangumiSubjectPage({
    this.searchRowCount,
    required this.items,
    required this.total,
    required this.offset,
    required this.limit,
    required this.status,
    required this.issue,
    this.httpStatus,
  });

  final List<BangumiSubjectCandidate> items;
  final int? searchRowCount;
  final int total;
  final int offset;
  final int limit;
  final BangumiFetchStatus status;
  final BangumiFetchIssue? issue;
  final int? httpStatus;

  bool get isComplete => status == BangumiFetchStatus.complete;
}

class BangumiCalendarDay {
  const BangumiCalendarDay({
    required this.weekdayId,
    required this.weekdayCn,
    required this.weekdayEn,
    required this.weekdayJa,
    required this.items,
  });

  final int weekdayId;
  final String weekdayCn;
  final String weekdayEn;
  final String weekdayJa;
  final List<BangumiSubjectCandidate> items;
}

class BangumiCalendarResult {
  const BangumiCalendarResult({
    required this.days,
    required this.status,
    required this.issue,
    this.httpStatus,
  });

  final List<BangumiCalendarDay> days;
  final BangumiFetchStatus status;
  final BangumiFetchIssue? issue;
  final int? httpStatus;

  bool get isComplete => status == BangumiFetchStatus.complete;
}

/// Search-only metadata stays on the desktop side of the title contract.
/// Keeping it separate prevents tags from becoming identity/search aliases.
final class _TaggedSubject extends BangumiSubjectCandidate {
  _TaggedSubject(BangumiSubjectCandidate item, this.seriesTags, this.airDate, this.tags, this.platform, this.endDate)
    : super(
        id: item.id,
        name: item.name,
        nameCn: item.nameCn,
        type: item.type,
        episodeCount: item.episodeCount,
        aliases: item.aliases,
        coverUrl: item.coverUrl,
        score: item.score,
        rank: item.rank,
      );

  final DateTime? airDate;
  final Set<String> seriesTags;
  final Set<String> tags;
  final String? platform;
  final DateTime? endDate;
}

extension BangumiSearchMetadata on BangumiSubjectCandidate {
  Set<String> get discoveryTags => switch (this) {
    _TaggedSubject(:final tags) => tags,
    _ => const {},
  };
  String? get discoveryPlatform => switch (this) {
    _TaggedSubject(:final platform) => platform,
    _ => null,
  };
  DateTime? get discoveryEndDate => switch (this) {
    _TaggedSubject(:final endDate) => endDate,
    _ => null,
  };
  int? get discoveryRank => (rank ?? 0) > 0 ? rank : null;
  String? get discoveryImage => coverUrl;

  String? discoveryImageFor({
    required int season,
    required int episode,
    required Map<int, String>? aligned,
  }) {
    if (aligned is! AlignedEpisodeStills || aligned.subjectId != id || id <= 0 ||
        season <= 0 || episode <= 0 || aligned.season != season ||
        !aligned.confirmed.contains(episode)) {
      return discoveryImage;
    }
    return aligned[episode] ?? discoveryImage;
  }

  bool? overlapsQuarter(DateTime anchor) {
    final first = seriesAirDate;
    final last = discoveryEndDate;
    if (first == null || last == null || last.isBefore(first)) return null;
    final month = ((anchor.month - 1) ~/ 3) * 3 + 1;
    return first.isBefore(DateTime.utc(anchor.year, month + 3)) &&
        !last.isBefore(DateTime.utc(anchor.year, month));
  }

  DateTime? get seriesAirDate => switch (this) {
    _TaggedSubject(:final airDate) => airDate,
    _ => null,
  };

  Set<String> get seriesTags => switch (this) {
    _TaggedSubject(:final seriesTags) => seriesTags,
    _ => const {},
  };
}

/// Result of a lightweight Bangumi API connectivity probe.
class BangumiConnectivityResult {
  const BangumiConnectivityResult({
    required this.ok,
    required this.elapsedMs,
    this.statusCode,
    this.errorMessage,
    this.details = const [],
  });

  final List<String> details;
  final bool ok;
  final int elapsedMs;
  final int? statusCode;
  final String? errorMessage;
}

BangumiSubjectCandidate withSearchMetadata(
  BangumiSubjectCandidate item, Set<String> tags, DateTime? date, {
  Set<String> discoveryTags = const {}, String? platform, DateTime? endDate,
}) => tags.isEmpty && date == null && discoveryTags.isEmpty && platform == null && endDate == null
    ? item
    : _TaggedSubject(item, Set.unmodifiable(tags), date, Set.unmodifiable(discoveryTags), platform, endDate);

BangumiEpisodeEntry? parseEpisodeEntry(Object? raw, int order) {
  if (raw is! Map<Object?, Object?>) return null;
  final id = raw['id'];
  final type = raw['type'];
  final sort = raw['sort'];
  final name = raw['name'];
  final nameCnRaw = raw['name_cn'];
  if (id is! int || id <= 0) return null;
  if (type is! int || type < 0) return null;
  if (sort is! num || !sort.isFinite || sort < 0) return null;
  if (name is! String) return null;
  if (nameCnRaw != null && nameCnRaw is! String) return null;
  final nameCn = nameCnRaw is String ? nameCnRaw : '';
  return BangumiEpisodeEntry(
    externalId: id,
    airDate: parseBangumiDate(raw['airdate']),
    type: type,
    rawSort: sort,
    displayNumber: BangumiEpisodeEntry.formatDisplayNumber(type, sort),
    order: order,
    title: nameCn.isNotEmpty ? nameCn : name,
  );
}

String _formatDate(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-'
    '${date.month.toString().padLeft(2, '0')}-'
    '${date.day.toString().padLeft(2, '0')}';

DateTime? parseBangumiDate(Object? value) {
  if (value is! String || value.length < 10) return null;
  final day = value.substring(0, 10);
  final parsed = DateTime.tryParse(day);
  return parsed != null && _formatDate(parsed) == day
      ? DateTime.utc(parsed.year, parsed.month, parsed.day)
      : null;
}

/// On-demand current-season discovery (quarter derived from the request date).
Map<String, Object?> seasonBody(DateTime date) {
  final startMonth = ((date.month - 1) ~/ 3) * 3 + 1;
  final start = DateTime.utc(date.year, startMonth, 1);
  final end = DateTime.utc(date.year, startMonth + 3, 1);
  return <String, Object?>{
    'keyword': '',
    'sort': 'heat',
    'filter': <String, Object?>{
      'type': <int>[2],
      'air_date': <String>['>=${_formatDate(start)}', '<${_formatDate(end)}'],
    },
  };
}
