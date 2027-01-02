import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart' show VelaNetworkSettingsStore;
import 'package:vela_desktop/src/media/bangumi/index.dart' show BangumiDiscoveryCache;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/about_vela_pane.dart';
import 'package:vela_desktop/src/ui/control_center/appearance_settings_pane.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_widgets.dart';
import 'package:vela_desktop/src/ui/control_center/managed_enhancement_widgets.dart';
import 'package:vela_desktop/src/ui/control_center/network_settings_pane.dart';
import 'package:vela_desktop/src/ui/control_center/playback_settings_pane.dart';

import '../../control_center_ui_test.dart' show createControlCenterTestController;

Widget _host(Widget child, {AppearancePreferences prefs = AppearancePreferences.defaults}) {
  final tokens = VelaVisualTokens.fromPreferences(prefs);
  return MaterialApp(
    theme: ThemeData.dark(),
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

void main() {
  test('132-22 removes redundant （默认） suffix from accent palette label', () {
    expect(VelaAccentPalette.sakuraPink.displayLabel, '樱粉');
    for (final palette in VelaAccentPalette.values) {
      expect(palette.displayLabel, isNot(contains('（默认）')));
      expect(palette.displayLabel, isNot(contains('(默认)')));
    }
  });

  testWidgets('132-05-04 and 132-24 appearance pane drops tooltips, deleted copy, and toggles OLED notes', (tester) async {
    final prefs = ValueNotifier(AppearancePreferences.defaults);
    addTearDown(prefs.dispose);

    await tester.pumpWidget(_host(
      AppearanceSettingsPane(
        preferencesListenable: prefs,
        onAccentChanged: (_) {},
        onOledPureBlackChanged: (_) {},
        onBackgroundTextureChanged: (_) {},
        onHomeAmbientTintChanged: (_) {},
        onNavLayoutChanged: (_) {},
        onHomeLayoutModeChanged: (_) {},
        onDefaultStartTabChanged: (_) {},
        onMinimalHideTopBarChanged: (_) {},
      ),
    ));
    await tester.pumpAndSettle();

    // 132-05-04: no Tooltip wrapper on accent chips, Semantics preserved.
    expect(find.byType(Tooltip), findsNothing);
    for (final palette in VelaAccentPalette.values) {
      expect(
        find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.label == palette.displayLabel,
        ),
        findsOneWidget,
      );
    }

    // 132-22: nav layout drops （默认）.
    expect(find.text('侧边栏'), findsOneWidget);
    expect(find.text('侧边栏（默认）'), findsNothing);

    // 132-24: deleted descriptions absent.
    expect(find.text('在左侧窄侧边栏与经典顶部栏之间切换'), findsNothing);
    expect(find.text('在影院焦点与效率平铺之间切换'), findsNothing);
    expect(find.text('启动后默认进入的工作台页面'), findsNothing);
    expect(find.text('鼠标移到窗口顶部即可显示。'), findsOneWidget);

    // 132-24: OLED conditional notes hidden outside pure-black theme.
    expect(find.text('纯黑主题下隐藏纹理。'), findsNothing);
    expect(find.text('纯黑主题下不可用。'), findsNothing);

    prefs.value = AppearancePreferences.defaults.copyWith(
      surfaceTheme: VelaSurfaceTheme.oledBlack,
    );
    await tester.pumpAndSettle();
    expect(find.text('纯黑主题下隐藏纹理。'), findsOneWidget);
    expect(find.text('纯黑主题下不可用。'), findsOneWidget);
  });

  testWidgets('132-05-07 about copy version removes tooltip while keeping copy action and semantics', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map<dynamic, dynamic>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    await tester.pumpWidget(_host(
      AboutVelaPane(
        onShowChangelog: () {},
        onOpenDiagnostics: () {},
        onOpenLink: (_) {},
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.byTooltip('复制版本号'), findsNothing);
    final button = find.bySemanticsLabel('复制版本号');
    expect(button, findsOneWidget);
    await tester.tap(button);
    await tester.pump();
    expect(copied, isNotEmpty);
    expect(find.byTooltip('已复制'), findsNothing);
    expect(find.bySemanticsLabel('已复制'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('132-24 and 132-25 network pane collapses deleted subtitles and toggles backup helper', (tester) async {
    final store = VelaNetworkSettingsStore(persistToDisk: false);
    final tempDir = Directory.systemTemp.createTempSync('vela_b6_net_');
    addTearDown(() {
      store.dispose();
      tempDir.deleteSync(recursive: true);
    });
    final cache = BangumiDiscoveryCache(directory: tempDir);

    await tester.pumpWidget(_host(
      NetworkSettingsPane(settingsStore: store, discoveryCache: cache),
    ));
    await tester.pumpAndSettle();

    // Deleted subtitles absent.
    expect(find.text('规则源检索和视频播放使用上方的连接方式。'), findsNothing);
    expect(find.text('使用官方源获取当季、日历、热门及剧集目录。'), findsNothing);

    // Single-line tile with deleted subtitle is strictly shorter than two-line sibling.
    final directTile = find.byKey(const ValueKey('stream-rule-direct'));
    final followTile = find.byKey(const ValueKey('stream-rule-followGlobal'));
    expect(
      tester.getSize(followTile).height,
      lessThan(tester.getSize(directTile).height),
    );

    // Backup helper switches from optional to required when auto-failover is enabled.
    final backupField = find.byKey(const ValueKey('network-backup'));
    await tester.ensureVisible(backupField);
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(backupField).decoration?.helperText,
      '仅支持公网 HTTPS 地址，留空则直连',
    );

    final autoSwitch = find.text('官方优先 · 超时自动切换备用镜像');
    await tester.ensureVisible(autoSwitch);
    await tester.tap(autoSwitch);
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(backupField).decoration?.helperText,
      '请填写公网 HTTPS 备用镜像',
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('network-image')))
          .decoration
          ?.helperText,
      '仅支持公网 HTTPS 地址，留空则直连',
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('network-prefix')))
          .decoration
          ?.helperText,
      '仅支持公网 HTTPS 地址，留空则直连',
    );
  });

  testWidgets('132-25 subtitles helper sits under language input and license keeps GPL/unresolved', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(_host(
      PlaybackSettingsPane(
        controller: controller,
        page: PlaybackPage.subtitles,
        detectInstallMode: () async => null,
      ),
    ));
    await tester.pumpAndSettle();

    final langHelper = find.text('按优先级填写语言代码，逗号分隔。下次开播生效，同系列手选优先。');
    final fontsRow = find.text('自动加载同目录 Fonts 字体');
    expect(langHelper, findsOneWidget);
    expect(find.text('切集时自动更新字体。'), findsOneWidget);
    expect(
      tester.getRect(langHelper).top,
      lessThan(tester.getRect(fontsRow).top),
    );

    await tester.pumpWidget(_host(
      ManagedRuntimeCard(
        managedRuntime: ManagedRuntimeSnapshot.initial,
        downloadState: EnhancementDownloadTaskState.idle,
        includeRife: true,
        confirmUninstall: false,
        busy: false,
        onToggleIncludeRife: (_) {},
        onStartManagedInstall: null,
        onInstallRifeAddon: null,
        onClearDownloadCache: null,
        onRequestUninstall: null,
        onConfirmUninstall: () {},
        onCancelUninstall: () {},
      ),
    ));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('GPL-2.0'),
      findsOneWidget,
    );
    expect(
      find.textContaining('unresolved（未取得可复核 SPDX 声明），点击安装后才下载，可能按设置使用镜像。'),
      findsOneWidget,
    );
    expect(find.textContaining('从官方 GitHub Releases 直接下载'), findsNothing);
  });
}
