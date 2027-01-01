import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart' show VelaRuntimeConfig;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/danmaku_external_service_card.dart';

void main() {
  testWidgets(
    'DanmakuExternalServiceCard validates, adds, tests, switches, deletes and falls back',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('vela_w2c_ui_');
      addTearDown(() {
        try {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        } on FileSystemException {
          // Ignore transient Windows handle release at end of test.
        }
      });
      final configFile = File('${dir.path}/vela_runtime.json');
      configFile.writeAsStringSync(jsonEncode(<String, Object?>{
        'defaultHwdec': 'nvdec',
      }));

      final initialConfig = VelaRuntimeConfig(
        ajiRuntimeRoot: '',
        animejanaiConfPath: '',
        defaultHwdec: 'nvdec',
        defaultMediaDir: '',
        danmuApiEndpoint: const DanmakuSourcePreset.localSidecar().endpointUrl,
        danmuApiLauncherPath: '',
        sourcePath: configFile.path,
      );

      final switched = <String>[];
      final probed = <String>[];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                const AppearancePreferences(reduceMotion: true),
              ),
              child: SingleChildScrollView(
                child: DanmakuExternalServiceCard(
                  initialConfig: initialConfig,
                  configFilePath: configFile.path,
                  onTestEndpoint: (url) async {
                    probed.add(url);
                    return (ok: true, latencyMs: 42, message: '连通成功（42 ms）');
                  },
                  onActiveChanged: (active, _) async {
                    switched.add(active);
                  },
                ),
              ),
            ),
          ),
        ),
      );

      // Built-in local service is active and cannot be deleted.
      expect(find.text('内置弹幕服务'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-active-danmu_api')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-delete-danmu_api')),
        findsNothing,
      );

      // Reject plain non-loopback HTTP.
      await tester.enterText(
        find.byKey(const ValueKey<String>('danmaku-external-url-input')),
        'http://danmu.example.com',
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-external-add-button')),
      );
      await tester.pump();
      expect(find.textContaining('https://'), findsWidgets);
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-row-external-1')),
        findsNothing,
      );

      Future<void> waitForFinder(Finder finder) async {
        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (finder.evaluate().isNotEmpty) return;
        }
        await tester.pumpAndSettle();
      }

      Future<void> waitUntilGone(Finder finder) async {
        for (var i = 0; i < 80; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (finder.evaluate().isEmpty) return;
        }
        await tester.pumpAndSettle();
      }

      // Add a valid public HTTPS external service.
      await tester.enterText(
        find.byKey(const ValueKey<String>('danmaku-external-name-input')),
        '测试节点',
      );
      await tester.enterText(
        find.byKey(const ValueKey<String>('danmaku-external-url-input')),
        'https://danmu.example.com/',
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-external-add-button')),
      );
      await waitForFinder(
        find.byKey(const ValueKey<String>('danmaku-service-row-external-1')),
      );
      expect(find.text('测试节点'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(
            const ValueKey<String>('danmaku-service-row-external-1'),
          ),
          matching: find.text('https://danmu.example.com'),
        ),
        findsOneWidget,
      );

      // Test connectivity.
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-service-test-external-1')),
      );
      await waitForFinder(find.text('连通成功（42 ms）'));
      expect(probed, <String>['https://danmu.example.com']);
      expect(find.text('连通成功（42 ms）'), findsOneWidget);

      // Switch active service to external.
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-1')),
      );
      await waitForFinder(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-1')),
      );
      expect(switched, <String>['https://danmu.example.com']);
      var saved = jsonDecode(configFile.readAsStringSync()) as Map<String, dynamic>;
      expect(saved['danmuApiEndpoint'], 'https://danmu.example.com');
      expect(saved['defaultHwdec'], 'nvdec');

      // Delete active external service -> falls back to built-in local service.
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-service-delete-external-1')),
      );
      await waitUntilGone(
        find.byKey(const ValueKey<String>('danmaku-service-row-external-1')),
      );
      expect(
        switched.last,
        const DanmakuSourcePreset.localSidecar().endpointUrl,
      );
      expect(find.text('测试节点'), findsNothing);
      saved = jsonDecode(configFile.readAsStringSync()) as Map<String, dynamic>;
      expect(
        saved['danmuApiEndpoint'],
        const DanmakuSourcePreset.localSidecar().endpointUrl,
      );
      expect(saved['danmuApiServers'], isEmpty);
    },
  );
}
