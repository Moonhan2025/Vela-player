// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart' show VelaPlayerController;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/motion/vela_smooth_wheel_scroll.dart';

import '../../control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;

final _mark = find.byKey(const ValueKey('control-center-search-highlight'));
Finder _nav(String name) => find.byKey(ValueKey('control-center-nav-$name'));
ScrollController _scroll(WidgetTester tester) =>
    tester.widget<VelaSmoothWheelScroll>(find.byType(VelaSmoothWheelScroll)).controller;

void main() {
  late VelaPlayerController player;
  late ValueNotifier<EnhancementStatus> status;
  final consumed = <int>[];
  setUp(() {
    player = createControlCenterTestController();
    status = ValueNotifier(testEnhancementStatus());
    consumed.clear();
    addTearDown(player.dispose);
    addTearDown(status.dispose);
  });

  Future<void> show(WidgetTester tester, {SettingsMatch? match, int serial = 0}) =>
      tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ControlCenterOverlay(
            controller: player,
            enhancementStatus: status,
            settingsRequest: match == null ? null : (match: match, serial: serial),
            onSettingsConsumed: consumed.add,
            onClose: () {},
            onImportRuntime: () async {},
            onRemoveRuntime: () async {},
            onSetEnhancementEnabled: (_) async {},
            onSelectEnhancementPreset: (_) async {},
            onRefreshPreflight: () async {},
          ),
        ),
      ));

  testWidgets('split shell preserves the 680 reading width and 3/5/3/2 rail', (tester) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final (width, rail, body) in [
      (1280.0, 180, 680), (954.0, 180, 680), (952.0, 180, 679),
      (760.0, 180, 487), (759.0, 136, 530), (680.0, 136, 451),
    ]) {
      await tester.binding.setSurfaceSize(Size(width, 800));
      await show(tester);
      await tester.pumpAndSettle();
      final nav = find.byType(ControlCenterSearchBar);
      expect(tester.getSize(nav).width, rail);
      expect(tester.getSize(find.byType(ControlCenterGroupedCard).first).width, body);
      final tokens = VelaAppearanceScope.of(tester.element(nav));
      final rim = find.ancestor(
        of: nav,
        matching: find.byWidgetPredicate((w) => w is DecoratedBox &&
            w.position == DecorationPosition.foreground &&
            w.decoration is BoxDecoration &&
            (w.decoration as BoxDecoration).border == tokens.overlayBorder),
      );
      expect(tester.getSize(rim), Size((width - 32).clamp(0, 1040).toDouble(), 720));
      final lines = find.descendant(of: nav, matching: find.byType(Divider));
      expect(lines, findsNWidgets(4));
      for (final (i, start) in [3, 8, 11].indexed) {
        final name = ControlCenterSection.values[start].name;
        expect(tester.getCenter(lines.at(i + 1)).dy, tester.getCenter(_nav(name)).dy - 18);
      }
      expect(ControlCenterSection.values, hasLength(13));
      for (final section in ControlCenterSection.values) {
        final item = tester.widget<Semantics>(_nav(section.name));
        expect(item.properties.selected, section == ControlCenterSection.playback);
      }
    }
  });

  testWidgets('manual section return restores only its own scroll offset', (tester) async {
    await show(tester);
    await tester.pumpAndSettle();
    await tester.tap(_nav('audio'));
    await tester.pumpAndSettle();
    final offset = _scroll(tester).position.maxScrollExtent / 2;
    expect(offset, greaterThan(0));
    _scroll(tester).jumpTo(offset);
    await tester.pump();
    await tester.tap(_nav('video'));
    await tester.pumpAndSettle();
    expect(_scroll(tester).offset, 0);
    await tester.tap(_nav('audio'));
    await tester.pumpAndSettle();
    expect(_scroll(tester).offset, offset);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'control-center-overlay');
  });

  testWidgets('local alias reports the real hidden parent and keeps the rail active',
      (tester) async {
    await show(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('搜索设置'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('control-center-search')), '减少动态效果');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(player.activeToast?.title, contains('需先开启低内存模式'));
    expect(tester.getRect(_mark).contains(tester.getCenter(find.text('低内存模式'))), isTrue);
    expect(tester.widget<Semantics>(_nav('startup')).properties.selected, isTrue);
    expect(consumed, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  final volume = searchControlCenter('音量上限').first;
  final missing = (section: ControlCenterSection.audio, target: 'missing', fallback: '增益与声道');

  testWidgets('fresh serial locates the same row twice without replay on rebuild or ack',
      (tester) async {
    await show(tester, match: volume, serial: 7);
    await tester.pumpAndSettle();
    expect(consumed, [7]);
    await show(tester);
    expect(tester.getRect(_mark).contains(tester.getCenter(find.text('音量上限'))), isTrue);
    final scroll = _scroll(tester);
    expect(scroll.offset, greaterThan(0));
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    expect(_mark, findsNothing);
    for (final serial in [7, 6]) {
      await show(tester, match: volume, serial: serial);
      await tester.pumpAndSettle();
      expect(scroll.offset, 0);
      expect(consumed, [7]);
      expect(_mark, findsNothing);
    }
    await show(tester, match: volume, serial: 8);
    await tester.pumpAndSettle();
    expect(consumed, [7, 8]);
    expect(scroll.offset, greaterThan(0));
    expect(tester.getRect(_mark).contains(tester.getCenter(find.text('音量上限'))), isTrue);
    await tester.pump(const Duration(seconds: 2));
    expect(_mark, findsNothing);
  });

  testWidgets('section-only request acknowledges once without highlighting a row',
      (tester) async {
    final audio = searchControlCenter('音频').first;
    expect(audio.fallback, isNull);
    await show(tester, match: audio, serial: 1);
    await tester.pumpAndSettle();
    expect(consumed, [1]);
    expect(find.byType(AudioSettingsPane), findsOneWidget);
    expect(_mark, findsNothing);
    await show(tester, match: audio, serial: 1);
    await tester.pump(const Duration(seconds: 3));
    expect(consumed, [1]);
  });

  testWidgets('deadline reports the reachable group once and preserves feedback',
      (tester) async {
    await show(tester, match: missing, serial: 2);
    await tester.pump(const Duration(milliseconds: 1999));
    expect(consumed, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    expect(consumed, [2]);
    expect(player.activeToast?.title, contains('增益与声道'));
    final id = player.activeToast!.id;
    await show(tester, match: missing, serial: 2);
    await tester.pump(const Duration(seconds: 3));
    expect(consumed, [2]);
    expect(player.activeToast?.id, id);
  });

  testWidgets('replacing, cancelling and closing drop stale completions after reopen',
      (tester) async {
    await show(tester, match: missing, serial: 1);
    await show(tester, match: volume, serial: 2);
    await tester.pumpAndSettle();
    expect(consumed, [2]);
    await show(tester, match: missing, serial: 3);
    await show(tester);
    await tester.pump(const Duration(seconds: 3));
    expect(consumed, [2]);
    expect(_mark, findsNothing);
    await show(tester, match: missing, serial: 4);
    await show(tester, match: searchControlCenter('硬解').first, serial: 5);
    await tester.pumpAndSettle();
    expect(consumed, [2, 5]);
    expect(tester.getRect(_mark).contains(tester.getCenter(find.text('硬件解码'))), isTrue);
    await show(tester, match: missing, serial: 6);
    await tester.pumpWidget(const SizedBox.shrink());
    await show(tester, match: volume, serial: 7);
    await tester.pumpAndSettle();
    expect(consumed, [2, 5, 7]);
    await tester.pump(const Duration(seconds: 3));
    expect(consumed, [2, 5, 7]);
    expect(player.activeToast?.title, isNot(contains('missing')));
    expect(_mark, findsNothing);
  });
}
