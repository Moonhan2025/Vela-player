import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/release_update_check.dart' show SemanticVersion;
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/about_vela_pane.dart';
import 'package:vela_desktop/src/ui/control_center/changelog_dialog.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_widgets.dart';
import 'package:vela_desktop/src/ui/control_center/diagnostics_pane.dart';
import 'package:vela_desktop/src/ui/control_center/general_update_pane.dart';
import 'package:vela_desktop/src/ui/startup_error_page.dart';
import 'package:vela_desktop/src/ui/update_notice.dart';
import 'package:vela_desktop/src/ui/vela_startup_splash.dart';
import 'package:vela_desktop/src/update/index.dart';

import '../../control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;

class _Offline extends ReleaseUpdateChecker {
  _Offline() : super(currentVersion: kAppVersion);
  int calls = 0;

  @override
  Future<VelaReleaseInfo?> checkChannel(UpdateChannel channel) async {
    if (++calls == 1) throw StateError('offline');
    return null;
  }
}

class _Update extends VelaSelfUpdateController {
  _Update({super.checker})
    : super(settings: AppSettingsStore(persistToDisk: false));

  @override
  Future<void> load() async {}
}

void _clipboard(WidgetTester tester, Future<void> Function(String) save) {
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      await save((call.arguments as Map)['text'] as String);
    }
    return null;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
}

void main() {
  testWidgets('first frame is opaque and has a single startup announcement', (tester) async {
    await tester.pumpWidget(MaterialApp(home: VelaStartupSplash(onFinished: () {})));
    final mask = find.byKey(const ValueKey('vela-startup-splash'));
    expect(tester.widget<ColoredBox>(mask).color, const Color(0xFF0D0D0D));
    expect(find.bySemanticsLabel('正在启动 Vela'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('long startup text and clipboard failures redact secrets and allow retry', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final saved = <String>[];
    _clipboard(tester, (text) async {
      saved.add(text);
      if (saved.length == 1) throw PlatformException(code: 'denied', message: 'private-note');
    });
    await tester.pumpWidget(MaterialApp(home: StartupErrorPage(
      controller: controller,
      snapshot: StartupEnvironmentSnapshot(
        status: StartupStatus.probeFailed,
        nativeError: 'token=private-note\n${'diagnostic ' * 160}',
      ),
      onRetry: () async {},
    )));
    expect(find.textContaining('private-note'), findsNothing);
    final copy = find.text('复制诊断摘要');
    await tester.ensureVisible(copy);
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(find.textContaining('复制失败'), findsOneWidget);
    expect(find.textContaining('private-note'), findsNothing);
    await tester.ensureVisible(copy);
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(saved, hasLength(2));
    expect(saved.join(), isNot(contains('private-note')));
    expect(find.textContaining('已复制脱敏诊断摘要'), findsOneWidget);
  });

  testWidgets('diagnostics retry refreshes a failed probe and copies one redacted summary', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final status = ValueNotifier(testEnhancementStatus());
    addTearDown(status.dispose);
    final saved = <String>[];
    _clipboard(tester, (text) async => saved.add(text));
    var probes = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: DiagnosticsPane(
      controller: controller,
      enhancementStatus: status,
      snapshotLoader: () async {
        if (++probes == 1) throw StateError('private-note');
        return const StartupEnvironmentSnapshot(status: StartupStatus.ready);
      },
      webViewRuntimeProbe: () async => (
        installed: true, version: '1', label: '就绪',
        diagnosticsLine: 'WebView2 Runtime = ok token=private-note',
      ),
    ))));
    await tester.pumpAndSettle();
    final copy = find.byKey(const ValueKey('diagnostics-copy-summary'));
    await tester.ensureVisible(copy);
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(probes, 2);
    expect(saved.single, contains('WebView2 Runtime = ok'));
    expect(saved.single, isNot(contains('private-note')));
    expect(find.textContaining('已复制诊断摘要'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('two update notice requests dismiss in one Escape and restore focus', (tester) async {
    final origin = FocusNode();
    addTearDown(origin.dispose);
    var actions = 0;
    final release = VelaReleaseInfo(
      tagName: 'v9.0.0',
      version: const SemanticVersion(major: 9, minor: 0, patch: 0),
      htmlUrl: '',
    );
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(
      builder: (context) => TextButton(
        focusNode: origin,
        autofocus: true,
        onPressed: () {
          for (var i = 0; i < 2; i++) {
            unawaited(showUpdateNoticeDialog(context, release, onOpenInAppUpdate: () => actions++));
          }
        },
        child: const Text('notice'),
      ),
    ))));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog, skipOffstage: false), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(origin.hasFocus, isTrue);
    expect(actions, 0);
    await tester.tap(find.text('notice'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('应用内更新'));
    await tester.pumpAndSettle();
    expect(actions, 1);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('offline check retries to no update without a second prompt', (tester) async {
    final checker = _Offline();
    final update = _Update(checker: checker);
    addTearDown(checker.close);
    addTearDown(update.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: GeneralUpdatePane(controller: update))));
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('general-update-error')), findsOneWidget);
    final retry = find.byKey(const ValueKey('general-retry-update'));
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(checker.calls, 2);
    expect(find.text('当前版本已是最新'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('cancelled import clears the preceding export success and never imports', (tester) async {
    final update = _Update();
    addTearDown(update.dispose);
    var imports = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: GeneralUpdatePane(
      controller: update,
      onExportProfile: () async => const VelaProfileTransferResult(success: true, message: '导出完成'),
      onImportProfile: () async {
        imports++;
        return null;
      },
    ))));
    await tester.tap(find.text('导出配置'));
    await tester.pumpAndSettle();
    expect(find.text('导出完成'), findsOneWidget);
    await tester.tap(find.text('导入配置'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(imports, 0);
    expect(find.text('导出完成'), findsNothing);
    await tester.tap(find.text('导入配置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认导入'));
    await tester.pumpAndSettle();
    expect(imports, 1);
    expect(find.text('导出完成'), findsNothing);
  });

  testWidgets('about feedback ignores duplicate activation until completion', (tester) async {
    final pending = Completer<void>();
    var reports = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: AboutVelaPane(
      onOpenLink: (_) {},
      onShowChangelog: () {},
      onOpenDiagnostics: () {},
      onReportIssue: () {
        reports++;
        return pending.future;
      },
    ))));
    final button = find.byKey(const ValueKey('about-report-issue'));
    await tester.tap(button);
    await tester.tap(button);
    pending.complete();
    await tester.pumpAndSettle();
    expect(reports, 1);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(reports, 2);
  });

  testWidgets('changelog reopens with current theme and keyboard close', (tester) async {
    for (final theme in [VelaSurfaceTheme.chromaticLight, VelaSurfaceTheme.oledBlack]) {
      final tokens = VelaVisualTokens.fromPreferences(AppearancePreferences(surfaceTheme: theme));
      await tester.pumpWidget(MaterialApp(home: VelaAppearanceScope(
        tokens: tokens,
        child: Builder(builder: (context) => TextButton(
          onPressed: () => showControlCenterDialog<void>(
            context: context,
            builder: (_) => ChangelogDialog(onOpenGitHub: () {}),
          ),
          child: const Text('open'),
        )),
      )));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final done = tester.widget<FilledButton>(find.widgetWithText(FilledButton, '完成'));
      expect(done.style?.backgroundColor?.resolve({}), tokens.actionAccentColor);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(ChangelogDialog), findsNothing);
    }
  });
}
