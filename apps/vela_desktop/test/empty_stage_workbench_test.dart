// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/enhancement_status_capsule.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';

import 'control_center_ui_test.dart';

void main() {
  testWidgets('home keeps two actions and the opaque mask at narrow widths', (
    WidgetTester tester,
  ) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var opened = 0;

    for (final size in [const Size(900, 600), const Size(600, 480)]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EmptyStageHome(
              controller: controller,
              onOpenControlCenter: () => opened++,
            ),
          ),
        ),
      );
      final mask = tester.widget<ColoredBox>(
        find.byKey(const ValueKey<String>('empty-stage-mask')),
      );
      expect(mask.color, const Color(0xFF0D0D0D));
      expect(find.text('打开本地视频'), findsOneWidget);
      expect(find.text('控制中心'), findsOneWidget);
      expect(find.byType(FilledButton), findsOneWidget);
      expect(find.byType(OutlinedButton), findsOneWidget);
      expect(find.byType(EnhancementStatusCapsule), findsNothing);
      expect(find.byKey(const ValueKey<String>('empty-slot-strip')), findsNothing);
      expect(find.text('预设画质'), findsNothing);
      expect(find.textContaining('Plan B Vulkan'), findsNothing);
      expect(find.textContaining('danmu_api'), findsNothing);
      expect(find.textContaining('未配置超分运行时'), findsNothing);
      expect(tester.takeException(), isNull);
    }

    await tester.tap(find.byKey(const ValueKey<String>('empty-open-control-center')));
    expect(opened, 1);
  });

  testWidgets('i/T render page shows the exact out-of-range passthrough copy', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final status = ValueNotifier<EnhancementStatus>(
      testEnhancementStatus(activation: EnhancementActivation.active),
    );
    final fps = ValueNotifier<double>(120);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: <Widget>[
              MediaStatsOverlay(
                controller: controller,
                mode: MediaStatsOverlayMode.pinned,
                uiFpsListenable: fps,
                enhancementStatus: status,
                onClose: () {},
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(
      find.byKey(const ValueKey<String>('media-stats-tab-1')),
    );
    await tester.pump();
    expect(find.text('增强状态'), findsOneWidget);
    expect(find.text('S1 超分 + RIFE 4.26 已启用'), findsOneWidget);

    status.value = testEnhancementStatus(
      activation: EnhancementActivation.bypassed,
    );
    await tester.pump();
    expect(
      find.text(EnhancementStatus.sourceOutOfRangeMessage),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    // Dispose the overlay so its 1s sampling timer is cancelled.
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
