import 'dart:async';

import 'package:vela_core/vela_core.dart';

enum StreamDiscoverySection {
  currentSeason('季度新番'),
  calendar('放送日历'),
  popular('热门排行'),
  favorites('我的追番'),
  search('番剧索引');

  const StreamDiscoverySection(this.label);
  final String label;
}

enum StreamDiscoveryPageStatus { complete, partial, failed, cancelled }

class StreamDiscoveryPageRequest {
  const StreamDiscoveryPageRequest({
    required this.section,
    required this.page,
    required this.pageSize,
    required this.query,
    required this.refresh,
    required this.abortTrigger,
  });

  final StreamDiscoverySection section;
  final int page;
  final int pageSize;
  final String query;
  final bool refresh;
  final Future<void> abortTrigger;

  int get offset => page * pageSize;
}

class StreamDiscoveryCalendarDay {
  const StreamDiscoveryCalendarDay({
    required this.label,
    required this.items,
    this.subtitle,
  });

  final String label;
  final String? subtitle;
  final List<BangumiSubjectCandidate> items;
}

class StreamDiscoveryPageResult {
  const StreamDiscoveryPageResult({
    required this.items,
    required this.status,
    this.hasMore = false,
    this.stale = false,
    this.offline = false,
    this.calendarDays = const <StreamDiscoveryCalendarDay>[],
    this.message,
    this.loadSeries,
  });

  final List<BangumiSubjectCandidate> items;
  final StreamDiscoveryPageStatus status;
  final bool hasMore;
  final bool stale;
  final bool offline;
  final List<StreamDiscoveryCalendarDay> calendarDays;
  final String? message;
  final Future<List<BangumiSubjectCandidate>> Function(Future<void> abort)?
  loadSeries;
}

typedef StreamDiscoveryPageLoader = Future<StreamDiscoveryPageResult> Function(
  StreamDiscoveryPageRequest request,
);
