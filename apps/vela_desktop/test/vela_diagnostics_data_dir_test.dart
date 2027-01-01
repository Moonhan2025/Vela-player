// S-06 / v0.7.2 regression: the diagnostics output must disclose which data
// root this session is using exactly once, and that line must stay redacted
// (no user name, no `C:\Users\...` path).
//
// v0.7.2 moved the 数据目录 line into `StartupDiagnosticsSummary` itself; the
// drawer must not append a second copy.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';

const _runtimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: 'https://private.invalid/api',
  danmuApiLauncherPath: '',
);

const _dataDirPattern = r'^数据目录: %(LOCALAPPDATA|USERPROFILE|TEMP)%';

const _failedSnapshot = StartupEnvironmentSnapshot(
  status: StartupStatus.probeFailed,
);

Iterable<String> _dataDirLines(String text) =>
    text.split('\n').where((line) => line.startsWith('数据目录:'));

void main() {
  test('diagnostics report carries a redacted 数据目录 line', () {
    final controller = VelaPlayerController(
      runtimeConfig: _runtimeConfig,
      playerBackend: _StubPlayerBackend(),
      qualityEngine: _StubQualityEngine(),
      danmakuPipeline: _StubDanmakuPipeline(),
      mediaProvider: _StubMediaProvider(),
      identityResolver: _StubIdentityResolver(),
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
    );
    addTearDown(controller.dispose);

    final report = controller.formatDiagnosticsReport(60.0);
    expect(report, contains('AJI last=- active=0 attached=false failed=false'));
    expect(report, isNot(contains('Stage 1 M3')));
    expect(report, isNot(contains('private.invalid')));
    expect(report, isNot(contains('Watched episode')));
    expect(report, isNot(contains('Secret Folder')));
    expect(report, isNot(contains('server.invalid')));
    final dataDirLine = report
        .split('\n')
        .firstWhere((line) => line.startsWith('数据目录:'));

    expect(_dataDirLines(report), hasLength(1));
    expect(dataDirLine, '数据目录: ${VelaDataDir.current().displayPath}');
    expect(dataDirLine, matches(RegExp(_dataDirPattern)));
    expect(dataDirLine, isNot(contains(r'C:\Users\')));
    final userName = Platform.environment['USERNAME'];
    if (userName != null && userName.isNotEmpty) {
      expect(dataDirLine, isNot(contains(userName)));
    }
    final userProfile = Platform.environment['USERPROFILE'];
    if (userProfile != null && userProfile.isNotEmpty) {
      expect(dataDirLine, isNot(contains(userProfile)));
    }
  });

  test('startup summary body embeds exactly one redacted 数据目录 line', () {
    final text = StartupDiagnosticsSummary.compose(
      snapshot: _failedSnapshot,
      appVersion: '9.9.9-test',
      planBLogTail: r'[12:00:00.001] gpu="C:\Users\alice\Vela\log.txt"',
      danmuApiLogTail: '',
      generatedAt: DateTime.utc(2026, 12, 1, 8, 0),
    );

    final lines = _dataDirLines(text).toList();
    expect(lines, hasLength(1));
    expect(lines.single, '数据目录: ${VelaDataDir.current().displayPath}');
    expect(lines.single, matches(RegExp(_dataDirPattern)));
    // The line belongs to the summary body, before the log tail sections, so
    // the drawer no longer has to append anything.
    expect(
      text.indexOf('数据目录:'),
      lessThan(text.indexOf('--- vela_planb.log')),
    );

    final redacted = StartupDiagnosticsSummary.redact(text);
    expect(redacted, isNot(contains('alice')));
    expect(redacted, isNot(contains(r'C:\Users\')));
    expect(_dataDirLines(redacted), hasLength(1));
  });

  test('buildFor awaits the summary and keeps exactly one 数据目录 line',
      () async {
    final text = await StartupDiagnosticsSummary.buildFor(_failedSnapshot);

    // A missing `await` would interpolate the Future object itself.
    expect(text, isNot(contains('Future<String>')));
    expect(text, isNot(contains("Instance of 'Future<String>'")));

    final lines = _dataDirLines(text).toList();
    expect(lines, hasLength(1));
    final dataDirLine = lines.single;
    expect(dataDirLine, '数据目录: ${VelaDataDir.current().displayPath}');
    expect(dataDirLine, matches(RegExp(_dataDirPattern)));
    expect(dataDirLine, isNot(contains(r'C:\Users\')));

    final userName = Platform.environment['USERNAME'];
    if (userName != null && userName.isNotEmpty) {
      expect(dataDirLine, isNot(contains(userName)));
    }
    final userProfile = Platform.environment['USERPROFILE'];
    if (userProfile != null && userProfile.isNotEmpty) {
      expect(dataDirLine, isNot(contains(userProfile)));
    }

    // No trailing append: the summary must not end with a second data dir
    // line similar to the v0.7.1 `composeStartupSummaryText` helper.
    expect(
      text.trimRight().endsWith('数据目录: ${VelaDataDir.current().displayPath}'),
      isFalse,
      reason: 'the data dir line belongs to the body, not to a trailing append',
    );
  });
}

/// Minimal stubs: the report path only type-checks the backend/pipeline and
/// reads two filter getters, so unimplemented members may throw.
class _StubPlayerBackend implements PlayerBackend {
  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubQualityEngine implements QualityProfileEngine {
  @override
  int get activeSlot => 0;

  @override
  bool get isFilterAttached => false;

  @override
  bool get isFilterFailed => false;

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubDanmakuPipeline extends VelaDanmakuPipeline {
  @override
  String get lastMatchedServerUrl => 'https://server.invalid/api';

  @override
  String get lastMatchedLabel => 'Watched episode';

  @override
  String get sidecarLogPath => '/tmp/A Secret Folder/log.txt';
}

class _StubMediaProvider implements MediaSourceProvider {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubIdentityResolver implements MediaIdentityResolver {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
