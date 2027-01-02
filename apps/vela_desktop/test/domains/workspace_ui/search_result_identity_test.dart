import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_search_bar.dart';
import 'package:vela_desktop/src/ui/shell/shell_stream_palette.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_history_and_labels.dart';
import 'package:vela_desktop/src/ui/workspace/history/history_sections.dart';
import 'package:vela_desktop/src/ui/workspace/search/search_result_projection.dart';

CommandPaletteEntry _entry(String id, String title, {
  String subtitle = '',
  List<String> keywords = const [],
}) => CommandPaletteEntry(
  id: id,
  kind: CommandPaletteEntryKind.recentWatch,
  title: title,
  subtitle: subtitle,
  keywords: keywords,
);

final _now = DateTime(2026, 12, 29, 12);

WorkspaceHistoryRow _row(
  String key, {
  int season = 1,
  String title = '同名',
  String detail = '同名 · 第 1 集 · 第 1 集',
  String raw = 'Original',
  String? locator,
  String? disabled,
  List<SourceItemRef> sources = const [],
  bool online = false,
  int position = 120000,
}) => (
  rowKey: key, workId: 'work', season: season, episodeKey: 's${season}e01',
  episodeNumber: 1, online: online, locator: locator, sources: sources,
  revision: 4, sourceRevision: 'v1', title: title, detail: detail, rawQuery: raw,
  at: _now, positionMs: position, durationMs: 120000, completed: true,
  disabledReason: disabled,
  open: disabled == null ? () async => fail('unexpected playback') : null,
);

