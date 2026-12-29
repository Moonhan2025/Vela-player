import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/ui/shell/shell_command_palette_helper.dart';

import '../../control_center_ui_test.dart';

class _Engine extends ControlCenterFakeQualityEngine {
  @override
  List<QualitySlotSpec> get availableSlots => [
    ...super.availableSlots,
    const QualitySlotSpec(
      slotIndex: 2,
      name: 'Upscale + RIFE',
      tier: QualityTier.flagship,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
      usesRife: true,
    ),
    const QualitySlotSpec(
      slotIndex: 4,
      name: 'Physical 4',
      tier: QualityTier.upscaleOnly,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
    ),
  ];
}

class _Bindings extends Fake implements VelaEnhancementService {
  final selected = <String>[];
  @override
  final preferences = EnhancementPreferences.defaults.copyWith(
    customSlots: const [CustomEnhancementSlot(id: 'ext1', name: '扩展 1')],
  );
  @override
  final ValueNotifier<List<EnhancementChainOption>>
  availableChainOptionsNotifier = ValueNotifier(const []);
  @override
  final ValueNotifier<EnhancementSlotBindings> slotBindingsNotifier =
      ValueNotifier(EnhancementSlotBindings.defaults);
  @override
  EnhancementStatus get status => EnhancementStatus.initial;
  @override
  Future<void> reloadPreferences() async {}
  @override
  int? physicalIndexForCustomSlot(String id) => null;
  @override
  int physicalIndexForPreset(EnhancementPreset preset) =>
      switch (preset.index) {
        1 => 2,
        2 => 1,
        _ => preset.index,
      };
  @override
  bool isUnavailablePreset(EnhancementPreset preset) => false;
  @override
  bool isUnavailablePhysicalSlot(int index) => false;
  @override
  EnhancementRangeStatus get rangeStatus => EnhancementRangeStatus.withinRange;
  @override
  Future<void> selectCustomSlot(
    String id, {
    EnhancementRangeStatus? sourceRange,
  }) async {
    selected.add(id);
  }
}

void main() {
  late VelaPlayerController player;
  late _Bindings bindings;
  late _Engine engine;
  setUp(() async {
    bindings = _Bindings();
    engine = _Engine();
    player = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: ControlCenterFakePlayerBackend(),
      qualityEngine: engine,
      enhancementService: bindings,
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
    );
    addTearDown(bindings.availableChainOptionsNotifier.dispose);
    addTearDown(bindings.slotBindingsNotifier.dispose);
    addTearDown(player.dispose);
    await player.enhancementCoordinator.reloadPreferences();
  });

  Future<void> choose(String id) async {
    final entry = buildShellCommandPaletteEntries(player)
        .singleWhere((e) => e.id == id);
    handleShellCommandPaletteSelected(
      controller: player,
      entry: entry,
      onOpenControlCenter: (_) => fail('settings'),
    );
    await player.enhancementCoordinator.pendingManualSwitch;
  }

  for (final slot in [1, 2]) {
    test(
      'palette selects physical $slot while shortcuts follow swapped presets',
      () async {
        await player.switchQualitySlot(slot);
        expect(engine.activeSlot, 3 - slot);
        await choose('slot:$slot');
        expect(engine.activeSlot, slot);
        expect(bindings.selected, isEmpty);
      },
    );
  }

  test('physical 4 coexists with extension 1 on shortcut 4', () async {
    await player.switchQualitySlot(4);
    expect(bindings.selected, ['ext1']);
    await choose('slot:4');
    expect(engine.activeSlot, 4);
    expect(bindings.selected, ['ext1']);
    await choose('custom-slot:ext1');
    expect(bindings.selected, ['ext1', 'ext1']);
  });
}
