import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart' show VelaRuntimeConfig;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_widgets.dart';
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

      final delete = find.byKey(const ValueKey('danmaku-service-delete-external-1'));
      final confirm = find.text('确认删除');
      final before = configFile.readAsStringSync();
      await tester.tap(delete);
      await tester.pumpAndSettle();
      expect(find.text('删除外置弹幕服务？'), findsOneWidget);
      expect(find.textContaining('第 1 个外置服务“测试节点”（danmu.example.com）'), findsOneWidget);
      expect(find.textContaining('切回内置弹幕服务'), findsOneWidget);
      expect(
        tester.widget<ControlCenterActionButton>(find.widgetWithText(
          ControlCenterActionButton, '确认删除',
        )).variant,
        ControlCenterActionVariant.danger,
      );
      expect(Focus.of(tester.element(find.text('取消'))).hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(confirm, findsNothing);
      await tester.tap(delete);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(confirm, findsNothing);
      expect(configFile.readAsStringSync(), before);
      expect(switched, ['https://danmu.example.com']);
      expect(find.text('连通成功（42 ms）'), findsOneWidget);

      // Only an explicit confirmation may fall back to the built-in service.
      await tester.tap(delete);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(Focus.of(tester.element(confirm)).hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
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
      expect(switched, ['https://danmu.example.com', const DanmakuSourcePreset.localSidecar().endpointUrl]);
    },
  );

  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('delete stays bound to its target, cancels and rolls back in $theme', (tester) async {
      final dir = Directory.systemTemp.createTempSync('vela_delete_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/vela_runtime.json')..writeAsStringSync('{}');
      const local = DanmakuSourcePreset.localSidecar();
      var changes = 0;
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(surfaceTheme: theme, reduceMotion: true),
      );
      Widget card(String name) => MaterialApp(
        home: Scaffold(body: VelaAppearanceScope(
          tokens: tokens,
          child: SingleChildScrollView(child: DanmakuExternalServiceCard(
            initialConfig: VelaRuntimeConfig(
              ajiRuntimeRoot: '', animejanaiConfPath: '', defaultHwdec: 'nvdec',
              defaultMediaDir: '', danmuApiEndpoint: local.endpointUrl,
              danmuApiLauncherPath: '', sourcePath: file.path,
              danmakuSourcePresets: DanmakuSourcePreset.parse([
                {'id': 'external-1', 'name': name, 'endpointUrl': 'https://example.invalid/private-path'},
              ]),
            ),
            onActiveChanged: (_, _) async {
              changes++;
              throw StateError('switch failed');
            },
          )),
        )),
      );
      final delete = find.byKey(const ValueKey('danmaku-service-delete-external-1'));
      final confirm = find.text('确认删除');
      await tester.binding.setSurfaceSize(Size(tokens.isLight ? 460 : 960, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(card('甲' * 70));
      final action = tester.widget<ControlCenterActionButton>(
        find.widgetWithText(ControlCenterActionButton, '删除'),
      );
      expect(action.variant, ControlCenterActionVariant.danger);
      action.onPressed!();
      action.onPressed!();
      await tester.pumpAndSettle();
      expect(Theme.of(tester.element(confirm)).colorScheme.surface, tokens.surfaceColor);
      final dialog = find.byType(AlertDialog);
      expect(find.descendant(of: dialog, matching: find.textContaining('甲')), findsOneWidget);
      expect(find.descendant(of: dialog, matching: find.textContaining('private-path')), findsNothing);
      expect(find.textContaining('切回内置'), findsNothing);
      await tester.pumpWidget(card('乙'));
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(confirm, findsNothing);
      expect(changes, 0);
      expect(file.readAsStringSync(), '{}');
      expect(find.text('乙'), findsOneWidget);
      await tester.ensureVisible(delete);
      await tester.tap(delete);
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(confirm, findsNothing);
      expect(file.readAsStringSync(), '{}');
      await tester.tap(delete);
      await tester.pumpAndSettle();
      final accept = tester.widget<ControlCenterActionButton>(
        find.widgetWithText(ControlCenterActionButton, '确认删除'),
      );
      accept.onPressed!();
      accept.onPressed!();
      final error = find.text('切换失败，已恢复原服务配置');
      for (var i = 0; i < 80 && error.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump();
      }
      expect(error, findsOneWidget);
      expect(changes, 1);
      expect(delete, findsOneWidget);
      expect(jsonDecode(file.readAsStringSync())['danmuApiServers'].single['name'], '乙');
    });
  }

  testWidgets(
    'without configFilePath, card persists and rolls back in user services file leaving vela_runtime.json untouched',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('vela_f01_card_');
      addTearDown(() {
        try {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        } on FileSystemException {
          // Ignore transient Windows handle release at end of test.
        }
      });
      final appDir = Directory('${dir.path}/app')..createSync();
      final userDir = Directory('${dir.path}/user')..createSync();
      final exePath = '${appDir.path}/vela_desktop.exe';
      final runtimeFile = File('${appDir.path}/vela_runtime.json');
      const runtimeRaw = '{"defaultHwdec":"nvdec","danmuApiLauncherPath":"danmu_api/start_hidden.vbs"}';
      runtimeFile.writeAsStringSync(runtimeRaw);
      final userFile = File('${userDir.path}/danmaku_services.json');
      final initialConfig = VelaRuntimeConfig.load(
        resolvedExecutable: exePath,
        workingDirectory: appDir.path,
        userServicesPath: userFile.path,
      );
      var failSwitch = false;
      final switched = <String>[];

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
                  onActiveChanged: (active, _) async {
                    if (failSwitch) throw StateError('offline');
                    switched.add(active);
                  },
                ),
              ),
            ),
          ),
        ),
      );

      Future<void> waitForFinder(Finder finder) async {
        for (var i = 0; i < 80 && finder.evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
      }

      // Add an external service without passing configFilePath.
      await tester.enterText(
        find.byKey(const ValueKey<String>('danmaku-external-name-input')),
        '用户态节点',
      );
      await tester.enterText(
        find.byKey(const ValueKey<String>('danmaku-external-url-input')),
        'https://user.example.com',
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-external-add-button')),
      );
      await waitForFinder(
        find.byKey(const ValueKey<String>('danmaku-service-row-external-1')),
      );
      expect(runtimeFile.readAsStringSync(), runtimeRaw);
      expect(userFile.existsSync(), isTrue);

      // Failed switch rolls back user services file without touching vela_runtime.json.
      failSwitch = true;
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-1')),
      );
      await waitForFinder(find.text('切换失败，已恢复原服务配置'));
      var saved = jsonDecode(userFile.readAsStringSync()) as Map<String, Object?>;
      var payload = saved['payload'] as Map<String, Object?>;
      expect(payload['danmuApiEndpoint'], const DanmakuSourcePreset.localSidecar().endpointUrl);
      expect((payload['danmuApiServers'] as List<Object?>), hasLength(1));
      expect(runtimeFile.readAsStringSync(), runtimeRaw);

      // Successful switch persists in user services file without touching vela_runtime.json.
      failSwitch = false;
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-1')),
      );
      await waitForFinder(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-1')),
      );
      expect(switched, <String>['https://user.example.com']);
      saved = jsonDecode(userFile.readAsStringSync()) as Map<String, Object?>;
      payload = saved['payload'] as Map<String, Object?>;
      expect(payload['danmuApiEndpoint'], 'https://user.example.com');
      expect(runtimeFile.readAsStringSync(), runtimeRaw);

      // Delete active external service reverts user services file to built-in default.
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-service-delete-external-1')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认删除'));
      for (var i = 0; i < 80; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (find.byKey(const ValueKey<String>('danmaku-service-row-external-1')).evaluate().isEmpty) {
          break;
        }
      }
      saved = jsonDecode(userFile.readAsStringSync()) as Map<String, Object?>;
      payload = saved['payload'] as Map<String, Object?>;
      expect(payload['danmuApiEndpoint'], const DanmakuSourcePreset.localSidecar().endpointUrl);
      expect(payload['danmuApiServers'], isEmpty);
      expect(runtimeFile.readAsStringSync(), runtimeRaw);
    },
  );

  testWidgets(
    'D-02 distinguishes same-host paths by case, dedupes scheme/host/slash, and deletes inactive without fallback',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('vela_d02_card_');
      addTearDown(() {
        try {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        } on FileSystemException {
          // Ignore transient Windows handle release at end of test.
        }
      });
      final appDir = Directory('${dir.path}/app')..createSync();
      final userDir = Directory('${dir.path}/user')..createSync();
      final exePath = '${appDir.path}/vela_desktop.exe';
      File('${appDir.path}/vela_runtime.json').writeAsStringSync('{}');
      final userFile = File('${userDir.path}/danmaku_services.json');
      final initialConfig = VelaRuntimeConfig.load(
        resolvedExecutable: exePath,
        workingDirectory: appDir.path,
        userServicesPath: userFile.path,
      );
      const serviceUpper = 'https://danmu.example.com/ServiceA';
      const serviceLower = 'https://danmu.example.com/servicea';
      var failSwitch = false;
      final switched = <String>[];

      Future<void> waitForFinder(Finder finder) async {
        for (var i = 0; i < 80 && finder.evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
      }

      Future<void> waitUntilGone(Finder finder) async {
        for (var i = 0; i < 80 && finder.evaluate().isNotEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
        }
      }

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
                  onActiveChanged: (active, _) async {
                    if (failSwitch) throw StateError('switch failed');
                    switched.add(active);
                  },
                ),
              ),
            ),
          ),
        ),
      );

      // 1. Add /ServiceA.
      await tester.enterText(
        find.byKey(const ValueKey<String>('danmaku-external-name-input')),
        '节点大写',
      );
      await tester.enterText(
        find.byKey(const ValueKey<String>('danmaku-external-url-input')),
        serviceUpper,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-external-add-button')),
      );
      await waitForFinder(
        find.byKey(const ValueKey<String>('danmaku-service-row-external-1')),
      );

      // 2. Scheme/host case and trailing slash variant is still deduplicated.
      await tester.enterText(
        find.byKey(const ValueKey<String>('danmaku-external-name-input')),
        '重复节点',
      );
      await tester.enterText(
        find.byKey(const ValueKey<String>('danmaku-external-url-input')),
        'HTTPS://DANMU.EXAMPLE.COM/ServiceA/',
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-external-add-button')),
      );
      await tester.pump();
      expect(find.text('该服务地址已存在于列表中'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-row-external-2')),
        findsNothing,
      );

      // 3. Same host with different path case (/servicea) is allowed to coexist.
      await tester.enterText(
        find.byKey(const ValueKey<String>('danmaku-external-name-input')),
        '节点小写',
      );
      await tester.enterText(
        find.byKey(const ValueKey<String>('danmaku-external-url-input')),
        serviceLower,
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-external-add-button')),
      );
      await waitForFinder(
        find.byKey(const ValueKey<String>('danmaku-service-row-external-2')),
      );
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-row-external-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-row-external-2')),
        findsOneWidget,
      );

      // 4. Activate /ServiceA -> only external-1 is highlighted.
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-1')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-1')),
      );
      await waitForFinder(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-1')),
      );
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-2')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-active-danmu_api')),
        findsNothing,
      );

      // 5. Failed switch to /servicea rolls back and keeps /ServiceA active.
      failSwitch = true;
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-2')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-2')),
      );
      await waitForFinder(find.text('切换失败，已恢复原服务配置'));
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-2')),
        findsNothing,
      );
      var reloaded = VelaRuntimeConfig.load(
        resolvedExecutable: exePath,
        workingDirectory: appDir.path,
        userServicesPath: userFile.path,
      );
      expect(reloaded.danmuApiEndpoint, serviceUpper);

      // 6. Successful switch to /servicea transfers unique highlight and survives reload.
      failSwitch = false;
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-2')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-2')),
      );
      await waitForFinder(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-2')),
      );
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-1')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-2')),
        findsOneWidget,
      );
      reloaded = VelaRuntimeConfig.load(
        resolvedExecutable: exePath,
        workingDirectory: appDir.path,
        userServicesPath: userFile.path,
      );
      expect(reloaded.danmuApiEndpoint, serviceLower);
      expect(
        reloaded.danmuServers.map((s) => s.url),
        containsAll(<String>[serviceUpper, serviceLower]),
      );

      // 7. Switch back to /ServiceA, then delete inactive /servicea -> must stay on /ServiceA.
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-1')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-1')),
      );
      await waitForFinder(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-1')),
      );

      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('danmaku-service-delete-external-2')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-service-delete-external-2')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('当前使用的服务不变'), findsOneWidget);
      expect(find.textContaining('切回内置'), findsNothing);
      await tester.tap(find.text('确认删除'));
      await waitUntilGone(
        find.byKey(const ValueKey<String>('danmaku-service-row-external-2')),
      );
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-1')),
        findsOneWidget,
      );
      expect(switched.last, serviceUpper);
      reloaded = VelaRuntimeConfig.load(
        resolvedExecutable: exePath,
        workingDirectory: appDir.path,
        userServicesPath: userFile.path,
      );
      expect(reloaded.danmuApiEndpoint, serviceUpper);
      expect(
        reloaded.danmakuSourcePresets
            .where((item) => !item.isDefault)
            .map((item) => item.endpointUrl),
        <String>[serviceUpper],
      );
    },
  );

  testWidgets(
    'D-02 save failure preserves existing active endpoint and service list',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('vela_d02_save_fail_');
      addTearDown(() {
        try {
          if (dir.existsSync()) dir.deleteSync(recursive: true);
        } on FileSystemException {
          // Ignore transient Windows handle release at end of test.
        }
      });
      // Point configFilePath at a directory so persistence deterministically fails.
      final dirAsFile = Directory('${dir.path}/not_a_file')..createSync();
      const serviceUpper = 'https://danmu.example.com/ServiceA';
      const serviceLower = 'https://danmu.example.com/servicea';
      final initialConfig = VelaRuntimeConfig(
        ajiRuntimeRoot: '',
        animejanaiConfPath: '',
        defaultHwdec: 'nvdec',
        defaultMediaDir: '',
        danmuApiEndpoint: serviceUpper,
        danmuApiLauncherPath: '',
        sourcePath: dirAsFile.path,
        danmakuSourcePresets: DanmakuSourcePreset.parse(<Object?>[
          <String, Object?>{
            'id': 'external-1',
            'name': '节点大写',
            'endpointUrl': serviceUpper,
            'enabled': true,
            'type': 'remote',
          },
          <String, Object?>{
            'id': 'external-2',
            'name': '节点小写',
            'endpointUrl': serviceLower,
            'enabled': true,
            'type': 'remote',
          },
        ]),
      );
      var switchedCount = 0;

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
                  configFilePath: dirAsFile.path,
                  onActiveChanged: (_, _) async {
                    switchedCount++;
                  },
                ),
              ),
            ),
          ),
        ),
      );

      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-2')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('danmaku-service-switch-external-2')),
      );
      final errorFinder = find.text('保存服务配置失败，请检查目录写入权限');
      for (var i = 0; i < 80 && errorFinder.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
      }
      expect(errorFinder, findsOneWidget);
      expect(switchedCount, 0);
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('danmaku-service-active-external-2')),
        findsNothing,
      );
    },
  );
}
