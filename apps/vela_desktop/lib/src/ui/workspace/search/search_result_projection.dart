import 'dart:convert';

import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart' show streamSubjectSeason;
import '../../control_center/control_center_search_bar.dart';
import '../history/history_thumbnail.dart' show historyProgress;
import '../workspace_models.dart';
import '../../shell/workspace_shell/workspace_history_and_labels.dart'
    show WorkspaceHistoryRow;
import '../history/history_sections.dart';

enum SearchGroup {
  all('综合'),
  series('番剧'),
  online('在线'),
  history('观看记录'),
  sources('片源'),
  settings('设置'),
  commands('命令');

  const SearchGroup(this.label);
  final String label;
}

/// Local, opaque identity. Navigation adds the current page, scroll and focus
/// at activation time. Never log this key or display its private target.
typedef SearchActionId = ({String rowKey, String intent, String target});

/// The request owner supplies this only after an explicit online submission.
typedef OnlineSearchResponse = ({
  String query,
  int generation,
  List<BangumiSubjectCandidate> items,
});

final class SearchResult {
  const SearchResult._({
    required this.id,
    required this.group,
    required this.title,
    this.subtitle = '',
    this.entry,
    this.history,
    this.setting,
    this.subject,
    this.disabledReason,
    this.alternatives = const [],
  });

  final SearchActionId id;
  final SearchGroup group;
  final String title;
  final String subtitle;
  final String? disabledReason;
  final List<SearchResult> alternatives;

  /// A secondary filename for explicit inspection. Multi-source rows retain
  /// all their original refs without guessing a selected item.
  String? get originalFileName => history == null ? null : _fileName(history!);

  // Exactly one original target. Dispatch never has to parse a label.
  final CommandPaletteEntry? entry;
  final WorkspaceHistoryRow? history;
  final SettingsMatch? setting;
  final BangumiSubjectCandidate? subject;
}

String? _fileName(WorkspaceHistoryRow row) {
  if (row.online || row.locator == null) return null;
  if (row.sources.isNotEmpty && !row.sources.any(
    (s) => s.kind == MediaSourceKind.localFile && s.locator == row.locator,
  )) {
    return null;
  }
  return MediaTitleSanitizer.stripDirectory(row.locator!);
}

bool _isRelease(String name) =>
    (name.startsWith('[') || name.startsWith('【')) &&
    MediaTitleSanitizer.stripVideoExtension(name) != name;

final _resumePrefix = RegExp(r'^(?:继续观看\s*[·•:：]\s*)+');
final _separators = RegExp(r'[\s._·・:：\-–—「」『』!！?？、，,]+');

String _fold(String text) => MediaTitleSanitizer.normalizeTitleSymbols(text)
    .replaceAll(_separators, '');

String _displayTitle(String text) {
  final title = text.trim().replaceFirst(_resumePrefix, '');
  if (MediaTitleSanitizer.stripVideoExtension(title) == title) {
    return title.isEmpty ? text.trim() : title;
  }
  final file = MediaTitleSanitizer.stripDirectory(title);
  final clean = MediaTitleSanitizer.parseFilename(file).cleanSeriesTitle;
  return clean.isEmpty ? file : clean;
}

String _detail(String title, String detail) {
  if (detail.trim().toLowerCase() == title.trim().toLowerCase()) return '';
  final seen = {title.trim().toLowerCase()};
  return detail.split(' · ').map((s) => s.trim())
      .where((s) => s.isNotEmpty && seen.add(s.toLowerCase())).join(' · ');
}

