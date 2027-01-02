import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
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

  testWidgets('only eight recent files are checked asynchronously and quality stays selectable',
      (tester) async {
    final files = List.generate(12, (i) => p.absolute('synthetic', 'record-$i.mkv'));
    for (var i = files.length - 1; i >= 0; i--) {
      await player.historyStore.upsert(RecentWatchEntry(
        locator: files[i], displayTitle: 'Record $i', episodeKey: 'ep-$i',
        lastPosition: const Duration(seconds: 61), duration: const Duration(seconds: 210),
        lastOpenedAt: DateTime.utc(2026, 12, 29).subtract(Duration(minutes: i)),
      ));
    }
    final reads = <String>[], syncReads = <String>[];
    var closes = 0;
    await IOOverrides.runZoned(() async {
      Future<void> render() async {
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: CommandPaletteOverlay(
          entries: buildShellCommandPaletteEntries(player),
          onSelected: (entry) => handleShellCommandPaletteSelected(
            controller: player, entry: entry, onOpenControlCenter: (_) => fail('settings'),
          ),
          onClose: () => closes++,
        ))));
        await tester.pumpAndSettle();
      }
      await render();
      await render();
      expect(find.text('本地文件不可用'), findsNWidgets(8));
      expect(find.text('继续观看 · Record 8'), findsNothing);
      await tester.enterText(find.byType(TextField), 'record-7.mkv');
      await tester.pump();
      expect(find.text('继续观看 · Record 7'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(closes, 0);
      await tester.enterText(find.byType(TextField), '画质槽 S2');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await player.enhancementCoordinator.pendingManualSwitch;
      expect(engine.activeSlot, 2);
      expect(closes, 1);
    }, stat: (path) async {
      reads.add(path);
      throw FileSystemException('missing', path);
    }, statSync: (path) {
      syncReads.add(path);
      throw StateError('unexpected synchronous stat');
    });
    expect(reads, unorderedEquals(files.take(8)));
    expect(syncReads, isEmpty);
  });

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
