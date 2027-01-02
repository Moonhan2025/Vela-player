import 'dart:collection';
import 'dart:io';
import 'dart:typed_data' show Uint32List;
import 'dart:ui' show ImageByteFormat, PointerDeviceKind;

import 'package:flutter/gestures.dart'
    show PointerScrollEvent, kPrimaryMouseButton, kSecondaryMouseButton;
// Same Material host as WorkspaceLibraryView on the locked Flutter SDK.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' show velaDesktopTheme;
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart'
    show CoverGradientSpec;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_widgets.dart' show ControlCenterOption;
import 'package:vela_desktop/src/ui/home_landing_slot.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_library_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_series_drawer.dart';

import '../../m2_shell_integration_w6_test.dart' show emptyShellFixture;

typedef _Card = WorkspaceSeriesCardModel;

_Card _book(
  int id, {
  String? title,
  BangumiSubjectCandidate? subject,
  bool cover = false,
  SeriesPlaybackState state = SeriesPlaybackState.watching,
}) => _Card(
  canonicalId: 'root-$id',
  discoverySubject: subject,
  title: title ?? 'Book ${id.toString().padLeft(5, '0')}',
  alternateTitles: ['別名 $id'],
  episodeCount: 10,
  hasCover: cover,
  gradientPlaceholder: cover ? CoverGradientSpec.fromTitle(title ?? 'cover-$id') : null,
  action: state == SeriesPlaybackState.watching
      ? const SeriesPlaybackAction.online(state: SeriesPlaybackState.watching)
      : SeriesPlaybackAction.online(state: state),
);

class _Observed extends ListBase<_Card> {
  _Observed(int size) : source = List.generate(size, (i) => _book(i));
  final List<_Card> source;
  int reads = 0;
  @override
  int get length => source.length;
  @override
  set length(int n) => throw UnsupportedError('snapshot');
  @override
  _Card operator [](int i) {
    reads++;
    return source[i];
  }

  @override
  void operator []=(int i, _Card value) => throw UnsupportedError('snapshot');
}

class _Shelf {
  _Shelf(int size, {AppearancePreferences prefs = const AppearancePreferences(reduceMotion: true)})
      : rows = _Observed(size), tokens = VelaVisualTokens.fromPreferences(prefs);
  final _Observed rows;
  final seen = <String>{};
  final played = <_Card>[];
  final opened = <_Card>[];
  ValueChanged<_Card>? review;
  final VelaVisualTokens tokens;
  var filter = WorkspaceLibraryFilter.all;
  var sort = WorkspaceLibrarySort.title;
  var mode = WorkspaceLibraryViewMode.grid;
  Object library = Object();
  int revision = 0;
  bool bound = true;

  Widget app() => MaterialApp(
    home: VelaAppearanceScope(
      tokens: tokens,
      child: Scaffold(body: wall(opened.add)),
    ),
  );

  Widget wall(ValueChanged<_Card> open) => WorkspaceLibraryView(
    catalogBinding: bound
        ? () => ((this, library, revision), rows)
        : null,
    items: WorkspaceLibraryItems(
      rows,
      markVisible: seen.addAll,
      showWarning: false,
      reset: () async {},
      dismiss: () {},
      filter: filter,
      onFilter: (next) => filter = next,
    ),
    hasNetworkSources: false,
    activeFilter: WorkspaceSourceFilter.all,
    onFilterChanged: (_) {},
    sort: sort,
    onSortChanged: (next) => sort = next,
    viewMode: mode,
    onViewModeChanged: (next) => mode = next,
    onPlaySeries: played.add,
    onOpenDrawer: open,
    onPackageReview: review,
  );

  Future<void> show(WidgetTester t) async {
    await t.pumpWidget(app());
    await t.pumpAndSettle();
  }
}

Finder _poster(int id) =>
    find.byKey(ValueKey('workspace-library-poster-root-$id'));

Future<void> _desktop(WidgetTester t) async {
  await t.binding.setSurfaceSize(const Size(1280, 820));
  addTearDown(() => t.binding.setSurfaceSize(null));
}

enum _Entry { mouse, blockOutside, programmatic, noShell }

class _DrawerHost {
  _DrawerHost(this.shelf, {this.entry = _Entry.mouse, this.loaded = true, this.inset = EdgeInsets.zero});
  final _Shelf shelf;
  final EdgeInsets inset;
  final _Entry entry;
  final shell = FocusNode(debugLabel: 'shell');
  bool open = false, loaded, covered = false, onShelf = true;
  int closes = 0, actions = 0;
  late StateSetter change;
  void Function(String phase)? trace;

