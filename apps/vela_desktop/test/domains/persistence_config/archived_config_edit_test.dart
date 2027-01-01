import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';

void main() {
  late File file;
  late File backup;

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('vela_config_edit_');
    addTearDown(() => dir.delete(recursive: true));
    file = File('${dir.path}/config.json');
    backup = File('${file.path}.corrupt.bak');
  });

  for (final (damage, bytes) in [
    ('truncated JSON', utf8.encode('{"accent":')),
    ('invalid UTF-8', [0xff, 0x80]),
  ]) {
    for (final snapshot in [false, true]) {
      final edit = snapshot ? 'update' : 'setOledPureBlack';
      test('first $edit persists after archiving $damage', () async {
        await file.writeAsBytes(bytes);
        final look = AppearanceStore(file: file);
        addTearDown(look.dispose);
        await look.load();
        expect(look.preferences, AppearancePreferences.defaults);
        expect(await backup.readAsBytes(), bytes);
        expect(await file.readAsBytes(), bytes);
        if (snapshot) {
          await look.update(look.preferences.copyWith(oledPureBlack: true));
        } else {
          await look.setOledPureBlack(true);
        }
        expect(look.tokens.stageMaskArgb, 0xff000000);
        final reopened = AppearanceStore(file: file);
        addTearDown(reopened.dispose);
        await reopened.load();
        expect(reopened.preferences, look.preferences);
        expect(await backup.readAsBytes(), bytes);
      });
    }

    test('first shortcut edit persists after archiving $damage', () async {
      await file.writeAsBytes(bytes);
      final keys = ShortcutCoordinator(file: file);
      addTearDown(keys.dispose);
      await keys.load();
      expect(keys.config.toJson(), ShortcutConfig.defaults.toJson());
      await keys.setMouseWheelAction(MouseWheelAction.seek);
      expect(keys.config.mouseWheelAction, MouseWheelAction.seek);
      final reopened = ShortcutCoordinator(file: file);
      addTearDown(reopened.dispose);
      await reopened.load();
      expect(reopened.config.mouseWheelAction, MouseWheelAction.seek);
      expect(await backup.readAsBytes(), bytes);
    });

    test('first settings edit persists after archiving $damage', () async {
      await file.writeAsBytes(bytes);
      final settings = AppSettingsStore(stateFilePath: file.path);
      addTearDown(settings.dispose);
      await settings.load();
      await settings.setAutoNextEpisode(false);
      expect(settings.autoNextEpisode, isFalse);
      final reopened = AppSettingsStore(stateFilePath: file.path);
      addTearDown(reopened.dispose);
      await reopened.load();
      expect(reopened.autoNextEpisode, isFalse);
      expect(await backup.readAsBytes(), bytes);
    });
  }

  test('failed archive blocks edits until a safe read', () async {
    final bytes = utf8.encode('{broken');
    await file.writeAsBytes(bytes);
    final blocker = await Directory('${backup.path}.tmp').create();
    final look = AppearanceStore(file: file);
    final keys = ShortcutCoordinator(file: file);
    final settings = AppSettingsStore(stateFilePath: file.path);
    addTearDown(look.dispose);
    addTearDown(keys.dispose);
    addTearDown(settings.dispose);
    await look.setOledPureBlack(true);
    await keys.setMouseWheelAction(MouseWheelAction.seek);
    await settings.setAutoNextEpisode(false);
    expect(look.preferences, AppearancePreferences.defaults);
    expect(keys.config.mouseWheelAction, MouseWheelAction.volume);
    expect(await file.readAsBytes(), bytes);
    expect(await backup.exists(), isFalse);
    await blocker.delete();
    await look.setOledPureBlack(true);
    expect(look.preferences.oledPureBlack, isTrue);
    expect(await backup.readAsBytes(), bytes);
  });

  for (final shortcuts in [false, true]) {
    final name = shortcuts ? 'shortcuts' : 'appearance';
    test(
      '$name retries cannot treat a broken reload as a cold start',
      () async {
        final look = AppearanceStore(file: file);
        final keys = ShortcutCoordinator(file: file);
        addTearDown(look.dispose);
        addTearDown(keys.dispose);
        Future<void> edit() => shortcuts
            ? keys.setMouseWheelAction(MouseWheelAction.seek)
            : look.setOledPureBlack(true);
        await (shortcuts ? keys.load() : look.load());
        await file.writeAsString('{broken');
        await (shortcuts ? keys.reload() : look.reload());
        await edit();
        await edit();
        expect(await file.readAsString(), '{broken');
        expect(await backup.readAsString(), '{broken');
        expect(look.preferences, AppearancePreferences.defaults);
        expect(keys.config.mouseWheelAction, MouseWheelAction.volume);
        await file.delete();
        await edit();
        expect(await file.exists(), isTrue);
      },
    );
  }

  if (Platform.isWindows) {
    test(
      'a denied read cannot replace settings after the lock lifts',
      () async {
        final bytes = utf8.encode('{"runtime":{"allowMultiInstance":true}}');
        await file.writeAsBytes(bytes);
        final settings = AppSettingsStore(stateFilePath: file.path);
        addTearDown(settings.dispose);
        final handle = await file.open(mode: FileMode.append);
        try {
          await handle.lock(FileLock.exclusive, 0, bytes.length);
          await expectLater(
            file.readAsBytes(),
            throwsA(isA<FileSystemException>()),
          );
          await settings.load();
        } finally {
          await handle.close();
        }
        await settings.setAutoNextEpisode(false);
        expect(await file.readAsBytes(), bytes);
        expect(await backup.exists(), isFalse);
        await settings.reload();
        expect(settings.allowMultiInstance, isTrue);
        await settings.setAutoNextEpisode(false);
        final reopened = AppSettingsStore(stateFilePath: file.path);
        addTearDown(reopened.dispose);
        await reopened.load();
        expect(reopened.allowMultiInstance, isTrue);
        expect(reopened.autoNextEpisode, isFalse);
      },
    );
  }
}
