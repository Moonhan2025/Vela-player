import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/chromatic_mist_background.dart';
import 'package:vela_desktop/src/ui/control_center/appearance_settings_pane.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';
import 'package:vela_desktop/src/ui/home_shelf_cover_coordinator.dart';

import 'control_center_ui_test.dart' show createControlCenterTestController;

const _tint = 0xFF504230;

class _MountedContext extends Fake implements BuildContext {
  @override
  bool get mounted => true;
}

class _PreparedCoverCache extends RecentThumbCache {
  _PreparedCoverCache(this.files);

  final Map<String, File> files;

  @override
  Future<Map<String, File>> precacheTopEntries(
    BuildContext context,
    Iterable<RecentWatchEntry> entries, {
    Duration? timeout,
  }) async => files;
}

List<RadialGradient> _stageGradients(WidgetTester tester) =>
    tester.widgetList<DecoratedBox>(find.descendant(
      of: find.byKey(const ValueKey('empty-stage-mask')),
      matching: find.byType(DecoratedBox),
    )).map((box) => box.decoration).whereType<BoxDecoration>()
        .map((decoration) => decoration.gradient).whereType<RadialGradient>()
        .toList();

Color _mask(WidgetTester tester) => tester.widget<ColoredBox>(
  find.byKey(const ValueKey('empty-stage-mask')),
).color;

HomeShelfCoverCoordinator _coordinator(Future<int?> Function(File) sample) =>
    HomeShelfCoverCoordinator(
      readController: () => throw StateError('no controller needed'),
      readCache: () => throw StateError('no cache needed'),
      readLibmpvPath: () => null,
      readContext: () => throw StateError('no context needed'),
      isMounted: () => true,
      sampleAmbientTint: sample,
    );