  void show(_Card item) {
    shelf.opened.add(item);
    trace?.call('open-${item.canonicalId}');
    change(() => open = true);
  }

  Widget app({ThemeData? theme}) => MaterialApp(theme: theme, home: VelaAppearanceScope(
    tokens: shelf.tokens,
    child: Scaffold(backgroundColor: theme == null ? null : shelf.tokens.canvasColor,
        body: Focus(focusNode: shell, child: StatefulBuilder(
      builder: (context, setState) {
        change = setState;
        final item = shelf.opened.lastOrNull;
        final wall = Padding(padding: inset, child: shelf.wall(show));
        return Stack(fit: StackFit.expand, children: [
          if (entry == _Entry.blockOutside)
            Actions(actions: {
              EditableTextTapOutsideIntent: CallbackAction<EditableTextTapOutsideIntent>(
                onInvoke: (intent) { trace?.call('outside'); return null; },
              ),
            }, child: wall)
          else if (onShelf) wall,
          WorkspaceSeriesDrawer(
            isOpen: open,
            closeOnEscape: !covered,
            model: !loaded || item == null ? null : WorkspaceDrawerModel(
              seriesCanonicalId: item.canonicalId, title: item.title, subtitle: 'Episode 1',
              primaryActionLabel: 'Play', primaryAction: item.action,
              episodes: [WorkspaceDrawerEpisodeModel(
                episodeKey: 'e1', title: 'Episode 1', episodeNumber: 1,
              )],
            ),
            onClose: () {
              change(() { closes++; open = false; });
              if (entry != _Entry.noShell) shell.requestFocus();
            },
            onPrimaryPlay: (_) => actions++,
            onPlayEpisode: (_) => actions++,
            onPreferenceChanged: (_) => actions++,
          ),
        ]);
      },
    ))),
  ));
}

bool _drawerFocus() {
  final node = FocusManager.instance.primaryFocus;
  return node != null && [node, ...node.ancestors]
      .any((n) => n.debugLabel == 'workspace-series-drawer-focus');
}

Future<EditableText> _edit(WidgetTester t) async {
  await t.tap(find.byType(TextField), kind: PointerDeviceKind.mouse);
  await t.pump();
  final edit = t.widget<EditableText>(find.byType(EditableText));
  expect(edit.focusNode.hasPrimaryFocus && t.testTextInput.hasAnyClients, isTrue);
  t.testTextInput.enterText('e');
  await t.pumpAndSettle();
  expect(edit.controller.text, 'e');
  await t.sendKeyEvent(LogicalKeyboardKey.backspace);
  await t.pumpAndSettle();
  expect(edit.controller.text, isEmpty);
  return edit;
}

final _windows = TargetPlatformVariant.only(TargetPlatform.windows);

_DrawerHost _wallHost(WidgetTester t, _Shelf shelf) {
  t.view.devicePixelRatio = 2;
  t.view.physicalSize = const Size(2560, 1440);
  addTearDown(t.view.reset);
  final host = _DrawerHost(shelf, inset: const EdgeInsets.only(top: 42, left: 68));
  addTearDown(host.shell.dispose);
  return host;
}

_Shelf _largeShelf(AppearancePreferences prefs) {
  final shelf = _Shelf(4096, prefs: prefs);
  for (var i = 0; i < shelf.rows.length; i++) {
    final title = 'Shelf ${(i ~/ 2).toString().padLeft(4, '0')}';
    shelf.rows.source[i] = _book(i, title: title, cover: true);
  }
  return shelf;
}

Future<(_DrawerHost, ScrollController)> _largeWall(WidgetTester t) async {
  final host = _wallHost(t, _largeShelf(AppearancePreferences.defaults));
  await t.pumpWidget(host.app());
  await t.pumpAndSettle();
  final grid = t.widget<GridView>(find.byType(GridView));
  final layout = grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
  expect(layout.crossAxisCount, 5);
  final stride = layout.mainAxisExtent! + layout.mainAxisSpacing;
  final scroll = grid.controller!;
  scroll.jumpTo(t.getTopLeft(_poster(0)).dy + stride * 2 - 220);
  await t.pumpAndSettle();
  return (host, scroll);
}

String _pose(WidgetTester t, int id) {
  final poster = t.widget<VelaPosterCard>(_poster(id));
  final box = t.renderObject<RenderBox>(_poster(id));
  return '${poster.workKey} ${poster.title} ${box.size.width}x${box.size.height} '
      '${box.getTransformTo(null).storage.toList()}';
}

