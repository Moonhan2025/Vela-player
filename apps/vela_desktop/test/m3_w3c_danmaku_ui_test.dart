import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart' show DialogDanmaku;
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart' show DanmuApiSidecarClient, DanmuManualQuery;
import 'package:vela_desktop/src/danmaku/danmu_api_models.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/danmaku_source_status_widgets.dart';

import 'control_center_ui_test.dart' show createControlCenterTestController;

const List<String> _bannedJargon = <String>[
  '侧车',
  'Plan B',
  'VelaDataDir',
  'BYOR',
  'DPAPI',
  'conf overlay',
  'rehost',
  'M5b',
  'backend=TensorRT',
];

Widget _wrap(Widget child) {
  final tokens = VelaVisualTokens.fromPreferences(
    AppearancePreferences.defaults,
  );
  return MaterialApp(
    home: VelaAppearanceScope(
      tokens: tokens,
      child: Builder(
        builder: (context) => Theme(
          data: controlCenterTheme(context, tokens),
          child: Scaffold(body: child),
        ),
      ),
    ),
  );
}

List<DanmakuSourceStatusSnapshot> _eightSnapshots() {
  final updatedAt = DateTime(2026, 12, 14);
  DanmakuSourceStatusSnapshot snap(
    String key,
    String name,
    DanmakuSourceHealthState state, {
    int hitCount = 0,
    bool enabled = true,
    int cooldown = 0,
  }) => DanmakuSourceStatusSnapshot(
    sourceKey: key,
    displayName: name,
    enabled: enabled,
    state: state,
    hitCount: hitCount,
    cooldownRemainingMs: cooldown,
    providerManaged: true,
    updatedAt: updatedAt,
  );
  return <DanmakuSourceStatusSnapshot>[
    snap('s0', '来源未查询', DanmakuSourceHealthState.unqueried),
    snap('s1', '来源查询中', DanmakuSourceHealthState.querying),
    snap('s2', '来源命中', DanmakuSourceHealthState.hit, hitCount: 12),
    snap('s3', '来源未找到', DanmakuSourceHealthState.notFound),
    snap('s4', '来源超时', DanmakuSourceHealthState.timeout),
    snap(
      's5',
      '来源冷却',
      DanmakuSourceHealthState.cooldown,
      cooldown: 5000,
    ),
    snap(
      's6',
      '来源关闭',
      DanmakuSourceHealthState.disabled,
      enabled: false,
    ),
    snap('s7', '来源不可用', DanmakuSourceHealthState.unavailable),
  ];
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey<String>(key));
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pump();
}

Future<void> _pumpPane(
  WidgetTester tester,
  Widget pane,
) async {
  await tester.binding.setSurfaceSize(const Size(900, 1000));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(_wrap(pane));
  await tester.pump();
}

DanmakuComment _comment(String id) => DanmakuComment(
  id: id,
  sourceId: 'danmu_api',
  timestamp: Duration(seconds: 1),
  text: '弹幕 $id',
  mode: DanmakuMode.scrollRtl,
  colorArgb: 0xFFFFFFFF,
);

DanmuDirectUrlFetchResult _directResult(int count, {String? errorCode}) {
  return DanmuDirectUrlFetchResult(
    comments: <DanmakuComment>[
      for (var i = 0; i < count; i++) _comment('c$i'),
    ],
    platformId: 'bilibili',
    canonicalTargetKey: 'bilibili:video:BV1GJ411x7h7',
    isRebuildable: true,
    serverUrl: 'http://127.0.0.1:9321/87654321',
    serverLabel: 'danmu_api',
    errorCode: errorCode,
  );
}