SearchResult _palette(CommandPaletteEntry entry) {
  final id = entry.id;
  final colon = id.indexOf(':');
  final kind = colon < 0 ? '' : id.substring(0, colon);
  final target = id.substring(colon + 1);
  final (group, intent) = switch (kind) {
    'series' => (SearchGroup.series, 'details'),
    'recent' => (SearchGroup.history, 'resume'),
    'source' => (SearchGroup.sources, 'source'),
    'section' => (SearchGroup.settings, 'section'),
    'stream' when target == 'discovery' => (SearchGroup.online, 'discovery'),
    'stream' when target == 'rules' => (SearchGroup.sources, 'rules'),
    'slot' || 'custom-slot' => (SearchGroup.commands, 'quality'),
    _ => (SearchGroup.commands, 'command'),
  };
  final recent = kind == 'recent';
  final name = recent ? _displayTitle(entry.title) : entry.title;
  final subtitle = entry.subtitle.trim();
  return SearchResult._(
    id: (rowKey: id, intent: intent, target: target),
    group: group,
    title: name,
    subtitle: recent && _isRelease(subtitle) ? '' : _detail(name, subtitle),
    entry: entry,
    disabledReason: target.trim().isEmpty ? '目标不可用' : null,
  );
}

SearchResult _history(WorkspaceHistoryRow row) {
  final name = _displayTitle(row.title);
  final file = _fileName(row);
  final detail = file != null && !_isRelease(file) &&
      (row.detail == '本地视频' || row.detail.isEmpty) ? file : row.detail;
  final info = _detail(name, detail);
  final progress = historyProgress(row).label;
  return SearchResult._(
    id: (rowKey: row.rowKey, intent: 'resume', target: row.rowKey),
    group: SearchGroup.history,
    title: name,
    subtitle: info.isEmpty ? progress : '$info · $progress',
    history: row,
    disabledReason: row.disabledReason,
  );
}

SearchResult _setting(SettingsMatch match) {
  final section = match.section;
  final panel = match.fallback == null;
  return SearchResult._(
    id: (
      rowKey: 'section:${section.name}',
      intent: panel ? 'section' : 'setting',
      target: jsonEncode([match.fallback, match.target]),
    ),
    group: SearchGroup.settings,
    title: '设置 · ${panel ? section.label : match.target}',
    subtitle: panel ? '' : _detail(match.target, '${section.label} · ${match.fallback}'),
    setting: match,
  );
}

SearchResult _subject(BangumiSubjectCandidate subject) {
  final name = subject.nameCn.trim().isEmpty ? subject.name : subject.nameCn;
  return SearchResult._(
    id: (
      rowKey: 'bangumi:${subject.id}',
      intent: 'onlineDetails',
      target: subject.id.toString(),
    ),
    group: SearchGroup.online,
    title: name,
    subtitle: _detail(name, subject.name),
    subject: subject,
  );
}

/// Only this immutable history snapshot is reusable. Settings, commands and
/// online candidates are still rebuilt and ranked together on every edit.
final class HistorySearchTerms {
  HistorySearchTerms([this._sections]);

  Iterable<HistorySection>? _sections;
  Map<CommandPaletteEntry, SearchResult>? _items;

  void clear() {
    _sections = null;
    _items = null;
  }

  void _bind(Iterable<HistorySection>? sections) {
    if (identical(_sections, sections)) return;
    _sections = sections;
    _items = null;
  }

  Map<CommandPaletteEntry, SearchResult> _prepare() {
    final entries = <CommandPaletteEntry, SearchResult>{};
    for (final row in _sections!.expand((section) => section.rows)) {
      final result = _history(row);
      entries[_candidate(result, _keywords(row), true)] = result;
    }
    return entries;
  }

  List<SearchResult> find(String query) => projectSearchResults(
    query: query, history: _sections, historyTerms: this, group: SearchGroup.history,
  );
}

List<String> _keywords(WorkspaceHistoryRow row) => [
  '继续观看', '续播', '最近观看', '观看记录', row.title, row.detail, row.rawQuery,
  if (!row.online && row.sources.isEmpty && row.locator != null)
    MediaTitleSanitizer.stripDirectory(row.locator!),
  for (final ref in row.sources)
    if (ref.kind == MediaSourceKind.localFile && ref.locator != null)
      MediaTitleSanitizer.stripDirectory(ref.locator!),
];