Future<Uint32List> _wallFrame(WidgetTester t, GlobalKey key) async {
  final box = t.renderObject<RenderRepaintBoundary>(find.byKey(key));
  final frame = await t.runAsync(() async {
    final image = await box.toImage(pixelRatio: 2);
    try {
      expect((image.width, image.height), (2560, 1440));
      final data = (await image.toByteData(format: ImageByteFormat.rawStraightRgba))!;
      return data.buffer.asUint32List(data.offsetInBytes, data.lengthInBytes ~/ 4);
    } finally {
      image.dispose();
    }
  });
  expect(frame!.length, 2560 * 1440);
  return frame;
}

int _changedPixels(Uint32List a, Uint32List b) {
  var changed = 0;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) changed++;
  }
  return changed;
}

Finder get _wallBar => find.descendant(
  of: find.byType(WorkspaceLibraryView),
  matching: find.byWidgetPredicate(
    (w) => w is CustomPaint && w.foregroundPainter is ScrollbarPainter,
  ),
);

const _onThumb = Offset(1206, 26);
const _overGrid = Offset(432, 412.5);

bool _thumbHit(WidgetTester t) {
  final painter = t.widget<CustomPaint>(_wallBar).foregroundPainter! as ScrollbarPainter;
  return painter.hitTestOnlyThumbInteractive(_onThumb, PointerDeviceKind.mouse);
}

void _wheel(WidgetTester t, double delta) {
  t.binding.handlePointerEvent(PointerScrollEvent(
    position: _overGrid, kind: PointerDeviceKind.mouse, scrollDelta: Offset(0, delta),
  ));
}

