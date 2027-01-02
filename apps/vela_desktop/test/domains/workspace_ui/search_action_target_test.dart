import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/enhancement_coordinator.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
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
RecentWatchEntry _recent(String title, {String? locator, String? revision,
    String episode = 'e1', int seconds = 61}) =>
    RecentWatchEntry(
      locator: locator ?? p.absolute('synthetic', '$title.mkv'),
      displayTitle: title, episodeKey: episode, localFileRevision: revision,
      lastPosition: Duration(seconds: seconds), duration: const Duration(seconds: 210),
      lastOpenedAt: _now,
    );

class _Stat extends Fake implements FileStat {
  _Stat([this.type = FileSystemEntityType.file]);
  @override
  final FileSystemEntityType type;
  @override
  int get size => 42;
  @override
  DateTime get modified => DateTime.fromMicrosecondsSinceEpoch(1);
  @override
  DateTime get changed => DateTime.fromMicrosecondsSinceEpoch(2);
}

Future<void> _palette(WidgetTester tester, _Player player, VoidCallback close) async {
  player.mediaVisible = true;
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: CommandPaletteOverlay(
    entries: buildShellCommandPaletteEntries(player),
    onSelected: (entry) => handleShellCommandPaletteSelected(
      controller: player, entry: entry, onOpenControlCenter: player.events.add,
    ),
    onClose: close,
  ))));
  await tester.pumpAndSettle();
}

