import "dart:ui" show PointerDeviceKind;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

const _long = '操作完成后请返回原来正在观看的这一部动画继续选择下一集或切换到另一个来源';

void main() {
  testWidgets('bare icon and pill activate once, including held Enter', (
    tester,
  ) async {
    final hits = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Row(
            children: [
              VelaInteractiveIconButton(
                icon: Icons.add,
                onTap: () => hits.add(1),
              ),
              VelaInteractivePillButton(
                label: '下一集',
                active: true,
                accent: Colors.amber,
                onTap: () => hits.add(2),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
    expect(hits, [1, 2, 2]);
  });

  testWidgets(
    'existing settings wrapper has one target, Escape returns focus',
    (tester) async {
      var hits = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) {
                void open() {
                  hits++;
                  showDialog<void>(
                    context: context,
                    builder: (_) => const SimpleDialog(title: Text('设置')),
                  );
                }

                return VelaFocusableButton(
                  onActivate: open,
                  child: ExcludeSemantics(
                    child: VelaInteractiveIconButton(
                      icon: Icons.settings,
                      onTap: open,
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
      expect(find.byType(VelaFocusableButton), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final original = FocusManager.instance.primaryFocus;
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('设置'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus, original);
      expect(hits, 1);
    },
  );

  testWidgets('disabled active icon ignores input and tracks live theme', (
    tester,
  ) async {
    for (final theme in VelaSurfaceTheme.values) {
      for (final brightness in Brightness.values) {
        final prefs = AppearancePreferences(
          surfaceTheme: theme,
          followSystemBrightness: theme == VelaSurfaceTheme.chromaticLight,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: MediaQuery(
              data: MediaQueryData(platformBrightness: brightness),
              child: Builder(
                builder: (context) => VelaAppearanceScope(
                  tokens: resolveLiveVelaVisualTokens(context, prefs),
                  child: Center(
                    child: VelaInteractiveIconButton(
                      icon: Icons.add,
                      enabled: false,
                      active: true,
                      onTap: () => fail('disabled'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        final icon = find.byIcon(Icons.add);
        final tokens = VelaAppearanceScope.of(tester.element(icon));
        expect(
          tokens.isLight,
          theme == VelaSurfaceTheme.chromaticLight &&
              brightness == Brightness.light,
        );
        expect(tester.widget<Icon>(icon).color, tokens.textDisabledColor);
        await tester.tap(icon);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      }
    }
  });

  testWidgets(
    'long pill and single action toast in reduced light and darkroom',
    (tester) async {
      final tokens = VelaVisualTokens.fromPreferences(
        const AppearancePreferences(
          surfaceTheme: VelaSurfaceTheme.chromaticLight,
        ),
        effectiveReduceMotion: true,
      );
      for (final active in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: VelaAppearanceScope(
                tokens: tokens,
                child: VelaDarkroomOverride(
                  active: active,
                  child: Center(
                    child: SizedBox(
                      width: 240,
                      child: Column(
                        children: [
                          VelaInteractivePillButton(
                            label: _long,
                            active: true,
                            accent: Colors.amber,
                            leadingIcon: Icons.add,
                            onTap: () {},
                          ),
                          VelaLeftSlideToast(
                            toast: VelaToastMessage(
                              id: 1,
                              title: '完成',
                              actionLabel: _long,
                              onAction: () {},
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull);
        expect(
          tester
              .widget<AnimatedContainer>(find.byType(AnimatedContainer).first)
              .duration,
          Duration.zero,
        );
        final title = find.text('完成');
        final current = VelaAppearanceScope.of(tester.element(title));
        expect(current.isLight, !active);
        expect(
          tester.widget<Text>(title).style?.color,
          current.textPrimaryColor,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets(
    'mouse drag out cancels, focus stays visible, disable clears hover',
    (tester) async {
      var hits = 0;
      Future<void> show(bool enabled) => tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: VelaInteractiveIconButton(
              icon: Icons.add,
              enabled: enabled,
              onTap: () => hits++,
            ),
          ),
        ),
      );
      await show(true);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      final center = tester.getCenter(find.byIcon(Icons.add));
      await mouse.moveTo(center);
      await tester.pumpAndSettle();
      final rings = tester
          .widgetList<DecoratedBox>(
            find.descendant(
              of: find.byType(VelaFocusableButton),
              matching: find.byType(DecoratedBox),
            ),
          )
          .where(
            (d) =>
                d.position == DecorationPosition.foreground &&
                (d.decoration as BoxDecoration).border != null,
          );
      expect(rings, hasLength(1));
      await mouse.down(center);
      await mouse.moveTo(Offset.zero);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(hits, 0);
      await mouse.moveTo(center);
      await tester.pumpAndSettle();
      await show(false);
      await mouse.moveTo(Offset.zero);
      await show(true);
      await tester.pumpAndSettle();
      final box = tester.widget<AnimatedContainer>(
        find.byType(AnimatedContainer).first,
      );
      expect((box.decoration as BoxDecoration).color!.a, 0);
    },
  );
}
