import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play/site_policy.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_webview_runtime_support.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(clearWebViewSniffDiagnosticsForTesting);

  group('F2a WebView2 missing guidance and official installer', () {
    test('resolutionFailureHint distinguishes webview_runtime_missing', () {
      final hint = resolutionFailureHint(
        StreamRuleResolutionStatus.browserFailure,
        diagnosticCode: kWebViewRuntimeMissingErrorCode,
      );
      expect(hint, contains('Microsoft Edge WebView2'));
      expect(hint, isNot(contains('浏览器执行失败')));

      final withDepth = resolutionFailureHint(
        StreamRuleResolutionStatus.browserFailure,
        diagnosticCode: '$kWebViewRuntimeMissingErrorCode:iframe:2',
      );
      expect(withDepth, contains('Microsoft Edge WebView2'));
      expect(withDepth, contains('已跟进 2 层嵌套页'));
    });

    test('streamFailureMessage preserves actionable WebView2 message', () {
      const stats = StreamOpenStats(
        configuredCandidates: 1,
        selectableCandidates: 1,
        queriedCandidates: 1,
        qualifiedCandidates: 1,
        qualifiedAttempts: 1,
        openAttempts: 1,
        authRefreshes: 0,
        businessFailures: 0,
        shardFailures: 1,
      );
      for (final failure in <StreamOpenShardFailure?>[
        StreamOpenShardFailure.resolveTransport,
        StreamOpenShardFailure.probeTransport,
        StreamOpenShardFailure.resolveTimeout,
        StreamOpenShardFailure.totalTimeout,
        null,
      ]) {
        final failures = failure == null
            ? const <StreamOpenShardFailure>{}
            : <StreamOpenShardFailure>{failure};
        final rawCode = StreamOpenResult(
          outcome: StreamOpenOutcome.failed,
          stats: stats,
          shardFailures: failures,
          failureHint: kWebViewRuntimeMissingErrorCode,
        );
        expect(streamFailureMessage(rawCode), kWebViewRuntimeMissingHint);

        final mapped = StreamOpenResult(
          outcome: StreamOpenOutcome.failed,
          stats: stats,
          shardFailures: failures,
          failureHint: kWebViewRuntimeMissingHint,
        );
        expect(streamFailureMessage(mapped), kWebViewRuntimeMissingHint);
      }
      final rawWithDepth = StreamOpenResult(
        outcome: StreamOpenOutcome.failed,
        stats: stats,
        shardFailures: const <StreamOpenShardFailure>{
          StreamOpenShardFailure.resolveTransport,
        },
        failureHint: '$kWebViewRuntimeMissingErrorCode:iframe:1',
      );
      expect(
        streamFailureMessage(rawWithDepth),
        '$kWebViewRuntimeMissingHint（已跟进 1 层嵌套页）',
      );
    });

    test('official WebView2 Evergreen Bootstrapper URL is strictly HTTPS', () async {
      const expected = 'https://go.microsoft.com/fwlink/p/?LinkId=2124703';
      expect(kWebView2BootstrapperUrl, expected);
      expect(WebViewPrewarmScheduler.officialInstallerUrl, expected);
      expect(isOfficialWebView2InstallerUri(Uri.parse(expected)), isTrue);
      expect(
        isOfficialWebView2InstallerUri(
          Uri.parse('http://go.microsoft.com/fwlink/p/?LinkId=2124703'),
        ),
        isFalse,
      );
      expect(
        isOfficialWebView2InstallerUri(
          Uri.parse('https://evil.example/fwlink/p/?LinkId=2124703'),
        ),
        isFalse,
      );
      expect(
        isOfficialWebView2InstallerUri(
          Uri.parse('$expected&extra=1'),
        ),
        isFalse,
      );

      Uri? launched;
      final ok = await launchWebView2OfficialInstaller(
        launcher: (uri) async {
          launched = uri;
          return true;
        },
      );
      expect(ok, isTrue);
      expect(launched.toString(), expected);

      final rejected = await launchWebView2OfficialInstaller(
        uri: Uri.parse('https://evil.example/installer.exe'),
        launcher: (_) async => true,
      );
      expect(rejected, isFalse);
    });
  });

  group('F2b WebView2 runtime version probe', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('vela_wv2_probe_');
    });

    tearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    test('detects highest numeric filesystem version with executable', () async {
      final appRoot = Directory(p.join(temp.path, 'Microsoft', 'EdgeWebView', 'Application'));
      final vOld = Directory(p.join(appRoot.path, '129.0.1000.1'))..createSync(recursive: true);
      final vNew = Directory(p.join(appRoot.path, '131.0.2903.86'))..createSync(recursive: true);
      final vNoExe = Directory(p.join(appRoot.path, '199.0.0.1'))..createSync(recursive: true);
      File(p.join(vOld.path, 'msedgewebview2.exe')).writeAsStringSync('stub');
      File(p.join(vNew.path, 'msedgewebview2.exe')).writeAsStringSync('stub');
      // Directory without executable must be ignored.
      expect(vNoExe.existsSync(), isTrue);

      final roots = defaultWebView2SearchRoots(
        environment: <String, String>{'ProgramFiles(x86)': temp.path},
      );
      final info = await probeWebView2Runtime(
        isWindows: true,
        searchRoots: roots,
        registryProbe: () async => '128.0.0.1',
      );
      expect(info.installed, isTrue);
      expect(info.version, '131.0.2903.86');
      expect(info.source, 'filesystem');
      expect(info.displayLabel, '已安装 131.0.2903.86');
      expect(info.diagnosticsLine, 'WebView2 Runtime = installed (131.0.2903.86) [filesystem]');
    });

    test('falls back to registry probe and reports missing when absent', () async {
      final fromReg = await probeWebView2Runtime(
        isWindows: true,
        searchRoots: <String>[p.join(temp.path, 'empty')],
        registryProbe: () async => '130.0.2849.68',
      );
      expect(fromReg.installed, isTrue);
      expect(fromReg.version, '130.0.2849.68');
      expect(fromReg.source, 'registry');

      final missing = await probeWebView2Runtime(
        isWindows: true,
        searchRoots: <String>[p.join(temp.path, 'empty')],
        registryProbe: () async => '0.0.0.0',
      );
      expect(missing.installed, isFalse);
      expect(missing.source, 'none');
      expect(missing.displayLabel, contains('未安装'));

      final nonWin = await probeWebView2Runtime(isWindows: false);
      expect(nonWin.installed, isFalse);
      expect(nonWin.source, 'unsupported');
    });
  });

  group('F2c stale temp cleanup and structured failure logging', () {
    late Directory base;

    setUp(() async {
      base = await Directory.systemTemp.createTemp('vela_wv2_clean_');
    });

    tearDown(() async {
      if (await base.exists()) await base.delete(recursive: true);
    });

    test('removes only stale webview_sniff GUID dirs and pending markers', () async {
      final now = DateTime.now();
      const orphanPendingGuid = '{99999999-2222-3333-4444-555555555555}';
      const freshGuid = '{AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE}';
      const mixedGuid = '{66666666-7777-8888-9999-000000000000}';

      final orphanStalePending = File(p.join(base.path, 'webview_sniff_$orphanPendingGuid.pending'))
        ..writeAsStringSync('p');
      final freshDir = Directory(p.join(base.path, 'webview_sniff_$freshGuid'))..createSync();
      final freshPending = File(p.join(base.path, 'webview_sniff_$freshGuid.pending'))
        ..writeAsStringSync('p');
      final mixedDir = Directory(p.join(base.path, 'webview_sniff_$mixedGuid'))..createSync();
      final mixedFreshPending = File(p.join(base.path, 'webview_sniff_$mixedGuid.pending'))
        ..writeAsStringSync('p');
      final unrelatedDir = Directory(p.join(base.path, 'webview_sniff_custom'))..createSync();
      final unrelatedFile = File(p.join(base.path, 'keep_me.pending'))..writeAsStringSync('k');

      orphanStalePending.setLastModifiedSync(now.subtract(const Duration(hours: 8)));
      mixedFreshPending.setLastModifiedSync(now);
      freshPending.setLastModifiedSync(now);

      // Stale orphan .pending marker is deleted while fresh dirs/markers stay untouched.
      final firstPass = await cleanupStaleWebViewSniffDirs(
        baseDirs: <Directory>[base],
        maxAge: const Duration(hours: 6),
        now: now,
      );
      expect(firstPass.deletedDirs, 0);
      expect(firstPass.deletedPendingFiles, 1);
      expect(firstPass.skippedRecent, 4);
      expect(orphanStalePending.existsSync(), isFalse);
      expect(freshDir.existsSync(), isTrue);
      expect(freshPending.existsSync(), isTrue);
      expect(mixedDir.existsSync(), isTrue);
      expect(mixedFreshPending.existsSync(), isTrue);
      expect(unrelatedDir.existsSync(), isTrue);
      expect(unrelatedFile.existsSync(), isTrue);

      // Once all entries are older than maxAge, remaining GUID dirs/markers are removed.
      final result = await cleanupStaleWebViewSniffDirs(
        baseDirs: <Directory>[base],
        maxAge: Duration.zero,
        now: now.add(const Duration(hours: 1)),
      );
      expect(result.deletedDirs, 2);
      expect(result.deletedPendingFiles, 2);
      expect(freshDir.existsSync(), isFalse);
      expect(freshPending.existsSync(), isFalse);
      expect(mixedDir.existsSync(), isFalse);
      expect(mixedFreshPending.existsSync(), isFalse);
      expect(unrelatedDir.existsSync(), isTrue);
      expect(unrelatedFile.existsSync(), isTrue);
    });

    test('sniffer logs structured failure codes without leaking sensitive URLs', () async {
      const channel = MethodChannel('vela/webview_sniffer_test_diag');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'sniffMediaPage') {
          return <String, Object?>{
            'status': 'error',
            'errorCode': 'no_media',
            'iframeDepth': 1,
          };
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final sniffer = MethodChannelWebViewSniffer(channel: channel);
      addTearDown(sniffer.dispose);

      final result = await sniffer.sniff(
        WebViewSniffRequest(
          sessionId: 'diag_session_1',
          url: Uri.parse('https://example.com/watch/secret-token?cookie=abc'),
        ),
      );
      expect(result.found, isFalse);
      expect(result.errorCode, 'no_media');

      recordWebViewSniffDiagnostic(
        operation: 'sniff',
        code: 'https://secret.example/token?a=b',
      );
      final summary = formatWebViewSniffDiagnostics();
      expect(summary, contains('sniff=no_media:iframe:1'));
      expect(summary, contains('sniff=unknown'));
      expect(summary, isNot(contains('secret-token')));
      expect(summary, isNot(contains('cookie=abc')));
      expect(summary, isNot(contains('secret.example')));
    });
  });
}
