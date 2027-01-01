import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';

void main() {
  group('AppSettingsStore allowSpeedWithEnhancement', () {
    late Directory tempDir;
    late String path;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('vela_settings_');
      path = p.join(tempDir.path, 'vela_settings.json');
    });

    tearDown(() async {
      await tempDir.delete(recursive: true);
    });

    test('ordinary saves preserve explicit local overlay permission', () async {
      await File(path).writeAsString('{"version":1,"allowOverwolfOverlay":true}');
      final store = AppSettingsStore(stateFilePath: path);
      await store.setAutoNextEpisode(false);
      final saved =
          jsonDecode(await File(path).readAsString()) as Map<String, Object?>;
      expect(saved['allowOverwolfOverlay'], isTrue);
    });

    test('only a known document can opt in, even after an ordinary save', () async {
      for (final raw in <String?>[
        null,
        '{',
        '{"version":1}',
        '{"allowOverwolfOverlay":true}',
        '{"version":1,"allowOverwolfOverlay":false}',
        '{"version":1.0,"allowOverwolfOverlay":true}',
        '{"version":1,"allowOverwolfOverlay":"true"}',
        '{"version":1,"playback":{"allowOverwolfOverlay":true}}',
        '{"version":2,"allowOverwolfOverlay":true}',
        '{"schemaVersion":2,"payload":{"version":1,"allowOverwolfOverlay":true}}',
      ]) {
        if (raw != null) await File(path).writeAsString(raw);
        for (final suffix in ['.tmp', '.corrupt.bak.tmp', '.corrupt.bak']) {
          await File('$path$suffix').writeAsString(
            '{"version":1,"allowOverwolfOverlay":true}',
          );
        }
        final store = AppSettingsStore(stateFilePath: path);
        await store.prepareOverwolfPolicy();
        expect(store.isolateOverwolf, isTrue, reason: raw);
        for (final suffix in ['.tmp', '.corrupt.bak.tmp', '.corrupt.bak']) {
          expect(await File('$path$suffix').readAsString(), contains('true'));
        }
        await store.setAutoNextEpisode(false);
        expect(store.allowOverwolfOverlay.value, isFalse);
        final restarted = AppSettingsStore(stateFilePath: path);
        await restarted.prepareOverwolfPolicy();
        expect(restarted.isolateOverwolf, isTrue);
      }
    });

    test('probe bypasses frame barrier, restore locks now but saves later', () async {
      const raw = '{"version":1,"allowOverwolfOverlay":true}';
      await File(path).writeAsString(raw);
      final gate = Completer<void>();
      final store = AppSettingsStore(stateFilePath: path)
        ..startupRecovery = gate.future;
      expect(store.isolateOverwolf, isTrue);
      final peek = store.prepareOverwolfPolicy();
      expect(store.prepareOverwolfPolicy(), same(peek));
      await peek.timeout(const Duration(seconds: 2));
      expect(store.isolateOverwolf, isFalse);
      final saving = store.restoreOverwolfIsolation();
      expect(store.isolateOverwolf, isTrue);
      await store.reload();
      expect(store.allowOverwolfOverlay.value, isTrue);
      expect(store.isolateOverwolf, isTrue);
      expect(await File(path).readAsString(), raw);
      gate.complete();
      await saving;
      expect(store.allowOverwolfOverlay.value, isFalse);
      final restarted = AppSettingsStore(stateFilePath: path);
      await restarted.prepareOverwolfPolicy();
      expect(restarted.isolateOverwolf, isTrue);
    });

    test('late probe or recovery cannot undo isolation or newer intent', () async {
      await File(path).writeAsString('{"version":1,"allowOverwolfOverlay":true}');
      final gate = Completer<void>();
      final store = AppSettingsStore(stateFilePath: path)
        ..startupRecovery = gate.future;
      final peek = store.prepareOverwolfPolicy();
      final old = expectLater(store.restoreOverwolfIsolation(), throwsStateError);
      final latest = store.setAllowOverwolfOverlay(true);
      await peek;
      expect(store.isolateOverwolf, isTrue);
      gate.complete();
      await Future.wait([old, latest, store.setAutoNextEpisode(false)]);
      final fresh = AppSettingsStore(stateFilePath: path);
      await fresh.prepareOverwolfPolicy();
      await fresh.load();
      expect(fresh.isolateOverwolf, isFalse);
      expect(fresh.allowOverwolfOverlay.value, isTrue);
      expect(fresh.autoNextEpisode, isFalse);
      await fresh.setAllowOverwolfOverlay(false);
      await fresh.reload();
      await fresh.prepareOverwolfPolicy();
      expect(fresh.isolateOverwolf, isFalse);
      expect(fresh.allowOverwolfOverlay.value, isFalse);
    });

    test('denied or stale writers cannot publish or replace settings', () async {
      final store = AppSettingsStore(stateFilePath: path);
      await store.prepareOverwolfPolicy();
      for (final denyAt in [1, 2, 3]) {
        var calls = 0;
        await expectLater(
          store.setAllowOverwolfOverlay(true, canWrite: () => ++calls < denyAt),
          throwsStateError,
        );
        expect(store.allowOverwolfOverlay.value, isFalse);
        expect(await File(path).exists(), isFalse);
        expect(await File('$path.tmp').exists(), isFalse);
      }
      await store.setAllowOverwolfOverlay(true);
      expect(store.allowOverwolfOverlay.value, isTrue);
      expect(store.isolateOverwolf, isTrue);
    });

    test('failed restore reports failure but immediately isolates', () async {
      const raw = '{"schemaVersion":1,"payload":{"allowOverwolfOverlay":true}}';
      await File(path).writeAsString(raw);
      final store = AppSettingsStore(stateFilePath: path);
      await store.prepareOverwolfPolicy();
      await store.load();
      expect(store.isolateOverwolf, isFalse);
      expect(store.allowOverwolfOverlay.value, isTrue);
      await Directory('$path.tmp').create();
      final failure = store.restoreOverwolfIsolation();
      expect(store.isolateOverwolf, isTrue);
      await expectLater(failure, throwsA(isA<FileSystemException>()));
      await store.prepareOverwolfPolicy();
      expect(store.isolateOverwolf, isTrue);
      expect(store.allowOverwolfOverlay.value, isTrue);
      expect(await File(path).readAsString(), raw);
    });

    test('memory-only probe latches the initial in-memory permission', () async {
      final store = AppSettingsStore(stateFilePath: path, persistToDisk: false);
      await store.setAllowOverwolfOverlay(true);
      await store.prepareOverwolfPolicy();
      expect(store.isolateOverwolf, isFalse);
      await store.setAllowOverwolfOverlay(false);
      expect(store.isolateOverwolf, isFalse);
      await store.restoreOverwolfIsolation();
      expect(store.isolateOverwolf, isTrue);
      expect(await File(path).exists(), isFalse);
    });

    test('defaults to false (locked) and autoNext defaults to true', () async {
      final store = AppSettingsStore(stateFilePath: path);
      await store.load();
      expect(store.allowSpeedWithEnhancement, isFalse);
      expect(store.autoNextEpisode, isTrue);
    });

    test('round-trips both keys without dropping autoNextEpisode', () async {
      final writer = AppSettingsStore(stateFilePath: path);
      await writer.setAutoNextEpisode(false);
      await writer.setAllowSpeedWithEnhancement(true);

      final decoded =
          jsonDecode(await File(path).readAsString()) as Map<String, Object?>;
      final playback = decoded['playback'] as Map<String, Object?>;
      expect(playback['autoNextEpisode'], isFalse);
      expect(playback['allowSpeedWithEnhancement'], isTrue);

      final reader = AppSettingsStore(stateFilePath: path);
      await reader.load();
      expect(reader.autoNextEpisode, isFalse);
      expect(reader.allowSpeedWithEnhancement, isTrue);
    });

    test('writing autoNext after allowSpeed keeps the new key', () async {
      final writer = AppSettingsStore(stateFilePath: path);
      await writer.setAllowSpeedWithEnhancement(true);
      await writer.setAutoNextEpisode(false);

      final reader = AppSettingsStore(stateFilePath: path);
      await reader.load();
      expect(reader.allowSpeedWithEnhancement, isTrue);
      expect(reader.autoNextEpisode, isFalse);
    });

    test('corrupted JSON never throws and keeps defaults', () async {
      await File(path).writeAsString(' {{{ not json ');
      final store = AppSettingsStore(stateFilePath: path);
      await store.load();
      expect(store.allowSpeedWithEnhancement, isFalse);
      expect(store.autoNextEpisode, isTrue);
    });

    test('non-bool values are ignored', () async {
      await File(path).writeAsString(
        jsonEncode(<String, Object?>{
          'version': 1,
          'playback': <String, Object?>{
            'autoNextEpisode': 'no',
            'allowSpeedWithEnhancement': 'yes',
          },
        }),
      );
      final store = AppSettingsStore(stateFilePath: path);
      await store.load();
      expect(store.allowSpeedWithEnhancement, isFalse);
      expect(store.autoNextEpisode, isTrue);
    });

    test('poster opt-out survives legacy settings, other edits and restart', () async {
      await File(path).writeAsString('{"version":1,"runtime":{"allowMultiInstance":true}}');
      final settings = AppSettingsStore(stateFilePath: path);
      await settings.load();
      expect(settings.runtimePreferences.alternatePosters, isTrue);
      await settings.setAlternatePosters(false);
      await settings.setSkipStartupSplash(true);
      final restored = AppSettingsStore(stateFilePath: path);
      await restored.load();
      expect(restored.runtimePreferences.alternatePosters, isFalse);
      expect(restored.allowMultiInstance, isTrue);
      expect(restored.skipStartupSplash, isTrue);
      await restored.setAlternatePosters(true);
      await settings.reload();
      expect(settings.runtimePreferences.alternatePosters, isTrue);
    });

    test('failed poster opt-out reports error and keeps this session private', () async {
      final store = AppSettingsStore(stateFilePath: path);
      await store.load();
      await Directory(path).create();
      await expectLater(store.setAlternatePosters(false), throwsA(isA<FileSystemException>()));
      expect(store.runtimePreferences.alternatePosters, isFalse);
    });

    test('a failed source save leaves the previous preference active', () async {
      final store = AppSettingsStore(stateFilePath: path);
      await store.load();
      await Directory(path).create();
      await expectLater(store.setDownloadSourcePreferences(
        DownloadSourcePreferences(mode: DownloadSourceMode.officialDirect),
      ), throwsA(isA<FileSystemException>()));
      expect(store.downloadSourcePreferences, DownloadSourcePreferences.defaults);
    });

    test('persists custom mirror but keeps diagnostics anonymous', () async {
      final store=AppSettingsStore(stateFilePath:path);
      await store.load();
      final prefs=DownloadSourcePreferences(customMirrorPrefix:'https://cdn.example.org/private-route');
      await store.setDownloadSourcePreferences(prefs);
      final second=AppSettingsStore(stateFilePath:path);
      await second.load();
      expect(second.downloadSourcePreferences,prefs);
      expect(jsonEncode(second.downloadSourceDiagnostics),isNot(contains('cdn.example.org')));
      expect(second.downloadSourceDiagnostics['hasCustomMirror'],true);
    });

    test('loads legacy settings and round-trips both runtime flags', () async {
      final legacyBounds = {
        'left': 24,
        'top': 48,
        'width': 1280,
        'height': 720,
        'maximized': false,
      };
      await File(path).writeAsString(
        jsonEncode({
          'version': 1,
          'playback': {'autoPlayNextEpisode': false},
          'windowBounds': legacyBounds,
        }),
      );
      final writer = AppSettingsStore(stateFilePath: path);
      await writer.load();
      expect(writer.allowMultiInstance, isFalse);
      expect(writer.lowMemoryMode, isFalse);
      expect(writer.windowBounds?.width, 1280);

      await Future.wait([
        writer.setAllowMultiInstance(true),
        writer.setLowMemoryMode(true),
      ]);
      await writer.setAutoNextEpisode(false);

      final decoded = jsonDecode(await File(path).readAsString()) as Map;
      expect(decoded['version'], 1);
      expect(decoded['windowBounds'], legacyBounds);
      expect(decoded['runtime'], {
        'allowMultiInstance': true,
        'lowMemoryMode': true,
        'lowMemoryReduceMotion': true,
        'skipStartupSplash': false,
      });
      final reader = AppSettingsStore(stateFilePath: path);
      await reader.load();
      expect(reader.allowMultiInstance, isTrue);
      expect(reader.lowMemoryMode, isTrue);
      expect(reader.autoNextEpisode, isFalse);
    });

    test('updates runtime flags in memory without writing settings', () async {
      final writer = AppSettingsStore(
        stateFilePath: path,
        persistToDisk: false,
      );
      await writer.setAllowMultiInstance(true);
      await writer.setLowMemoryMode(true);
      await writer.setAllowMultiInstance(false);
      expect(writer.allowMultiInstance, isFalse);
      expect(writer.lowMemoryMode, isTrue);
      expect(File(path).existsSync(), isFalse);
    });

    test('in-memory mode does not touch disk', () async {
      final store = AppSettingsStore(stateFilePath: path, persistToDisk: false);
      await store.setAllowSpeedWithEnhancement(true);
      expect(store.allowSpeedWithEnhancement, isTrue);
      expect(File(path).existsSync(), isFalse);
    });
  });
}
