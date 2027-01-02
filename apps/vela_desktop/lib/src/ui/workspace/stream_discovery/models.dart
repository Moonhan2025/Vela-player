import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart' show controlCenterTheme;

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

typedef DiscoveryIndexFilters = ({
  List<List<String>> tagGroups,
  DateTime? from,
  DateTime? until,
  double? minScore,
  String? platform,
  String sort,
});

enum DiscoveryWeekSource { calendar, cachedCalendar, bangumiData, datedEpisodes, unavailable }

/// Weekdays are local civil dates. Construct adjoining Mondays by calendar
/// arithmetic so that a DST transition never shifts the date by one day.
class DiscoveryWeek {
  DiscoveryWeek({
    required DateTime date,
    required DateTime requestedAt,
    required this.source,
    this.unavailableReason,
    this.earliest,
  }) : start = monday(date),
       current = monday(requestedAt),
       utcOffset = requestedAt.timeZoneOffset;

  static DateTime monday(DateTime day) => DateTime(day.year, day.month, day.day + 1 - day.weekday);

  final DateTime start, current;
  final Duration utcOffset;
  final DiscoveryWeekSource source;
  final String? unavailableReason;
  final DateTime? earliest;

  DateTime get endExclusive => DateTime(start.year, start.month, start.day + 7);
  bool get canNext => start.isBefore(current);
  bool get canPrevious => start == current || earliest != null && start.isAfter(earliest!);

  DateTime? dateOf(int? weekdayId) => weekdayId == null || weekdayId < 1 || weekdayId > 7
      ? null : DateTime(start.year, start.month, start.day + weekdayId - 1);
}

class StreamDiscoveryPageRequest {
  const StreamDiscoveryPageRequest({
    required this.section,
    required this.page,
    required this.pageSize,
    required this.query,
    required this.refresh,
    required this.abortTrigger,
    this.cursor,
    this.filters,
    this.anchor,
    this.requestedAt,
    this.knownSubjects = const [],
    this.onLocal,
    this.localContinuation = false,
  });

  final StreamDiscoverySection section;
  final int page;
  final int pageSize;
  final String query;
  final bool refresh;
  final Future<void> abortTrigger;

  final String? cursor;
  final DiscoveryIndexFilters? filters;
  final DateTime? anchor;
  final DateTime? requestedAt;
  final List<BangumiSubjectCandidate> knownSubjects;

  /// Local first paint shares this request's lifetime and never reports connectivity.
  final ValueChanged<StreamDiscoveryPageResult>? onLocal;

  /// Continue a committed local index until the user starts a fresh search.
  final bool localContinuation;

  int get offset => page * pageSize;
}

class StreamDiscoveryCalendarDay {
  const StreamDiscoveryCalendarDay({
    required this.label,
    required this.items,
    this.subtitle,
    this.weekdayId,
  });

  final String label;
  final String? subtitle;
  final List<BangumiSubjectCandidate> items;
  final int? weekdayId;
}

int calendarDaySelectionToken(StreamDiscoveryCalendarDay day, int index) {
  final id = day.weekdayId;
  return id != null && id >= 1 && id <= 7 ? -id : index;
}

({int todayIdx, int activeIdx}) resolveCalendarDaySelection(
  List<StreamDiscoveryCalendarDay> days, {
  required DateTime now,
  required bool hasAnchor,
  required int? selected,
}) {
  final todayIdx = hasAnchor
      ? -1
      : days.indexWhere((d) => d.weekdayId == now.weekday);
  final manualIdx = selected == null
      ? -1
      : selected < 0
      ? days.indexWhere((d) => d.weekdayId == -selected)
      : (selected < days.length ? selected : -1);
  final activeIdx = manualIdx >= 0 ? manualIdx : (todayIdx >= 0 ? todayIdx : 0);
  return (todayIdx: todayIdx, activeIdx: activeIdx);
}