void main() {
  test('opaque command IDs distinguish same labels and overloaded kinds', () {
    final entries = [
      for (final id in [
        'series:s:1', 'series:s:2', 'source:s:1', 'slot:1', 'custom-slot:1',
        'section:audio', 'series:s:1',
      ]) _entry(id, 'Same'),
      ...streamPaletteEntries,
    ];
    final results = projectSearchResults(query: '', entries: entries);
    expect(results.map((r) => r.group), [
      SearchGroup.series, SearchGroup.series, SearchGroup.sources,
      SearchGroup.commands, SearchGroup.commands, SearchGroup.settings,
      SearchGroup.online, SearchGroup.sources,
    ]);
    expect(results.map((r) => r.id).toSet(), hasLength(8));
    expect(results.first.entry, same(entries.first));
    expect(results.first.id.target, 's:1');
    expect(results.last.entry?.id, 'stream:rules');
    expect(() => results.clear(), throwsUnsupportedError);
    expect(entries, hasLength(9));
    expect(projectSearchResults(query: '', entries: entries,
        group: SearchGroup.series).map((r) => r.id), results.take(2).map((r) => r.id));
  });

  test('prefix, substring, subsequence and input order survive normalization', () {
    final entries = [
      _entry('series:infix', 'my Vela'),
      _entry('series:fuzzy', 'Video enhancement level A'),
      _entry('series:first', '番剧', keywords: ['VELA archive']),
      _entry('series:second', 'Vela'),
    ];
    final results = projectSearchResults(query: ' VeLa ', entries: entries,
        group: SearchGroup.series);
    expect(results.map((r) => r.id.target), ['first', 'second', 'infix', 'fuzzy']);
  });

  test('original aliases, full width, punctuation and literal symbols', () {
    final item = _entry('series:id', '番剧 · 葬送的芙莉莲',
        keywords: ['葬送のフリーレン', 'Sousou no Frieren', 'A:B', '🎥 和 🎮']);
    for (final word in ['葬送的', 'フリーレン', 'SOUSOU', 'Ｓｏｕｓｏｕ',
      'Sousou・no', 'A：B', '🎥🎮', ':']) {
      expect(projectSearchResults(query: word, entries: [item],
          group: SearchGroup.series).single.entry, same(item), reason: word);
    }
    expect(projectSearchResults(query: '！', entries: [item],
        group: SearchGroup.series), isEmpty);
  });

  test('offline history keeps distinct seasons and coherent tied observations', () {
    final first = _row('a', disabled: '不可用');
    final other = _row('b', season: 2, online: true);
    final snapshot = historySections([
      other, first, _row('a', position: 31000, locator: 'other.mkv'),
    ], now: _now);
    final results = projectSearchResults(query: '同名', history: snapshot,
        group: SearchGroup.history);
    expect(results.map((r) => r.id.rowKey), ['a', 'b']);
    expect(results.map((r) => r.history!.season), [1, 2]);
    expect(results.first.history, first);
    expect(results.first.history!.positionMs, 120000);
    expect(results.first.history!.locator, isNull);
    expect(results.first.disabledReason, '不可用');
    expect(results.first.history!.open, isNull);
    expect(results.first.subtitle, '第 1 集 · 已看完');
    expect(results.last.history!.open, same(other.open));
    expect(results.last.history!.online, isTrue);
    final id = results.last.id;
    final action = other.actionKey(intent: id.intent, target: id.target,
        page: 'search', scrollPx: 81, focus: 'row');
    expect((action.rowKey, action.target, action.scrollPx), ('b', 'b', 81.0));
  });

  test('release title is clean, basename remains searchable without directory', () {
    const file = '[NC-Raws] Frieren - 01 [1080p].mkv';
    final row = _row('private-id', title: '继续观看 · 继续观看 · $file',
        locator: '/private-folder/$file', detail: 'Frieren', raw: '別名');
    final sections = historySections([row], now: _now);
    for (final query in ['NC-Raws', file, 'Frieren', '別名', '续播']) {
      final result = projectSearchResults(query: query, history: sections,
          group: SearchGroup.history).single;
      expect(result.title, 'Frieren');
      expect(result.subtitle, '已看完');
      expect(result.originalFileName, file);
      expect(result.history!.locator, '/private-folder/$file');
    }
    for (final query in ['private-folder', 'private-id']) {
      expect(projectSearchResults(query: query, history: sections), isEmpty);
    }
  });

  test('every local basename finds the same unresolved multi-source action', () {
    final sources = List<SourceItemRef>.unmodifiable([
      for (final name in ['First cut', 'Other cut'])
        SourceItemRef(endpointId: name, providerItemId: '1',
            kind: MediaSourceKind.localFile, locator: '/library/$name.mkv'),
    ]);
    final row = _row('episode', sources: sources);
    final history = historySections([row], now: _now);
    for (final query in ['First cut.mkv', 'Other cut.mkv']) {
      final hit = projectSearchResults(query: query, history: history).single;
      expect(hit.history!.sources, same(sources));
      expect(hit.originalFileName, isNull);
      expect(hit.disabledReason, isNull);
      expect(hit.id.target, 'episode');
    }
  });

  test('legacy shortcuts cover loading only and preserve the original entry', () {
    final recent = _entry('recent:/private/Show - 01.mkv',
        '继续观看 · 继续观看 · Show - 01.mkv', subtitle: 'Show - 01.mkv');
    final loading = projectSearchResults(query: '', entries: [recent]).single;
    expect(loading.title, 'Show');
    expect(loading.subtitle, 'Show - 01.mkv');
    expect(loading.entry, same(recent));
    expect(projectSearchResults(query: '', entries: [recent], history: const []),
        isEmpty);
    final ready = projectSearchResults(query: '', entries: [recent],
        history: historySections([_row('new')], now: _now));
    expect(ready.single.id.rowKey, 'new');
    expect(ready.single.title, '同名');
    final snapshot = historySections([
      _row('local', title: 'Frieren EP01', detail: '本地视频',
          locator: '/private/Show - 01.mkv', disabled: '本地文件不可用'),
    ], now: _now);
    for (final query in ['继续观看', 'Show - 01.mkv', 'Frieren EP01']) {
      final hit = projectSearchResults(query: query, history: snapshot,
          group: SearchGroup.history).single;
      expect(hit.title, 'Frieren EP01');
      expect(hit.subtitle, 'Show - 01.mkv · 已看完');
      expect(hit.disabledReason, '本地文件不可用');
    }
  });

  test('search watch progress uses floor once and keeps % inside titles intact', () {
    WorkspaceHistoryRow progressRow({
      required String key,
      String title = '100% 少女',
      String detail = '第 1 集 · 50% 回忆',
      int? positionMs,
      int? durationMs = 210000,
      bool? completed = false,
      bool online = true,
    }) => (
      rowKey: key, workId: 'bangumi:42', season: null, episodeKey: 'bangumi:42:ep:1',
      episodeNumber: 1, online: online, locator: 'vela-stream://bangumi:42/ep:1',
      sources: const [], revision: null, sourceRevision: null, title: title, detail: detail,
      rawQuery: title, at: _now, positionMs: positionMs, durationMs: durationMs,
      completed: completed, disabledReason: null, open: () async {},
    );
    final rows = [
      progressRow(key: 'floor-83', positionMs: 175583), // 83.61% -> 83% (not 84%)
      progressRow(key: 'floor-50', positionMs: 105000), // exact 50%
      progressRow(key: 'floor-99', positionMs: 209999), // 99.999% -> 99% (not 100%)
      progressRow(key: 'done', positionMs: 210000, completed: true),
      progressRow(key: 'unknown', positionMs: 1000, durationMs: null),
    ];
    final results = projectSearchResults(
      query: '', history: historySections(rows, now: _now), group: SearchGroup.history,
    );
    final byKey = {for (final r in results) r.id.rowKey: r};
    expect(byKey['floor-83']!.subtitle, '第 1 集 · 50% 回忆 · 83%');
    expect(byKey['floor-50']!.subtitle, '第 1 集 · 50% 回忆 · 50%');
    expect(byKey['floor-99']!.subtitle, '第 1 集 · 50% 回忆 · 99%');
    expect(byKey['done']!.subtitle, '第 1 集 · 50% 回忆 · 已看完');
    expect(byKey['unknown']!.subtitle, '第 1 集 · 50% 回忆 · 进度未知');
    expect(byKey['floor-83']!.title, '100% 少女');
  });

  test('settings keep exact alias and every distinct fallback group', () {
    final alias = projectSearchResults(query: ' HwDec ',
        group: SearchGroup.settings).first;
    expect(alias.setting, searchControlCenter('HwDec').first);
    expect(alias.setting!.target, '硬件解码');
    final matches = [
      for (final group in ['one:two', 'two', 'one:two'])
        (section: ControlCenterSection.audio, target: 'same', fallback: group),
    ];
    final settings = projectSearchResults(query: 'alias', settings: matches);
    expect(settings.map((item) => item.setting), matches.take(2));
    expect(settings.map((item) => item.id).toSet(), hasLength(2));
  });

  test('explicit online results obey generation and query including A-B-A', () {
    final entries = [_entry('series:local', 'A')];
    const subject = BangumiSubjectCandidate(id: 41, name: '原題', nameCn: '同名');
    final OnlineSearchResponse response = (
      query: 'A', generation: 1, items: const [
        subject, subject,
        BangumiSubjectCandidate(id: 42, name: '同名', nameCn: '同名'),
        BangumiSubjectCandidate(id: 0, name: '无效', nameCn: ''),
        BangumiSubjectCandidate(id: 9, type: 1, name: '其他', nameCn: ''),
      ],
    );
    expect(projectSearchResults(query: 'A', entries: entries, settings: const [])
        .single.entry, same(entries.single));
    final active = projectSearchResults(query: 'A', entries: entries,
        generation: 1, online: response, settings: const []);
    expect(active.map((r) => r.id.rowKey), ['series:local', 'bangumi:41', 'bangumi:42']);
    expect(active[1].subject, same(subject));
    expect(active[2].subtitle, isEmpty);
    for (final (query, generation) in [('B', 1), ('B', 2), ('A', 3), ('', 1)]) {
      expect(projectSearchResults(query: query, generation: generation,
          online: response, group: SearchGroup.online), isEmpty);
    }
  });
}