void main() {
  testWidgets('search switches streaming queries and keeps the episode session', (tester) async {
    final lateOld = Completer<http.Response>();
    final lateNew = Completer<http.Response>();
    http.Response result(int id, String title) =>
        http.Response('{"animes":[{"animeId":$id,"animeTitle":"$title"}]}', 200);
    const endpoint = 'http://127.0.0.1:9321/aggregate';
    final client = DanmuApiSidecarClient(
      baseEndpoint: endpoint,
      serverEndpoints: const [(url: 'https://second.invalid', label: 'Second')],
      httpClient: MockClient((request) async {
        final url = request.url;
        if (url.path.endsWith('/favorite/list')) return http.Response('{"success":true}', 200);
        if (url.path.endsWith('/bangumi/2')) {
          return http.Response('{"bangumi":{"episodes":[{"episodeId":42,"episodeNumber":"1","episodeTitle":"Pilot"}]}}', 200);
        }
        final old = url.queryParameters['keyword'] == 'old';
        if (url.host == 'second.invalid') return old ? lateOld.future : lateNew.future;
        return old ? result(1, 'First') : result(2, 'Current');
      }),
    );
    final controller = createControlCenterTestController(
      danmakuPipeline: VelaDanmakuPipeline(sidecarClient: client),
    );
    addTearDown(controller.dispose);
    await _pumpPane(tester, DanmakuSearchDialog(controller: controller, initialKeyword: 'old'));
    expect(find.text('First'), findsOneWidget);
    expect(find.byKey(const ValueKey('danmaku-search-streaming')), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'new');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    lateOld.complete(result(3, 'Stale'));
    await tester.pump();
    expect(find.text('Current'), findsOneWidget);
    expect(find.text('First'), findsNothing);
    expect(find.text('Stale'), findsNothing);
    expect(find.byKey(const ValueKey('danmaku-search-streaming')), findsOneWidget);
    lateNew.complete(result(4, 'Additional'));
    await tester.pump();
    await _tapKey(tester, 'danmaku-deferred-results');
    expect(find.text('Additional'), findsOneWidget);
    expect(find.text('Stale'), findsNothing);
    final query = DanmuManualQuery();
    final actions = controller.danmakuSearch;
    final episodes = await actions.episodes('2', serverUrl: endpoint, query: query);
    expect(episodes.single.episodeId, 42);
    expect(query.sidecarSessionId, same(client.sidecarSessionId));
    // A direct tear-off preserves every named argument, including catalog and inheritance.
    expect(actions.bind, controller.danmakuSessionCoordinator.bindDanmakuEpisode);
  });

  group('W3C DanmakuSettingsPane', () {
    testWidgets('only an unconfirmed supplement shows a pending label', (
      tester,
    ) async {
      final pipeline = VelaDanmakuPipeline();
      final controller = createControlCenterTestController(
        danmakuPipeline: pipeline,
      );
      addTearDown(controller.dispose);
      controller.danmakuSessionCoordinator.attach();
      const extra = VelaDanmakuPipeline.supplementalSourceId;
      for (final id in ['danmu_api', extra]) {
        await pipeline.applyRemoteArchiveComments(
          episodeKey: 'episode',
          sourceId: id,
          comments: [_comment(id)],
          label: id,
          serverUrl: 'https://example.org',
          serverLabel: 'example',
          persistToArchive: false,
        );
      }
      await _pumpPane(tester, DanmakuSettingsPane(controller: controller));
      expect(find.textContaining('待确认'), findsOneWidget);
      await controller.toggleSourceEnabled(extra, true);
      await tester.pump();
      expect(find.textContaining('待确认'), findsNothing);
    });

    testWidgets('endpoint is read-only and managed toggles fence old requests', (
      tester,
    ) async {
      final pipeline = VelaDanmakuPipeline();
      final controller = createControlCenterTestController(
        danmakuPipeline: pipeline,
      );
      addTearDown(controller.dispose);
      final pending = Completer<void>();
      final snapshots = [
        DanmakuSourceStatusSnapshot(
          sourceKey: 'endpoint:0',
          displayName: '服务地址',
          providerManaged: false,
          enabled: true,
          state: DanmakuSourceHealthState.unqueried,
          updatedAt: DateTime(2026),
        ),
        _eightSnapshots().first,
      ];
      await _pumpPane(
        tester,
        DanmakuSettingsPane(
          controller: controller,
          sourceStatusSnapshots: snapshots,
          onSourceEnabledChanged: (_, _) => pending.future,
        ),
      );
      expect(find.text('服务地址'), findsOneWidget);
      final old = pipeline.currentFence;
      final toggle = find.byKey(const ValueKey('danmaku-source-toggle-s0'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pump();
      expect(pipeline.matchesFence(old), isFalse);
      pending.complete();
      await tester.pump();
      expect(
        find.byKey(const ValueKey('danmaku-source-toggle-endpoint:0')),
        findsNothing,
      );
    });

    testWidgets(
      'unifies grouped cards, 86px slider columns and removes duplicate pane header',
      (tester) async {
        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        await _pumpPane(tester, DanmakuSettingsPane(controller: controller));

        expect(find.byType(ControlCenterPaneHeader), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('control-center-danmaku-pane')),
          findsOneWidget,
        );

        final sliders = tester
            .widgetList<ControlCenterSliderRow>(
              find.byType(ControlCenterSliderRow),
            )
            .toList();
        expect(sliders, isNotEmpty);
        for (final slider in sliders) {
          expect(slider.labelWidth, 86);
          expect(slider.valueWidth, 86);
        }
        expect(
          find.byKey(
            const ValueKey<String>('danmaku-bottom-safe-margin-slider'),
          ),
          findsOneWidget,
        );

        for (final title in <String>[
          '弹幕显示',
          '屏内互动与显示',
          '显示与排版',
          '离线弹幕缓存',
          '弹幕服务与来源',
          '弹幕网络代理',
          '过滤与去重',
          '字体与描边',
          '屏蔽规则中心',
        ]) {
          final finder = find.text(title);
          expect(finder, findsOneWidget, reason: title);
          expect(
            find.ancestor(
              of: finder,
              matching: find.byType(ControlCenterGroupedCard),
            ),
            findsNothing,
            reason: '$title 应位于卡片上方',
          );
        }

        final dividers = tester
            .widgetList<Divider>(
              find.descendant(
                of: find.byType(ControlCenterGroupedCard),
                matching: find.byType(Divider),
              ),
            )
            .toList();
        expect(dividers, isNotEmpty);
        for (final divider in dividers) {
          expect(divider.height, 1);
          expect(divider.thickness, 1);
        }

        final opacitySlider = find.byKey(
          const ValueKey<String>('danmaku-opacity-slider'),
        );
        final marginSlider = find.byKey(
          const ValueKey<String>('danmaku-bottom-safe-margin-slider'),
        );
        await tester.ensureVisible(marginSlider);
        await tester.pump();
        final opacityRect = tester.getRect(opacitySlider);
        final marginRect = tester.getRect(marginSlider);
        expect(
          (opacityRect.left - marginRect.left).abs(),
          lessThanOrEqualTo(0.5),
        );
        expect(
          (opacityRect.right - marginRect.right).abs(),
          lessThanOrEqualTo(0.5),
        );
      },
    );

    testWidgets('inline interaction and HDR adaptive controls fire callbacks', (
      tester,
    ) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      var inlineCalls = 0;
      var hdrCalls = 0;
      final strengthCalls = <double>[];

      await _pumpPane(
        tester,
        DanmakuSettingsPane(
          controller: controller,
          inlineInteractionEnabled: true,
          onInlineInteractionChanged: (value) async => inlineCalls++,
          hdrAdaptiveEnabled: false,
          onHdrAdaptiveChanged: (value) async => hdrCalls++,
          hdrAdaptiveStrength: 0.5,
          onHdrAdaptiveStrengthChanged: (value) async =>
              strengthCalls.add(value),
        ),
      );

      expect(find.textContaining('暂停时直接点，播放时按住 Alt 再点。'), findsOneWidget);
      await _tapKey(tester, 'danmaku-inline-interaction-switch');
      expect(inlineCalls, 1);
      await _tapKey(tester, 'danmaku-hdr-adaptive-switch');
      expect(hdrCalls, 1);

      final slider = find.byKey(
        const ValueKey<String>('danmaku-hdr-adaptive-strength-slider'),
      );
      await tester.ensureVisible(slider);
      tester.widget<Slider>(slider).onChanged!(0.8);
      await tester.pump();
      expect(strengthCalls, <double>[0.8]);
    });

    testWidgets(
      'offline archive shows usage, adjustable limit and one-click clear',
      (tester) async {
        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        const stats = OfflineDanmakuArchiveStats(
          uniqueBodyCount: 2,
          indexEntryCount: 3,
          uniquePhysicalBytes: 12 * 1024 * 1024,
          totalCommentCount: 120,
          maxBytes: kDefaultOfflineArchiveMaxBytes,
        );
        var cleared = 0;
        final limitCalls = <int>[];

        await _pumpPane(
          tester,
          DanmakuSettingsPane(
            controller: controller,
            offlineArchiveStats: stats,
            offlineArchiveMaxBytes: kDefaultOfflineArchiveMaxBytes,
            onOfflineArchiveMaxBytesChanged: (bytes) async =>
                limitCalls.add(bytes),
            onClearOfflineArchive: () async => cleared++,
          ),
        );

        final usage = find.byKey(
          const ValueKey<String>('danmaku-offline-archive-usage'),
        );
        final usageText = tester.widget<Text>(usage).data!;
        expect(usageText, contains('12.0 MiB'));
        expect(usageText, contains('256 MiB'));

        final dropdownFinder = find.byKey(
          const ValueKey<String>('danmaku-offline-archive-max-dropdown'),
        );
        final dropdown = tester.widget<ControlCenterDropdown<int>>(
          dropdownFinder,
        );
        expect(dropdown.value, kDefaultOfflineArchiveMaxBytes);

        dropdown.onChanged!(512 * 1024 * 1024);
        await tester.pump();
        expect(limitCalls, <int>[512 * 1024 * 1024]);
        expect(tester.widget<Text>(usage).data, contains('512 MiB'));

        final clear = find.byKey(
          const ValueKey<String>('danmaku-offline-archive-clear'),
        );
        await tester.ensureVisible(clear);
        await tester.tap(clear);
        await tester.pump();
        await tester.pump();
        expect(cleared, 1);
        expect(
          find.byKey(const ValueKey<String>('danmaku-offline-archive-notice')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'source panel renders all 8 states, toggles, reset readback and external notice',
      (tester) async {
        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        final snapshots = _eightSnapshots();
        final toggles = <(String, bool)>[];
        var resetCalls = 0;
        final readback = <DanmakuSourceStatusSnapshot>[
          for (final snapshot in snapshots)
            if (snapshot.sourceKey == 's2')
              snapshot.copyWith(hitCount: 20)
            else
              snapshot,
        ];

        await _pumpPane(
          tester,
          DanmakuSettingsPane(
            controller: controller,
            sourceStatusSnapshots: snapshots,
            externalDanmakuService: true,
            onSourceEnabledChanged: (key, enabled) async =>
                toggles.add((key, enabled)),
            onResetDanmakuBreakers: () async {
              resetCalls++;
              return DanmakuSourceResetOutcome(
                clientReset: true,
                serverReset: false,
                externalUntouched: true,
                statuses: readback,
              );
            },
          ),
        );

        const expectedLabels = <String, String>{
          's0': '未查询',
          's1': '查询中',
          's2': '命中 12',
          's3': '未找到',
          's4': '超时',
          's5': '冷却',
          's6': '关闭',
          's7': '状态不可用',
        };
        for (final entry in expectedLabels.entries) {
          final badge = find.byKey(
            ValueKey<String>('danmaku-source-badge-${entry.key}'),
          );
          expect(badge, findsOneWidget);
          expect(
            find.descendant(of: badge, matching: find.text(entry.value)),
            findsOneWidget,
            reason: entry.key,
          );
        }

        expect(
          find.textContaining('保留离线弹幕'),
          findsOneWidget,
        );
        expect(find.textContaining('仅重置本机记录，不影响外置服务。'), findsOneWidget);

        final toggle = find.byKey(
          const ValueKey<String>('danmaku-source-toggle-s0'),
        );
        await tester.ensureVisible(toggle);
        await tester.tap(toggle);
        await tester.pump();
        expect(toggles, <(String, bool)>[('s0', false)]);

        final reset = find.byKey(
          const ValueKey<String>('danmaku-source-reset-breakers'),
        );
        await tester.ensureVisible(reset);
        await tester.tap(reset);
        await tester.pump();
        await tester.pump();
        expect(resetCalls, 1);
        expect(find.textContaining('仅重置本机记录，不影响外置服务。'), findsOneWidget);
        final resetResult = tester.widget<Text>(
          find.byKey(const ValueKey<String>('danmaku-source-reset-result')),
        );
        expect(resetResult.data, contains('服务端状态不可控'));
        final updatedBadge = find.byKey(
          const ValueKey<String>('danmaku-source-badge-s2'),
        );
        expect(
          find.descendant(of: updatedBadge, matching: find.text('命中 20')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'proxy mode and input apply only on explicit apply with live validation',
      (tester) async {
        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        final applied = <DanmakuOutboundProxyConfig>[];

        await _pumpPane(
          tester,
          DanmakuSettingsPane(
            controller: controller,
            danmakuProxyConfig: DanmakuOutboundProxyConfig.defaults,
            onApplyDanmakuProxy: (config) async => applied.add(config),
          ),
        );

        await _tapKey(tester, 'danmaku-proxy-mode-custom');
        expect(applied, isEmpty);

        final input = find.byKey(
          const ValueKey<String>('danmaku-proxy-url-input'),
        );
        await tester.ensureVisible(input);
        await tester.enterText(input, 'http://user:pass@127.0.0.1:7890');
        await tester.pump();
        expect(applied, isEmpty);
        expect(
          find.textContaining('默认不允许在代理地址中内嵌账号或密码'),
          findsOneWidget,
        );

        await tester.enterText(input, 'http://127.0.0.1:7890');
        await tester.pump();
        expect(applied, isEmpty);
        expect(
          find.textContaining('默认不允许在代理地址中内嵌账号或密码'),
          findsNothing,
        );

        final apply = find.byKey(
          const ValueKey<String>('danmaku-proxy-apply'),
        );
        await tester.ensureVisible(apply);
        await tester.tap(apply);
        await tester.pump();
        await tester.pump();
        expect(applied, hasLength(1));
        expect(applied.single.mode, DanmakuOutboundProxyMode.custom);
        expect(applied.single.customProxyUrl, 'http://127.0.0.1:7890');
        expect(
          find.byKey(const ValueKey<String>('danmaku-proxy-status')),
          findsOneWidget,
        );

        await _tapKey(tester, 'danmaku-proxy-mode-off');
        expect(applied, hasLength(1));
        await tester.ensureVisible(apply);
        await tester.tap(apply);
        await tester.pump();
        await tester.pump();
        expect(applied, hasLength(2));
        expect(applied.last.mode, DanmakuOutboundProxyMode.off);
        expect(applied.last.customProxyUrl, isNull);
      },
    );

    testWidgets('W3C danmaku UI has zero BackdropFilter and zero jargon', (
      tester,
    ) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      await _pumpPane(
        tester,
        DanmakuSettingsPane(
          controller: controller,
          sourceStatusSnapshots: _eightSnapshots(),
          danmakuProxyConfig: const DanmakuOutboundProxyConfig(
            mode: DanmakuOutboundProxyMode.custom,
            customProxyUrl: 'http://127.0.0.1:7890',
          ),
          onApplyDanmakuProxy: (_) async {},
        ),
      );

      expect(find.byType(BackdropFilter), findsNothing);
      final rendered = tester
          .widgetList<Text>(find.byType(Text))
          .map((widget) => widget.data ?? widget.textSpan?.toPlainText() ?? '')
          .join('\n');
      for (final word in _bannedJargon) {
        expect(rendered.contains(word), isFalse, reason: word);
      }

      for (final path in <String>[
        'lib/src/ui/control_center/danmaku_settings_pane.dart',
        'lib/src/ui/danmaku_search_dialog.dart',
        'lib/src/ui/danmaku_source_status_widgets.dart',
      ]) {
        final source = File(path).readAsStringSync();
        expect(source.contains('BackdropFilter'), isFalse, reason: path);
        for (final word in _bannedJargon) {
          expect(source.contains(word), isFalse, reason: '$path: $word');
        }
      }
    });
  });

  group('W3C DanmakuSearchDialog direct URL tab', () {
    testWidgets(
      'switches tabs, rejects invalid links locally and shows loading/hit counts',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1000, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        final calls = <String>[];
        final gate = Completer<DanmuDirectUrlFetchResult>();

        await tester.pumpWidget(
          _wrap(
            DanmakuSearchDialog(
              controller: controller,
              initialKeyword: '',
              sourceStatusSnapshots: _eightSnapshots(),
              onFetchByDirectUrl: (rawUrl) {
                calls.add(rawUrl);
                return gate.future;
              },
            ),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('danmaku-search-tab-keyword')),
          findsOneWidget,
        );
        expect(
          find.byKey(
            const ValueKey<String>('danmaku-search-tab-direct-url'),
          ),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('danmaku-direct-url-input')),
          findsNothing,
        );
        expect(
          find.byKey(
            const ValueKey<String>('danmaku-dialog-source-statuses'),
          ),
          findsOneWidget,
        );
        for (final entry in <String, String>{
          's0': '未查询',
          's1': '查询中',
          's2': '命中 12',
          's3': '未找到',
          's4': '超时',
          's5': '冷却',
          's6': '关闭',
          's7': '状态不可用',
        }.entries) {
          final badge = find.byKey(
            ValueKey<String>('danmaku-source-badge-${entry.key}'),
          );
          expect(
            find.descendant(of: badge, matching: find.text(entry.value)),
            findsOneWidget,
          );
        }

        await tester.tap(
          find.byKey(
            const ValueKey<String>('danmaku-search-tab-direct-url'),
          ),
        );
        await tester.pump();
        final directInput = find.byKey(
          const ValueKey<String>('danmaku-direct-url-input'),
        );
        expect(directInput, findsOneWidget);
        expect(find.textContaining('输入番剧名称'), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('danmaku-direct-url-whitelist')),
          findsOneWidget,
        );

        await tester.enterText(directInput, 'http://127.0.0.1/video/BV1GJ411x7h7');
        await tester.pump();
        expect(find.textContaining('仅支持 https 链接'), findsOneWidget);
        final submit = find.byKey(
          const ValueKey<String>('danmaku-direct-url-submit'),
        );
        await tester.tap(submit);
        await tester.pump();
        expect(calls, isEmpty);
        expect(
          find.byKey(const ValueKey<String>('danmaku-direct-url-error')),
          findsOneWidget,
        );
        expect(find.textContaining('支持哔哩哔哩'), findsWidgets);

        await tester.enterText(
          directInput,
          'https://www.bilibili.com/video/BV1GJ411x7h7',
        );
        await tester.pump();
        expect(find.textContaining('仅支持 https 链接'), findsNothing);
        await tester.tap(submit);
        await tester.pump();
        expect(calls, <String>[
          'https://www.bilibili.com/video/BV1GJ411x7h7',
        ]);
        expect(find.text('正在获取链接弹幕…'), findsOneWidget);

        gate.complete(_directResult(3));
        await tester.pump();
        await tester.pump();
        expect(find.text('正在获取链接弹幕…'), findsNothing);
        final result = find.byKey(
          const ValueKey<String>('danmaku-direct-url-result'),
        );
        expect(result, findsOneWidget);
        expect(tester.widget<Text>(result).data, '已命中 3 条弹幕');
      },
    );

    testWidgets('direct URL errors are sanitized with no BackdropFilter', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1000, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      var mode = 0;

      await tester.pumpWidget(
        _wrap(
          DanmakuSearchDialog(
            controller: controller,
            initialKeyword: '',
            onFetchByDirectUrl: (rawUrl) async {
              if (mode == 0) return _directResult(0, errorCode: 'timeout');
              throw Exception('raw-secret-url http://internal.example/secret');
            },
          ),
        ),
      );
      await tester.pump();

      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-search-tab-direct-url')),
      );
      await tester.pump();
      final input = find.byKey(
        const ValueKey<String>('danmaku-direct-url-input'),
      );
      await tester.enterText(
        input,
        'https://www.bilibili.com/video/BV1GJ411x7h7',
      );
      await tester.pump();
      final submit = find.byKey(
        const ValueKey<String>('danmaku-direct-url-submit'),
      );
      await tester.tap(submit);
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('超时'), findsOneWidget);
      expect(find.textContaining('raw-secret'), findsNothing);

      mode = 1;
      await tester.tap(submit);
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('弹幕服务暂时不可用'), findsOneWidget);
      expect(find.textContaining('raw-secret'), findsNothing);
      expect(find.textContaining('internal.example'), findsNothing);
      expect(find.byType(BackdropFilter), findsNothing);
    });
  });

  testWidgets('source status widget helper maps all states', (tester) async {
    expect(danmakuSourceHealthStateLabel(DanmakuSourceHealthState.unqueried), '未查询');
    expect(danmakuSourceHealthStateLabel(DanmakuSourceHealthState.querying), '查询中');
    expect(
      danmakuSourceHealthStateLabel(DanmakuSourceHealthState.hit, hitCount: 7),
      '命中 7',
    );
    expect(danmakuSourceHealthStateLabel(DanmakuSourceHealthState.notFound), '未找到');
    expect(danmakuSourceHealthStateLabel(DanmakuSourceHealthState.timeout), '超时');
    expect(danmakuSourceHealthStateLabel(DanmakuSourceHealthState.cooldown), '冷却');
    expect(danmakuSourceHealthStateLabel(DanmakuSourceHealthState.disabled), '关闭');
    expect(
      danmakuSourceHealthStateLabel(DanmakuSourceHealthState.unavailable),
      '状态不可用',
    );
  });
}
