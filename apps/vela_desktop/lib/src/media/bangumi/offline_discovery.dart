import 'package:vela_core/vela_core.dart';

import '../bangumi_data_fallback_client.dart';
import 'broadcast_snapshot.dart';
import 'catalog_models.dart';
import 'discovery_filter_query.dart';
import 'discovery_store.dart';
import 'proxy_transport.dart';

/// Exactly one payload is populated. A null result means the caller must
/// discard a retired read or there is no local evidence in this scope.
typedef LocalDiscovery = ({
  BangumiSubjectPage? page,
  BangumiCalendarResult? calendar,
  String source,
  DateTime updatedAt,
});

DateTime _monday(DateTime d) => DateTime.utc(d.year, d.month, d.day + 1 - d.weekday);
int _quarter(DateTime d) => (d.month - 1) ~/ 3 + 1;
bool _sameQuarter(DateTime a, DateTime b) => a.year == b.year && _quarter(a) == _quarter(b);

/// Local reads never call load, refresh, onFeed or any image providers.
/// The UI still owns the request generation and current selection.
Future<LocalDiscovery?> readLocalDiscovery(
  BangumiDiscoveryStore store,
  DateTime now,
  DateTime? season,
  DateTime? week,
  bool popular,
  BangumiDataFallbackClient? fallback,
  DiscoveryFilterQuery query,
) async {
  if (query.offset < 0 || query.limit <= 0) throw ArgumentError('Invalid local page');
  final network = bangumiNetwork;
  if (network.loading) await network.ensureLoaded();
  final scope = store.scope;
  final data = fallback ?? store.client.offlineSource ?? BangumiDataFallbackClient.shared;
  final revision = data.catalogRevision;
  bool retired() => !identical(network, bangumiNetwork) ||
      scope != store.scope || revision != data.catalogRevision;
  final disk = store.diskCache;
  final limit = query.limit, offset = query.offset;
  final period = week == null ? null : _monday(week);
  final key = season != null
      ? 'season:${season.year}-${_quarter(season)}:$limit:$offset'
      : popular ? 'popular:$limit:$offset' : query.key;
  BangumiSubjectPage? page;
  BangumiCalendarResult? calendar;
  DateTime? stamp;
  if (period != null) {
    final saved = await disk?.readCalendar('calendar', policy: query.policy);
    if (saved != null && _monday(saved.cachedAt) == period) {
      calendar = saved.value;
      stamp = saved.cachedAt;
    }
    if (_monday(now) == period) {
      final memory = store.readCalendar();
      if (memory != null && _monday(memory.fetchedAt) == period &&
          (stamp == null || memory.fetchedAt.isAfter(stamp))) {
        calendar = memory.value;
        stamp = memory.fetchedAt;
      }
    }
  } else {
    final saved = query.discovery
        ? await disk?.readSubjectPage(key, policy: query.policy)
        : null;
    page = saved?.value;
    stamp = saved?.cachedAt;
    final memory = popular
        ? store.readPopular(limit: limit, offset: offset)
        : season != null && _sameQuarter(now, season)
        ? store.readCurrentSeason(limit: limit, offset: offset)
        : null;
    if (memory != null && (stamp == null || memory.fetchedAt.isAfter(stamp))) {
      page = memory.value;
      stamp = memory.fetchedAt;
    }
  }
  if (retired()) return null;
  LocalDiscovery? cached() {
    final date = stamp;
    if (date == null || date.isAfter(now)) return null;
    if (page != null && page.items.isNotEmpty) {
      return (page: query.project(page), calendar: null, source: 'Bangumi 缓存', updatedAt: date);
    }
    if (calendar != null && calendar.days.any((d) => d.items.isNotEmpty)) {
      return (page: null, calendar: calendar, source: 'Bangumi 缓存', updatedAt: date);
    }
    return null;
  }

  final feed = cached();
  // A local timetable is never evidence of popularity. Custom servers may
  // have their own IDs and must not inherit the official schedule.
  if (popular || !store.client.officialDefault || network.value.usesCustomBangumiBaseUrl) {
    return feed;
  }
  final schedule = await data.localSchedule();
  if (retired()) return null;
  final localDate = schedule.cachedAt;
  final date = !data.bundled || (localDate != null && localDate.isAfter(broadcastDate))
      ? localDate : broadcastDate;
  if (date == null) return feed;
  if (feed != null && !feed.updatedAt.isBefore(date)) return feed;
  final source = [
    if (data.bundled) '$broadcastCredit 节选（2026 秋至 2027 冬）',
    if (localDate != null) '本地放送表',
  ].join(' + ');
  final items = schedule.subjects.values;
  if (period != null) {
    final result = _week(items, schedule.weekly, period);
    if (result.days.isEmpty) return feed;
    return (page: null, calendar: result, source: source, updatedAt: date);
  }

  final term = query.keyword.toLowerCase();
  final matches = term.isEmpty ? const <int>{}
      : schedule.catalog.index.lookup(term).map((e) => e.id).toSet();
  bool include(BangumiSubjectCandidate item) {
    if (season != null) {
      final day = item.seriesAirDate;
      if (day == null || !const {'tv', 'web'}.contains(item.discoveryPlatform) ||
          !_sameQuarter(day, season)) {
        return false;
      }
    }
    return term.isEmpty || matches.contains(item.id) ||
        [item.name, item.nameCn, ...item.aliases].any((s) => s.toLowerCase().contains(term));
  }

  // Filters run over the complete local projection, then pagination. The
  // upstream page contract (including its own count) remains untouched.
  final all = items.where(include).toList();
  if (all.isEmpty) return feed;
  final filtered = query.project(BangumiSubjectPage(
    items: all, total: all.length, offset: 0, limit: all.length,
    status: BangumiFetchStatus.complete, issue: null,
  )).items;
  final slice = List<BangumiSubjectCandidate>.unmodifiable(filtered.skip(offset).take(limit));
  final result = BangumiSubjectPage(
    items: slice, total: filtered.length, searchRowCount: slice.length,
    offset: offset, limit: limit, status: BangumiFetchStatus.complete, issue: null,
  );
  return (page: result, calendar: null, source: source, updatedAt: date);
}

BangumiCalendarResult _week(
  Iterable<BangumiSubjectCandidate> items, Set<int> weekly, DateTime monday,
) {
  final groups = <int, List<BangumiSubjectCandidate>>{};
  for (final item in items) {
    if (!const {'tv', 'web'}.contains(item.discoveryPlatform)) continue;
    final first = item.seriesAirDate;
    if (first == null) continue;
    final day = monday.add(Duration(days: first.weekday - 1));
    if (day.isBefore(first)) continue;
    // Only the premiere is dated without a recurrence rule. Never extend an
    // open-ended recurrence into a later quarter or past a published end.
    final end = item.discoveryEndDate;
    if (day != first && !weekly.contains(item.id)) continue;
    if (end == null ? !_sameQuarter(first, day) : day.isAfter(end)) continue;
    (groups[day.weekday] ??= []).add(item);
  }
  return BangumiCalendarResult(
    status: BangumiFetchStatus.complete, issue: null,
    days: List.unmodifiable([
      for (final day in groups.keys.toList()..sort())
        BangumiCalendarDay(
          weekdayId: day, weekdayCn: '星期${'一二三四五六日'[day - 1]}',
          weekdayEn: '', weekdayJa: '', items: List.unmodifiable(groups[day]!),
        ),
    ]),
  );
}
