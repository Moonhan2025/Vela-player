import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi_discovery_cache.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/network_settings_pane.dart';

void main() {
  Widget wrap(Widget child) {
    return MaterialApp(
      theme: ThemeData.dark(),
      home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
        child: Scaffold(body: child),
      ),
    );
  }

  group('NetworkSettingsPane', () {
    late Directory tempDir;

    Future<void> pumpUntilFound(
      WidgetTester tester,
      Finder finder,
    ) async {
      for (var i = 0; i < 40 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
    }

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('vela_net_pane_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    testWidgets(
      'switches proxy modes, validates custom proxy & Bangumi HTTPS/SSRF, tests connectivity and clears cache',
      (tester) async {
        final store = VelaNetworkSettingsStore(persistToDisk: false);
        addTearDown(store.dispose);

        final resolver = WindowsProxyResolver(
          environment: const <String, String>{},
          isWindowsOverride: true,
          registryReader: () async => const WindowsRegistryProxySettings(
            proxyEnable: true,
            proxyServer: '127.0.0.1:7897',
          ),
        );
        final cache = BangumiDiscoveryCache(directory: tempDir);
        await tester.runAsync(() async {
          await cache.writeSubjectPage(
            'popular:20:0',
            const BangumiSubjectPage(
              items: <BangumiSubjectCandidate>[
                BangumiSubjectCandidate(id: 1, name: 'Test', nameCn: '测试番剧'),
              ],
              total: 1,
              offset: 0,
              limit: 20,
              status: BangumiFetchStatus.complete,
              issue: null,
            ),
          );
        });

        await tester.pumpWidget(
          wrap(
            NetworkSettingsPane(
              settingsStore: store,
              proxyResolver: resolver,
              discoveryCache: cache,
              onTestConnectivity: (_) async => const BangumiConnectivityResult(
                ok: true,
                elapsedMs: 88,
                statusCode: 200,
              ),
            ),
          ),
        );
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pumpAndSettle();
        await pumpUntilFound(tester, find.textContaining('已缓存 1 条'));

        // System proxy status badge reflects active Windows registry proxy.
        expect(find.text('当前：系统代理 127.0.0.1:7897'), findsOneWidget);

        expect(find.text('当前连接方式：跟随系统代理'), findsOneWidget);

        expect(find.text('流媒体规则源网络'), findsOneWidget);
        for (final mode in [StreamRuleProxyMode.direct, StreamRuleProxyMode.followGlobal]) {
          final option = find.byKey(ValueKey('stream-rule-${mode.name}'));
          await tester.ensureVisible(option);
          await tester.tap(option);
          await tester.pumpAndSettle();
          expect(store.value.streamRuleProxyMode, mode);
          expect(store.value.proxyMode, VelaProxyMode.system);
          await tester.runAsync(() async {
            final path = '${tempDir.path}/network.json';
            final writer = VelaNetworkSettingsStore(filePath: path);
            final reader = VelaNetworkSettingsStore(filePath: path);
            await writer.update(store.value);
            await reader.load();
            expect(reader.value.streamRuleProxyMode, mode);
            writer.dispose();
            reader.dispose();
          });
        }
        await tester.ensureVisible(find.byKey(const ValueKey<String>('proxy-mode-system')));
        // Switch to direct mode.
        await tester.tap(find.byKey(const ValueKey<String>('proxy-mode-direct')));
        await tester.pumpAndSettle();
        expect(store.value.proxyMode, VelaProxyMode.direct);
        expect(find.text('当前：直连'), findsOneWidget);
        expect(find.text('当前连接方式：全部直连'), findsOneWidget);

        // Switch to custom mode and verify invalid vs valid proxy input.
        await tester.tap(find.byKey(const ValueKey<String>('proxy-mode-custom')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey<String>('custom-proxy-input')),
          'http://viewer:fixture@proxy.example.test:8080',
        );
        await tester.pump();
        expect(find.textContaining('不支持账号密码'), findsOneWidget);
        expect(tester.widget<TextField>(
          find.byKey(const ValueKey<String>('custom-proxy-input')),
        ).obscureText, isTrue);
        await tester.tap(find.byKey(const ValueKey<String>('custom-proxy-apply')));
        await tester.pump();
        expect(store.value.customProxyUrl, isEmpty);
        await tester.enterText(
          find.byKey(const ValueKey<String>('custom-proxy-input')),
          'socks5://127.0.0.1:1080',
        );
        await tester.pump();
        expect(find.textContaining('仅支持 http:// 或 https://'), findsOneWidget);

        await tester.enterText(
          find.byKey(const ValueKey<String>('custom-proxy-input')),
          'http://127.0.0.1:7890',
        );
        await tester.tap(find.byKey(const ValueKey<String>('custom-proxy-apply')));
        await tester.pumpAndSettle();
        expect(store.value.customProxyUrl, 'http://127.0.0.1:7890');
        expect(find.text('当前：自定义代理 127.0.0.1:7890'), findsOneWidget);

        expect(find.text('当前连接方式：自定义代理'), findsOneWidget);

        // Custom Bangumi source: reject non-HTTPS and private IP, accept public HTTPS.
        final customBangumiTile = find.byKey(
          const ValueKey<String>('bangumi-source-custom'),
        );
        await tester.ensureVisible(customBangumiTile);
        await tester.tap(customBangumiTile);
        await tester.pumpAndSettle();

        final bangumiInput = find.byKey(
          const ValueKey<String>('bangumi-custom-url-input'),
        );
        await tester.ensureVisible(bangumiInput);
        await tester.enterText(bangumiInput, 'http://mirror.example.test');
        await tester.pump();
        expect(find.textContaining('必须使用 https://'), findsOneWidget);

        await tester.enterText(bangumiInput, 'https://192.168.1.10');
        await tester.pump();
        expect(find.textContaining('不允许使用本机或内网私有地址'), findsOneWidget);

        await tester.enterText(bangumiInput, 'https://mirror.example.test/');
        await tester.pumpAndSettle();
        final apply = find.byKey(const ValueKey<String>('bangumi-custom-url-apply'));
        await tester.ensureVisible(apply);
        await tester.pumpAndSettle();
        await tester.tap(apply);
        await tester.pumpAndSettle();
        expect(store.value.bangumiBaseUrl, 'https://mirror.example.test');
        expect(
          store.value.effectiveBangumiBaseUrl,
          'https://mirror.example.test',
        );

        // Connectivity test button.
        final testButton = find.byKey(
          const ValueKey<String>('network-test-connectivity'),
        );
        await tester.ensureVisible(testButton);
        await tester.tap(testButton);
        await tester.pumpAndSettle();
        expect(find.text('连接成功 · 耗时 88 ms'), findsOneWidget);

        // Discovery cache stats & clear button.
        expect(find.textContaining('已缓存 1 条'), findsOneWidget);
        final clearButton = find.byKey(
          const ValueKey<String>('network-clear-cache'),
        );
        await tester.ensureVisible(clearButton);
        await tester.tap(clearButton);
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        });
        await tester.pumpAndSettle();
        await pumpUntilFound(tester, find.textContaining('已缓存 0 条'));
        expect(find.textContaining('已缓存 0 条'), findsOneWidget);
      },
    );
  });
}
