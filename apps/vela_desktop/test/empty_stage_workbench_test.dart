// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/enhancement_status_capsule.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';

import 'control_center_ui_test.dart';

void main() {
  testWidgets('empty workbench exposes the capsule and control-centre entry', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final status = ValueNotifier<EnhancementStatus>(
      testEnhancementStatus(
        activation: EnhancementActivation.ready,
        requested: EnhancementPreset.s0Passthrough,
        resolvedSlot: 0,
      ),
    );
    var opened = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EmptyStageHome(
            controller: controller,
            enhancementStatus: status,
            onOpenControlCenter: () => opened++,
          ),
        ),
      ),
    );
    await tester.pump();

    // Existing workbench keys are preserved.
    expect(
      find.byKey(const ValueKey<String>('empty-stage-mask')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('empty-slot-strip')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('empty-open-control-center')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('enhancement-status-capsule-ready')),
      findsOneWidget,
    );
    // The legacy conf-based chip must not contradict the capsule.
    expect(find.textContaining('未配置超分运行时'), findsNothing);
    expect(find.textContaining('AnimeJaNai TensorRT 就绪'), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey<String>('empty-open-control-center')),
    );
    await tester.pump();
    expect(opened, 1);

    // The capsule is a second entry to the same callback.
    await tester.tap(
      find.byKey(const ValueKey<String>('enhancement-status-capsule-ready')),
    );
    await tester.pump();
    expect(opened, 2);

    // External status flips refresh only the capsule subtree.
    status.value = testEnhancementStatus(
      activation: EnhancementActivation.active,
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('enhancement-status-capsule-active')),
      findsOneWidget,
    );
    expect(find.textContaining('已启用'), findsOneWidget);
    expect(find.textContaining('未配置超分运行时'), findsNothing);
    expect(tester.takeException(), isNull);

    // Narrow empty stage must stay overflow-free.
    await tester.binding.setSurfaceSize(const Size(640, 480));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('legacy constructor calls keep working without new params', (
    WidgetTester tester,
  ) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: EmptyStageHome(controller: controller)),
      ),
    );
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('empty-stage-mask')),
      findsOneWidget,
    );
    expect(find.byType(EnhancementStatusCapsule), findsNothing);
    expect(
      find.byKey(const ValueKey<String>('empty-open-control-center')),
      findsNothing,
    );
    // Without the capsule the legacy chip keeps its original wording.
    expect(find.text('未配置超分运行时（直通可用）'), findsOneWidget);
  });

  testWidgets('notConfigured capsule suppresses the legacy Aji chip', (
    WidgetTester tester,
  ) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final status = ValueNotifier<EnhancementStatus>(
      testEnhancementStatus(
        activation: EnhancementActivation.notConfigured,
        enabled: true,
        runtimeRoot: '',
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EmptyStageHome(
            controller: controller,
            enhancementStatus: status,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.byKey(
        const ValueKey<String>('enhancement-status-capsule-notConfigured'),
      ),
      findsOneWidget,
    );
    expect(find.text('未配置增强运行时'), findsOneWidget);
    expect(find.textContaining('未配置超分运行时'), findsNothing);
    expect(find.textContaining('AnimeJaNai TensorRT 就绪'), findsNothing);
    expect(tester.takeException(), isNull);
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