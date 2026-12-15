// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/ui/update_notice.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_transition.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';
import 'package:vela_desktop/src/ui/vela_startup_splash.dart';

void main() {
  testWidgets('direction reverses, interruptions keep two layers and upgrades only fade', (tester) async {
    Future<void> select(int index, String art) async {
      await tester.pumpWidget(MaterialApp(home: WorkspaceTransition(
        identity: art, index: index, incomingKey: const ValueKey('incoming'),
        child: Text(art),
      )));
      await tester.pump(const Duration(milliseconds: 50));
    }
    double x() => tester.widget<Transform>(
        find.byKey(const ValueKey('incoming'))).transform.storage[12];
    await select(0, 'first');
    await select(2, 'third');
    expect(x(), greaterThan(0));
    await select(1, 'second');
    expect(x(), lessThan(0));
    expect(find.text('first'), findsNothing);
    await select(1, 'frame');
    expect(x(), 0);
    await tester.pumpAndSettle();
    expect(find.text('second'), findsNothing);
    expect(find.text('frame'), findsOneWidget);
  });

  testWidgets('preview can walk through all states without an updater', (tester) async {
    var dismissed = false;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Stack(children: [
      UpdatePreview(onDismiss: () => dismissed = true),
    ]))));
    await tester.pumpAndSettle();
    expect(find.textContaining('预览'), findsWidgets);
    await tester.tap(find.text('立即更新'));
    await tester.pumpAndSettle();
    expect(find.textContaining('68%'), findsOneWidget);
    await tester.tap(find.text('下一步'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重启并安装'));
    expect(dismissed, isTrue);
  });

  testWidgets('startup actually measures top bar and moves toward its icon', (tester) async {
    final key = GlobalKey();
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Stack(children: [
      const SizedBox.expand(),
      Positioned(top: 0, left: 0, right: 0, child: WorkspaceTopBar(
        activeTab: WorkspaceTab.home, onTabSelected: (_) {},
        hideBrand: true, brandTarget: key)),
      Positioned.fill(child: VelaStartupSplash(destinationKey: key,
          workspaceFlight: true, onFinished: () {})),
    ]))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 710));
    await tester.pump(const Duration(milliseconds: 270));
    final flying = find.byKey(const ValueKey('vela-startup-flying-mark'));
    expect(tester.getCenter(flying).dx, lessThan(300));
    expect(tester.getCenter(flying).dy, lessThan(200));
    await tester.pumpAndSettle();
  });
}
