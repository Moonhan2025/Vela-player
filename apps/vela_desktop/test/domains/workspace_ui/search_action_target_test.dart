import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/enhancement_coordinator.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_search_bar.dart';
import 'package:vela_desktop/src/ui/shell/shell_command_palette_helper.dart';
import 'package:vela_desktop/src/ui/shell/shell_stream_palette.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell/workspace_history_and_labels.dart';
import 'package:vela_desktop/src/ui/workspace/history/history_sections.dart';
import 'package:vela_desktop/src/ui/workspace/search/search_result_projection.dart';

class _Slots extends Fake implements EnhancementCoordinator {
  _Slots(this.events);
  final List<Object> events;

  @override
  Future<void> switchQualitySlot(int slotIndex, {bool shortcut = true}) async {
    events.add(shortcut ? 'shortcut:$slotIndex' : slotIndex);
  }
}

class _Player extends Fake implements VelaPlayerController {
  final events = <Object>[];
  final messages = <String>[];

  @override
  bool mediaVisible = false;
  @override
  int get activeSlot => 1;
  @override
  QualitySlotSpec get activeSlotSpec => qualitySlots.first;
  @override
  List<QualitySlotSpec> get qualitySlots => const [
    QualitySlotSpec(slotIndex: 1, name: 'first',
        tier: QualityTier.passthrough, backend: QualityBackendKind.passthrough),
    QualitySlotSpec(slotIndex: 2, customSlotId: '1', name: 'custom',
        tier: QualityTier.custom, backend: QualityBackendKind.glsl),
  ];
  @override
  late final EnhancementCoordinator enhancementCoordinator = _Slots(events);
  @override
  Future<void> selectCustomSlot(String id) async { events.add('custom:$id'); }
  @override
  List<RecentWatchEntry> recentWatch = [];
  @override
  RecentWatchEntry? recentEntryForLocator(String locator) =>
      recentWatch.where((item) => item.locator == locator).firstOrNull;
  @override
  Future<void> openRecentEntry(RecentWatchEntry entry) async { events.add(entry); }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #pushToast) {
      messages.add(invocation.positionalArguments.first as String);
      return null;
    }
    return super.noSuchMethod(invocation);
  }
}

final _now = DateTime.utc(2026, 12, 29);
SearchResult _history(Future<void> Function()? open, {String? disabled, int revision = 2}) {
  final WorkspaceHistoryRow row = (
    rowKey: 'work:s2:e1', workId: 'work', season: 2, episodeKey: 'e1',
    episodeNumber: 1, online: false, locator: 'video', sources: const [],
    revision: revision, sourceRevision: 'v$revision', title: 'Episode', detail: '',
    rawQuery: 'Original', at: _now, positionMs: 31000, durationMs: 120000,
    completed: false, disabledReason: disabled, open: open,
  );
  return projectSearchResults(query: '', history: historySections([row], now: _now)).single;
}

List<SearchResult> _commands(List<String> ids) => projectSearchResults(
  query: '',
  entries: [
    for (final id in ids)
      CommandPaletteEntry(id: id, kind: CommandPaletteEntryKind.recentWatch, title: 'Same'),
  ],
);