void main() {
  testWidgets('OLED keeps the stage pure black even with a tint', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final tint = ValueNotifier<int?>(_tint);
    addTearDown(tint.dispose);
    const oled = AppearancePreferences(oledPureBlack: true);
    await tester.pumpWidget(MaterialApp(
      home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(oled),
        child: Scaffold(body: EmptyStageHome(
          controller: controller,
          ambientTintArgb: tint,
        )),
      ),
    ));
    expect(_mask(tester), const Color(0xFF000000));
    expect(_stageGradients(tester), isEmpty);
    expect(find.byKey(const ValueKey('empty-stage-precision-grid')), findsNothing);
  });

  testWidgets('home slot renders neutral slate glow when tint is disabled/absent and clamped cover glow when enabled',
      (tester) async {
    final controller = createControlCenterTestController();
    final appearance = ValueNotifier(AppearancePreferences.defaults);
    final thumbnails = ValueNotifier<Map<String, File>>(const {});
    final tint = ValueNotifier<int?>(null);
    addTearDown(controller.dispose);
    addTearDown(appearance.dispose);
    addTearDown(thumbnails.dispose);
    addTearDown(tint.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: HomeLandingSlot(
      controller: controller,
      appearance: appearance,
      thumbnails: thumbnails,
      ambientTintArgb: tint,
      brandMarkKey: GlobalKey(),
      hideBrandMark: false,
      onOpenControlCenter: () {},
    ))));

    final offPalette = AmbientTintColor.resolveHomeGlowPalette(
      ambientTintArgb: null,
    );
    final mist = VelaVisualTokens.fromPreferences(AppearancePreferences.defaults)
        .ambientBlobColors.map((argb) => Color(argb).withValues(alpha: .84));
    final baseline = _stageGradients(tester);
    expect(_mask(tester), const Color(0xFF0D0D0D));
    expect(baseline.map((gradient) => gradient.colors.first), <Color>[
      ...mist,
      Color(offPalette.primaryGlowArgb),
      Color(offPalette.secondaryGlowArgb),
    ]);

    final onPalette = AmbientTintColor.resolveHomeGlowPalette(
      ambientTintArgb: _tint,
    );
    tint.value = _tint;
    await tester.pump();
    expect(_stageGradients(tester).map((gradient) => gradient.colors.first),
        <Color>[
          ...mist,
          Color(onPalette.primaryGlowArgb),
          Color(onPalette.secondaryGlowArgb),
        ]);
    expect(tester.binding.hasScheduledFrame, isFalse);
    appearance.value = appearance.value.copyWith(homeAmbientTintEnabled: false);
    await tester.pump();
    expect(_stageGradients(tester), baseline);
    expect(_mask(tester), const Color(0xFF0D0D0D));
    appearance.value = const AppearancePreferences(oledPureBlack: true);
    await tester.pump();
    expect(_mask(tester), const Color(0xFF000000));
    expect(_stageGradients(tester), isEmpty);
  });

  testWidgets('cinema mist ignores legacy cover updates immediately when tint is off',
      (tester) async {
    final controller = createControlCenterTestController();
    final ambient = ChromaticAmbientController()..setLegacyAmbientTint(_tint);
    addTearDown(controller.dispose);
    addTearDown(ambient.dispose);
    const prefs = AppearancePreferences(qualityTier: VisualQualityTier.cinema);
    final accent = prefs.accent.primaryArgb;
    Widget host(bool enabled) => MaterialApp(
      home: ChromaticAmbientScope(
        controller: ambient,
        child: Scaffold(body: EmptyStageHome(
          controller: controller,
          backgroundTexture: HomeBackgroundTexture.pure,
          appearancePreferences: prefs.copyWith(homeAmbientTintEnabled: enabled),
        )),
      ),
    );
    void expectMist(int seed) {
      final colors = projectCinemaMistColors(
        seedArgb: seed,
        isLight: false,
        accentArgb: accent,
      );
      expect(_stageGradients(tester).take(3).map((gradient) => gradient.colors.first),
          colors.map((argb) => Color(argb).withValues(alpha: .84)));
    }
    await tester.pumpWidget(host(true));
    expectMist(_tint);
    await tester.pumpWidget(host(false));
    expectMist(accent);
    ambient.setLegacyAmbientTint(0xFF00FF00);
    await tester.pump();
    expectMist(accent);
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(host(true));
    await tester.pumpAndSettle();
    expectMist(0xFF00FF00);
  });

  testWidgets('appearance switch disables under OLED and retains preference',
      (tester) async {
    final appearance = ValueNotifier(const AppearancePreferences(oledPureBlack: true));
    addTearDown(appearance.dispose);
    var updates = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: AppearanceSettingsPane(
      preferencesListenable: appearance,
      onAccentChanged: (_) {},
      onOledPureBlackChanged: (_) {},
      onReduceMotionChanged: (_) {},
      onBackgroundTextureChanged: (_) {},
      onHomeAmbientTintChanged: (value) {
        updates++;
        appearance.value = appearance.value.copyWith(homeAmbientTintEnabled: value);
      },
    ))));

    final tile = find.ancestor(
      of: find.text('主页封面环境光微渗色'), matching: find.byType(SwitchListTile),
    );
    expect(tester.widget<SwitchListTile>(tile).onChanged, isNull);
    expect(appearance.value.homeAmbientTintEnabled, isTrue);
    appearance.value = appearance.value.copyWith(oledPureBlack: false);
    await tester.pump();
    expect(tester.widget<SwitchListTile>(tile).value, isTrue);
    await tester.ensureVisible(tile);
    await tester.tap(tile);
    expect(updates, 1);
    expect(appearance.value.homeAmbientTintEnabled, isFalse);
  });

  test('a cover result that arrives after dispose is ignored', () async {
    final pending = Completer<int?>();
    final coordinator = _coordinator((_) => pending.future);
    expect(coordinator.ambientTintArgb.value, isNull);
    var notifications = 0;
    coordinator.ambientTintArgb.addListener(() => notifications++);
    final request = coordinator.selectAmbientCover(File('cover.png'));
    coordinator.dispose();
    pending.complete(_tint);
    await request;
    expect(notifications, 0);
  });

  test('selecting the same path does not resample', () async {
    var samples = 0;
    final coordinator = _coordinator((_) async {
      samples++;
      return _tint;
    });
    addTearDown(coordinator.dispose);
    await coordinator.selectAmbientCover(File('cover.png'));
    await coordinator.selectAmbientCover(File('cover.png'));
    expect(samples, 1);
    expect(coordinator.ambientTintArgb.value, _tint);
  });

  test('prepared covers follow visible shelf order and prefer Bangumi art', () async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final older = RecentWatchEntry(
      locator: 'Older Show - 01.mkv',
      displayTitle: 'Older Show',
      episodeKey: 'older',
      lastPosition: Duration.zero,
      duration: const Duration(minutes: 24),
      lastOpenedAt: DateTime.utc(2026, 1, 1),
      thumbnailKey: 'old-thumb',
    );
    final newer = RecentWatchEntry(
      locator: 'Newer Show - 01.mkv',
      displayTitle: 'Newer Show',
      episodeKey: 'newer',
      lastPosition: Duration.zero,
      duration: const Duration(minutes: 24),
      lastOpenedAt: DateTime.utc(2026, 1, 2),
      thumbnailKey: 'new-thumb',
      bangumiCoverUrl: 'https://cover.example/newer.jpg',
    );
    await controller.historyStore.upsert(older);
    await controller.historyStore.upsert(newer);
    final cache = _PreparedCoverCache({
      'old-thumb': File('older.jpg'),
      'new-thumb': File('newer.jpg'),
      'bgm_${newer.bangumiCoverKey}': File('bangumi.jpg'),
    });
    final sampled = <String>[];
    final coordinator = HomeShelfCoverCoordinator(
      readController: () => controller,
      readCache: () => cache,
      readLibmpvPath: () => null,
      readContext: _MountedContext.new,
      isMounted: () => true,
      sampleAmbientTint: (file) async {
        sampled.add(file.path);
        return _tint;
      },
    );
    addTearDown(coordinator.dispose);
    final tintReady = Completer<int>();
    coordinator.ambientTintArgb.addListener(() {
      final tint = coordinator.ambientTintArgb.value;
      if (tint != null && !tintReady.isCompleted) tintReady.complete(tint);
    });
    await coordinator.prepareStartupCovers(
      _MountedContext(),
      startupSetup: Future<void>.value(),
      splashDone: () => false,
    );
    expect(sampled, ['bangumi.jpg']);
    expect(await tintReady.future.timeout(const Duration(seconds: 1)), _tint);

    await controller.removeRecentEntry(newer.locator);
    coordinator.syncRecentCover(wasMediaVisible: false);
    expect(sampled, ['bangumi.jpg', 'older.jpg']);
    await controller.removeRecentEntry(older.locator);
    coordinator.syncRecentCover(wasMediaVisible: false);
    expect(coordinator.ambientTintArgb.value, isNull);
  });

  test('latest cover wins and clearing invalidates pending work', () async {
    final first = Completer<int?>();
    final last = Completer<int?>();
    final coordinator = _coordinator(
      (file) => file.path == 'first.png' ? first.future : last.future,
    );
    addTearDown(coordinator.dispose);
    const newer = 0xFF305042;
    final oldRequest = coordinator.selectAmbientCover(File('first.png'));
    final newRequest = coordinator.selectAmbientCover(File('last.png'));
    last.complete(newer);
    await newRequest;
    first.complete(_tint);
    await oldRequest;
    expect(coordinator.ambientTintArgb.value, newer);
    final cleared = coordinator.selectAmbientCover(File('first.png'));
    await coordinator.selectAmbientCover(null);
    await cleared;
    expect(coordinator.ambientTintArgb.value, isNull);
  });
}
