import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';

void main() {
  String runner(String name) =>
      File('windows/runner/$name.cpp').readAsStringSync();

  test('client activation preserves the click and never refocuses on loss', () {
    final foreground = runner('win32_window');
    expect(foreground, contains('LOWORD(wparam) != WA_INACTIVE'));
    final activation = RegExp(r'case WM_MOUSEACTIVATE:([^}]+)')
        .firstMatch(foreground)
        ?.group(1);
    expect(activation, contains('HTCLIENT'));
    expect(activation, contains('return MA_ACTIVATE;'));
    expect(foreground, isNot(contains('MA_ACTIVATEANDEAT')));
    expect(runner('video_host_window'), contains('return MA_NOACTIVATE;'));
  });

  test(
    'Plan B writes under the instance data root, never a shared temp leaf',
    () {
      final utils = runner('utils');
      expect(utils.contains('GetTempPathW('), isFalse);
      expect(utils, contains('ResolveVelaDataDir()'));
      expect(runner('main'), contains('ResolveVelaDataDir()'));
      expect(utils, contains('create_directories'));
      expect(utils, contains('kPlanBLogMaxBytes'));
    },
  );

  test('diagnostics distinguish two isolated local application roots', () {
    final temp = Directory.systemTemp.createTempSync('vela-log-test-');
    addTearDown(() => temp.deleteSync(recursive: true));
    for (final name in ['first', 'second']) {
      final data = VelaDataDir.resolve({
        'LOCALAPPDATA': Directory.fromUri(temp.uri.resolve(name)).path,
      });
      final file = File(data.child('vela_planb.log'));
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(name);
      expect(
        StartupDiagnosticsSummary.readDefaultLogTails(dataDir: data).planB
            .trim(),
        name,
      );
    }
  });
}
