import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';
import 'package:vela_desktop/src/ui/control_center/custom_slot_risk_dialog.dart';
import 'package:vela_desktop/src/ui/control_center/custom_slot_workshop_dialog.dart';
import 'package:vela_desktop/src/ui/control_center/enhancement_center_pane.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_widgets.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'control_center_ui_test.dart' show
    createControlCenterTestController, kTestRuntimeConfig,
    ControlCenterFakeDanmakuPipeline, ControlCenterFakeMediaProvider,
    ControlCenterFakePlayerBackend;
import 'enhancement_coordinator_test.dart' show TestQualityEngine;

void main() {
  testWidgets('six quality options show named custom slots and a fine thumb', (tester) async {
    final engine = TestQualityEngine(availableSlots: [
      AnimeJaNaiQualityEngine.passthroughSlot,
      for (var index = 1; index <= 3; index++)
        QualitySlotSpec(
          slotIndex: index,
          name: '内置 $index',
          tier: QualityTier.values[index + 1],
          backend: QualityBackendKind.tensorRt,
          usesUpscale: true,
        ),
    ]);
    final controller = _workshopController(engine);
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    await controller.enhancementCoordinator.initialize(
      const QualityRuntimeConfig(
        ajiDllPath: '', animejanaiConfPath: '', modelDir: '',
        rifeModelDir: '', statsLogPath: '',
      ),
      const [],
    );
    await controller.saveCustomSlot(const CustomEnhancementSlot(id: 'one', name: '自定义画质 1'));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: PlaybackOsdOverlay(
      controller: controller,
      visible: true,
      danmakuFocusNode: focus,
      onUserInteraction: () {},
      onLockAutoHideChanged: (_) {},
    ))));
    await tester.tap(find.byKey(const ValueKey('osd-quality-pill')));
    await tester.pumpAndSettle();
    expect(find.text('自定义画质 1'), findsOneWidget);
    expect(find.byType(Scrollbar), findsNothing);
    await controller.saveCustomSlot(const CustomEnhancementSlot(id: 'two', name: '自定义画质 2'));
    await tester.pumpAndSettle();
    final thumb = tester.widget<Scrollbar>(find.byType(Scrollbar));
    expect(thumb.thumbVisibility, isTrue);
    expect(thumb.thickness, 3);
    expect(thumb.radius, const Radius.circular(2));
  });

  testWidgets('at five slots, creation, import and both clone paths are disabled', (tester) async {
    final controller = _workshopController();
    addTearDown(controller.dispose);
    for (var index = 1; index <= 5; index++) {
      await controller.saveCustomSlot(CustomEnhancementSlot(id: '$index', name: '方案 $index'));
    }
    await tester.binding.setSurfaceSize(const Size(600, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: SingleChildScrollView(child: CustomSlotWorkshopSection(controller: controller)),
    )));
    for (final id in ['custom-slot-new', 'custom-slot-import']) {
      final button = find.byKey(ValueKey(id));
      expect(tester.widget<ButtonStyleButton>(button).onPressed, isNull);
    }
    final preset = find.byKey(const ValueKey('custom-slot-clone-preset'));
    expect(tester.widget<ControlCenterDropdown<EnhancementPreset>>(preset).onChanged, isNull);
    await _tap(tester, find.byKey(const ValueKey('custom-slot-actions-1')));
    expect(tester.widget<PopupMenuItem<Object>>(find.ancestor(
      of: find.text('克隆'), matching: find.byWidgetPredicate((widget) => widget is PopupMenuItem<Object>),
    )).enabled, isFalse);
    expect(controller.customSlotsNotifier.value, hasLength(5));
  });

  testWidgets('workshop creates, edits, clones, reorders and deletes at 600 px', (tester) async {
    final controller = _workshopController();
    addTearDown(controller.dispose);
    await tester.binding.setSurfaceSize(const Size(600, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: SingleChildScrollView(child: CustomSlotWorkshopSection(controller: controller)),
    )));
    final dialog = find.byType(CustomSlotWorkshopDialog);
    final name = find.descendant(of: dialog, matching: find.byType(TextFormField)).first;
    await _tap(tester, find.byKey(const ValueKey('custom-slot-new')));
    await tester.enterText(name, '后处理');
    await _tap(tester, find.text('保存'));
    final initial = controller.customSlotsNotifier.value.single;
    expect(initial.isPurePostProcess, isTrue);
    expect(initial.name, '后处理');

    await _tap(tester, find.text('编辑'));
    await tester.enterText(name, '柔和画面');
    await _tap(tester, find.text('保存'));
    expect(controller.customSlotsNotifier.value.single.id, initial.id);

    final actions = find.byKey(ValueKey('custom-slot-actions-${initial.id}'));
    await _tap(tester, actions);
    await _tap(tester, find.text('克隆'));
    expect(controller.customSlotsNotifier.value.last.name, '柔和画面 (副本)');
    await _tap(tester, actions);
    await _tap(tester, find.text('下移'));
    expect(controller.customSlotsNotifier.value.last.id, initial.id);
    await _tap(tester, actions);
    await _tap(tester, find.text('删除'));
    await _tap(tester, find.widgetWithText(TextButton, '删除'));
    expect(controller.customSlotsNotifier.value.single.id, isNot(initial.id));
    expect(tester.takeException(), isNull);
  });

  const riskCases = {
    EnhancementHighRiskFeature.unlockRangeEnvelope: '解除 1080p / 31 fps 保护',
    EnhancementHighRiskFeature.preUpscaleResize: '输入前预缩放',
    EnhancementHighRiskFeature.tripleModelCascade: '添加第 3 级模型',
    EnhancementHighRiskFeature.globalEngineOverrides: '保留帧复用',
    EnhancementHighRiskFeature.rawSlotIni: '单槽 Raw INI',
  };
  for (final MapEntry(:key, :value) in riskCases.entries) {
    testWidgets('cancel leaves ${key.name} disabled at 600 px', (tester) async {
      await _openWorkshop(tester);
      if (key == EnhancementHighRiskFeature.preUpscaleResize ||
          key == EnhancementHighRiskFeature.tripleModelCascade) {
        await _tap(tester, find.text('条件链 1'));
      }
      if (key == EnhancementHighRiskFeature.globalEngineOverrides) {
        await _tap(tester, find.text('全局引擎参数'));
        await _tap(tester, _dropdownFor(value));
        await _tap(tester, find.text('开启'));
      } else if (key == EnhancementHighRiskFeature.tripleModelCascade) {
        await _tap(tester, find.text(value));
      } else {
        await _tap(tester, _switchFor(value));
      }
      expect(tester.widget<CustomSlotRiskDialog>(find.byType(CustomSlotRiskDialog)).feature, key);
      await _tap(tester, find.descendant(
        of: find.byType(CustomSlotRiskDialog), matching: find.text('取消'),
      ));
      if (key == EnhancementHighRiskFeature.tripleModelCascade) {
        expect(find.text('第 3 级模型'), findsNothing);
      } else if (key == EnhancementHighRiskFeature.globalEngineOverrides) {
        expect(tester.widget<ControlCenterDropdown<String>>(_dropdownFor(value)).value, '默认');
      } else {
        expect(tester.widget<Switch>(_switchFor(value)).value, isFalse);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Raw INI rejects section headers and reserved keys before saving', (tester) async {
    await _openWorkshop(tester);
    await _tap(tester, _switchFor('单槽 Raw INI'));
    await _tap(tester, find.text('确认开启'));
    final raw = find.byKey(const ValueKey('custom-slot-raw-ini'));
    final errors = find.byKey(const ValueKey('custom-slot-raw-errors'));
    final save = find.widgetWithText(FilledButton, '保存');
    for (final bad in ['[global]\nbackend=TensorRT', 'vf=anything']) {
      await tester.ensureVisible(raw);
      await tester.enterText(raw, bad);
      await tester.pumpAndSettle();
      expect(errors, findsOneWidget);
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
    }
    await tester.enterText(raw, 'extra_filter=yes');
    await tester.pumpAndSettle();
    expect(errors, findsNothing);
    expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
  });

  testWidgets('coordinator busy and toast update without rebuilding the stage', (tester) async {
    final engine = _StageTestEngine();
    final controller = createControlCenterTestController(qualityEngine: engine);
    addTearDown(controller.dispose);
    await tester.pumpWidget(VelaDesktopApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 500));
    await controller.openMediaItem(const MediaItem(
      id: 'example',
      providerId: 'fake',
      kind: MediaSourceKind.localFile,
      displayTitle: 'Example',
      locator: 'example.mkv',
    ), showToast: false);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    final stage = find.byType(PlaybackOsdOverlay);
    final danmaku = find.byType(DanmakuCanvasOverlay);
    final stageWidget = tester.widget(stage);
    final danmakuWidget = tester.widget(danmaku);
    final switchSlot = controller.switchQualitySlot(0);
    unawaited(switchSlot);
    await tester.pump();
    expect(find.byKey(const ValueKey('enhancement-busy-indicator')), findsOneWidget);
    expect(tester.widget(stage), same(stageWidget));
    expect(tester.widget(danmaku), same(danmakuWidget));
    engine.completeSwitch();
    await switchSlot;
    await tester.pump();
    expect(find.byKey(const ValueKey('enhancement-busy-indicator')), findsNothing);
    expect(tester.widget<VelaLeftSlideToast>(find.byType(VelaLeftSlideToast)).toast,
        same(controller.activeToast));
    expect(controller.activeToast, isNotNull);
    expect(tester.widget(stage), same(stageWidget));
    expect(tester.widget(danmaku), same(danmakuWidget));
  });
}