Finder _tile(String title) => find.ancestor(
  of: find.text('继续观看 · $title'), matching: find.byType(ListTile),
);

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

  testWidgets('playing palette disables missing files for pointer, keyboard and semantics',
      (tester) async {
    final good = _recent('Episode 10', revision: 'size:42:modified:1:changed:2');
    player.recentWatch = [_recent('Record 4094'), _recent('Record 4095'), good];
    var closes = 0;
    await IOOverrides.runZoned(() async {
      await _palette(tester, player, () => closes++);
      final ids = <int>{};
      for (final title in ['Record 4094', 'Record 4095']) {
        final row = _tile(title);
        expect(tester.widget<ListTile>(row).enabled, isFalse);
        expect(find.descendant(of: row, matching: find.text('本地文件不可用')), findsOneWidget);
        final node = tester.getSemantics(row);
        expect(ids.add(node.id), isTrue);
        expect(node, isSemantics(isButton: true, isEnabled: false, hasTapAction: false));
        expect(node.label, allOf(contains(title), contains('本地文件不可用')));
      }
      // The selected row owns a moving GlobalKey. Compare sibling semantics
      // before arrow navigation moves that key and its node to another row.
      for (final title in ['Record 4094', 'Record 4095']) {
        final row = _tile(title);
        expect(tester.widget<ListTile>(row).selected, isTrue);
        await tester.tap(row);
        await tester.tap(row, kind: PointerDeviceKind.mouse);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
        expect((player.events.length, player.messages.length, closes), (0, 0, 0));
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
      }
      expect(tester.widget<ListTile>(_tile('Episode 10')).selected, isTrue);
      expect(tester.getSemantics(_tile('Episode 10')),
          isSemantics(isButton: true, isEnabled: true, hasTapAction: true));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(player.events, [good]);
      expect(closes, 1);
    }, stat: (path) async => path == good.locator ? _Stat() : _Stat(FileSystemEntityType.notFound));
  });

  testWidgets('playing palette preserves selection across reorder and rejects old revisions',
      (tester) async {
    final old = _recent('Original');
    final other = _recent('Other');
    player.recentWatch = [old, other];
    final first = Completer<FileStat>();
    final second = Completer<FileStat>();
    var probes = 0, closes = 0;
    await IOOverrides.runZoned(() async {
      Future<void> render() => _palette(tester, player, () => closes++);
      await render();
      expect(tester.widget<ListTile>(_tile('Original')).enabled, isFalse);
      expect(find.text('正在检查文件'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.tap(_tile('Original'));
      player.recentWatch = [other, _recent('Original')];
      await render();
      expect(tester.widget<ListTile>(_tile('Original')).selected, isTrue);
      expect(probes, 1);
      final replacement = _recent('Replaced', locator: old.locator, revision: 'v2');
      player.recentWatch = [other, replacement];
      await render();
      expect(probes, 2);
      first.complete(_Stat());
      await tester.pump();
      expect(tester.widget<ListTile>(_tile('Replaced')).enabled, isFalse);
      second.complete(_Stat());
      await tester.pumpAndSettle();
      expect(tester.widget<ListTile>(_tile('Replaced')).enabled, isFalse);
      expect(find.text('本地文件不可用'), findsOneWidget);
      expect((player.events.length, closes), (0, 0));
      await tester.tap(_tile('Other'), kind: PointerDeviceKind.mouse);
      expect(player.events, [other]);
      expect(closes, 1);
    }, stat: (path) async {
      if (path == other.locator) return _Stat();
      return ++probes == 1 ? first.future : second.future;
    });
  });

  testWidgets('a mouse press cannot activate another recent after the results reorder',
      (tester) async {
    final missing = _recent('Missing');
    final first = _recent('First');
    final next = _recent('Next');
    player.recentWatch = [missing, first, next];
    var closes = 0;
    await IOOverrides.runZoned(() async {
      await _palette(tester, player, () => closes++);
      final staleTap = tester.widget<ListTile>(_tile('First')).onTap!;
      final mouse = await tester.startGesture(
        tester.getCenter(_tile('First')), kind: PointerDeviceKind.mouse,
      );
      player.recentWatch = [missing, next, first];
      await _palette(tester, player, () => closes++);
      staleTap();
      expect((player.events.length, closes), (0, 0));
      await mouse.up();
      await tester.pump();
      expect(player.events, isNot(contains(next)));
      expect(tester.widget<ListTile>(_tile('Missing')).selected, isTrue);
    }, stat: (path) async =>
        path == missing.locator ? _Stat(FileSystemEntityType.notFound) : _Stat());
  });

  for (final mode in ['moved', 'unchanged', 'progress']) {
    testWidgets('selected recent held for 55 ms with $mode results', (tester) async {
      final a = _recent('A'), b = _recent('B');
      final live = mode == 'progress' ? _recent('A', seconds: 62) : a;
      final moved = mode == 'moved';
      var closes = 0;
      await IOOverrides.runZoned(() async {
        player.recentWatch = [a, b];
        await _palette(tester, player, () => closes++);
        final start = tester.getCenter(_tile('A'));
        expect(tester.widget<ListTile>(_tile('A')).selected, isTrue);
        final mouse = await tester.startGesture(start, kind: PointerDeviceKind.mouse);
        await tester.pump(const Duration(milliseconds: 55));
        player.recentWatch = moved ? [b, live] : [live, b];
        await _palette(tester, player, () => closes++);
        expect(tester.getCenter(_tile(moved ? 'B' : 'A')), start);
        expect(tester.widget<ListTile>(_tile('A')).selected, isTrue);
        await mouse.up();
        await tester.pump();
        if (moved) {
          expect((player.events.length, closes), (0, 0),
              reason: 'A dispatched ${player.events.contains(a)}, B dispatched ${player.events.contains(b)}');
          await tester.tap(_tile('A'), kind: PointerDeviceKind.mouse);
        }
        expect(player.events, [live]);
        expect(closes, 1);
      }, stat: (_) async => _Stat());
    });
  }
  testWidgets('playing palette reports errors without leaking paths and drops late answers',
      (tester) async {
    final broken = _recent('Broken');
    final slow = _recent('Slow');
    player.recentWatch = [broken, slow];
    final delayed = Completer<FileStat>();
    var closes = 0;
    await IOOverrides.runZoned(() async {
      await _palette(tester, player, () => closes++);
      expect(find.text('本地文件不可用'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      await tester.pump(const Duration(seconds: 5));
      expect(tester.widget<ListTile>(_tile('Slow')).enabled, isFalse);
      expect(find.text('正在检查文件'), findsNothing);
      expect(find.text('文件检查超时'), findsOneWidget);
      delayed.complete(_Stat());
      await tester.pump();
      expect(tester.widget<ListTile>(_tile('Slow')).enabled, isFalse);
      final last = _recent('Late');
      player.recentWatch = [last];
      final afterClose = Completer<FileStat>();
      await IOOverrides.runZoned(() async {
        await _palette(tester, player, () => closes++);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        expect(closes, 1);
        await tester.pumpWidget(const SizedBox());
        afterClose.complete(_Stat());
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(player.events, isEmpty);
      }, stat: (_) => afterClose.future);
    }, stat: (path) async {
      if (path == broken.locator) throw FileSystemException('private', path);
      return delayed.future;
    });
  });

  testWidgets('playing palette validates streams and never probes remote or relative locators',
      (tester) async {
    final stream = _recent('Online', locator: 'vela-stream://work/e1');
    player.recentWatch = [
      _recent('Conflict', locator: 'vela-stream://work/e2'),
      stream,
      _recent('Remote', locator: 'https://example.invalid/remote.mkv'),
      _recent('Share', locator: r'\\example.invalid\private\share.mkv'),
      _recent('Relative', locator: 'relative.mkv'),
    ];
    final calls = <String>[];
    var closes = 0;
    await IOOverrides.runZoned(() async {
      await _palette(tester, player, () => closes++);
      expect(calls, isEmpty);
      expect(find.text('在线记录身份不符'), findsOneWidget);
      expect(find.text('远程记录无法直接续播'), findsOneWidget);
      for (final title in ['Conflict', 'Remote', 'Share', 'Relative']) {
        expect(tester.widget<ListTile>(_tile(title)).enabled, isFalse);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(closes, 0);
      await tester.tap(_tile('Online'));
      expect(player.events, [stream]);
      expect(closes, 1);
    }, stat: (path) async {
      calls.add(path);
      return _Stat();
    });
  });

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
