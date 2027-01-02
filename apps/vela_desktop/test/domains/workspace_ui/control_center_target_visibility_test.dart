// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';

import 'package:vela_desktop/src/ui/control_center/control_center_search_bar.dart'
    show SettingsTargetLocator;

import '../../control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;

final _field = find.byKey(const ValueKey('control-center-search'));

Future<void> _open(WidgetTester tester) async {
  final controller = createControlCenterTestController();
  final status = ValueNotifier(testEnhancementStatus());
  addTearDown(controller.dispose);
  addTearDown(status.dispose);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: ControlCenterOverlay(
        controller: controller,
        enhancementStatus: status,
        onClose: () {},
        onImportRuntime: () async {},
        onRemoveRuntime: () async {},
        onSetEnhancementEnabled: (_) async {},
        onSelectEnhancementPreset: (_) async {},
        onRefreshPreflight: () async {},
      ),
    ),
  ));
  await tester.pumpAndSettle();
  await tester.tap(find.bySemanticsLabel('搜索设置'));
  await tester.pumpAndSettle();
}

void main() {
  test('section queries preserve all 249 structured targets and their exact lookups', () {
    const counts = [13, 7, 14, 11, 21, 15, 3, 55, 48, 5, 18, 26, 13];
    final ids = <SettingsMatch>{};
    for (final section in ControlCenterSection.values) {
      final targets = searchControlCenter(section.label)
          .where((m) => m.section == section && m.fallback != null);
      expect(targets.length, counts[section.index], reason: section.name);
      for (final target in targets) {
        expect(ids.add(target), isTrue, reason: target.toString());
        expect(searchControlCenter(target.target), contains(target));
      }
    }
    expect(ids, hasLength(249));
    const overlay = (
      section: ControlCenterSection.video,
      target: '允许 Overwolf 游戏叠加层',
      fallback: '解码与显示',
    );
    expect(ids, contains(overlay));
    expect(searchControlCenter('overwolf'), [overlay]);
    expect(searchControlCenter('游戏叠加层'), [overlay]);
    for (final action in ShortcutAction.values) {
      expect(ids, contains((section: ControlCenterSection.shortcuts,
          target: action.displayLabel, fallback: '快捷键绑定')));
    }
  });

  test('same section and label keep both source tile and independent heading', () {
    final both = searchControlCenter('本地自备目录').where((m) => m.target == '本地自备目录');
    expect(both.map((m) => m.fallback), ['组件来源', '本地自备目录']);
    expect(searchControlCenter('运行诊断摘要').map((m) => m.section),
        containsAll([ControlCenterSection.about, ControlCenterSection.updatesAndDiagnostics]));
    expect(searchControlCenter('s/pdif').first.target, '源码直通');
    expect(searchControlCenter('减少动态效果').first.fallback, '低内存模式');
    expect(searchControlCenter('  '), isEmpty);
  });

  testWidgets('composition blocks result taps and Enter, then clear and Esc restore navigation',
      (tester) async {
    await _open(tester);
    await tester.enterText(_field, '音量上限');
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: '音量上限', selection: TextSelection.collapsed(offset: 4),
      composing: TextRange(start: 0, end: 4),
    ));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(_field, findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '音量上限'));
    await tester.pump();
    expect(_field, findsOneWidget);
    expect(find.byKey(const ValueKey('control-center-content-playback')), findsOneWidget);
    await tester.enterText(_field, '');
    await tester.pump();
    expect(find.text('音量上限'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(_field, findsNothing);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'control-center-overlay');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  group('incoming panel location', () {
    late GlobalKey<State<StatefulWidget>> page;
    late SettingsTargetLocator locator;
    late List<(Rect?, String?)> responses;
    late bool current;

    setUp(() {
      page = GlobalKey();
      locator = SettingsTargetLocator();
      responses = [];
      current = true;
    });
    tearDown(() => locator.cancel());

    Future<void> mount(WidgetTester tester, List<Widget> children) =>
        tester.pumpWidget(MaterialApp(
          home: Scaffold(body: SizedBox(
            key: page, width: 340, height: 180,
            child: ControlCenterPanelBody(children: children),
          )),
        ));

    void request(SettingsMatch match, int serial) {
      locator.reveal(page.currentContext!, match, serial: serial,
        isCurrent: () => current, onComplete: (mark, reason) => responses.add((mark, reason)));
    }

    testWidgets('same text resolves source and title separately with no activation', (tester) async {
      const title = '本地自备目录';
      final matches = searchControlCenter(title).where((m) => m.target == title).toList();
      const source = ValueKey('enhancement-source-byor');
      const heading = ValueKey('heading');
      await mount(tester, [
        const ControlCenterSectionTitle(title: '组件来源'),
        const Text(title),
        TextButton(key: source, onPressed: () => fail('source activated'), child: const Text(title)),
        const SizedBox(height: 800),
        const ControlCenterSectionTitle(key: heading, title: title),
      ]);
      for (final (i, key) in [source, heading].indexed) {
        request(matches[i], i + 1);
        await tester.pumpAndSettle();
        expect(responses, hasLength(i + 1));
        expect(responses.last.$2, isNull);
        expect(responses.last.$1!.contains(tester.getCenter(find.byKey(key))), isTrue);
        expect(tester.getRect(find.byKey(page)).contains(tester.getCenter(find.byKey(key))), isTrue);
      }
    });

    testWidgets('pending request survives layout change and consumes once per serial', (tester) async {
      final match = searchControlCenter('音量上限').first;
      List<Widget> content(double height) => [
        const ControlCenterSectionTitle(title: '增益与声道'),
        SizedBox(height: height),
        const Text('音量上限'),
      ];
      await mount(tester, [const ControlCenterSectionTitle(title: '增益与声道')]);
      request(match, 5);
      await tester.pump();
      expect(responses, isEmpty);
      await mount(tester, content(650));
      await tester.pumpAndSettle();
      expect(responses, hasLength(1));
      request(match, 5);
      await mount(tester, content(1320));
      expect(responses, hasLength(1));
      request(match, 6);
      await tester.pumpAndSettle();
      expect(responses, hasLength(2));
      expect(responses.last.$1!.contains(tester.getCenter(find.text('音量上限'))), isTrue);
      await tester.pump(const Duration(seconds: 3));
      expect(responses, hasLength(2));
    });

    testWidgets('hidden preview goes to its parent, never the offstage label', (tester) async {
      await mount(tester, [
        const ControlCenterSectionTitle(title: '更新设置'),
        const Text('检查更新'),
        const Offstage(child: Text('预览更新提示')),
      ]);
      request(searchControlCenter('预览更新提示').first, 1);
      await tester.pumpAndSettle();
      expect(responses.single.$2, contains('工作区构建'));
      expect(responses.single.$1!.contains(tester.getCenter(find.text('更新设置'))), isTrue);
      expect(responses.single.$1!.contains(tester.getCenter(find.text('检查更新'))), isFalse);
    });

    testWidgets('collapsed EQ stays closed and disabled DSP falls back with reason', (tester) async {
      final match = searchControlCenter('频段').first;
      for (final enabled in [true, false]) {
        await mount(tester, [
          const ControlCenterSectionTitle(title: '软件音效'),
          ControlCenterSwitchRow(
            label: '10 段均衡器', value: false, enabled: enabled,
            onChanged: (_) => fail('switch activated'),
          ),
          TextButton(onPressed: () => fail('expanded'), child: const Text('展开 10 段均衡器')),
        ]);
        request(match, enabled ? 1 : 2);
        await tester.pumpAndSettle();
        expect(responses.last.$2, enabled ? isNull : contains('源码直通'));
        final label = find.text(enabled ? '10 段均衡器' : '软件音效');
        expect(responses.last.$1!.contains(tester.getCenter(label)), isTrue);
      }
    });

    testWidgets('wrong mode and a matching user rule cannot impersonate the regex field', (tester) async {
      await mount(tester, [
        const ControlCenterSectionTitle(title: '屏蔽规则中心'),
        const TextField(key: ValueKey('danmaku-block-pattern'),
            decoration: InputDecoration(labelText: '屏蔽关键词')),
        const Text('屏蔽正则'),
      ]);
      request(searchControlCenter('屏蔽正则').first, 1);
      await tester.pumpAndSettle();
      expect(responses.single.$2, contains('先选中正则'));
    });

    testWidgets('unknown installation waits, then fails once at two seconds', (tester) async {
      await mount(tester, [const ControlCenterSectionTitle(title: '启动与资源占用')]);
      request(searchControlCenter('打开 Windows 设置').first, 1);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1999));
      expect(responses, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(responses.single.$2, contains('安装版'));
      await mount(tester, [const Text('打开 Windows 设置')]);
      await tester.pump(const Duration(seconds: 3));
      expect(responses, hasLength(1));
    });

    testWidgets('replacement, page exit, cancellation and disposal suppress stale callbacks',
        (tester) async {
      await mount(tester, [const Text('音频延迟')]);
      final missing = searchControlCenter('音量上限').first;
      request(missing, 1);
      await tester.pump();
      request(searchControlCenter('音频延迟').first, 2);
      await tester.pumpAndSettle();
      expect(responses.single.$2, isNull);
      request(missing, 3);
      current = false;
      await tester.pump();
      current = true;
      request(missing, 4);
      locator.cancel();
      request(missing, 5);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 3));
      expect(responses, hasLength(1));
    });
  });
}
