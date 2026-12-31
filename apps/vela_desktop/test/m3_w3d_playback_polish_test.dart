import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/episode_queue_drawer.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';
import 'package:vela_desktop/src/ui/slot_labels.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        kTestRuntimeConfig;
import 'enhancement_coordinator_test.dart'
    show TestQualityEngine, createTestPlayer;

const QualityRuntimeConfig _emptyQualityConfig = QualityRuntimeConfig(
  ajiDllPath: '',
  animejanaiConfPath: '',
  modelDir: '',
  rifeModelDir: '',
  statsLogPath: '',
);

const ValueKey<String> _qualityPill = ValueKey<String>('osd-quality-pill');
const ValueKey<String> _qualityPopover = ValueKey<String>('popover-quality');
final BorderRadius _controlRadius = BorderRadius.circular(
  VelaVisualTokens.radiusControl,
);

PlaybackQueueEntry _queueEntry(String path) => PlaybackQueueEntry(
  localPath: path,
  item: MediaItem(
    id: path,
    providerId: 'local',
    kind: MediaSourceKind.localFile,
    displayTitle: path,
    locator: path,
  ),
);

RecentWatchEntry _recent(String path, double progress) {
  const duration = Duration(minutes: 24);
  return RecentWatchEntry(
    locator: path,
    displayTitle: path,
    episodeKey: path,
    lastPosition: Duration(
      milliseconds: (duration.inMilliseconds * progress).round(),
    ),
    duration: duration,
    lastOpenedAt: DateTime(2026, 12, 14),
  );
}

class _DrawerController implements VelaPlayerController {
  _DrawerController(
    this.queue, {
    Map<String, MediaDisplayInfo> displayInfos =
        const <String, MediaDisplayInfo>{},
    this.recentEntries = const <String, RecentWatchEntry>{},
  }) : displayInfoListenable = ValueNotifier<
         Map<String, MediaDisplayInfo>
       >(displayInfos);

  final PlaybackQueue queue;
  final Map<String, RecentWatchEntry> recentEntries;

  @override
  final ValueNotifier<Map<String, MediaDisplayInfo>> displayInfoListenable;

  @override
  String displayIdentityKeyFor(String path) => path;

  @override
  void requestDisplayInfoForPaths(List<String> rawPaths) {}

  @override
  PlaybackState get playbackState => const PlaybackState(status: PlaybackStatus.playing);

  @override
  PlaybackQueue localQueueSnapshot() => queue;

  @override
  RecentWatchEntry? recentEntryForLocator(String locator) =>
      recentEntries[locator];