CommandPaletteEntry _candidate(SearchResult result, List<String> keywords, bool fold) {
  final fields = <String>{...keywords, result.title, result.subtitle};
  return CommandPaletteEntry(
    id: result.id.rowKey,
    kind: result.entry?.kind ?? CommandPaletteEntryKind.recentWatch,
    title: result.title,
    subtitle: result.subtitle,
    keywords: [
      ...keywords,
      if (fold)
        for (final text in fields)
          if (text.isNotEmpty) _fold(text),
    ],
  );
}

/// [history] is the ordered output of historySections. Null keeps the legacy
/// recent shortcuts while the offline projection loads. An empty snapshot is
/// authoritative. [settings], when provided, must be matches for this query.
///
/// The caller owns cancellation. Never initiate provider or history work here.
List<SearchResult> projectSearchResults({
  required String query,
  Iterable<CommandPaletteEntry> entries = const [],
  Iterable<HistorySection>? history,
  HistorySearchTerms? historyTerms,
  SearchGroup group = SearchGroup.all,
  int generation = 0,
  OnlineSearchResponse? online,
  bool filteredIndex = false,
  Iterable<SettingsMatch>? settings,
}) {
  final needle = query.trim();
  final folded = _fold(needle);
  final results = <SearchActionId, SearchResult>{};
  final candidates = <CommandPaletteEntry, SearchResult>{};
  final includeAll = group == SearchGroup.all;

  final matchedSections = <String>{};
  void add(SearchResult result) {
    if (result.entry != null && matchedSections.contains(result.id.rowKey)) {
      return;
    }
    if (includeAll || group == result.group) {
      results.putIfAbsent(result.id, () => result);
    }
  }

  void index(SearchResult result, List<String> keywords) {
    if (!includeAll && group != result.group) return;
    if (needle.isEmpty) {
      add(result);
      return;
    }
    candidates[_candidate(result, keywords, folded.isNotEmpty)] = result;
  }

  historyTerms?._bind(history);
  if (history != null && (includeAll || group == SearchGroup.history)) {
    if (historyTerms != null && folded.isNotEmpty) {
      candidates.addAll(historyTerms._items ??= historyTerms._prepare());
    } else {
      for (final row in history.expand((section) => section.rows)) {
        if (needle.isEmpty) {
          add(_history(row));
        } else {
          index(_history(row), _keywords(row));
        }
      }
    }
  }
  for (final entry in entries) {
    if (history != null && entry.id.startsWith('recent:')) continue;
    index(_palette(entry), [
      entry.title, entry.subtitle, ...entry.keywords,
      if (entry.id.startsWith('recent:')) '继续观看',
    ]);
  }

  // Preserve exact/alias priority and fallback routing from the settings owner.
  if (needle.isNotEmpty && (includeAll || group == SearchGroup.settings)) {
    for (final match in settings ?? searchControlCenter(needle)) {
      final result = _setting(match);
      if (match.fallback == null) matchedSections.add(result.id.rowKey);
      add(result);
    }
  }
  if (candidates.isNotEmpty) {
    final items = candidates.keys.toList(growable: false);
    for (final term in {needle, if (folded.isNotEmpty) folded}) {
      for (final hit in CommandPaletteMatcher.filter(items, term)) {
        add(candidates[hit]!);
      }
    }
  }
  // Retain server order and matches on remote aliases absent from the UI.
  if (online != null && (needle.isNotEmpty || filteredIndex) && online.generation == generation &&
      online.query.trim() == needle && (includeAll || group == SearchGroup.online)) {
    for (final subject in online.items) {
      if (subject.id > 0 && subject.type == 2) add(_subject(subject));
    }
  }
  return List<SearchResult>.unmodifiable(results.values);
}

