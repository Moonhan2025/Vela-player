// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/network_settings_pane.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';

void main() {
  for (final surface in VelaSurfaceTheme.values) {
    testWidgets(
      'offline network settings inherit $surface and return to cache',
      (tester) async {
        final old = VelaNetworkSettingsStore.instance;
        final store = VelaNetworkSettingsStore.instance =
            VelaNetworkSettingsStore(
              persistToDisk: false,
              initial: VelaNetworkSettings.defaults.copyWith(
                proxyMode: VelaProxyMode.direct,
              ),
            );
        final revision = store.revision;
        addTearDown(() => VelaNetworkSettingsStore.instance = old);
        final tokens = VelaVisualTokens.fromPreferences(
          AppearancePreferences(surfaceTheme: surface, reduceMotion: true),
        );
        var loads = 0;
        await tester.binding.setSurfaceSize(
          Size(tokens.isLight ? 540 : 1000, 820),
        );
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(),
            builder: (context, child) => MediaQuery.withClampedTextScaling(
              minScaleFactor: tokens.isLight ? 1.25 : 1,
              child: child!,
            ),
            home: VelaAppearanceScope(
              tokens: tokens,
              child: Scaffold(
                body: StreamDiscoveryView(
                  onOpenSubject: (_) {},
                  onManageSources: () {},
                  hasConfiguredSources: true,
                  loadCurrentSeason: (_) async {
                    loads++;
                    return const StreamDiscoveryPageResult(
                      items: [
                        BangumiSubjectCandidate(
                          id: 1,
                          name: '缓存作品',
                          nameCn: '',
                        ),
                      ],
                      stale: true,
                      offline: true,
                      status: StreamDiscoveryPageStatus.complete,
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final trigger = find.text('前往网络设置');
        final focus = Focus.of(tester.element(trigger));
        focus.requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        final pane = find.byType(NetworkSettingsPane);
        expect(pane, findsOneWidget);
        final theme = Theme.of(tester.element(pane));
        expect(theme.colorScheme.surface, tokens.surfaceColor);
        expect(theme.dialogTheme.backgroundColor, tokens.surfaceColor);
        expect(theme.colorScheme.onSurface, tokens.textPrimaryColor);
        expect(theme.colorScheme.primary, tokens.actionAccentColor);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(pane, findsNothing);
        expect(focus.hasFocus, isTrue);
        await tester.tap(trigger);
        await tester.pumpAndSettle();
        await tester.tap(
          find.descendant(
            of: find.byType(Dialog),
            matching: find.byType(CloseButton),
          ),
        );
        await tester.pumpAndSettle();
        expect(pane, findsNothing);
        expect(find.text('缓存作品'), findsOneWidget);
        expect(loads, 1);
        expect(store.revision, revision);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
