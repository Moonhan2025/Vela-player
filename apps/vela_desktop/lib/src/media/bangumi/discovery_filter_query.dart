import 'dart:convert';

import 'package:vela_core/vela_core.dart';

import 'catalog_models.dart';

enum DiscoveryOrder { upstream, score, rank, date }

/// Evaluate locally against a single upstream page. The service has no
/// verified group semantics. Never replace its total with the visible count.
final class DiscoveryFilterQuery {
  DiscoveryFilterQuery({
    required String keyword,
    required List<List<String>> tagGroups,
    required DateTime? from,
    required DateTime? until,
    required this.minScore,
    required String? platform,
    required String sort,
    required this.limit,
    required this.offset,
    required this.policy,
  }) : keyword = keyword.trim(),
       groups = _normalize(tagGroups),
       from = _day(from),
       until = _day(until),
       platform = (platform ?? '').trim().toLowerCase(),
       order = switch (sort.trim().toLowerCase()) {
         'score' => DiscoveryOrder.score,
         'rank' => DiscoveryOrder.rank,
         'date' => DiscoveryOrder.date,
         'default' => DiscoveryOrder.upstream,
         _ => throw ArgumentError.value(sort, 'sort'),
       } {
    if (this.from != null && this.until != null && !this.from!.isBefore(this.until!)) {
      throw ArgumentError('Empty date interval');
    }
    if (minScore != null && !(minScore! >= 0 && minScore! <= 10)) {
      throw ArgumentError.value(minScore, 'minScore');
    }
  }

  final String keyword, platform, policy;
  final List<List<String>> groups;
  final DateTime? from, until;
  final double? minScore;
  final DiscoveryOrder order;
  final int limit, offset;

  static DateTime? _day(DateTime? value) =>
      value == null ? null : DateTime.utc(value.year, value.month, value.day);

  static List<List<String>> _normalize(List<List<String>> input) {
    final unique = <String, List<String>>{};
    for (final group in input) {
      final tags = group.map((s) => s.trim().toLowerCase()).where((s) => s.isNotEmpty).toSet().toList()
        ..sort();
      if (tags.isNotEmpty) unique[jsonEncode(tags)] = List.unmodifiable(tags);
    }
    return List.unmodifiable((unique.keys.toList()..sort()).map((key) => unique[key]!));
  }

  bool get discovery => keyword.isEmpty;
  String get key =>
      'index:${deriveThumbnailCacheKey(jsonEncode([discovery ? 'browse' : 'text', keyword, groups, from?.toIso8601String(), until?.toIso8601String(), minScore, platform, order.name, limit, offset, policy]))}';

  bool _matches(BangumiSubjectCandidate item) {
    final date = item.seriesAirDate;
    if (from != null && (date == null || date.isBefore(from!))) return false;
    if (until != null && (date == null || !date.isBefore(until!))) return false;
    if (minScore != null && (item.score ?? -1) < minScore!) return false;
    if (platform.isNotEmpty && item.discoveryPlatform != platform) return false;
    return groups.every((group) => group.any(item.discoveryTags.contains));
  }

  num? _metric(BangumiSubjectCandidate item) => switch (order) {
    DiscoveryOrder.rank => item.discoveryRank,
    DiscoveryOrder.score => item.score,
    DiscoveryOrder.date => item.seriesAirDate?.millisecondsSinceEpoch,
    DiscoveryOrder.upstream => null,
  };

  BangumiSubjectPage project(BangumiSubjectPage page) {
    if (page.status == BangumiFetchStatus.failed) return page;
    final rows = page.items.where(_matches).toList();
    if (order != DiscoveryOrder.upstream) {
      rows.sort((a, b) {
        final left = _metric(a), right = _metric(b);
        if (left == right) return a.id.compareTo(b.id);
        if (left == null) return 1;
        if (right == null) return -1;
        return order == DiscoveryOrder.rank ? left.compareTo(right) : right.compareTo(left);
      });
    }
    return BangumiSubjectPage(
      items: List.unmodifiable(rows),
      searchRowCount: page.searchRowCount,
      total: page.total,
      offset: page.offset,
      limit: page.limit,
      status: page.status,
      issue: page.issue,
      httpStatus: page.httpStatus,
    );
  }
}
