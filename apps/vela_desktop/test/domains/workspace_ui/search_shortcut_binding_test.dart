// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/search_shortcut_binding.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_top_bar.dart';

const _action = ShortcutAction.openCommandPalette;
const _primary = ShortcutChord(usbHidUsage: 0x00070009, ctrl: true);
const _second = ShortcutChord(usbHidUsage: 0x00070041, shift: true);

ShortcutConfig _bind(
  ShortcutConfig config,
  ShortcutChord? chord, {
  bool secondary = false,
  ShortcutAction action = _action,
}) {
  final edit = config.rebind(
    action: action,
    isSecondary: secondary,
    chord: chord,
  );
  expect(edit.accepted, isTrue);
  return edit.config;
}

final class _Config extends ValueNotifier<ShortcutConfig> {
  _Config() : super(ShortcutConfig.defaults);
  bool get listening => hasListeners;
}

_Config _settings() {
  final config = _Config();
  addTearDown(config.dispose);
  return config;
}

Widget _trigger(
  ValueNotifier<ShortcutConfig> config, {
  required VoidCallback? onTap,
  double width = 276,
  double scale = 1,
  VelaSurfaceTheme? theme,
}) => MaterialApp(
  home: Scaffold(
    body: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(
        AppearancePreferences(
          surfaceTheme: theme ?? VelaSurfaceTheme.values.first,
          reduceMotion: true,
        ),
      ),
      child: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: SizedBox(
          width: width,
          height: 30,
          child: VelaFocusableButton(
            label: '搜索',
            onActivate: onTap,
            child: SearchShortcutHint(
              binding: SearchShortcutBinding(config),
              enabled: onTap != null,
              reservedWidth: 90,
              builder: (context, badge) => GestureDetector(
                onTap: onTap,
                behavior: HitTestBehavior.opaque,
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        '搜索',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    ?badge,
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('standalone defaults and host replacement update the top bar without hover tooltip', (
    t,
  ) async {
    final config = _settings();
    config.value = _bind(config.value, _primary);
    await t.binding.setSurfaceSize(const Size(1280, 400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorkspaceTopBar(
            activeTab: WorkspaceTab.home,
            onTabSelected: (_) {},
            onSearchTap: () {},
          ),
        ),
      ),
    );
    expect(find.text('Ctrl+K'), findsOneWidget);
    expect(find.text('Ctrl+F'), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('workspace-top-bar-search-trigger')),
        matching: find.byType(VelaTooltip),
      ),
      findsNothing,
    );
    expect(
      find.ancestor(
        of: find.byKey(const ValueKey('workspace-top-bar-search-trigger')),
        matching: find.byType(VelaTooltip),
      ),
      findsNothing,
    );
    expect(config.value.bindingFor(_action).primary, _primary);
    final topBar = WorkspaceTopBar(
      activeTab: WorkspaceTab.home,
      onTabSelected: (_) {},
      onSearchTap: () {},
    );
    Widget host(_Config source) => MaterialApp(
      home: Scaffold(
        body: SearchShortcutScope(config: source, child: topBar),
      ),
    );
    await t.pumpWidget(host(config));
    expect(find.text('Ctrl+F'), findsOneWidget);
    expect(find.text('Ctrl+K'), findsNothing);
    expect(config.listening, isTrue);
    final second = _settings();
    await t.pumpWidget(host(second));
    expect(config.listening, isFalse);
    expect(second.listening, isTrue);
    expect(find.text('Ctrl+K'), findsOneWidget);
    expect(find.text('Ctrl+F'), findsNothing);
    await t.pumpWidget(_trigger(config, onTap: () {}));
    expect(second.listening, isFalse);
    expect(find.text('Ctrl+K'), findsNothing);
    expect(find.text('Ctrl+F'), findsOneWidget);
  });

  testWidgets('live slots, conflict, unbound pointer and disabled semantics', (
    t,
  ) async {
    final config = _settings();
    var hits = 0;
    String hint() => t.getSemantics(find.bySemanticsLabel('搜索')).hint;
    await t.pumpWidget(_trigger(config, onTap: () => hits++));
    expect(hint(), 'Ctrl+K');
    config.value = _bind(
      _bind(config.value, _primary),
      _second,
      secondary: true,
    );
    await t.pump();
    expect(hint(), 'Ctrl+F 或 Shift+F8');
    expect(find.text('Ctrl+F'), findsOneWidget);
    expect(find.text('Ctrl+K'), findsNothing);
    config.value = _bind(
      config.value,
      _primary,
      action: ShortcutAction.toggleMute,
    );
    await t.pump();
    expect(hint(), 'Shift+F8');
    expect(find.text('Shift+F8'), findsOneWidget);
    config.value = _bind(config.value, null, secondary: true);
    await t.pump();
    expect(hint(), isEmpty);
    expect(find.text('Shift+F8'), findsNothing);
    await t.tap(find.text('搜索'));
    expect(hits, 1);
    config.value = config.value.resetAction(_action);
    await t.pump();
    expect(hint(), 'Ctrl+K');
    await t.pumpWidget(_trigger(config, onTap: null));
    expect(hint(), isEmpty);
    expect(find.text('Ctrl+K'), findsNothing);
    expect(
      t.getSemantics(find.bySemanticsLabel('搜索')),
      isSemantics(isEnabled: false, hasTapAction: false),
    );
    expect(hits, 1);
  }, semanticsEnabled: true);

  testWidgets('narrow and large text never display a partial key sequence', (
    t,
  ) async {
    final config = _settings();
    const long = ShortcutChord(
      usbHidUsage: 0x0007004f,
      ctrl: true,
      alt: true,
      shift: true,
      meta: true,
    );
    config.value = _bind(config.value, long);
    for (final theme in VelaSurfaceTheme.values) {
      await t.pumpWidget(
        _trigger(config, onTap: () {}, width: 86, scale: 2, theme: theme),
      );
      final node = t.getSemantics(find.bySemanticsLabel('搜索'));
      expect(node.hint, long.displayLabel);
      expect(
        t.widget<VelaTooltip>(find.byType(VelaTooltip)).message,
        long.displayLabel,
      );
      expect(find.text(long.displayLabel), findsNothing);
      expect(t.takeException(), isNull);
      await t.pumpWidget(
        _trigger(config, onTap: () {}, width: 520, scale: 1.25, theme: theme),
      );
      final text = t.widget<Text>(find.text(long.displayLabel));
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(surfaceTheme: theme, reduceMotion: true),
      );
      expect(text.style!.color, tokens.textSecondaryColor);
      expect(t.takeException(), isNull);
    }
    final replacement = _settings();
    await t.pumpWidget(_trigger(replacement, onTap: () {}));
    expect(find.text('Ctrl+K'), findsOneWidget);
    expect(config.listening, isFalse);
    await t.pumpWidget(const SizedBox.shrink());
    expect(replacement.listening, isFalse);
  }, semanticsEnabled: true);

  testWidgets('old Ctrl+K and extra modifiers do not refocus the editor', (
    t,
  ) async {
    final config = _settings();
    config.value = _bind(
      _bind(config.value, _primary),
      _second,
      secondary: true,
    );
    final binding = SearchShortcutBinding(config);
    final editor = TextEditingController(text: 'Emby');
    final input = FocusNode(), list = FocusNode();
    addTearDown(editor.dispose);
    addTearDown(input.dispose);
    addTearDown(list.dispose);
    var oldHits = 0, hits = 0, bubbled = 0;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Focus(
            onKeyEvent: (_, event) {
              if (event is KeyDownEvent &&
                  event.logicalKey == LogicalKeyboardKey.keyF) {
                bubbled++;
              }
              return KeyEventResult.ignored;
            },
            child: FocusScope(
              onKeyEvent: (_, event) {
                if (event is KeyDownEvent &&
                    event.logicalKey == LogicalKeyboardKey.keyK &&
                    HardwareKeyboard.instance.isControlPressed) {
                  oldHits++;
                }
                return binding.handle(
                      event,
                      editor: editor.value,
                      inputFocused: input.hasFocus,
                      active: true,
                      focusSearch: () {
                        hits++;
                        input.requestFocus();
                      },
                    ) ??
                    KeyEventResult.ignored;
              },
              child: Column(
                children: [
                  TextField(controller: editor, focusNode: input),
                  Focus(
                    focusNode: list,
                    autofocus: true,
                    child: const Text('搜索结果'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await t.pump();
    expect(list.hasFocus, isTrue);
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyK);
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyK);
    await t.sendKeyEvent(LogicalKeyboardKey.keyF);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(oldHits, 2);
    expect(hits, 0);
    expect(bubbled, 1);
    await t.sendKeyDownEvent(LogicalKeyboardKey.keyF);
    await t.sendKeyRepeatEvent(LogicalKeyboardKey.keyF);
    await t.sendKeyUpEvent(LogicalKeyboardKey.keyF);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pump();
    expect(hits, 1);
    expect(bubbled, 1);
    expect(input.hasFocus, isTrue);
    list.requestFocus();
    await t.pump();
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.f8);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await t.pump();
    expect(hits, 2);
    expect(input.hasFocus, isTrue);
    expect(editor.text, 'Emby');
    expect(t.takeException(), isNull);
  });

  testWidgets('physical layout, no scan code, unbound, held and stale keys', (
    t,
  ) async {
    final config = _settings();
    final binding = SearchShortcutBinding(config);
    var hits = 0;
    KeyEventResult? send(KeyEvent event, {bool active = true}) =>
        binding.handle(
          event,
          editor: TextEditingValue.empty,
          inputFocused: false,
          active: active,
          focusSearch: () => hits++,
        );
    const physical = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.keyK,
      logicalKey: LogicalKeyboardKey.keyQ,
      timeStamp: Duration.zero,
    );
    const fallback = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey(0),
      logicalKey: LogicalKeyboardKey.keyK,
      timeStamp: Duration.zero,
    );
    expect(send(physical), isNull);
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    expect(send(physical), KeyEventResult.handled);
    expect(send(fallback), KeyEventResult.handled);
    expect(send(fallback, active: false), KeyEventResult.handled);
    expect(
      send(
        const KeyRepeatEvent(
          physicalKey: PhysicalKeyboardKey.keyK,
          logicalKey: LogicalKeyboardKey.keyK,
          timeStamp: Duration.zero,
        ),
      ),
      KeyEventResult.handled,
    );
    expect(
      send(
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.keyK,
          logicalKey: LogicalKeyboardKey.keyK,
          timeStamp: Duration.zero,
          synthesized: true,
        ),
      ),
      KeyEventResult.handled,
    );
    expect(
      send(
        const KeyUpEvent(
          physicalKey: PhysicalKeyboardKey.keyK,
          logicalKey: LogicalKeyboardKey.keyK,
          timeStamp: Duration.zero,
        ),
      ),
      isNull,
    );
    expect(
      send(
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.keyK,
          logicalKey: LogicalKeyboardKey.escape,
          timeStamp: Duration.zero,
        ),
      ),
      isNull,
    );
    config.value = _bind(config.value, null);
    expect(send(physical), isNull);
    expect(send(fallback), isNull);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(hits, 2);
  });

  testWidgets(
    'composition and text editing retain the input and prevent leakage',
    (t) async {
      final config = _settings();
      final binding = SearchShortcutBinding(config);
      var hits = 0;
      const composing = TextEditingValue(
        text: '拼音',
        composing: TextRange(start: 0, end: 2),
      );
      const down = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.keyK,
        logicalKey: LogicalKeyboardKey.keyK,
        timeStamp: Duration.zero,
        character: 'k',
      );
      KeyEventResult? send(TextEditingValue editor, {bool editing = true}) =>
          binding.handle(
            down,
            editor: editor,
            inputFocused: editing,
            active: true,
            focusSearch: () => hits++,
          );
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      expect(send(composing), KeyEventResult.skipRemainingHandlers);
      expect(
        send(composing, editing: false),
        KeyEventResult.skipRemainingHandlers,
      );
      expect(send(TextEditingValue.empty), KeyEventResult.handled);
      await t.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      config.value = _bind(
        config.value,
        const ShortcutChord(usbHidUsage: 0x0007000e, ctrl: true, alt: true),
      );
      expect(
        send(TextEditingValue.empty),
        KeyEventResult.skipRemainingHandlers,
      );
      await t.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      config.value = _bind(
        config.value,
        const ShortcutChord(usbHidUsage: 0x0007000e),
      );
      expect(
        send(TextEditingValue.empty),
        KeyEventResult.skipRemainingHandlers,
      );
      expect(hits, 0);
      expect(
        send(TextEditingValue.empty, editing: false),
        KeyEventResult.handled,
      );
      config.value = _bind(
        config.value,
        const ShortcutChord(usbHidUsage: 0x0007002c),
      );
      KeyEventResult? space(bool editing) => binding.handle(
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.space,
          logicalKey: LogicalKeyboardKey.space,
          timeStamp: Duration.zero,
          character: ' ',
        ),
        editor: TextEditingValue.empty,
        inputFocused: editing,
        active: true,
        focusSearch: () => hits++,
      );
      expect(space(true), KeyEventResult.skipRemainingHandlers);
      expect(space(false), isNull);
      expect(hits, 1);
    },
  );
}