void main() {
  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('wall thumb preserves both whole frames and drags in ${theme.name}', (t) async {
      final shelf = _largeShelf(AppearancePreferences(surfaceTheme: theme))
        ..review = (_) => fail('unexpected review');
      final host = _wallHost(t, shelf);
      final key = GlobalKey();
      await t.pumpWidget(RepaintBoundary(key: key, child: host.app(theme: velaDesktopTheme())));
      final scroll = t.widget<GridView>(find.byType(GridView)).controller!;
      final start = t.binding.clock.now();
      Future<void> until(int ms) async {
        final target = start.add(Duration(milliseconds: ms));
        while (t.binding.clock.now().isBefore(target)) {
          await t.pump(const Duration(milliseconds: 10));
        }
        expect(t.binding.clock.now(), target);
      }

      const origin = Offset(12, 20);
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
      await mouse.addPointer(location: origin);
      // 180 ms hover, six wheel ticks 90 ms apart, leave, then observe at 660 ms.
      Future<void> roll(int from, double delta) async {
        await mouse.moveTo(_overGrid);
        for (var i = 0; i < 6; i++) {
          await until(from + 180 + i * 90);
          _wheel(t, delta);
          await t.pump();
        }
        await until(from + 720);
        await mouse.moveTo(origin);
        await until(from + 1380);
        expect(scroll.position.isScrollingNotifier.value, isFalse);
      }

      await until(1000);
      final initial = await _wallFrame(t, key);
      final top = _pose(t, 0);
      await roll(1000, 133);
      expect(scroll.offset, 798);
      final down = await _wallFrame(t, key);
      final pose = _pose(t, 10);
      await mouse.down(const Offset(192.5, 355));
      await mouse.up();
      await mouse.moveTo(origin);
      await t.pump();
      await until(3280);
      expect(_drawerFocus(), isTrue);
      expect(shelf.opened.single, same(shelf.rows.source[10]));
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      await until(4380);
      expect(host.closes, 1);
      expect(_drawerFocus(), isFalse);
      expect(_pose(t, 10), pose);
      expect(scroll.offset, 798);
      final returned = _changedPixels(down, await _wallFrame(t, key));
      await roll(4380, -133);
      expect(scroll.offset, 0);
      expect(_pose(t, 0), top);
      final reversed = _changedPixels(initial, await _wallFrame(t, key));
      await until(7360);
      final idle = _changedPixels(initial, await _wallFrame(t, key));
      expect((returned, reversed, idle), (0, 0, 0), reason: 'changed pixels on return, reverse, idle');

      expect(_thumbHit(t), isTrue);
      final point = t.getTopLeft(_wallBar) + _onThumb;
      await mouse.removePointer();
      final drag = await t.startGesture(point, kind: PointerDeviceKind.mouse);
      await t.pump();
      await drag.moveBy(const Offset(0, 24));
      await t.pump(const Duration(milliseconds: 25));
      await drag.moveBy(const Offset(0, 40));
      await t.pump(const Duration(milliseconds: 25));
      await drag.up();
      await t.pumpAndSettle();
      expect(scroll.offset, greaterThan(0));
      expect(shelf.played, isEmpty);
      expect(shelf.opened, hasLength(1));
      expect(host.actions, 0);
    }, variant: _windows);

    testWidgets('wall thumb is inert without overflow in ${theme.name}', (t) async {
      final shelf = _Shelf(1, prefs: AppearancePreferences(surfaceTheme: theme));
      final host = _wallHost(t, shelf);
      await t.pumpWidget(host.app(theme: velaDesktopTheme()));
      await t.pumpAndSettle();
      final scroll = t.widget<GridView>(find.byType(GridView)).controller!;
      expect(scroll.position.maxScrollExtent, 0);
      expect(_thumbHit(t), isFalse);
      _wheel(t, 133);
      await t.pumpAndSettle();
      expect(scroll.offset, 0);
      expect(_thumbHit(t), isFalse);
    }, variant: _windows);
  }

  testWidgets('wall thumb override preserves the theme and stays inside desktop grids', (t) async {
    await _desktop(t);
    final shelf = _Shelf(80);
    const base = ScrollbarThemeData(
      thumbColor: WidgetStatePropertyAll(Colors.teal),
      thickness: WidgetStatePropertyAll(9),
    );
    final theme = velaDesktopTheme().copyWith(scrollbarTheme: base);
    final host = _DrawerHost(shelf);
    addTearDown(host.shell.dispose);
    await t.pumpWidget(host.app(theme: theme));
    await t.pumpAndSettle();
    final desktop = TargetPlatformVariant.desktop().values.contains(theme.platform);
    final grid = t.element(find.byType(GridView));
    expect(ScrollbarTheme.of(grid), desktop
        ? base.copyWith(thumbVisibility: const WidgetStatePropertyAll(true))
        : base);
    expect(ScrollbarTheme.of(t.element(find.byType(TextField))), base);
    host.change(() => shelf.mode = WorkspaceLibraryViewMode.list);
    await t.pumpAndSettle();
    expect(ScrollbarTheme.of(t.element(find.byType(ListView))), base);
  }, variant: TargetPlatformVariant.all());

  testWidgets('two right clicks on a scrolled shelf preserve both transforms', (t) async {
    final (host, scroll) = await _largeWall(t);
    final first = _pose(t, 10), fourth = _pose(t, 13);
    var moves = 0;
    scroll.addListener(() => moves++);
    const point = Offset(205, 310);
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await mouse.addPointer();
    await mouse.moveTo(point);
    await t.pumpAndSettle();
    expect(t.getRect(_poster(10)).contains(point), isTrue);
    for (var i = 1; i <= 2; i++) {
      await mouse.down(point);
      await t.pump();
      await mouse.up();
      await t.pumpAndSettle();
      expect(host.shelf.opened, List.filled(i, host.shelf.rows.source[10]));
      expect(_drawerFocus(), isTrue);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(host.closes, i);
      expect(t.testTextInput.hasAnyClients, isFalse);
      expect(_pose(t, 10), first);
      expect(_pose(t, 13), fourth);
      expect(scroll.position.isScrollingNotifier.value, isFalse);
      expect(moves, 0);
    }
    await mouse.removePointer();
  }, variant: _windows);

  for (final entry in _Entry.values) {
    for (final timing in ['split', 'same', 'delayed']) {
      testWidgets('drawer search $entry $timing', (t) async {
        await _desktop(t);
        final shelf = _Shelf(4096);
        final host = _DrawerHost(shelf, entry: entry, loaded: timing != 'delayed');
        addTearDown(host.shell.dispose);
        await t.pumpWidget(host.app());
        await t.pumpAndSettle();
        final edit = await _edit(t);
        final node = edit.focusNode;
        final selection = edit.controller.selection;
        final input = t.testTextInput;
        void trace(String phase) {
          final primary = FocusManager.instance.primaryFocus;
          debugPrint('$entry $timing $phase primary=${primary?.debugLabel ?? primary.runtimeType} '
              'edit=${node.hasPrimaryFocus} drawer=${_drawerFocus()} client=${input.hasAnyClients} '
              'selection=${edit.controller.selection} opened=${shelf.opened.length} closed=${host.closes}');
        }
        host.trace = trace;
        void changed() => trace('focus');
        FocusManager.instance.addListener(changed);
        addTearDown(() => FocusManager.instance.removeListener(changed));
        trace('before');
        final item = shelf.rows.source[5];
        if (entry == _Entry.programmatic) {
          host.show(item);
        } else {
          final mouse = await t.startGesture(t.getCenter(_poster(5)),
              kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
          trace('down');
          if (timing != 'same') await t.pump();
          trace('beforeUp');
          await mouse.up();
          trace('up');
        }
        expect(shelf.opened.single, same(item));
        if (!host.loaded) {
          await t.pump();
          trace('loading');
          host.change(() => host.loaded = true);
        }
        await t.pump();
        trace('model');
        await t.pump();
        trace('next');
        await t.pumpAndSettle();
        trace('preEsc');
        expect(_drawerFocus(), isTrue);
        expect(input.hasAnyClients || node.hasFocus, isFalse);
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        trace('esc');
        await t.pump();
        trace('closed');
        await t.pumpAndSettle();
        trace('settled');
        expect(host.closes, 1);
        expect(t.widget<EditableText>(find.byType(EditableText)).focusNode, same(node));
        expect(node.hasPrimaryFocus, isTrue);
        expect(input.hasAnyClients, isTrue);
        expect(edit.controller.selection, selection);
        input.enterText('e');
        await t.pumpAndSettle();
        expect(find.text('e'), findsOneWidget);
        expect(edit.controller.selection, const TextSelection.collapsed(offset: 1));
        expect(shelf.played, isEmpty);
        expect(host.actions, 0);
      }, variant: _windows);
    }
  }
  for (final theme in VelaSurfaceTheme.values) {
    for (final mode in WorkspaceLibraryViewMode.values) {
      testWidgets('drawer keeps partial search selection twice $mode $theme', (t) async {
        await _desktop(t);
        final shelf = _Shelf(32, prefs: AppearancePreferences(surfaceTheme: theme))..mode = mode;
        final host = _DrawerHost(shelf);
        addTearDown(host.shell.dispose);
        await t.pumpWidget(host.app());
        await t.pumpAndSettle();
        final edit = await _edit(t);
        const query = TextEditingValue(
          text: 'Book', selection: TextSelection(baseOffset: 1, extentOffset: 3),
        );
        t.testTextInput.updateEditingValue(query);
        await t.pumpAndSettle();
        expect(edit.controller.value, query);
        final target = mode == WorkspaceLibraryViewMode.list
            ? find.byKey(const ValueKey('workspace-library-row-root-0')) : _poster(0);
        for (var n = 1; n <= 2; n++) {
          final mouse = await t.startGesture(t.getCenter(target),
              kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
          await t.pump();
          await mouse.up();
          await t.pumpAndSettle();
          expect(shelf.opened, List.filled(n, shelf.rows.source.first));
          expect(_drawerFocus(), isTrue);
          expect(t.testTextInput.hasAnyClients, isFalse);
          await t.sendKeyEvent(LogicalKeyboardKey.escape);
          await t.pumpAndSettle();
          expect(host.closes, n);
          expect(edit.focusNode.hasPrimaryFocus && t.testTextInput.hasAnyClients, isTrue);
          expect(edit.controller.value, query);
          expect(t.widget<EditableText>(find.byType(EditableText)).selectAllOnFocus, isTrue);
        }
        t.testTextInput.updateEditingValue(const TextEditingValue(
          text: 'Bek', selection: TextSelection.collapsed(offset: 2),
        ));
        await t.pumpAndSettle();
        expect(find.text('Bek'), findsOneWidget);
        const composing = TextEditingValue(
          text: '番', selection: TextSelection.collapsed(offset: 1),
          composing: TextRange(start: 0, end: 1),
        );
        t.testTextInput.updateEditingValue(composing);
        await t.pump();
        expect(edit.controller.value, composing);
        expect(shelf.played, isEmpty);
        expect(host.actions, 0);
      }, variant: _windows);
    }
  }

  testWidgets('loading yields to a covering layer and cannot return to a removed search', (t) async {
    await _desktop(t);
    final host = _DrawerHost(_Shelf(32), loaded: false);
    addTearDown(host.shell.dispose);
    await t.pumpWidget(host.app());
    await t.pumpAndSettle();
    await _edit(t);
    final mouse = await t.startGesture(t.getCenter(_poster(0)),
        kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await mouse.up();
    await t.pump();
    host.change(() { host.covered = true; host.loaded = true; });
    host.shell.requestFocus();
    await t.pumpAndSettle();
    expect(host.shell.hasPrimaryFocus && !_drawerFocus(), isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(host.closes, 0);
    host.change(() { host.covered = false; host.onShelf = false; });
    await t.pumpAndSettle();
    expect(_drawerFocus(), isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(host.closes, 1);
    expect(t.testTextInput.hasAnyClients, isFalse);
    expect(host.actions, 0);
  }, variant: _windows);

  for (final kind in ['blank', 'primary', 'cancel', 'drag', 'stale', 'retire', 'online']) {
    testWidgets('outside search keeps platform handling for $kind', (t) async {
      await _desktop(t);
      final shelf = _Shelf(32);
      if (kind == 'online') {
        shelf.rows.source[0] = _book(0,
          subject: const BangumiSubjectCandidate(id: 1, name: 'Book', nameCn: 'Book'));
      }
      await shelf.show(t);
      final edit = await _edit(t);
      if (kind == 'stale') shelf.revision++;
      final target = t.getCenter(_poster(0));
      final mouse = await t.startGesture(kind == 'blank' ? Offset(8, target.dy) : target,
          kind: PointerDeviceKind.mouse, buttons: kind == 'primary' ? kPrimaryMouseButton : kSecondaryMouseButton);
      await t.pump();
      if (kind == 'retire') shelf.revision++;
      if (kind == 'drag') await mouse.moveBy(const Offset(96, 96));
      if (kind == 'cancel') {
        await mouse.cancel();
      } else {
        await mouse.up();
      }
      await t.pumpAndSettle();
      expect(edit.focusNode.hasFocus || t.testTextInput.hasAnyClients, isFalse);
      expect(shelf.played.length, kind == 'primary' ? 1 : 0);
      expect(shelf.opened.length, kind == 'online' ? 1 : 0);
    }, variant: _windows);
  }

  testWidgets('Escape dismisses an action menu without invoking an action', (t) async {
    await t.pumpWidget(MaterialApp(home: VelaAppearanceScope(tokens: _Shelf(0).tokens,
      child: Scaffold(body: WorkspaceOptionMenu<String>(label: 'Actions',
        items: const [ControlCenterOption('delete', 'Remove')],
        onChanged: (value) => fail('Unexpected action $value'))))));
    await t.tap(find.byType(IconButton), kind: PointerDeviceKind.mouse);
    await t.pumpAndSettle();
    expect(find.byType(MenuItemButton), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(find.byType(MenuItemButton), findsNothing);
  });

  for (final order in [true, false]) {
    testWidgets('Escape closes the library ${order ? "sort" : "filter"} menu before typing', (t) async {
      await _desktop(t);
      final shelf = _Shelf(32);
      await shelf.show(t);
      final menu = order
          ? find.byType(WorkspaceOptionMenu<WorkspaceLibrarySort>)
          : find.byType(WorkspaceOptionMenu<WorkspaceLibraryFilter>);
      await t.tap(find.descendant(of: menu, matching: find.byType(OutlinedButton)));
      await t.pumpAndSettle();
      expect(find.byType(MenuItemButton), findsWidgets);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(find.byType(MenuItemButton), findsNothing);
      expect(shelf.sort, WorkspaceLibrarySort.title);
      expect(shelf.filter, WorkspaceLibraryFilter.all);
      final field = find.byType(TextField);
      await t.tap(field);
      await t.pump();
      expect(t.testTextInput.isVisible, isTrue);
      t.testTextInput.enterText('10');
      await t.pumpAndSettle();
      expect(_poster(10), findsOneWidget);
      expect(_poster(11), findsNothing);
      expect(shelf.played, isEmpty);
    });
  }

  testWidgets('full wall scans the complete snapshot once on cover backfill', (t) async {
    await _desktop(t);
    final shelf = _Shelf(4096);
    await shelf.show(t);
    final first = shelf.rows.reads;
    final previous = t.widget<VelaPosterCard>(_poster(1));
    final changed = t.widget<VelaPosterCard>(_poster(0));
    shelf.rows.reads = 0;
    shelf.rows.source[0] = _book(0, cover: true);
    shelf.rows.source.last = _book(4095, cover: true);
    await shelf.show(t);
    final reads = shelf.rows.reads;
    final updated = t.widget<VelaPosterCard>(_poster(0));
    final retained = identical(t.widget<VelaPosterCard>(_poster(1)), previous);
    debugPrint(
      'VH wall n=4096 initial=$first update=$reads '
      'unaffectedPosterReused=$retained',
    );
    expect(updated, isNot(same(changed)));
    expect(
      updated.gradientPlaceholder,
      same(shelf.rows.source[0].gradientPlaceholder),
    );
    expect(shelf.seen, containsAll(['root-0', 'root-1']));
    expect(reads, 4096);
    expect(retained, isTrue);
    await t.tap(_poster(1));
    expect(shelf.played.single, same(shelf.rows.source[1]));
  });

  testWidgets('displaced poster callbacks cannot act on a replaced work', (t) async {
    await _desktop(t);
    final shelf = _Shelf(40);
    await shelf.show(t);
    final old = t.widget<VelaPosterCard>(_poster(0));
    shelf.rows.source[0] = _book(
      0,
      title: 'Another season',
      state: SeriesPlaybackState.completed,
    );
    await shelf.show(t);
    old.onTap();
    expect(old.onMorePressed, isNull);
    old.onSecondaryTapUp!(TapUpDetails(kind: PointerDeviceKind.mouse));
    debugPrint(
      'VH stale callback plays=${shelf.played.length} '
      'opens=${shelf.opened.length}',
    );
    expect(shelf.played, isEmpty);
    expect(shelf.opened, isEmpty);
    await t.tap(_poster(0));
    expect(shelf.opened.single, same(shelf.rows.source[0]));
  });

  testWidgets(
    'detail return follows the visible work after an earlier item moves',
    (t) async {
      await _desktop(t);
      final shelf = _Shelf(240);
      await shelf.show(t);
      final grid = t.widget<GridView>(find.byType(GridView));
      final layout =
          grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
      final stride = layout.mainAxisExtent! + layout.mainAxisSpacing;
      final id = layout.crossAxisCount * 5;
      grid.controller!.jumpTo(4 + stride * 5 + 12);
      await t.pumpAndSettle();
      final top = t.getTopLeft(_poster(id)).dy;
      await t.tap(_poster(id));
      expect(shelf.played.single, same(shelf.rows.source[id]));
      shelf.rows.source[0] = _book(0, title: 'ZZZ');
      await shelf.show(t);
      final after = t.getTopLeft(_poster(id)).dy;
      debugPrint('VH detail return grid id=$id top=$top after=$after');
      expect(after, closeTo(top, .1));
      await t.tap(_poster(id));
      expect(shelf.played.last, same(shelf.rows.source[id]));
    },
  );

  testWidgets(
    'mixed hidden and visible covers preserve search, filter and current action',
    (t) async {
      await _desktop(t);
      final shelf = _Shelf(300)..filter = WorkspaceLibraryFilter.noCoverOnly;
      await shelf.show(t);
      await t.enterText(find.byType(TextField), '別名 29');
      await t.pumpAndSettle();
      expect(find.text('11 / 300'), findsOneWidget);
      shelf.rows.source[29] = _book(29, cover: true);
      shelf.rows.source[295] = _book(295, cover: true);
      shelf.rows.source[3] = _book(3, cover: true);
      await shelf.show(t);
      expect(find.text('9 / 300'), findsOneWidget);
      expect(_poster(29), findsNothing);
      shelf.filter = WorkspaceLibraryFilter.all;
      shelf.sort = WorkspaceLibrarySort.recentlyAdded;
      await shelf.show(t);
      expect(find.text('11 / 300'), findsOneWidget);
      await t.tap(_poster(29));
      expect(shelf.played.single, same(shelf.rows.source[29]));
    },
  );

  testWidgets(
    'live provider, library and revision must agree before dispatch',
    (t) async {
      await _desktop(t);
      final shelf = _Shelf(40);
      await shelf.show(t);
      VelaPosterCard current() => t.widget<VelaPosterCard>(_poster(1));
      final first = current();
      await shelf.show(t);
      expect(current(), same(first));
      shelf.library = Object();
      first.onTap();
      await shelf.show(t);
      expect(first.onMorePressed, isNull);
      final rebound = current();
      expect(rebound, isNot(same(first)));
      shelf.revision++;
      rebound.onTap();
      await shelf.show(t);
      final revised = current();
      expect(revised, isNot(same(rebound)));
      shelf.rows.source[1] = _book(1, title: 'Book 00001 new');
      revised.onTap();
      expect(shelf.opened, isEmpty);
      expect(shelf.played, isEmpty);
      await shelf.show(t);
      await t.tap(_poster(1));
      expect(shelf.played.single, same(shelf.rows.source[1]));
      shelf.bound = false;
      await shelf.show(t);
      final unknown = current();
      await shelf.show(t);
      expect(current(), isNot(same(unknown)));
      unknown.onTap();
      expect(shelf.played, hasLength(1));
    },
  );

  testWidgets('package selection rejects retired work and admits the new one', (t) async {
    await _desktop(t);
    final selected = <_Card>[];
    final shelf = _Shelf(4)..review = selected.add;
    final open = find.byKey(const ValueKey('workspace-library-package-review'));
    final pick = find.byKey(
      const ValueKey('workspace-library-package-pick-root-0'),
    );
    await shelf.show(t);
    await t.tap(open);
    await t.pumpAndSettle();
    shelf.rows.source[0] = _book(0, title: 'Book 00000 new');
    await shelf.show(t);
    await t.tap(pick);
    await t.pumpAndSettle();
    expect(selected, isEmpty);
    await t.tap(open);
    await t.pumpAndSettle();
    await t.tap(pick);
    await t.pumpAndSettle();
    expect(selected.single, same(shelf.rows.source[0]));
  });

  testWidgets(
    'HomeLandingSlot publishes the actual shell and catalog identity',
    (t) async {
      await _desktop(t);
      final dir = Directory.systemTemp.createTempSync('library-owner-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = AppearanceStore(directory: dir);
      final prefs = ValueNotifier(AppearancePreferences.defaults);
      final thumbs = ValueNotifier(<String, File>{});
      for (final close in [store.dispose, prefs.dispose, thumbs.dispose]) {
        addTearDown(close);
      }
      Future<WorkspaceShellCoordinator> shell(String name) async {
        final fixture = emptyShellFixture(dir.createTempSync(name));
        addTearDown(fixture.controller.dispose);
        await fixture.seed();
        final ws = WorkspaceShellCoordinator(
          controller: fixture.controller,
          appearanceStore: store,
          allowFrameExtraction: false,
          allowRemoteCoverFetch: false,
          onlineDiscoveryHeroLoader: () async => [],
        );
        addTearDown(ws.dispose);
        await ws.refresh();
        ws.selectTab(WorkspaceTab.library);
        return ws;
      }

      final a = await shell('first-'), b = await shell('second-');
      final alternate = WorkspaceShellCoordinator(
        controller: a.controller,
        appearanceStore: store,
        allowFrameExtraction: false,
        allowRemoteCoverFetch: false,
        onlineDiscoveryHeroLoader: () async => [],
      );
      addTearDown(alternate.dispose);
      await alternate.refresh();
      alternate.selectTab(WorkspaceTab.library);
      final brand = GlobalKey();
      Future<void> mount(WorkspaceShellCoordinator ws) async {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: HomeLandingSlot(
                controller: ws.controller,
                workspaceCoordinator: ws,
                appearance: prefs,
                thumbnails: thumbs,
                brandMarkKey: brand,
                hideBrandMark: false,
                onOpenControlCenter: () {},
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        final view = t.widget<WorkspaceLibraryView>(
          find.byType(WorkspaceLibraryView),
        );
        final (identity, live) = view.catalogBinding!();
        expect(identity.$1, same(ws));
        expect(identity.$2, same(ws.controller.workspaceLibrary));
        expect(
          identity.$3,
          ws.controller.workspaceLibrary.catalogRevisionListenable.value,
        );
        expect(live, orderedEquals(view.items));
        expect(live.length, greaterThanOrEqualTo(2));
      }

      final key = find.byKey(
        const ValueKey('workspace-library-poster-s-watching'),
      );
      await mount(a);
      final first = t.widget<VelaPosterCard>(key);
      final state = t.state(find.byType(WorkspaceLibraryView));
      await mount(a);
      expect(t.widget<VelaPosterCard>(key), same(first));
      // The stage is keyed by controller. A different shell under that
      // controller must leave the wall mounted and retire its old callbacks.
      await mount(alternate);
      expect(t.state(find.byType(WorkspaceLibraryView)), same(state));
      expect(t.widget<VelaPosterCard>(key), isNot(same(first)));
      first.onTap();
      await t.pumpAndSettle();
      expect(a.isDrawerOpen || alternate.isDrawerOpen, isFalse);
      final second = t.widget<VelaPosterCard>(key);
      await mount(b);
      expect(state.mounted, isFalse);
      expect(t.widget<VelaPosterCard>(key), isNot(same(second)));
      second.onTap();
      await t.pumpAndSettle();
      expect(alternate.isDrawerOpen || b.isDrawerOpen, isFalse);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'list return follows the selected row and yields to later scrolling',
    (t) async {
      await _desktop(t);
      final shelf = _Shelf(200)..mode = WorkspaceLibraryViewMode.list;
      await shelf.show(t);
      Finder row(int id) =>
          find.byKey(ValueKey('workspace-library-row-root-$id'));
      final list = t.widget<ListView>(find.byType(ListView));
      final scroll = list.controller!;
      final stride = t.getTopLeft(row(1)).dy - t.getTopLeft(row(0)).dy;
      scroll.jumpTo(4 + stride * 12 + 8);
      await t.pumpAndSettle();
      final top = t.getTopLeft(row(12)).dy;
      await t.tap(row(12));
      shelf.rows.source[0] = _book(0, title: 'ZZZ');
      await shelf.show(t);
      expect(t.getTopLeft(row(12)).dy, closeTo(top, .1));
      await t.tap(row(12));
      scroll.jumpTo(0);
      await t.pumpAndSettle();
      shelf.rows.source[0] = _book(0);
      await shelf.show(t);
      expect(scroll.offset, 0);
      expect(shelf.played, [shelf.rows.source[12], shelf.rows.source[12]]);
    },
  );
}