class _StageTestEngine extends TestQualityEngine {
  @override
  Future<AutoTuneRecommendation?> recommendSlotForDevice({
    required int sourceWidth,
    required int sourceHeight,
    required double sourceFps,
    double targetOverlayFps = 120,
  }) async => null;
}

VelaPlayerController _workshopController([QualityProfileEngine? qualityEngine]) {
  final media = ControlCenterFakeMediaProvider();
  final backend = ControlCenterFakePlayerBackend();
  final engine = qualityEngine ?? AnimeJaNaiQualityEngine(backend: backend);
  return VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: backend,
    qualityEngine: engine,
    enhancementService: VelaEnhancementService(
      qualityEngine: engine,
      store: VelaEnhancementStore(persistToDisk: false),
      persistToDisk: false,
    ),
    danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
    mediaProvider: media,
    identityResolver: media,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
  );
}

Future<void> _openWorkshop(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(600, 600));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(const MaterialApp(home: Scaffold(
    body: CustomSlotWorkshopDialog(
      slot: CustomEnhancementSlot(id: 'test', name: '方案', chains: [
        CustomEnhancementChain(upscale: true, modelNames: ['first', 'second']),
      ]),
      globalOverrides: GlobalEngineOverrides.defaults,
    ),
  )));
  await _tap(tester, find.text('进阶参数'));
}

Finder _switchFor(String label) => find.descendant(
  of: find.ancestor(of: find.text(label), matching: find.byType(ControlCenterSwitchRow)),
  matching: find.byType(Switch),
);

Finder _dropdownFor(String label) => find.descendant(
  of: find.ancestor(of: find.text(label), matching: find.byType(VelaSettingRow)),
  matching: find.byType(ControlCenterDropdown<String>),
);

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}
