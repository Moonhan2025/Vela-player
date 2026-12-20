import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/diagnostics_pane.dart';
import 'package:vela_desktop/src/ui/control_center/playback_settings_pane.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';
import 'package:vela_desktop/src/ui/playback_end_overlay.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';
import 'package:vela_desktop/src/ui/vela_overlay_transition.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        createControlCenterTestController,
        kTestRuntimeConfig,
        testEnhancementStatus;

void main() {
  group('v0.10.6 W2C OSD & copy polish', () {
    testWidgets(
      'tracks popover subtitle delay stepper adjusts, resets, and avoids -0.0s',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final backend = _RecordingPlayerBackend();
        final media = ControlCenterFakeMediaProvider();
        final controller = VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig,
          playerBackend: backend,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: media,
          identityResolver: media,
          historyStore: LocalWatchHistoryStore(persistToDisk: false),
          settingsStore: AppSettingsStore(persistToDisk: false),
        );
        final focus = FocusNode();
        addTearDown(controller.dispose);
        addTearDown(focus.dispose);

        await controller.initialize();
        await controller.openMediaItem(
          const MediaItem(
            id: 'delay-ep',
            providerId: 'fake',
            kind: MediaSourceKind.localFile,
            displayTitle: 'Delay Test.mkv',
            locator: 'C:/videos/Delay Test.mkv',
          ),
          showToast: false,
        );

        await tester.pumpWidget(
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
          ),
        );

        await tester.tap(find.byKey(const ValueKey<String>('osd-subtitle-pill')));
        await tester.pumpAndSettle();

        final minus05 = find.byKey(const ValueKey<String>('osd-subtitle-delay-minus-05'));
        final minus01 = find.byKey(const ValueKey<String>('osd-subtitle-delay-minus-01'));
        final resetPill = find.byKey(const ValueKey<String>('osd-subtitle-delay-reset'));
        final plus01 = find.byKey(const ValueKey<String>('osd-subtitle-delay-plus-01'));
        final plus05 = find.byKey(const ValueKey<String>('osd-subtitle-delay-plus-05'));

        expect(minus05, findsOneWidget);
        expect(minus01, findsOneWidget);
        expect(resetPill, findsOneWidget);
        expect(plus01, findsOneWidget);
        expect(plus05, findsOneWidget);
        expect(find.descendant(of: resetPill, matching: find.text('0.0s')), findsOneWidget);

        await tester.ensureVisible(plus05);
        await tester.tap(plus05);
        await tester.pumpAndSettle();
        expect(controller.subDelaySecondsListenable.value, closeTo(0.5, 0.001));
        expect(backend.properties['sub-delay'], '0.5');
        expect(find.descendant(of: resetPill, matching: find.text('+0.5s')), findsOneWidget);

        await tester.tap(plus01);
        await tester.pumpAndSettle();
        expect(controller.subDelaySecondsListenable.value, closeTo(0.6, 0.001));
        expect(find.descendant(of: resetPill, matching: find.text('+0.6s')), findsOneWidget);

        await tester.tap(minus01);
        await tester.pumpAndSettle();
        expect(controller.subDelaySecondsListenable.value, closeTo(0.5, 0.001));

        // Adversarial float drift / negative zero check: +0.1 then -0.1, or tiny negative drift.
        await tester.tap(minus05);
        await tester.pumpAndSettle();
        await controller.setSubDelay(-0.002);
        await tester.pumpAndSettle();
        expect(find.descendant(of: resetPill, matching: find.text('0.0s')), findsOneWidget);
        expect(find.text('-0.0s'), findsNothing);

        await controller.setSubDelay(-0.04);
        await tester.pumpAndSettle();
        expect(find.text('-0.0s'), findsNothing);
        expect(find.descendant(of: resetPill, matching: find.text('0.0s')), findsOneWidget);

        // Negative delay then tap value pill to reset.
        await controller.resetSubDelay();
        await tester.pumpAndSettle();
        await tester.tap(minus05);
        await tester.pumpAndSettle();
        expect(controller.subDelaySecondsListenable.value, closeTo(-0.5, 0.001));
        expect(find.descendant(of: resetPill, matching: find.text('-0.5s')), findsOneWidget);

        await tester.tap(resetPill);
        await tester.pumpAndSettle();
        expect(controller.subDelaySecondsListenable.value, 0.0);
        expect(backend.properties['sub-delay'], '0.0');
        expect(find.descendant(of: resetPill, matching: find.text('0.0s')), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'tracks popover subtitle scale stepper syncs slider, avoids float drift, clamps 50%-200%, and fits fullscreen/720p',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final controller = createControlCenterTestController();
        final focus = FocusNode();
        addTearDown(controller.dispose);
        addTearDown(focus.dispose);

        await tester.pumpWidget(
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
          ),
        );

        await tester.tap(find.byKey(const ValueKey<String>('osd-subtitle-pill')));
        await tester.pumpAndSettle();

        final minusBtn = find.byKey(const ValueKey<String>('osd-subtitle-scale-minus'));
        final resetBtn = find.byKey(const ValueKey<String>('osd-subtitle-scale-reset'));
        final plusBtn = find.byKey(const ValueKey<String>('osd-subtitle-scale-plus'));
        final sliderFinder = find.byKey(const ValueKey<String>('osd-subtitle-scale'));

        expect(minusBtn, findsOneWidget);
        expect(resetBtn, findsOneWidget);
        expect(plusBtn, findsOneWidget);
        expect(sliderFinder, findsOneWidget);
        expect(find.descendant(of: resetBtn, matching: find.text('100%')), findsOneWidget);

        // Step down repeatedly across 0.8 (classic IEEE-754 drift point) down to 0.5 clamp.
        await tester.ensureVisible(minusBtn);
        for (final expectedScale in <double>[0.9, 0.8, 0.7, 0.6, 0.5]) {
          await tester.tap(minusBtn);
          await tester.pumpAndSettle();
          final actual = controller.playbackPreferencesNotifier.value.subtitlePresentation.scale;
          expect(actual, expectedScale);
          expect(tester.widget<Slider>(sliderFinder).value, expectedScale);
          expect(
            find.descendant(
              of: resetBtn,
              matching: find.text('${(expectedScale * 100).round()}%'),
            ),
            findsOneWidget,
          );
        }

        // Extra tap below minScale stays clamped at 0.5 (50%).
        await tester.tap(minusBtn);
        await tester.pumpAndSettle();
        expect(controller.playbackPreferencesNotifier.value.subtitlePresentation.scale, 0.5);
        expect(find.descendant(of: resetBtn, matching: find.text('50%')), findsOneWidget);

        // Tap reset pill -> 100% (1.0).
        await tester.tap(resetBtn);
        await tester.pumpAndSettle();
        expect(controller.playbackPreferencesNotifier.value.subtitlePresentation.scale, 1.0);
        expect(tester.widget<Slider>(sliderFinder).value, 1.0);
        expect(find.descendant(of: resetBtn, matching: find.text('100%')), findsOneWidget);

        // Drag slider mid-drag, then click + -> clears drag state & steps cleanly.
        tester.widget<Slider>(sliderFinder).onChanged!(1.3);
        await tester.pump();
        await tester.tap(plusBtn);
        await tester.pumpAndSettle();
        expect(controller.playbackPreferencesNotifier.value.subtitlePresentation.scale, 1.4);
        expect(tester.widget<Slider>(sliderFinder).value, 1.4);

        // Step up to 2.0 (200%) and verify upper clamp.
        for (var i = 0; i < 8; i++) {
          await tester.tap(plusBtn);
          await tester.pumpAndSettle();
        }
        expect(controller.playbackPreferencesNotifier.value.subtitlePresentation.scale, 2.0);
        expect(tester.widget<Slider>(sliderFinder).value, 2.0);
        expect(find.descendant(of: resetBtn, matching: find.text('200%')), findsOneWidget);

        // Verify zero overflow at fullscreen 1920x1080 as well.
        await tester.binding.setSurfaceSize(const Size(1920, 1080));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'PlaybackEndOverlay inherits VelaAppearanceScope accent, surface, hairline border, and card/control radii',
      (WidgetTester tester) async {
        final tokens = VelaVisualTokens.fromPreferences(
          const AppearancePreferences(
            accent: VelaAccentPalette.skyCyan,
            oledPureBlack: true,
          ),
        );
        var replayed = 0;
        var queued = 0;
        var homed = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: tokens,
              child: Scaffold(
                body: PlaybackEndOverlay(
                  currentTitle: 'Frieren - 01',
                  onReplay: () => replayed++,
                  onOpenQueue: () => queued++,
                  onHome: () => homed++,
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 220));

        expect(find.byKey(const ValueKey<String>('playback-end-overlay')), findsOneWidget);
        expect(find.byType(VelaOverlayTransition), findsWidgets);
        expect(tester.binding.transientCallbackCount, 0);

        // Scrim uses refined Cinema Dissolve dark tone (~0xC2000000).
        final scrim = tester.widget<ColoredBox>(
          find.descendant(
            of: find.byKey(const ValueKey<String>('playback-end-overlay')),
            matching: find.byType(ColoredBox),
          ).first,
        );
        expect(scrim.color, const Color(0xC2000000));

        // Flag icon and primary replay button inherit skyCyan, never hardcoded #FB7299.
        final flagIcon = tester.widget<Icon>(find.byIcon(Icons.flag_rounded));
        expect(flagIcon.color, tokens.accentColor);
        expect(flagIcon.color, isNot(const Color(0xFFFB7299)));

        final replayBtn = tester.widget<FilledButton>(
          find.byKey(const ValueKey<String>('end-replay')),
        );
        expect(
          replayBtn.style?.backgroundColor?.resolve(<WidgetState>{}),
          tokens.accentColor,
        );
        expect(
          replayBtn.style?.shape?.resolve(<WidgetState>{}),
          const RoundedRectangleBorder(
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
          ),
        );

        // Card container uses cardRadius and hairlineBorderColor.
        final cardContainer = tester.widget<Container>(
          find.descendant(
            of: find.byKey(const ValueKey<String>('playback-end-overlay')),
            matching: find.byWidgetPredicate(
              (w) =>
                  w is Container &&
                  w.decoration is BoxDecoration &&
                  (w.decoration! as BoxDecoration).borderRadius ==
                      VelaVisualTokensFlutterX.cardRadius,
            ),
          ),
        );
        final decoration = cardContainer.decoration! as BoxDecoration;
        expect(decoration.border, Border.all(color: tokens.hairlineBorderColor));

        await tester.tap(find.byKey(const ValueKey<String>('end-replay')));
        await tester.tap(find.byKey(const ValueKey<String>('end-queue')));
        await tester.tap(find.byKey(const ValueKey<String>('end-home')));
        expect(replayed, 1);
        expect(queued, 1);
        expect(homed, 1);
      },
    );

    testWidgets(
      'PlaybackSettingsPane renders 跳过启动动画 toggle wired to runtimePrefs.skipStartupSplash',
      (WidgetTester tester) async {
        final store = AppSettingsStore(persistToDisk: false);
        await store.load();
        final controller = createControlCenterTestController(settingsStore: store);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: PlaybackSettingsPane(controller: controller)),
          ),
        );
        await tester.pump();

        final row = find.byKey(const ValueKey<String>('playback-skip-startup-splash-switch'));
        expect(row, findsOneWidget);
        expect(find.text('跳过启动动画'), findsOneWidget);
        expect(find.text('启动后直接进入主页'), findsOneWidget);

        Switch toggle() => tester.widget<Switch>(
          find.descendant(of: row, matching: find.byType(Switch)),
        );
        expect(controller.runtimePreferencesListenable.value.skipStartupSplash, isFalse);
        expect(toggle().value, isFalse);

        await tester.ensureVisible(row);
        await tester.tap(row);
        await tester.pumpAndSettle();

        expect(controller.runtimePreferencesListenable.value.skipStartupSplash, isTrue);
        expect(toggle().value, isTrue);
        expect(store.skipStartupSplash, isTrue);

        await tester.tap(row);
        await tester.pumpAndSettle();
        expect(controller.runtimePreferencesListenable.value.skipStartupSplash, isFalse);
        expect(toggle().value, isFalse);
      },
    );

    testWidgets(
      'final jargon sweep replaces sidecar and Plan B wording in DanmakuSearchDialog, DiagnosticsPane, and MediaStatsOverlay',
      (WidgetTester tester) async {
        // 1. DanmakuSearchDialog copy check (header, busy spinner, error message).
        final slowGate = Completer<void>();
        final dir = await tester.runAsync(
          () => Directory.systemTemp.createTemp('vela_w2c_jargon_'),
        );
        addTearDown(() => dir!.deleteSync(recursive: true));
        final pipeline = _TestJargonDanmakuPipeline(
          userDanmakuDir: dir!.path,
          onSearch: () async {
            await slowGate.future;
            return const <DanmuAnimeSearchResult>[];
          },
        );
        addTearDown(pipeline.dispose);
        final media = ControlCenterFakeMediaProvider();
        final controller = VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig,
          playerBackend: _RecordingPlayerBackend(),
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: pipeline,
          mediaProvider: media,
          identityResolver: media,
          historyStore: LocalWatchHistoryStore(persistToDisk: false),
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DanmakuSearchDialog(
                controller: controller,
                initialKeyword: 'Frieren',
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('通过弹幕服务搜索番剧并绑定单集弹幕 (Ctrl+D)'), findsOneWidget);
        expect(find.text('正在查询弹幕服务…'), findsOneWidget);
        expect(find.textContaining('侧车'), findsNothing);

        slowGate.complete();
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();

        expect(find.textContaining('弹幕服务暂不可用：'), findsOneWidget);
        expect(find.textContaining('侧车'), findsNothing);

        // 2. DiagnosticsPane on-screen row uses 渲染窗口句柄 instead of Plan B wid.
        final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());
        addTearDown(status.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DiagnosticsPane(
                controller: controller,
                enhancementStatus: status,
                snapshotLoader: () async => const StartupEnvironmentSnapshot(
                  status: StartupStatus.ready,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('渲染窗口句柄'), findsOneWidget);
        expect(find.text('Plan B wid'), findsNothing);

        // 3. MediaStatsOverlay copy report uses [第 2 页 · 渲染与性能] without Plan B.
        String? copiedReport;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (MethodCall call) async {
            if (call.method == 'Clipboard.setData') {
              copiedReport =
                  (call.arguments as Map<Object?, Object?>)['text'] as String?;
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        });
        final uiFps = ValueNotifier<double>(120.0);
        addTearDown(uiFps.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: MediaStatsOverlay(
                controller: controller,
                mode: MediaStatsOverlayMode.pinned,
                uiFpsListenable: uiFps,
                onClose: () {},
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey<String>('media-stats-copy')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(copiedReport, contains('[第 2 页 · 渲染与性能]'));
        expect(copiedReport, isNot(contains('Plan B')));
      },
    );

    test(
      'lib/src/ui/** contains zero user-facing string literals with Plan B / 侧车 / BYOR / VelaDataDir / rehost',
      () {
        final uiDir = Directory('lib/src/ui');
        expect(uiDir.existsSync(), isTrue);
        final forbidden = RegExp(
          r'Plan\s*B|侧车|BYOR|VelaDataDir|rehost',
          caseSensitive: false,
        );
        final violations = <String>[];
        for (final entity in uiDir.listSync(recursive: true)) {
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          final lines = entity.readAsLinesSync();
          for (var i = 0; i < lines.length; i++) {
            final line = lines[i];
            final trimmed = line.trimLeft();
            if (trimmed.startsWith('//') || trimmed.startsWith('///') || trimmed.startsWith('*')) {
              continue;
            }
            // Extract actual string literal segments on this line (outside comments
            // and `${...}` expression interpolations).
            final codePart = _stripLineCommentOutsideStrings(line);
            for (final literal in _extractStringLiteralSegments(codePart)) {
              if (codePart.contains('ValueKey') &&
                  literal.contains('enhancement-source-byor')) {
                continue;
              }
              if (forbidden.hasMatch(literal)) {
                violations.add('${entity.path}:${i + 1}: $literal');
              }
            }
          }
        }
        expect(violations, isEmpty, reason: 'Found forbidden UI jargon literals:\n${violations.join('\n')}');
      },
    );
  });
}