void main() {
  late _Player player;
  late ShellSearchActions actions;
  setUp(() {
    player = _Player();
    actions = ShellSearchActions(
      controller: player,
      openSeries: (id) async { player.events.add('series:$id'); },
      openSource: (id) async { player.events.add('source:$id'); },
      openSettings: (match, serial) => player.events.add((match, serial)),
      openSubject: player.events.add,
      openDiscoveryTab: () => player.events.add('discovery'),
      openOnlineSourcesSegment: () => player.events.add('rules'),
    );
    addTearDown(actions.dispose);
  });

  Future<bool> select(SearchResult row, {List<SearchResult>? visible,
      bool current = true, bool composing = false, bool repeat = false}) =>
      actions.activate(row, visible: visible ?? [row], isCurrent: () => current,
          composing: composing, repeat: repeat, scrollPx: 42.5, focus: 'row');

  test('same kind and title keep the exact target and stream destination', () async {
    final rows = _commands(['series:s:1', 'series:s:2', 'source:s:1', 'slot:1',
      'custom-slot:1', 'stream:discovery', 'stream:rules']);
    for (final row in rows) {
      expect(await select(row, visible: rows), isTrue);
    }
    expect(player.events, ['series:s:1', 'series:s:2', 'source:s:1',
      1, 'custom:1', 'discovery', 'rules']);
    expect(player.messages, isEmpty);
  });

  test('the original SettingsMatch and fresh serial survive repeated selection', () async {
    final row = projectSearchResults(query: '音量上限').first;
    final match = (section: ControlCenterSection.audio, target: '音量上限', fallback: '增益与声道');
    expect(await select(row), isTrue);
    expect(await select(row), isTrue);
    final alias = projectSearchResults(query: 'hwdec').first;
    expect(await select(alias), isTrue);
    expect(player.events, [(match, 1), (match, 2), (alias.setting, 3)]);
    expect(alias.setting!.target, '硬件解码');
    final point = actions.takeReturnPoint()!;
    expect((point.rowKey, point.intent, point.target),
        (alias.id.rowKey, alias.id.intent, alias.id.target));
    expect(actions.takeReturnPoint(), isNull);
  });

  test('IME, repeat and concurrent Enter do not replay the history action', () async {
    final gate = Completer<void>();
    var count = 0;
    final row = _history(() { count++; return gate.future; });
    expect(await select(row, composing: true), isFalse);
    expect(await select(row, repeat: true), isFalse);
    final first = select(row);
    expect(await select(row), isFalse);
    expect(count, 1);
    gate.complete();
    expect(await first, isTrue);
    expect(actions.takeReturnPoint(), row.history!.actionKey(
      intent: 'resume', target: row.id.target, page: 'search', scrollPx: 42.5, focus: 'row',
    ));
    expect(player.messages, isEmpty);
  });

  test('reused ID after profile or revision change never opens either row', () async {
    final old = _history(() async { player.events.add('old'); });
    final fresh = _history(() async { player.events.add('fresh'); }, revision: 3);
    expect(old.id, fresh.id);
    expect(await select(old, visible: [fresh]), isFalse);
    expect(await select(old, current: false), isFalse);
    player.mediaVisible = true;
    expect(await select(fresh), isFalse);
    expect(player.events, isEmpty);
    expect(player.messages, List.filled(3, '搜索结果已更新，请重新选择'));
    expect(actions.takeReturnPoint(), isNull);
  });

  test('missing action, disabled, invalid and unknown targets each report once', () async {
    final rows = [
      _history(() async { player.events.add('disabled'); }, disabled: 'Unavailable'),
      _history(null),
      ..._commands(['series:', 'stream:none', 'unknown', 'section:missing',
        'slot:2', 'custom-slot:2', 'slot:abc', 'recent:missing']),
    ];
    for (final row in rows) {
      expect(await select(row), isFalse);
    }
    expect(player.messages.first, 'Unavailable');
    expect(player.messages.length, rows.length);
    expect(player.events, isEmpty);
  });

  for (final chinese in [null, '星海']) {
    test('playing palette keeps basename searchable with title $chinese', () {
      const file = 'Case-long.mp4';
      player.mediaVisible = true;
      player.recentWatch = [
        RecentWatchEntry(
          locator: '/private-folder/$file', displayTitle: file,
          bangumiChineseTitle: chinese, episodeKey: 'e1',
          lastPosition: Duration.zero, duration: const Duration(minutes: 2),
          lastOpenedAt: _now,
        ),
      ];
      final entries = buildShellCommandPaletteEntries(player);
      final first = entries.first;
      expect(first.title, '继续观看 · ${chinese ?? file}');
      expect(first.subtitle, chinese == null ? isEmpty : equals(file));
      expect(CommandPaletteMatcher.filter(entries, file).single, same(first));
      expect(projectSearchResults(query: file, entries: entries).single.entry, same(first));
      expect(CommandPaletteMatcher.filter(entries, 'private-folder'), isEmpty);
    });
  }

  test('legacy recent keeps identity across progress changes but never replacement', () async {
    RecentWatchEntry recent(String revision, int ms) => RecentWatchEntry(
      locator: 'episode.mkv', displayTitle: 'Episode', episodeKey: 'e1',
      lastPosition: Duration(milliseconds: ms), duration: const Duration(minutes: 2),
      lastOpenedAt: _now, localFileRevision: revision,
    );
    player.recentWatch = [recent('v1', 10)];
    final row = projectSearchResults(
      query: '', entries: buildShellCommandPaletteEntries(player),
    ).first;
    final updated = recent('v1', 20);
    player.recentWatch = [updated];
    expect(await select(row), isTrue);
    player.recentWatch = [recent('v2', 10)];
    expect(await select(row), isFalse);
    player.recentWatch = [];
    expect(await select(row), isFalse);
    expect(player.events, [updated]);
    expect(player.messages, hasLength(2));
  });

  test('online candidate opens only on explicit current selection', () async {
    const item = BangumiSubjectCandidate(id: 42, name: 'A', nameCn: '');
    final row = projectSearchResults(query: 'A', generation: 4,
      group: SearchGroup.online, online: (query: 'A', generation: 4, items: const [item]),
    ).single;
    expect(await select(row, composing: true), isFalse);
    expect(await select(row, current: false), isFalse);
    expect(player.events, isEmpty);
    expect(await select(row), isTrue);
    expect(player.events.single, same(item));
  });

  test('cancellation frees the next action and ignores late errors and disposal', () async {
    final old = Completer<void>();
    final first = select(_history(() => old.future));
    actions.cancel();
    expect(await first, isFalse);
    expect(actions.takeReturnPoint(), isNull);
    final next = Completer<void>();
    final second = select(_history(() => next.future));
    old.completeError(StateError('private'));
    await Future<void>.delayed(Duration.zero);
    expect(await select(_history(() async { player.events.add('busy'); })), isFalse);
    actions.dispose();
    next.complete();
    expect(await second, isFalse);
    expect(await select(_history(() async { player.events.add('disposed'); })), isFalse);
    expect(player.events, isEmpty);
    expect(player.messages, isEmpty);
  });

  testWidgets('timeout and failure release busy and do not disclose private errors', (tester) async {
    final gate = Completer<void>();
    final first = select(_history(() => gate.future));
    await tester.pump(const Duration(seconds: 30));
    expect(await first, isFalse);
    gate.complete();
    expect(await select(_history(() async => throw StateError('private'))), isFalse);
    expect(player.messages, ['操作超时，请重试', '操作失败，请重试']);
    expect(actions.takeReturnPoint(), isNull);
    expect(await select(_commands(['series:ok']).single), isTrue);
    expect(player.events, ['series:ok']);
  });

  test('legacy playback overlay routes sections and reports absent callbacks', () {
    player.mediaVisible = true;
    void route(CommandPaletteEntry entry) => handleShellCommandPaletteSelected(
      controller: player, entry: entry, onOpenControlCenter: player.events.add,
    );
    route(_commands(['section:audio']).single.entry!);
    route(_commands(['series:no-handler']).single.entry!);
    route(streamPaletteEntries.first);
    expect(player.events, [ControlCenterSection.audio]);
    expect(player.messages, hasLength(2));
  });
}
