import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/control_center/danmaku_external_service_card.dart';
import 'package:vela_desktop/src/ui/control_center/network_settings_pane.dart';
import 'package:vela_desktop/src/ui/danmaku_source_status_widgets.dart';
import 'package:vela_desktop/src/ui/shell/shell_command_palette_helper.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart' show VelaLeftSlideToast, VelaToastKind;

import '../../control_center_ui_test.dart'
    show ControlCenterFakePlayerBackend, createControlCenterTestController, testEnhancementStatus;

Widget _wrap(Widget child) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(
      const AppearancePreferences(reduceMotion: true),
    ),
    child: Scaffold(body: child),
  ),
);

Finder _key(String key) => find.byKey(ValueKey(key));

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

class _VolumeBackend extends ControlCenterFakePlayerBackend {
  double level = 100;
  @override
  PlaybackState get currentState => super.currentState.copyWith(volume: level);

  @override
  Future<void> setVolume(double volume) async => level = volume;
}

AudioCoordinator _audio([ControlCenterFakePlayerBackend? backend]) {
  final audio = AudioCoordinator(
    playerBackend: backend ?? ControlCenterFakePlayerBackend(),
    persistToDisk: false,
  );
  addTearDown(audio.dispose);
  return audio;
}

Directory _temporary() {
  final dir = Directory.systemTemp.createTempSync('vela_settings_');
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

void main() {
  testWidgets('network revision releases busy and old completion cannot unlock a new probe', (tester) async {
    final store = VelaNetworkSettingsStore(persistToDisk: false);
    addTearDown(store.dispose);
    final probes = <Completer<BangumiConnectivityResult>>[];
    final delivered = <int>[];
    await tester.pumpWidget(_wrap(NetworkSettingsPane(
      settingsStore: store,
      discoveryCache: BangumiDiscoveryCache(directory: _temporary()),
      onTestConnectivity: (_) {
        final probe = Completer<BangumiConnectivityResult>();
        probes.add(probe);
        unawaited(probe.future.then((result) => delivered.add(result.elapsedMs)));
        return probe.future;
      },
    )));
    ControlCenterActionButton button() =>
        tester.widget(_key('network-test-connectivity'));
    button().onPressed!();
    await tester.pump();
    expect(button().onPressed, isNull);
    await store.setBangumiBaseUrl('https://example.invalid');
    await tester.pump();
    expect(button().onPressed, isNotNull);
    button().onPressed!();
    await tester.pump();
    expect(probes, hasLength(2));
    expect(button().onPressed, isNull);
    final beforeDelivery = tester.binding.clock.now();
    // Drain both the injected Future and Future.wait before sampling the frame.
    probes.first.complete(const BangumiConnectivityResult(ok: true, elapsedMs: 88));
    await tester.idle();
    expect(delivered, [88]);
    expect(tester.binding.clock.now(), beforeDelivery);
    await tester.pump();
    expect(button().onPressed, isNull);
    expect(_key('network-connectivity-result'), findsNothing);
    probes.last.complete(const BangumiConnectivityResult(ok: true, elapsedMs: 22));
    await tester.idle();
    expect(delivered, [88, 22]);
    expect(tester.binding.clock.now(), beforeDelivery);
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();
    expect(button().onPressed, isNotNull);
    expect(find.text('连接成功 · 耗时 22 ms'), findsOneWidget);
    expect(probes, hasLength(2));
  });

  testWidgets('mirror switches follow store changes and preserve unrelated field edits', (tester) async {
    final store = VelaNetworkSettingsStore(persistToDisk: false);
    addTearDown(store.dispose);
    await tester.pumpWidget(_wrap(NetworkSettingsPane(
      settingsStore: store,
      discoveryCache: BangumiDiscoveryCache(directory: _temporary()),
    )));
    final draft = tester.widget<TextField>(_key('network-prefix')).controller!;
    draft.text = 'https://draft.example.org';
    await store.mutate((s) => s.copyWith(
      bangumiImageFollowApi: true,
      bangumiFallbackBaseUrl: 'https://example.invalid',
      bangumiAutoFallback: true,
    ));
    await tester.pump();
    expect(_key('network-image'), findsNothing);
    expect(draft.text, 'https://draft.example.org');
    expect(tester.widget<TextField>(_key('network-backup')).controller!.text,
        store.value.bangumiFallbackBaseUrl);
    for (final label in ['官方优先 · 超时自动切换备用镜像', '跟随自定义或备用镜像']) {
      final row = find.widgetWithText(ControlCenterSwitchRow, label);
      expect(tester.widget<ControlCenterSwitchRow>(row).value, isTrue);
      expect(find.descendant(of: row, matching: find.byType(SwitchListTile)), findsNothing);
    }
    await _tap(tester, find.text('跟随自定义或备用镜像'));
    expect(_key('network-image'), findsOneWidget);
    expect(store.value.bangumiImageFollowApi, isTrue);
    await _tap(tester, find.text('保存访问加速设置'));
    expect(store.value.bangumiImageFollowApi, isFalse);
  });

  testWidgets('audio clamp and continuous device delay survive pane re-open', (tester) async {
    final backend = _VolumeBackend();
    final audio = _audio(backend);
    await audio.applyOnBackendReady();
    await audio.setVolumeMax(200);
    await audio.setVolume(185);
    final pane = AudioSettingsPane(coordinator: audio);
    await tester.pumpWidget(_wrap(pane));
    await _tap(tester, find.widgetWithText(ChoiceChip, '100%'));
    expect(backend.level, 100);
    expect(audio.preferencesNotifier.value.volumeMax, 100);
    ControlCenterSliderRow delay() => tester.widget(
      find.widgetWithText(ControlCenterSliderRow, '音频延迟'),
    );
    for (final value in [0.01, -0.2, 0.35]) {
      delay().onChanged!(value);
    }
    await tester.pumpAndSettle();
    expect(delay().displayValue, '350 ms');
    await tester.pumpWidget(const SizedBox.shrink());
    await audio.setAudioDelay(-0.17);
    await tester.pumpWidget(_wrap(pane));
    expect(delay().displayValue, '-170 ms');
  });

  testWidgets('confirmation cannot target a coordinator replaced under the dialog', (tester) async {
    final first = _audio(), second = _audio();
    final binding = ValueNotifier(first);
    addTearDown(binding.dispose);
    await tester.pumpWidget(_wrap(ValueListenableBuilder(
      valueListenable: binding,
      builder: (_, audio, _) => AudioSettingsPane(coordinator: audio),
    )));
    await _tap(tester, _key('audio-spdif'));
    binding.value = second;
    await tester.pump();
    await _tap(tester, find.text('确认开启'));
    for (final audio in [first, second]) {
      expect(audio.preferencesNotifier.value.spdifEnabled, isFalse);
    }
  });

  testWidgets('bitstream interrupts EQ preview and disconnect shows the PCM fallback', (tester) async {
    final audio = _audio();
    await audio.applyOnBackendReady();
    await tester.pumpWidget(_wrap(AudioSettingsPane(coordinator: audio)));
    await _tap(tester, _key('audio-expand-eq'));
    Slider band() => tester.widget(_key('audio-eq-band-0'));
    band().onChanged!(2.5);
    await tester.pump();
    expect(band().value, 2.5);
    await audio.setSpdifEnabled(true);
    await tester.pump();
    expect(band().onChanged, isNull);
    expect(band().value, 0);
    expect(await audio.handleAudioOutputDisconnected(), isTrue);
    await tester.pump();
    expect(find.text('音频设备已断开，源码直通已临时退回 PCM'), findsOneWidget);
    expect(band().value, 0);
  });

  testWidgets('danmaku speed tracks clamped value and failed action rolls back its own source', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final first = Completer<void>();
    await tester.pumpWidget(_wrap(DanmakuSettingsPane(
      controller: controller,
      sourceStatusSnapshots: [
        for (final key in ['one', 'two'])
          DanmakuSourceStatusSnapshot(
            sourceKey: key,
            displayName: key,
            enabled: true,
            state: DanmakuSourceHealthState.unqueried,
            providerManaged: true,
            updatedAt: DateTime(2026),
          ),
      ],
      onSourceEnabledChanged: (key, enabled) =>
          key == 'one' ? first.future : Future<void>.value(),
    )));
    DanmakuSourceStatusPanel panel() => tester.widget(_key('danmaku-source-status-panel'));
    final pending = panel().onSourceEnabledChanged!('one', false);
    await tester.pump();
    await panel().onSourceEnabledChanged!('two', false);
    await tester.pump();
    expect(panel().snapshots.map((s) => s.enabled), [false, false]);
    first.completeError(StateError('denied'));
    await pending;
    await tester.pump();
    expect(panel().snapshots.map((s) => s.enabled), [true, false]);
    expect(find.textContaining('未能更改弹幕来源'), findsOneWidget);
    for (final value in [0.8, 1.13, 2.7]) {
      controller.setDanmakuScrollSpeed(value);
      await tester.pump();
      final row = tester.widget<ControlCenterSliderRow>(
        find.widgetWithText(ControlCenterSliderRow, '弹幕速度'),
      );
      expect(row.value, value.clamp(0.5, 2.0));
      expect(row.displayValue, contains('${row.value.toStringAsFixed(2)}×'));
    }
  });

  testWidgets('unavailable chains do not claim RIFE and source anchors remain distinct', (tester) async {
    await tester.pumpWidget(_wrap(EnhancementCenterPane(
      status: testEnhancementStatus(),
      onImportRuntime: () async {},
      onRemoveRuntime: () async {},
      onSetEnabled: (_) async {},
      onSelectPreset: (_) async {},
      onRefreshPreflight: () async {},
    )));
    expect(find.text('RIFE 已启用'), findsNothing);
    expect(find.text('当前来源没有可选链'), findsNWidgets(3));
    expect(find.descendant(
      of: _key('enhancement-source-byor'),
      matching: find.text('本地自备目录'),
    ), findsOneWidget);
    expect(find.widgetWithText(ControlCenterSectionTitle, '本地自备目录'), findsOneWidget);
  });

  testWidgets('enhancement failure releases busy without claiming a new preset', (tester) async {
    final request = Completer<void>();
    var calls = 0;
    await tester.pumpWidget(_wrap(EnhancementCenterPane(
      status: testEnhancementStatus(),
      onImportRuntime: () async {},
      onRemoveRuntime: () async {},
      onSetEnabled: (_) {
        calls++;
        return request.future;
      },
      onSelectPreset: (_) async {},
      onRefreshPreflight: () async {},
    )));
    ControlCenterSwitchRow row() => tester.widget(
      find.widgetWithText(ControlCenterSwitchRow, '启用 NVIDIA AI 增强'),
    );
    row().onChanged!(false);
    row().onChanged!(false);
    await tester.pump();
    expect(row().enabled, isFalse);
    expect(calls, 1);
    request.completeError(StateError('rejected'));
    await tester.pump();
    expect(row().enabled, isTrue);
    expect(row().value, isTrue);
    expect(find.text('增强操作失败，请检查组件状态后重试'), findsOneWidget);
  });

  testWidgets('startup warning leaves the playing palette usable at desktop size', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final player = createControlCenterTestController();
    addTearDown(player.dispose);
    final chosen = <CommandPaletteEntry>[];
    await tester.pumpWidget(_wrap(Stack(children: [
      Positioned.fill(child: CommandPaletteOverlay(
        entries: buildShellCommandPaletteEntries(player),
        onSelected: chosen.add, onClose: () {},
      )),
      const VelaLeftSlideToast(
        positionInShell: true,
        toast: VelaToastMessage(id: 1, title: '弹幕服务启动失败',
            subtitle: '弹幕服务未就绪，请稍后重试', kind: VelaToastKind.warning),
      ),
    ])));
    await tester.pumpAndSettle();
    final warning = tester.getRect(find.text('弹幕服务未就绪，请稍后重试'));
    final editor = tester.getRect(find.byType(TextField));
    expect(warning.bottom, lessThan(editor.top));
    await tester.tap(find.byType(ListTile).first);
    await tester.pump();
    expect(chosen, hasLength(1));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('service probes give safe local and remote recovery steps', (tester) async {
    const local = DanmakuSourcePreset.localSidecar();
    const private = 'sidecar /private-folder/node token=secret';
    var attempts = 0;
    await tester.pumpWidget(_wrap(SingleChildScrollView(
      child: DanmakuExternalServiceCard(
        initialConfig: VelaRuntimeConfig(
          ajiRuntimeRoot: '', animejanaiConfPath: '', defaultHwdec: 'nvdec',
          defaultMediaDir: '', danmuApiEndpoint: local.endpointUrl,
          danmuApiLauncherPath: '', sourcePath: '${_temporary().path}/runtime.json',
          danmakuSourcePresets: DanmakuSourcePreset.parse([
            {'id': 'remote', 'name': 'Remote', 'endpointUrl': 'https://example.org',
              'enabled': true, 'type': 'remote'},
          ]),
        ),
        onTestEndpoint: (url) async {
          if (url != local.endpointUrl) throw StateError(private);
          return (ok: ++attempts > 1, latencyMs: 12, message: private);
        },
      ),
    )));
    final probe = _key('danmaku-service-test-danmu_api');
    await _tap(tester, probe);
    const localError = '内置弹幕服务未响应，请重新搜索弹幕后再测试';
    expect(find.text(localError), findsOneWidget);
    expect(find.textContaining('private-folder'), findsNothing);
    await _tap(tester, probe);
    expect(find.text(localError), findsNothing);
    expect(find.text('连通成功（12 ms）'), findsOneWidget);
    await _tap(tester, _key('danmaku-service-test-remote'));
    expect(find.text('外置弹幕服务连接失败，请检查地址和网络后重试'), findsOneWidget);
    expect(find.textContaining('secret'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('failed service switch restores the persisted endpoint for re-open', (tester) async {
    final file = File('${_temporary().path}/runtime.json');
    file.writeAsStringSync('{"other":true}');
    const local = DanmakuSourcePreset.localSidecar();
    final cfg = VelaRuntimeConfig(
      ajiRuntimeRoot: '',
      animejanaiConfPath: '',
      defaultHwdec: 'nvdec',
      defaultMediaDir: '',
      danmuApiEndpoint: local.endpointUrl,
      danmuApiLauncherPath: '',
      sourcePath: file.path,
      danmakuSourcePresets: DanmakuSourcePreset.parse([
        {'id': 'remote', 'name': 'Remote', 'endpointUrl': 'https://example.org',
          'enabled': true, 'type': 'remote'},
      ]),
    );
    await tester.pumpWidget(_wrap(SingleChildScrollView(
      child: DanmakuExternalServiceCard(
        initialConfig: cfg,
        configFilePath: file.path,
        onActiveChanged: (_, _) async => throw StateError('offline'),
      ),
    )));
    await _tap(tester, _key('danmaku-service-switch-remote'));
    final failed = find.textContaining('切换失败');
    for (var i = 0; i < 80 && failed.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
    }
    expect(_key('danmaku-service-active-danmu_api'), findsOneWidget);
    final saved = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    expect(saved['other'], isTrue);
    expect(saved['danmuApiEndpoint'], local.endpointUrl);
    expect(failed, findsOneWidget);
  });
}