List<String> _extractStringLiteralSegments(String line) {
  final segments = <String>[];
  String? quote;
  final current = StringBuffer();
  var i = 0;
  while (i < line.length) {
    final ch = line[i];
    if (quote == null) {
      if (ch == '\'' || ch == '"') {
        quote = ch;
        current.clear();
      }
      i++;
      continue;
    }
    if (ch == '\\' && i + 1 < line.length) {
      current.write(line.substring(i, i + 2));
      i += 2;
      continue;
    }
    if (ch == r'$' && i + 1 < line.length && line[i + 1] == '{') {
      // Skip interpolated Dart expression `${...}` without treating it as text.
      var depth = 1;
      i += 2;
      while (i < line.length && depth > 0) {
        if (line[i] == '{') {
          depth++;
        } else if (line[i] == '}') {
          depth--;
        }
        i++;
      }
      continue;
    }
    if (ch == quote) {
      segments.add(current.toString());
      quote = null;
      i++;
      continue;
    }
    current.write(ch);
    i++;
  }
  return segments;
}

String _stripLineCommentOutsideStrings(String line) {
  String? quote;
  for (var i = 0; i < line.length - 1; i++) {
    final ch = line[i];
    if (quote == null) {
      if (ch == '\'' || ch == '"') {
        quote = ch;
      } else if (ch == '/' && line[i + 1] == '/') {
        return line.substring(0, i);
      }
    } else if (ch == '\\') {
      i++;
    } else if (ch == quote) {
      quote = null;
    }
  }
  return line;
}

class _RecordingPlayerBackend extends ControlCenterFakePlayerBackend {
  final Map<String, String> properties = <String, String>{};

  @override
  Future<void> setEngineProperty(String name, String value) async {
    properties[name] = value;
  }

  @override
  Future<String?> getEngineProperty(String name) async => properties[name];
}

class _FakeSidecarLifecycle implements SidecarLifecycle {
  @override
  SidecarLifecycleState get state => SidecarLifecycleState.stopped;

  @override
  String get lastError => '服务未响应';

  @override
  String get sidecarLogPath => '';

  @override
  Future<bool> ensureSidecarAvailable() async => false;
}

class _TestJargonDanmakuPipeline extends VelaDanmakuPipeline {
  _TestJargonDanmakuPipeline({
    required super.userDanmakuDir,
    required this.onSearch,
  });

  final Future<List<DanmuAnimeSearchResult>> Function() onSearch;
  final _lifecycle = _FakeSidecarLifecycle();

  @override
  SidecarLifecycle? get sidecarLifecycle => _lifecycle;

  @override
  Future<List<DanmuAnimeSearchResult>> searchSidecarAnime(
    String keyword, {
    DanmuManualQuery? query,
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) =>
      onSearch();
}