  @override
  Future<void> playLocalQueueIndex(int index) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _NoOpReleaseUpdateChecker extends ReleaseUpdateChecker {
  @override
  Future<VelaReleaseInfo?> checkForUpdate() async => null;
}

Future<void> _pumpDrawer(
  WidgetTester tester,
  _DrawerController controller, {
  VelaVisualTokens? tokens,
}) async {
  final drawer = Scaffold(
    body: EpisodeQueueDrawer(controller: controller, onClose: () {}),
  );
  await tester.pumpWidget(
    MaterialApp(
      home: tokens == null
          ? drawer
          : VelaAppearanceScope(tokens: tokens, child: drawer),
    ),
  );
  await tester.pump(const Duration(milliseconds: 260));
}

Widget _osdHarness(VelaPlayerController controller, FocusNode focus) =>
    MaterialApp(
      home: Scaffold(
        body: PlaybackOsdOverlay(
          controller: controller,
          visible: true,
          danmakuFocusNode: focus,
          onUserInteraction: () {},
          onLockAutoHideChanged: (_) {},
        ),
      ),
    );

void main() {
  group('W3D slot label sync', () {
    test('custom slots prefer real names, blank names and built-ins fall back', () {
      const custom = QualitySlotSpec(
        slotIndex: 0x10000,
        name: '  电影感超分  ',
        tier: QualityTier.custom,
        backend: QualityBackendKind.glsl,
        usesUpscale: true,
        customSlotId: 'custom-one',
      );
      expect(qualitySlotPrimaryLabel(custom), '电影感超分');

      const blankCustom = QualitySlotSpec(
        slotIndex: 0x10000,
        name: '   ',
        tier: QualityTier.custom,
        backend: QualityBackendKind.glsl,
        usesUpscale: true,
        customSlotId: 'custom-blank',
      );
      expect(
        qualitySlotPrimaryLabel(blankCustom),
        QualityTierLabels.upscale,
      );

      const builtIn = QualitySlotSpec(
        slotIndex: 1,
        name: '极致超分',
        tier: QualityTier.flagship,
        backend: QualityBackendKind.tensorRt,
        usesUpscale: true,
        usesRife: true,
      );
      expect(
        qualitySlotPrimaryLabel(builtIn),
        QualityTierLabels.dualEngine,
      );
    });

    testWidgets(
      'built-in label stays identical on pill and popover across hot switch',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final engine = TestQualityEngine(
          availableSlots: const <QualitySlotSpec>[
            AnimeJaNaiQualityEngine.passthroughSlot,
            QualitySlotSpec(
              slotIndex: 1,
              name: '极致超分',
              tier: QualityTier.flagship,
              backend: QualityBackendKind.tensorRt,
              usesUpscale: true,
              usesRife: true,
            ),
          ],
        );
        final player = createTestPlayer(engine);
        final focus = FocusNode();
        addTearDown(player.dispose);
        addTearDown(focus.dispose);
        player.enhancementCoordinator.attach();
        await player.enhancementCoordinator.initialize(
          _emptyQualityConfig,
          const [],
        );

        await tester.pumpWidget(_osdHarness(player, focus));
        await tester.pump();

        final pill = find.byKey(_qualityPill);
        expect(
          find.descendant(
            of: pill,
            matching: find.text(QualityTierLabels.passthrough),
          ),
          findsOneWidget,
        );

        await tester.tap(pill);
        await tester.pumpAndSettle();
        final popover = find.byKey(_qualityPopover);
        expect(popover, findsOneWidget);
        expect(
          find.descendant(
            of: popover,
            matching: find.text(QualityTierLabels.dualEngine),
          ),
          findsOneWidget,
        );

        engine.slots.add(1);
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: pill,
            matching: find.text(QualityTierLabels.dualEngine),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: popover,
            matching: find.text(QualityTierLabels.dualEngine),
          ),
          findsOneWidget,
        );
        final selectedTile = find.ancestor(
          of: find.descendant(
            of: popover,
            matching: find.byIcon(Icons.radio_button_checked),
          ),
          matching: find.byType(InkWell),
        );
        expect(
          find.descendant(
            of: selectedTile,
            matching: find.text(QualityTierLabels.dualEngine),
          ),
          findsOneWidget,
        );

        engine.slots.add(0);
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: pill,
            matching: find.text(QualityTierLabels.passthrough),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'active custom slot shows its real custom name on pill and popover',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final media = ControlCenterFakeMediaProvider();
        final backend = ControlCenterFakePlayerBackend();
        final engine = TestQualityEngine();
        final controller = VelaPlayerController(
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
        final focus = FocusNode();
        addTearDown(controller.dispose);
        addTearDown(focus.dispose);
        await controller.enhancementCoordinator.initialize(
          _emptyQualityConfig,
          const [],
        );
        await controller.saveCustomSlot(
          const CustomEnhancementSlot(id: 'custom-one', name: '电影感超分'),
        );
        await controller.selectCustomSlot('custom-one');

        await tester.pumpWidget(_osdHarness(controller, focus));
        await tester.pump();

        final pill = find.byKey(_qualityPill);
        expect(
          find.descendant(of: pill, matching: find.text('电影感超分')),
          findsOneWidget,
        );
        await tester.tap(pill);
        await tester.pumpAndSettle();
        final popover = find.byKey(_qualityPopover);
        expect(
          find.descendant(of: popover, matching: find.text('电影感超分')),
          findsOneWidget,
        );
      },
    );
  });

  group('W3D episode drawer hierarchy and completion state', () {
    testWidgets(
      'structured title and episode number lead the row; raw file moves to tooltip',
      (tester) async {
        const path = '/videos/[Fansub] Show - 03 [1080p].mkv';
        const raw = '[Fansub] Show - 03 [1080p].mkv';
        final controller = _DrawerController(
          PlaybackQueue(entries: [_queueEntry(path)], currentIndex: 0),
          displayInfos: const <String, MediaDisplayInfo>{
            path: MediaDisplayInfo(
              identityKey: path,
              primaryTitle: '第三集 转生之始',
              originalFileName: raw,
              source: DisplayTitleSource.bangumiMatched,
              episodeNumber: 3,
            ),
          },
        );
        addTearDown(controller.displayInfoListenable.dispose);
        await _pumpDrawer(tester, controller);

        final row = find.byKey(const ValueKey<String>('queue-entry-0'));
        expect(
          find.descendant(of: row, matching: find.text('第三集 转生之始')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: row, matching: find.text('03')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: row, matching: find.text(raw)),
          findsNothing,
        );
        expect(
          find.descendant(of: row, matching: find.byTooltip(raw)),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'missing or blank metadata falls back to the original filename stem',
      (tester) async {
        const noMeta = '/videos/No Meta.mkv';
        const blankMeta = '/videos/Blank Title.mkv';
        final controller = _DrawerController(
          PlaybackQueue(
            entries: [_queueEntry(noMeta), _queueEntry(blankMeta)],
            currentIndex: 1,
          ),
          displayInfos: const <String, MediaDisplayInfo>{
            blankMeta: MediaDisplayInfo(
              identityKey: blankMeta,
              primaryTitle: '   ',
              originalFileName: 'Blank Title.mkv',
              source: DisplayTitleSource.manualOverride,
              episodeNumber: 7,
            ),
          },
        );
        addTearDown(controller.displayInfoListenable.dispose);
        await _pumpDrawer(tester, controller);

        final first = find.byKey(const ValueKey<String>('queue-entry-0'));
        final second = find.byKey(const ValueKey<String>('queue-entry-1'));
        expect(
          find.descendant(of: first, matching: find.text('No Meta')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: first, matching: find.byTooltip('No Meta.mkv')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: second, matching: find.text('Blank Title')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: second, matching: find.text('07')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: second,
            matching: find.byTooltip('Blank Title.mkv'),
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'completed rows drop the percentage while unfinished rows keep it, using theme tokens',
      (tester) async {
        const done = '/videos/Done EP01.mkv';
        const partial = '/videos/Partial EP02.mkv';
        const current = '/videos/Current EP03.mkv';
        final controller = _DrawerController(
          PlaybackQueue(
            entries: [
              _queueEntry(done),
              _queueEntry(partial),
              _queueEntry(current),
            ],
            currentIndex: 2,
          ),
          recentEntries: <String, RecentWatchEntry>{
            done: _recent(done, 1.0),
            partial: _recent(partial, 0.42),
          },
        );
        addTearDown(controller.displayInfoListenable.dispose);
        final tokens = VelaVisualTokens.fromPreferences(
          const AppearancePreferences(accent: VelaAccentPalette.emeraldMint),
        );
        await _pumpDrawer(tester, controller, tokens: tokens);

        final doneRow = find.byKey(const ValueKey<String>('queue-entry-0'));
        final partialRow = find.byKey(const ValueKey<String>('queue-entry-1'));
        final currentRow = find.byKey(const ValueKey<String>('queue-entry-2'));

        expect(
          find.descendant(of: doneRow, matching: find.text('已看完')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: doneRow, matching: find.textContaining('100%')),
          findsNothing,
        );
        expect(
          find.descendant(of: doneRow, matching: find.textContaining('已看完 ·')),
          findsNothing,
        );

        expect(
          find.descendant(of: partialRow, matching: find.textContaining('42%')),
          findsOneWidget,
        );
        expect(
          find.descendant(of: partialRow, matching: find.textContaining('续播')),
          findsOneWidget,
        );
        final progressBars = tester
            .widgetList<LinearProgressIndicator>(
              find.descendant(
                of: partialRow,
                matching: find.byType(LinearProgressIndicator),
              ),
            )
            .toList();
        expect(progressBars, hasLength(1));
        expect(
          progressBars.single.valueColor?.value,
          tokens.accentColor,
        );
        expect(
          progressBars.single.valueColor?.value,
          isNot(const Color(0xFF00AEEC)),
        );

        final currentBadge = tester.widget<Text>(
          find.descendant(of: currentRow, matching: find.text('03')),
        );
        expect(currentBadge.style?.color, tokens.onAccentColor);

        final source = File(
          'lib/src/ui/episode_queue_drawer.dart',
        ).readAsStringSync();
        expect(source.contains('0xFF00AEEC'), isFalse);
      },
    );
  });

  group('W3D 8px control radius', () {
    testWidgets('OSD micro icon and pill buttons share the 8px control radius', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: <Widget>[
                VelaInteractiveIconButton(
                  icon: Icons.play_arrow_rounded,
                  onTap: () {},
                ),
                VelaInteractivePillButton(
                  label: '原画',
                  active: true,
                  accent: const Color(0xFF2DD4BF),
                  onTap: () {},
                ),
              ],
            ),
          ),
        ),
      );
      final iconContainer = tester.widget<AnimatedContainer>(
        find.descendant(
          of: find.byType(VelaInteractiveIconButton),
          matching: find.byType(AnimatedContainer),
        ),
      );
      expect(
        (iconContainer.decoration as BoxDecoration).borderRadius,
        _controlRadius,
      );
      final pillContainer = tester.widget<AnimatedContainer>(
        find.descendant(
          of: find.byType(VelaInteractivePillButton),
          matching: find.byType(AnimatedContainer),
        ),
      );
      expect(
        (pillContainer.decoration as BoxDecoration).borderRadius,
        _controlRadius,
      );
    });

    testWidgets('title bar action buttons use the 8px control radius', (
      tester,
    ) async {
      final controller = createTestPlayer(TestQualityEngine());
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomTitleBar(
              controller: controller,
              updateChecker: _NoOpReleaseUpdateChecker(),
            ),
          ),
        ),
      );
      await tester.pump();
      final decorations = tester
          .widgetList<AnimatedContainer>(
            find.descendant(
              of: find.byType(CustomTitleBar),
              matching: find.byType(AnimatedContainer),
            ),
          )
          .map((widget) => widget.decoration)
          .whereType<BoxDecoration>()
          .toList();
      expect(decorations, isNotEmpty);
      for (final decoration in decorations) {
        expect(decoration.borderRadius, _controlRadius);
      }
      expect(find.byType(CustomTitleBar), findsOneWidget);
    });

    testWidgets(
      'OSD bottom bar capsule, inputs and volume card use the 8px control radius',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final controller = createTestPlayer(TestQualityEngine());
        final focus = FocusNode();
        addTearDown(controller.dispose);
        addTearDown(focus.dispose);
        await tester.pumpWidget(_osdHarness(controller, focus));
        await tester.pump();

        final capsule = find.byKey(
          const ValueKey<String>('osd-danmaku-capsule-centered'),
        );
        expect(capsule, findsOneWidget);
        final capsuleDecorations = tester
            .widgetList<Container>(
              find.descendant(of: capsule, matching: find.byType(Container)),
            )
            .map((container) => container.decoration)
            .whereType<BoxDecoration>()
            .where((decoration) => decoration.borderRadius != null)
            .toList();
        expect(capsuleDecorations, isNotEmpty);
        for (final decoration in capsuleDecorations) {
          final radius = decoration.borderRadius! as BorderRadius;
          for (final corner in <Radius>[
            radius.topLeft,
            radius.topRight,
            radius.bottomLeft,
            radius.bottomRight,
          ]) {
            expect(corner.x, lessThanOrEqualTo(VelaVisualTokens.radiusControl));
          }
        }
        expect(
          capsuleDecorations.any(
            (decoration) =>
                decoration.borderRadius == _controlRadius,
          ),
          isTrue,
        );

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);
        await mouse.moveTo(
          tester.getCenter(find.byIcon(Icons.volume_up_rounded)),
        );
        await tester.pump(const Duration(milliseconds: 60));
        final volumeCard = find.byKey(const ValueKey('osd-volume-card'));
        expect(volumeCard, findsOneWidget);
        final volumeContainer = tester.widget<Container>(volumeCard);
        final volumeDecoration =
            volumeContainer.decoration! as BoxDecoration;
        expect(volumeDecoration.borderRadius, _controlRadius);
        await mouse.moveTo(const Offset(640, 200));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        await tester.tap(find.byTooltip('弹幕设置'));
        await tester.pumpAndSettle();
        final blockedField = find.byWidgetPredicate(
          (widget) =>
              widget is TextField &&
              widget.decoration?.hintText == '屏蔽词（逗号分隔，回车生效）',
        );
        expect(blockedField, findsOneWidget);
        final blockedFieldWidget = tester.widget<TextField>(blockedField);
        final border =
            blockedFieldWidget.decoration!.border! as OutlineInputBorder;
        expect(border.borderRadius, _controlRadius);
      },
    );
  });
}
