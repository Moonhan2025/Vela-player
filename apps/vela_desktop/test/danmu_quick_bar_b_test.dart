import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';

import 'control_center_ui_test.dart'
    show ControlCenterFakeDanmakuPipeline, createControlCenterTestController;

class _Sources extends ControlCenterFakeDanmakuPipeline {
  final updates = StreamController<List<DanmakuSourceInfo>>.broadcast();

  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream => updates.stream;

  void publish(bool enabled) {
    updates.add([
      for (final id in [
        'danmu_api',
        VelaDanmakuPipeline.supplementalSourceId,
        'local',
      ])
        DanmakuSourceInfo(
          sourceId: id,
          providerName: id,
          label: '来自深渊 烈日的黄金乡(2022)【TV动画】from $id · 第12话',
          commentCount: 100,
          enabled: id != VelaDanmakuPipeline.supplementalSourceId || enabled,
        ),
    ]);
  }
}

void main() {
  testWidgets('OSD only counts enabled remote sources', (tester) async {
    await tester.binding.setSurfaceSize(const Size(960, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final sources = _Sources();
    addTearDown(sources.updates.close);
    final controller = createControlCenterTestController(
      danmakuPipeline: sources,
    );
    addTearDown(controller.dispose);
    controller.danmakuSessionCoordinator.attach();
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              Positioned.fill(
                child: PlaybackOsdOverlay(
                  controller: controller,
                  visible: true,
                  danmakuFocusNode: focus,
                  onUserInteraction: () {},
                  onLockAutoHideChanged: (_) {},
                ),
              ),
            ],
          ),
        ),
      ),
    );
    sources.publish(false);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.tune_rounded));
    await tester.pump(const Duration(milliseconds: 220));
    await tester.drag(find.text('弹幕样式与过滤'), const Offset(0, -400));
    await tester.pumpAndSettle();
    await tester.tap(find.text('高级设置'));
    await tester.pump();
    await tester.ensureVisible(find.text('搜索绑定'));
    await tester.pump();
    expect(find.byTooltip('更新弹幕'), findsOneWidget);
    await tester.ensureVisible(find.byTooltip('更新弹幕'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('更新弹幕'));
    await tester.pumpAndSettle();
    expect(find.text('暂时无法更新，请稍后重试'), findsOneWidget);
    expect(find.textContaining('时间轴待确认'), findsOneWidget);
    expect(find.text('Vela 聚合弹幕 · 已启用 1 个来源'), findsOneWidget);
    sources.publish(true);
    await tester.pumpAndSettle();
    expect(find.text('Vela 聚合弹幕 · 已融合 2 个来源'), findsOneWidget);
    expect(find.textContaining('时间轴待确认'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