/// Combine only verified season identities. Individual watch events remain
/// distinct in the history group, including multiple versions of one episode.
List<SearchResult> seriesSearchRows(
  List<SearchResult> matches,
  Iterable<WorkspaceSeriesCardModel> library, {
  required bool localOnly,
}) {
  final cards = <String, WorkspaceSeriesCardModel?>{};
  final owners = <int, int>{};
  for (final card in library) {
    cards[card.canonicalId] = cards.containsKey(card.canonicalId) ? null : card;
    final id = card.discoverySubject?.id;
    if (id != null && id > 0) owners[id] = (owners[id] ?? 0) + 1;
  }
  final history = <String, List<SearchResult>>{};
  final catalog = <int, SearchResult>{};
  for (final hit in matches) {
    if (hit.subject case final subject?) catalog[subject.id] = hit;
    if (hit.history?.workId case final work?) {
      (history[work] ??= []).add(hit);
    }
  }
  final rows = <SearchResult>[];
  for (final hit in matches.where((item) => item.group == SearchGroup.series)) {
    final id = hit.id.target;
    final card = cards[id];
    if (localOnly && card?.isOnlineOnly == true) continue;
    final subject = card?.discoverySubject;
    final season = card?.action.episode?.seasonNumber;
    final single = card?.seasonCount == 1 && (season ?? 0) > 0;
    final exactSubject = subject != null && subject.id > 0 && owners[subject.id] == 1 &&
        card?.matchStatus != WorkspaceMatchStatus.unmatched;
    final direct = exactSubject && id == 'bangumi:${subject.id}' && card!.isOnlineOnly;
    final declared = subject == null ? null : streamSubjectSeason(subject);
    final sameSubject = direct || single && exactSubject && declared == season;
    final remote = sameSubject && !localOnly ? catalog[subject.id] : null;
    final remoteSeason = remote == null ? null : streamSubjectSeason(remote.subject!);
    final online = remote != null && (remoteSeason == null || remoteSeason == (direct ? declared : season))
        ? catalog.remove(remote.subject!.id) : null;
    final recent = history[id]?.where((item) {
      final row = item.history!;
      if (row.disabledReason != null || row.open == null || row.completed == true ||
          (row.positionMs ?? 0) <= 0) {
        return false;
      }
      if (row.online) {
        return !localOnly && direct && (row.season == null
            ? row.episodeKey.startsWith('$id:ep:') : row.season == declared);
      }
      return single && row.season == season && row.revision != null &&
          row.sources.any((source) => source.episodeKey == row.episodeKey &&
              source.seriesCanonicalId == id);
    }).firstOrNull;
    if (recent == null && online == null) {
      rows.add(hit);
      continue;
    }
    final main = recent ?? hit;
    final label = recent == null ? hit.subtitle :
        recent.subtitle.isEmpty ? '继续观看' : '继续观看 · ${recent.subtitle}';
    rows.add(SearchResult._(
      id: main.id, title: hit.title, group: SearchGroup.series,
      subtitle: label, entry: main.entry, history: main.history,
      alternatives: [if (recent != null) hit, ?online],
    ));
  }
  return [if (!localOnly) ...catalog.values, ...rows];
}

List<SearchResult> comprehensiveSearchRows(
  List<SearchResult> raw,
  List<SearchResult> series,
  String query,
) {
  if (query.trim().isEmpty) {
    final recent = raw.where((r) => r.group == SearchGroup.history).take(4);
    return [
      ...recent,
      if (recent.isEmpty) ...series.take(2),
      ...raw.where((r) => r.id.intent == 'discovery' || r.id.intent == 'rules' ||
          r.group == SearchGroup.commands).take(2),
    ];
  }
  final grouped = {for (final row in series) if (row.history != null) row.id};
  return [
    ...series,
    for (final hit in raw)
      if (hit.group != SearchGroup.series && hit.subject == null && !grouped.contains(hit.id)) hit,
  ];
}
