// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' show velaDesktopTheme;
import 'package:vela_desktop/src/app/stream_play/management_index.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/navigation.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';

import '../catalog_metadata/fixtures/episode_catalog.dart' show page;
import '../playback_orchestrator/fixtures/direct_probe.dart'
    show directProbeFixtures;

final _rule = const StreamRuleImporter()
    .importPayload(directProbeFixtures.rule(name: 'Rule', host: 'alpha'))
    .entries
    .single
    .compiled!;

void _network([StreamRuleProxyMode mode = StreamRuleProxyMode.followGlobal]) {
  final old = VelaNetworkSettingsStore.instance;
  addTearDown(() => VelaNetworkSettingsStore.instance = old);
  VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
    persistToDisk: false,
    initial: VelaNetworkSettings(
      proxyMode: VelaProxyMode.direct,
      streamRuleProxyMode: mode,
    ),
  );
}

Future<void> _openDialog(
  WidgetTester tester,
  AppearancePreferences prefs,
  bool verify,
) async {
  _network();
  final db = directProbeFixtures.store()
    ..ruleSnapshot = StreamRuleBindingSnapshot(
      rules: [
        StreamRuleStoredRule(
          document: _rule.document,
          enabled: true,
          compiled: _rule,
        ),
      ],
    ).toJsonString();
  final store = BangumiDiscoveryStore(
    client: HttpBangumiSearchClient(
      client: MockClient((r) async {
        if (r.url.path.endsWith('/episodes')) return page(29);
        return http.Response(
          '{"id":8,"type":2,"name":"Star S2","platform":"TV","eps":1}',
          200,
        );
      }),
    ),
  );
  final controller = StreamWorkspaceController()
    ..openSubject(
      const BangumiSubjectCandidate(id: 8, name: 'Star S2', nameCn: ''),
    );
  Future<StreamSessionResult?> play(StreamPlayIntent intent) async => verify
      ? const StreamSessionResult(
          outcome: StreamSessionOutcome.failed,
          message: '需要验证',
        )
      : const StreamSessionResult(
          outcome: StreamSessionOutcome.selectionRequired,
        );
  await tester.pumpWidget(
    MaterialApp(
      theme: velaDesktopTheme(),
      home: Builder(
        builder: (context) => VelaAppearanceScope(
          tokens: resolveLiveVelaVisualTokens(context, prefs),
          child: Scaffold(
            body: StreamWorkspace(
              controller: controller,
              workspaceStore: db,
              storeFactory: () => store,
              onPlayIntent: play,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  final state = tester.state<StreamNavigationState>(
    find.byType(StreamWorkspace),
  );
  final model = state.workModel!;
  final chapter = model.allChapters.single.chapterKey;
  final pending = state.handleWorkPlay(
    WorkPlayRequest(
      workId: model.workId,
      seasonKey: model.seasonKeyOfChapter(chapter),
      chapterKey: chapter,
      generation: model.generation,
      startPositionMs: 0,
      reason: WorkPlayReason.chapterTap,
      sourceId: encodeStreamRuleSourceId(
        _rule.document.id,
        _rule.document.version,
      ),
    ),
  );
  if (verify) {
    await pending;
    state.failedVerification!.open();
  }
  await tester.pumpAndSettle();
}

void _checkContrast(
  ButtonStyle style,
  VelaVisualTokens tokens,
  Map<String, Color> surfaces,
) {
  expect(
    style.foregroundColor!.resolve({WidgetState.disabled}),
    tokens.textDisabledColor,
  );
  for (final entry in surfaces.entries) {
    for (final hover in [false, true]) {
      final states = <WidgetState>{if (hover) WidgetState.hovered};
      final fg = style.foregroundColor!.resolve(states)!;
      final overlay = style.overlayColor!.resolve(states);
      if (hover) expect(overlay, tokens.actionAccentColor.withAlpha(20));
      final bg = overlay == null
          ? entry.value
          : Color.alphaBlend(overlay, entry.value);
      expect(
        wcagContrastRatio(fg.toARGB32(), bg.toARGB32()),
        greaterThanOrEqualTo(4.5),
        reason: '${entry.key} ${hover ? "hovered" : "normal"}',
      );
    }
  }
}

void main() {
  for (final (saved, system) in [
    (VelaSurfaceTheme.chromaticDark, Brightness.light),
    (VelaSurfaceTheme.chromaticLight, Brightness.dark),
    (VelaSurfaceTheme.oledBlack, Brightness.light),
  ]) {
    for (final verify in [true, false]) {
      final title = verify ? '打开验证窗口' : '确认「Star S2」在此来源的集号';
      testWidgets('$title ${saved.name} follows ${system.name}', (
        tester,
      ) async {
        await tester.binding.setSurfaceSize(const Size(1200, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final platform = tester.binding.platformDispatcher;
        platform.platformBrightnessTestValue = system;
        addTearDown(platform.clearPlatformBrightnessTestValue);
        await _openDialog(
          tester,
          AppearancePreferences(
            surfaceTheme: saved,
            followSystemBrightness: true,
            reduceMotion: true,
          ),
          verify,
        );
        final dialog = find.byType(SimpleDialog);
        final context = tester.element(dialog);
        final tokens = VelaAppearanceScope.of(context);
        expect(tokens.isLight, saved == VelaSurfaceTheme.chromaticDark);
        expect(tokens.oledPureBlack, saved == VelaSurfaceTheme.oledBlack);
        final material = tester.widget<Material>(
          find.descendant(of: dialog, matching: find.byType(Material)),
        );
        final text = tester.widgetList<RichText>(
          find.descendant(of: dialog, matching: find.byType(RichText)),
        );
        expect(text.map((w) => w.text.toPlainText()), [
          title,
          if (verify) 'Rule' else ...['第29集（连续编号）', '第1集（本季编号）'],
        ]);
        expect(
          material.color,
          tokens.oledPureBlack ? const Color(0xFF000000) : tokens.surfaceColor,
        );
        expect(material.surfaceTintColor?.a ?? 0, 0);
        expect(
          Theme.of(context).brightness,
          tokens.isLight ? Brightness.light : Brightness.dark,
        );
        for (final widget in text) {
          expect(
            widget.text.style!.color,
            tokens.textPrimaryColor,
            reason: widget.text.toPlainText(),
          );
        }
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();
        expect(dialog, findsNothing);
        await tester.pumpWidget(const SizedBox());
      });
    }
  }

  for (final accent in VelaAccentPalette.values) {
    final tokens = VelaVisualTokens.fromPreferences(
      AppearancePreferences(
        accent: accent,
        surfaceTheme: VelaSurfaceTheme.chromaticLight,
      ),
    );
    final masked = Color.alphaBlend(tokens.scrimColor, tokens.canvasColor);
    test('${accent.name} light workspace surfaces', () {
      _checkContrast(tokens.workspaceActionStyle, tokens, {
        'canvas': tokens.canvasColor,
        'surface': tokens.surfaceColor,
        'inset': tokens.insetSurfaceColor,
        'sheet/scrim': Color.alphaBlend(tokens.overlaySurfaceColor, masked),
        'sheet/black': Color.alphaBlend(
          tokens.overlaySurfaceColor,
          const Color(0xFF000000),
        ),
      });
    });

    for (final mode in StreamRuleProxyMode.values) {
      testWidgets('${accent.name} probe actions ${mode.name}', (tester) async {
        _network(mode);
        final doc = _rule.document;
        await tester.pumpWidget(
          MaterialApp(
            theme: velaDesktopTheme(),
            home: VelaAppearanceScope(
              tokens: tokens,
              child: WorkSourceProbeSheet(
                workTitle: '星海',
                keywords: const ['星海'],
                rules: [_rule],
                probePool: const StreamSourceProbePool(),
                onPlayItem: (_) {},
                initialCachedResults: {
                  doc.id: StreamSourceProbeUpdate(
                    ruleId: doc.id,
                    ruleName: doc.name,
                    ruleVersion: doc.version,
                    priorityIndex: 0,
                    status: StreamSourceProbeStatus.hit,
                    items: const [
                      StreamRuleSearchItem(name: '星海'),
                      StreamRuleSearchItem(name: '遥远的森林'),
                    ],
                  ),
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final route = mode == StreamRuleProxyMode.direct ? '跟随代理' : '强制直连';
        for (final label in [route, '展开无关结果（1）']) {
          final button = find.widgetWithText(TextButton, label);
          final widget = tester.widget<TextButton>(button);
          expect(widget.onPressed, isNotNull);
          expect(
            DefaultTextStyle.of(tester.element(find.text(label))).style.color,
            widget.style!.foregroundColor!.resolve({}),
          );
          final container = tester.widget<Container>(
            find.ancestor(
              of: button,
              matching: find.byKey(
                ValueKey(
                  label == route
                      ? 'work-source-probe-sheet'
                      : 'work-source-probe-row-${doc.id}',
                ),
              ),
            ),
          );
          final color = (container.decoration! as BoxDecoration).color!;
          expect(
            color,
            label == route
                ? tokens.overlaySurfaceColor
                : tokens.insetSurfaceColor,
          );
          _checkContrast(widget.style!, tokens, {
            label: Color.alphaBlend(color, masked),
            if (label == route)
              'route/black': Color.alphaBlend(color, const Color(0xFF000000)),
          });
        }
        await tester.pumpWidget(const SizedBox());
      });
    }
  }
}