class StreamDiscoveryPageResult {
  const StreamDiscoveryPageResult({
    required this.items,
    required this.status,
    this.hasMore = false,
    this.nextCursor,
    this.invalidated = false,
    this.stale = false,
    this.offline = false,
    this.calendarDays = const <StreamDiscoveryCalendarDay>[],
    this.message,
    this.localCaption,
    this.localRevision,
    this.loadSeries,
    this.week,
  });

  final List<BangumiSubjectCandidate> items;
  final StreamDiscoveryPageStatus status;
  final bool hasMore;
  final String? nextCursor;
  final bool invalidated;
  final bool stale;
  final bool offline;
  final List<StreamDiscoveryCalendarDay> calendarDays;
  final String? message;
  final String? localCaption;
  final Object? localRevision;
  final DiscoveryWeek? week;
  final Future<List<BangumiSubjectCandidate>> Function(Future<void> abort)?
  loadSeries;
}

typedef StreamDiscoveryPageLoader = Future<StreamDiscoveryPageResult> Function(
  StreamDiscoveryPageRequest request,
);

class DiscoveryFilterDialog extends StatefulWidget {
  const DiscoveryFilterDialog({super.key, this.initial});
  final DiscoveryIndexFilters? initial;

  @override
  State<DiscoveryFilterDialog> createState() => _DiscoveryFilterDialogState();
}

class _DiscoveryFilterDialogState extends State<DiscoveryFilterDialog> {
  late final initial = widget.initial;
  final form = GlobalKey<FormState>();
  late String sort = initial?.sort ?? 'default';
  String tags = '', platform = '';
  double? score;
  int? year;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Theme(
    data: controlCenterTheme(context, tokens),
    child: AlertDialog(
      title: const Text('番剧索引 · 留空关键词可直接浏览'),
      scrollable: true,
      content: Form(
        key: form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextFormField(
              initialValue: initial?.tagGroups
                  .map((tags) => tags.join('、'))
                  .join('；'),
              decoration: const InputDecoration(
                labelText: '标签 · 顿号分隔任选，分号分组同时满足',
              ),
              onSaved: (value) => tags = value ?? '',
            ),
            TextFormField(
              initialValue: initial?.platform,
              decoration: const InputDecoration(labelText: '平台，如 TV'),
              onSaved: (value) => platform = value?.trim() ?? '',
            ),
            TextFormField(
              initialValue: initial?.from?.year.toString(),
              decoration: const InputDecoration(labelText: '首播年份'),
              validator: (value) {
                year = int.tryParse(value ?? '');
                return value!.isEmpty ||
                        year != null && year! >= 1000 && year! <= 9999
                    ? null
                    : '请输入四位年份';
              },
            ),
            TextFormField(
              initialValue: initial?.minScore?.toString(),
              decoration: const InputDecoration(labelText: '最低评分'),
              validator: (value) {
                score = double.tryParse(value ?? '');
                return value!.isEmpty ||
                        score != null && score! >= 0 && score! <= 10
                    ? null
                    : '评分范围为 0 到 10';
              },
            ),
            DropdownButtonFormField<String>(
              initialValue: sort,
              dropdownColor: tokens.elevatedSurfaceColor,
              style: TextStyle(color: tokens.textPrimaryColor),
              iconEnabledColor: tokens.textSecondaryColor,
              decoration: const InputDecoration(labelText: '页内排序'),
              items: [
                for (final entry in const {
                  'default': '默认',
                  'score': '评分',
                  'rank': '排名',
                  'date': '首播日期',
                }.entries)
                  DropdownMenuItem(value: entry.key, child: Text(entry.value)),
              ],
              onChanged: (value) => sort = value!,
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            if (!form.currentState!.validate()) return;
            form.currentState!.save();
            final DiscoveryIndexFilters filters = (
              tagGroups: [
                for (final group in tags.split(RegExp('[；;]')))
                  if (group.trim().isNotEmpty) group.split(RegExp('[、,，]')),
              ],
              from: year == null ? null : DateTime.utc(year!),
              until: year == null ? null : DateTime.utc(year! + 1),
              minScore: score,
              platform: platform,
              sort: sort,
            );
            Navigator.pop(context, filters);
          },
          child: const Text('应用'),
        ),
      ],
    ),
  );
  }
}
