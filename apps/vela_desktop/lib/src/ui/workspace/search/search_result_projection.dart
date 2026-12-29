import 'dart:convert';

import 'package:vela_core/vela_core.dart';

import '../../control_center/control_center_search_bar.dart';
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
  });

  final SearchActionId id;
  final SearchGroup group;
  final String title;
  final String subtitle;
  final String? disabledReason;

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
  return SearchResult._(
    id: (rowKey: row.rowKey, intent: 'resume', target: row.rowKey),
    group: SearchGroup.history,
    title: name,
    subtitle: _detail(name, detail),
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

/// [history] is the ordered output of historySections. Null keeps the legacy
/// recent shortcuts while the offline projection loads. An empty snapshot is
/// authoritative. [settings], when provided, must be matches for this query.
///
/// The caller owns cancellation. Never initiate provider or history work here.
List<SearchResult> projectSearchResults({
  required String query,
  Iterable<CommandPaletteEntry> entries = const [],
  Iterable<HistorySection>? history,
  SearchGroup group = SearchGroup.all,
  int generation = 0,
  OnlineSearchResponse? online,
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
    final fields = <String>{...keywords, result.title, result.subtitle};
    final item = CommandPaletteEntry(
      id: result.id.rowKey,
      kind: result.entry?.kind ?? CommandPaletteEntryKind.recentWatch,
      title: result.title,
      subtitle: result.subtitle,
      keywords: [
        ...keywords,
        if (folded.isNotEmpty)
          for (final text in fields)
            if (text.isNotEmpty) _fold(text),
      ],
    );
    candidates[item] = result;
  }

  if (history != null && (includeAll || group == SearchGroup.history)) {
    for (final row in history.expand((section) => section.rows)) {
      index(_history(row), [
        '继续观看', '续播', '最近观看', '观看记录', row.title, row.detail, row.rawQuery,
        if (!row.online && row.sources.isEmpty && row.locator != null)
          MediaTitleSanitizer.stripDirectory(row.locator!),
        for (final ref in row.sources)
          if (ref.kind == MediaSourceKind.localFile && ref.locator != null)
            MediaTitleSanitizer.stripDirectory(ref.locator!),
      ]);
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
  if (online != null && needle.isNotEmpty && online.generation == generation &&
      online.query.trim() == needle && (includeAll || group == SearchGroup.online)) {
    for (final subject in online.items) {
      if (subject.id > 0 && subject.type == 2) add(_subject(subject));
    }
  }
  return List<SearchResult>.unmodifiable(results.values);
}
