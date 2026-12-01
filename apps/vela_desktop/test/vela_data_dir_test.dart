// S-06 regression: the four stores must share one data-root resolver so an
// automation-launched session without `LOCALAPPDATA` can never silently move
// state to `%TEMP%\Vela` while a normal launch keeps `%LOCALAPPDATA%\Vela`.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

void main() {
  const userProfile = r'C:\Users\alice';
  const localAppData = r'C:\Users\alice\AppData\Local';

  group('VelaDataDir resolution order', () {
    test('LOCALAPPDATA wins and keeps the exact v0.7.0 layout', () {
      final dir = VelaDataDir.resolve(<String, String>{
        'LOCALAPPDATA': localAppData,
        'USERPROFILE': userProfile,
      });

      expect(dir.rootPath, p.join(localAppData, 'Vela'));
      expect(dir.displayPath, VelaDataDir.localAppDataDisplay);
      expect(
        dir.child('vela_state.json'),
        p.join(localAppData, 'Vela', 'vela_state.json'),
      );
      expect(
        dir.child('user-danmaku'),
        p.join(localAppData, 'Vela', 'user-danmaku'),
      );
    });

    test('missing LOCALAPPDATA falls back to USERPROFILE AppData Local', () {
      final dir = VelaDataDir.resolve(<String, String>{
        'USERPROFILE': userProfile,
      });

      expect(dir.rootPath, p.join(userProfile, 'AppData', 'Local', 'Vela'));
      expect(dir.displayPath, VelaDataDir.userProfileDisplay);
    });

    test('empty or whitespace-only LOCALAPPDATA counts as missing', () {
      for (final blank in <String>['', '   ', '\t']) {
        final dir = VelaDataDir.resolve(<String, String>{
          'LOCALAPPDATA': blank,
          'USERPROFILE': userProfile,
        });
        expect(
          dir.rootPath,
          p.join(userProfile, 'AppData', 'Local', 'Vela'),
          reason: 'LOCALAPPDATA=${blank.codeUnits} must not win',
        );
        expect(dir.displayPath, VelaDataDir.userProfileDisplay);
      }
    });

    test('both missing falls back to %TEMP% Vela', () {
      final dir = VelaDataDir.resolve(const <String, String>{});
      expect(dir.rootPath, p.join(Directory.systemTemp.path, 'Vela'));
      expect(dir.displayPath, VelaDataDir.tempDisplay);
    });

    test('blank USERPROFILE also falls through to %TEMP% Vela', () {
      final dir = VelaDataDir.resolve(<String, String>{
        'LOCALAPPDATA': '',
        'USERPROFILE': '  ',
      });
      expect(dir.rootPath, p.join(Directory.systemTemp.path, 'Vela'));
      expect(dir.displayPath, VelaDataDir.tempDisplay);
    });

    test('trailing separators never produce a doubled separator', () {
      for (final trailing in <String>['\\', '/', '\\\\', '//']) {
        final dir = VelaDataDir.resolve(<String, String>{
          'LOCALAPPDATA': '$localAppData$trailing',
          'USERPROFILE': userProfile,
        });
        expect(
          dir.rootPath,
          p.join(localAppData, 'Vela'),
          reason: 'trailing "$trailing" must be stripped before joining',
        );
      }
    });

    test('a drive-root LOCALAPPDATA keeps its root separator', () {
      final dir = VelaDataDir.resolve(<String, String>{'LOCALAPPDATA': 'C:\\'});
      expect(dir.rootPath, p.join('C:\\', 'Vela'));
    });
  });

  group('VelaDataDir redacted display string', () {
    test('never contains the user name or a C:\\Users\\ path', () {
      final cases = <Map<String, String>>[
        <String, String>{
          'LOCALAPPDATA': localAppData,
          'USERPROFILE': userProfile,
        },
        <String, String>{'USERPROFILE': userProfile},
        const <String, String>{},
      ];
      for (final env in cases) {
        final display = VelaDataDir.resolve(env).displayPath;
        expect(display, isNot(contains('alice')));
        expect(display, isNot(contains(r'C:\Users\')));
        expect(display, isNot(contains(userProfile)));
      }
    });

    test('labels stay in the documented %VAR% form', () {
      expect(
        VelaDataDir.resolve(<String, String>{'LOCALAPPDATA': localAppData})
            .displayPath,
        r'%LOCALAPPDATA%\Vela',
      );
      expect(
        VelaDataDir.resolve(<String, String>{'USERPROFILE': userProfile})
            .displayPath,
        r'%USERPROFILE%\AppData\Local\Vela',
      );
      expect(
        VelaDataDir.resolve(const <String, String>{}).displayPath,
        r'%TEMP%\Vela',
      );
    });
  });

  group('store default paths', () {
    test('all four default*Path helpers use the unified resolver', () {
      final dir = VelaDataDir.current();
      expect(
        LocalWatchHistoryStore.defaultStateFilePath(),
        dir.child('vela_state.json'),
      );
      expect(
        AppSettingsStore.defaultStateFilePath(),
        dir.child('vela_settings.json'),
      );
      expect(
        DiskDanmakuBindingStore.defaultFilePath(),
        dir.child('vela_danmaku_bindings.json'),
      );
      expect(
        VelaDanmakuPipeline.defaultUserDanmakuDir(),
        dir.child('user-danmaku'),
      );
    });

    test('normal LOCALAPPDATA keeps the exact v0.7.0 paths', () {
      final localAppData = Platform.environment['LOCALAPPDATA'];
      if (localAppData == null ||
          localAppData.isEmpty ||
          localAppData.trim() != localAppData) {
        return;
      }
      expect(
        LocalWatchHistoryStore.defaultStateFilePath(),
        p.join(localAppData, 'Vela', 'vela_state.json'),
      );
      expect(
        AppSettingsStore.defaultStateFilePath(),
        p.join(localAppData, 'Vela', 'vela_settings.json'),
      );
      expect(
        DiskDanmakuBindingStore.defaultFilePath(),
        p.join(localAppData, 'Vela', 'vela_danmaku_bindings.json'),
      );
      expect(
        VelaDanmakuPipeline.defaultUserDanmakuDir(),
        p.join(localAppData, 'Vela', 'user-danmaku'),
      );
    });
  });
}