// S-06 regression: the diagnostics report copied from the Plan B drawer must
// disclose which data root this session is using, and that line must stay
// redacted (no user name, no `C:\Users\...` path).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/diagnostics_drawer.dart';

const _runtimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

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
    final dataDirLine = report
        .split('\n')
        .firstWhere((line) => line.startsWith('数据目录:'));

    expect(dataDirLine, '数据目录: ${VelaDataDir.current().displayPath}');
    expect(
      dataDirLine,
      matches(RegExp(r'^数据目录: %(LOCALAPPDATA|USERPROFILE|TEMP)%')),
    );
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

  test(
    'composeStartupSummaryText awaits the summary before appending 数据目录',
    () async {
      const summary = '=== Vela 启动诊断摘要 ===\n应用版本: 0.7.1\n';
      final text = await composeStartupSummaryText(
        () => Future<String>.value(summary),
        r'%LOCALAPPDATA%\Vela',
      );

      // a) The summary body must survive composition.
      expect(text, contains('=== Vela 启动诊断摘要 ==='));
      expect(text, contains('应用版本: 0.7.1'));
      // b) A missing `await` would interpolate the Future object itself.
      expect(text, isNot(contains('Future<String>')));
      expect(text, isNot(contains("Instance of 'Future<String>'")));
      // c) `数据目录:` is its own trailing line, right after the summary.
      expect(text, contains('\n数据目录: %LOCALAPPDATA%\\Vela\n'));
      expect(
        text.split('\n').elementAt(2),
        '数据目录: %LOCALAPPDATA%\\Vela',
      );
      expect(text.endsWith('\n'), isTrue);
    },
  );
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
  bool get isFilterAttached => false;

  @override
  bool get isFilterFailed => false;

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubDanmakuPipeline implements DanmakuPipeline {
  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubMediaProvider implements MediaSourceProvider {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubIdentityResolver implements MediaIdentityResolver {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}