// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';

import 'enhancement_coordinator_test.dart' show createTestPlayer, TestQualityEngine;

const _pill = ValueKey<String>('osd-quality-pill');
const _banner = ValueKey<String>('quality-popover-status-banner');

void main() {
  testWidgets('open speed menu reacts to a slot change without a shell rebuild', (tester) async {
    final engine = TestQualityEngine();
    final player = createTestPlayer(engine);
    final focus = FocusNode();
    addTearDown(player.dispose);
    addTearDown(focus.dispose);
    player.enhancementCoordinator.attach();

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: PlaybackOsdOverlay(
          controller: player,
          visible: true,
          danmakuFocusNode: focus,
          onUserInteraction: () {},
          onLockAutoHideChanged: (_) {},
        ),
      ),
    ));
    await tester.tap(find.text('1.0x'));
    await tester.pumpAndSettle();
    expect(find.text('倍速'), findsOneWidget);

    final speedLocked = find.text('增强模式下倍速锁定 1.0x');
    expect(speedLocked, findsNothing);
    engine.slots.add(1);
    await tester.pumpAndSettle();
    expect(player.speedLocked, isTrue);
    expect(speedLocked, findsOneWidget);
  });

  testWidgets('replacing the shell popover handle clears the old open state', (tester) async {
    final player = createTestPlayer(TestQualityEngine());
    final focus = FocusNode();
    addTearDown(player.dispose);
    addTearDown(focus.dispose);
    final oldHandle = OsdPopoverController();
    final newHandle = OsdPopoverController();

    Widget host(OsdPopoverController handle) => MaterialApp(
      home: Scaffold(
        body: PlaybackOsdOverlay(
          controller: player,
          visible: true,
          danmakuFocusNode: focus,
          onUserInteraction: () {},
          onLockAutoHideChanged: (_) {},
          popoverController: handle,
        ),
      ),
    );

    await tester.pumpWidget(host(oldHandle));
    await tester.tap(find.byKey(_pill));
    await tester.pumpAndSettle();
    expect(oldHandle.isOpen, isTrue);

    await tester.pumpWidget(host(newHandle));
    expect(oldHandle.isOpen, isFalse);
    expect(oldHandle.close(), isFalse);
    expect(newHandle.isOpen, isTrue);
    expect(newHandle.close(), isTrue);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('popover-quality')), findsNothing);
  });

  testWidgets('quality card only gives a single line for runtime and range warnings', (tester) async {
    final engine = TestQualityEngine(availableSlots: const [
      AnimeJaNaiQualityEngine.passthroughSlot,
      QualitySlotSpec(
        slotIndex: 1,
        name: 'Upscaler with interpolation',
        tier: QualityTier.flagship,
        backend: QualityBackendKind.tensorRt,
        usesUpscale: true,
        usesRife: true,
      ),
      QualitySlotSpec(
        slotIndex: 2,
        name: 'Upscaler',
        tier: QualityTier.upscaleOnly,
        backend: QualityBackendKind.tensorRt,
        usesUpscale: true,
      ),
      QualitySlotSpec(
        slotIndex: 3,
        name: 'Interpolator',
        tier: QualityTier.interpolationOnly,
        backend: QualityBackendKind.tensorRt,
        usesRife: true,
      ),
    ]);
    final player = createTestPlayer(engine);
    final focus = FocusNode();
    addTearDown(player.dispose);
    addTearDown(focus.dispose);
    await player.enhancementCoordinator.initialize(
      const QualityRuntimeConfig(
        ajiDllPath: '',
        animejanaiConfPath: '',
        modelDir: '',
        rifeModelDir: '',
        statsLogPath: '',
      ),
      const [],
    );
    final tokens = VelaVisualTokens.fromPreferences(
      const AppearancePreferences(accent: VelaAccentPalette.emeraldMint),
    );
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: VelaAppearanceScope(
          tokens: tokens,
          child: PlaybackOsdOverlay(
            controller: player,
            visible: true,
            danmakuFocusNode: focus,
            onUserInteraction: () {},
            onLockAutoHideChanged: (_) {},
            onOpenEnhancementCenter: () {},
          ),
        ),
      ),
    ));

    final quality = find.byKey(_pill);
    final subtitle = find.byKey(const ValueKey<String>('osd-subtitle-pill'));
    final speed = find.byKey(const ValueKey<String>('osd-speed-pill'));
    final aspect = find.byTooltip('画面比例');
    expect(tester.getRect(subtitle).left - tester.getRect(quality).right, 7);
    expect(tester.getRect(speed).left - tester.getRect(subtitle).right, 7);
    expect(tester.getRect(aspect).left - tester.getRect(speed).right, 7);
    final qualityPill = find.descendant(
      of: quality,
      matching: find.byType(VelaInteractivePillButton),
    );
    final subtitlePill = find.descendant(
      of: subtitle,
      matching: find.byType(VelaInteractivePillButton),
    );
    final speedPill = find.descendant(
      of: speed,
      matching: find.byType(VelaInteractivePillButton),
    );
    expect(tester.widget<VelaInteractivePillButton>(qualityPill).accent, tokens.accentColor);
    expect(tester.widget<VelaInteractivePillButton>(subtitlePill).accent, tokens.accentColor);
    expect(tester.widget<VelaInteractivePillButton>(speedPill).accent, tokens.accentColor);

    await tester.tap(quality);
    await tester.pumpAndSettle();
    expect(find.byKey(_banner), findsNothing);
    final card = find.byKey(const ValueKey<String>('popover-quality'));
    final cardFrame = find.descendant(of: card, matching: find.byType(ClipRRect));
    final frame = tester.getRect(cardFrame);
    final stage = tester.getRect(find.byType(PlaybackOsdOverlay));
    final expectedX = tester.getCenter(quality).dx.clamp(
      stage.left + frame.width / 2 + 8,
      stage.right - frame.width / 2 - 8,
    );
    expect(frame.center.dx, closeTo(expectedX, 0.5));
    for (final label in ['原画', '双擎', '超分', '补帧', '画质设置']) {
      final row = find.descendant(of: card, matching: find.text(label));
      expect(row.hitTestable(), findsOneWidget);
    }
    expect(find.textContaining('Upscaler'), findsNothing);
    expect(find.textContaining('Auto-Tuner'), findsNothing);
    for (final icon in [Icons.auto_fix_high_rounded, Icons.auto_awesome_rounded, Icons.radio_button_checked]) {
      final marker = find.descendant(of: card, matching: find.byIcon(icon));
      expect(tester.widget<Icon>(marker).color, tokens.accentColor);
    }

    for (final activation in [EnhancementActivation.blocked, EnhancementActivation.bypassed]) {
      player.enhancementStatus.value = EnhancementStatus(
        enabled: true,
        requestedPreset: EnhancementPreset.s1UpscaleRife,
        effectivePreset: EnhancementPreset.s0Passthrough,
        activation: activation,
        gpuTier: EnhancementGpuTier.unsupported,
        preflight: EnhancementStatus.initial.preflight,
      );
      await tester.pump();
      expect(find.descendant(of: find.byKey(_banner), matching: find.byType(Text), matchRoot: true), findsOneWidget);
    }

    player.enhancementStatus.value = EnhancementStatus.initial;
    engine.isFilterFailed = true;
    player.enhancementCoordinator.handleBackendLog(BackendLogEntry(
      level: BackendLogLevel.warn,
      prefix: 'vf',
      message: 'Disabling filter aji because it has failed',
      timestamp: DateTime.now(),
    ));
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(_banner)).maxLines, 1);
    expect(find.text('增强滤镜失效，已回退原画'), findsOneWidget);
  });
}
