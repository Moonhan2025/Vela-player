import 'dart:async';
import 'dart:io';

import 'package:vela_desktop/main.dart' as desktop;
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/startup/local_startup_service.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

import '../../control_center_ui_test.dart'
    show
        ControlCenterFakeSurfaceHost,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        kTestRuntimeConfig;

const bounds = WindowRectBounds(left: 25, top: 20, width: 900, height: 600);

class _Window extends ControlCenterFakeSurfaceHost
    implements NativeWindowGeometry {
  @override
  Future<WindowRectBounds?> getWindowBounds() async => bounds;
  @override
  Future<List<MonitorWorkArea>> getMonitorWorkAreas() async => const [
    MonitorWorkArea(left: 0, top: 0, width: 1920, height: 1080),
  ];
  @override
  Future<bool> setWindowBounds(WindowRectBounds bounds) async => true;
}

class _Backend extends ControlCenterFakePlayerBackend {
  final _window = _Window();
  @override
  NativeVideoSurfaceHost get surfaceHost => _window;
}

Future<void> _removeProfile(
  Future<void> Function() remove, {
  Directory? markers,
}) async {
  // The controller queues its own marker write after the startup mirror.
  if (markers != null) {
    await LocalStartupService.syncAllowMultiInstanceMarker(false, directory: markers);
  }
  try {
    await remove();
  } on FileSystemException catch (error) {
    final code = error.osError?.errorCode;
    if (!Platform.isWindows || !const {5, 32, 33}.contains(code)) rethrow;
    debugPrint('Profile cleanup refused (errno $code), retrying once.');
    await Future<void>.delayed(const Duration(milliseconds: 35));
    await remove();
  }
}

void _profileCleanupTests() {
  test('profile cleanup deletes a real nested fixture once', () async {
    final root = await Directory.systemTemp.createTemp('vela-clean-');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    await File.fromUri(root.uri.resolve('library/sample.db')).create(recursive: true);
    var calls = 0;
    await _removeProfile(() async {
      calls++;
      await root.delete(recursive: true);
    });
    expect(calls, 1);
    expect(await root.exists(), isFalse);
  });

  test('profile cleanup waits for queued marker publication', () async {
    final dir = await Directory.systemTemp.createTemp('vela-marker-');
    addTearDown(() => dir.delete(recursive: true));
    var settled = false;
    final write = LocalStartupService.syncAllowMultiInstanceMarker(true, directory: dir)
        .then((_) => settled = true);
    try {
      await _removeProfile(() async {
        expect(settled, isTrue);
        expect(await dir.list().toList(), isEmpty);
      }, markers: dir);
    } finally {
      await write;
    }
  });

  const denial = FileSystemException('denied', '', OSError('denied', 5));
  const busy = FileSystemException('busy', '', OSError('busy', 32));
  const locked = FileSystemException('locked', '', OSError('locked', 33));
  const full = FileSystemException('full', '', OSError('full', 112));

  for (final error in [denial, busy, locked]) {
    test('profile cleanup transient error ${error.osError!.errorCode}', () async {
      var calls = 0;
      final cleanup = _removeProfile(() async {
        if (++calls == 1) throw error;
      });
      await expectLater(cleanup, Platform.isWindows ? completes : throwsA(same(error)));
      expect(calls, Platform.isWindows ? 2 : 1);
    });
  }

  for (final (name, first, last) in [
    ('persistent denial', denial, denial),
    ('sharing violation', busy, busy),
    ('non-transient error', full, full),
    ('different final error', denial, full),
  ]) {
    test('profile cleanup propagates $name', () async {
      var calls = 0;
      final retry = Platform.isWindows && !identical(first, full);
      await expectLater(
        _removeProfile(() async => throw (++calls == 1 ? first : last)),
        throwsA(same(retry ? last : first)),
      );
      expect(calls, retry ? 2 : 1);
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  _profileCleanupTests();
  late VelaDataDir data;
  late SqliteLibraryRepository db;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('vela-profile-');
    data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    addTearDown(() => _removeProfile(
      () => root.delete(recursive: true),
      markers: Platform.isWindows ? Directory(data.rootPath) : null,
    ));
    await Directory(data.rootPath).create(recursive: true);
    db = await SqliteLibraryRepository.open(data);
    addTearDown(db.close);
  });

  for (final existing in [true, false]) {
    test(
      'startup gates settings writes until rollback across two starts (existing=$existing)',
      () async {
        final file = File(data.child('vela_settings.json'));
        if (existing) {
          await file.writeAsString(
            '{"version":1,"runtime":{"allowMultiInstance":true,"alternatePosters":false},"playback":{"autoPlayNextEpisode":false}}',
          );
        }
        final profile = VelaProfileBackup.sanitized(
          schemaVersion: VelaProfileBackup.v2SchemaVersion,
          exportedAtUtcIso: '2026-12-12T00:00:00Z',
          appVersion: '1.0.0',
          playback: PlaybackPreferences.defaults.copyWith(
            autoPlayNextEpisode: existing,
          ),
          allowSpeedWithEnhancement: true,
        );
        final input = await File(data.child('pending.vela-profile'))
            .writeAsString(profile.encodePrettyJson());
        final interrupted = await VelaProfileBackupService(
          directory: Directory(data.rootPath),
          repository: db,
          beforePhaseHook: (stage) {
            if (stage == 'before_committed_marker' ||
                stage == 'during_rollback') {
              throw StateError('Interrupted at $stage');
            }
          },
        ).importFromFile(input);
        expect(interrupted.success, isFalse);
        expect(
          (await db.readSnapshot((v) => v.pendingImport()))?.phase,
          LibraryImportPhase.rollingBack,
        );
        await db.close();
        for (final first in [true, false]) {
          final settings = AppSettingsStore(stateFilePath: file.path);
          addTearDown(settings.dispose);
          await settings.load();
          if (first) {
            expect(settings.autoNextEpisode, existing);
            expect(settings.allowSpeedWithEnhancement, isTrue);
          }
          final timing = StartupTimingRecorder()..startMain();
          final library = DesktopLibrary(
            data,
            recorder: timing,
            endOfFrame: () async {},
          );
          final provider = ControlCenterFakeMediaProvider();
          final controller = VelaPlayerController(
            runtimeConfig: kTestRuntimeConfig,
            playerBackend: _Backend(),
            qualityEngine: ControlCenterFakeQualityEngine(),
            danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
            mediaProvider: provider,
            identityResolver: provider,
            historyStore: library.history,
            library: library,
            settingsStore: settings,
            dataDir: data,
          );
          addTearDown(library.close);
          addTearDown(controller.dispose);
          final zone = Zone.current;
          const name = LocalStartupService.multiInstanceMarker;
          final marker = File(data.child(name));
          // The controller also mirrors settings through the default data root.
          final startup = IOOverrides.runZoned(
            () => desktop.prepareDesktopController(controller, () => true),
            createFile: (path) =>
                zone.run(() => path.endsWith(name) ? marker : File(path)),
          );
          var saved = false;
          final write = first
              ? controller.systemWatchAidsCoordinator.saveWindowBounds().then((
                  _,
                ) {
                  saved = true;
                })
              : Future<void>.value();
          await pumpEventQueue();
          expect(saved, isFalse);
          expect(library.repository, isNull);
          timing.markAppFirstFrame();
          await Future.wait([startup, write])
              .timeout(const Duration(seconds: 10));
          db = library.repository!;
          expect(
            controller.playbackPreferencesNotifier.value.autoPlayNextEpisode,
            !existing,
          );
          expect(controller.allowSpeedWithEnhancement, isFalse);
          expect(settings.allowMultiInstance, existing);
          if (Platform.isWindows) expect(await marker.exists(), existing);
          expect(
            RecentThumbCache.alternatePostersEnabled,
            settings.runtimePreferences.alternatePosters,
          );
          expect(settings.windowBounds?.toJson(), bounds.toJson());
          expect(
            settings.autoNextEpisode,
            !existing,
            reason: 'discard the uncommitted playback preference',
          );
          expect(settings.allowSpeedWithEnhancement, isFalse);
          expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
          controller.dispose();
          await library.close();
        }
      },
    );
  }

  for (final (existing, sections) in [
    for (final existing in [true, false]) ...[
      (existing, const ['shortcuts', 'appearance']),
      (existing, const ['shortcuts']),
      (existing, const ['appearance']),
    ],
  ]) {
    final withKeys = sections.contains('shortcuts');
    final withLook = sections.contains('appearance');
    final suffix = sections.length == 2 ? '' : ' ${sections.single} only';
    test('preloaded stores consume verified rollback (existing=$existing)$suffix', () async {
      final dir = Directory(data.rootPath);
      final keys = ShortcutCoordinator(directory: dir);
      final look = AppearanceStore(directory: dir);
      addTearDown(keys.dispose);
      addTearDown(look.dispose);
      if (existing) {
        final oldKeys = ShortcutCoordinator(directory: dir);
        final oldLook = AppearanceStore(directory: dir);
        await oldKeys.setMouseWheelAction(MouseWheelAction.none);
        await oldLook.setOledPureBlack(true);
        oldKeys.dispose();
        oldLook.dispose();
      }
      final wheel = existing ? MouseWheelAction.none : MouseWheelAction.volume;
      final original = <String, List<int>?>{};
      for (final name in ['vela_shortcuts.json', 'vela_appearance.json']) {
        final saved = File(data.child(name));
        original[name] = existing ? await saved.readAsBytes() : null;
      }
      final input = VelaProfileBackup.sanitized(
        schemaVersion: VelaProfileBackup.v2SchemaVersion,
        exportedAtUtcIso: '2026-12-12T00:00:00Z',
        appVersion: '1.0.0',
        shortcuts: withKeys
            ? ShortcutConfig.defaults.copyWith(mouseWheelAction: MouseWheelAction.seek)
            : null,
        appearance: withLook
            ? AppearancePreferences.defaults.copyWith(reduceMotion: true)
            : null,
      );
      final crash = VelaProfileBackupService(
        directory: dir, repository: db,
        beforePhaseHook: (stage) {
          if (stage == 'before_committed_marker' || stage == 'during_rollback') {
            throw StateError(stage);
          }
        },
      );
      final file = await File(data.child('pending.vela-profile'))
          .writeAsString(input.encodePrettyJson());
      expect((await crash.importFromFile(file)).success, isFalse);
      await Future.wait([keys.load(), look.load()]);
      expect(keys.config.mouseWheelAction, withKeys ? MouseWheelAction.seek : wheel);
      expect(look.preferences.reduceMotion, withLook);
      final service = VelaProfileBackupService(directory: dir, repository: db);
      final result = await service.recoverPendingImport();
      expect(result.success, isTrue);
      expect(result.restoredSections, unorderedEquals(sections));
      for (final entry in original.entries) {
        final saved = File(data.child(entry.key));
        expect(await saved.exists(), existing);
        if (existing) expect(await saved.readAsBytes(), entry.value);
      }
      // Exercise selective reload in isolation from the startup wiring below.
      await Future.wait([
        if (result.restoredSections.contains('shortcuts')) keys.reload(),
        if (result.restoredSections.contains('appearance')) look.reload(),
      ]);
      expect(keys.config.mouseWheelAction, wheel);
      expect(look.preferences.reduceMotion, isFalse);
      expect(look.preferences.oledPureBlack, existing);
      await keys.setMouseDoubleClickAction(MouseDoubleClickAction.none);
      await look.setHomeAmbientTintEnabled(false);
      final clean = await service.recoverPendingImport();
      expect(clean.success, isTrue);
      expect(clean.restoredSections, isEmpty);
      final nextKeys = ShortcutCoordinator(directory: dir);
      final nextLook = AppearanceStore(directory: dir);
      addTearDown(nextKeys.dispose);
      addTearDown(nextLook.dispose);
      await Future.wait([nextKeys.load(), nextLook.load()]);
      expect(nextKeys.config.mouseWheelAction, wheel);
      expect(nextKeys.config.mouseDoubleClickAction, MouseDoubleClickAction.none);
      expect(nextLook.preferences.reduceMotion, isFalse);
      expect(nextLook.preferences.oledPureBlack, existing);
      expect(nextLook.preferences.homeAmbientTintEnabled, isFalse);
    });
  }

  test('unreadable shortcut config is distinct from verified absence', () async {
    final file = File(data.child('vela_shortcuts.json'));
    final keys = ShortcutCoordinator(file: file);
    addTearDown(keys.dispose);
    await keys.setMouseWheelAction(MouseWheelAction.seek);
    await file.writeAsString('{broken');
    await keys.reload();
    expect(keys.config.mouseWheelAction, MouseWheelAction.seek);
    await file.delete();
    final obstacle = await Directory(file.path).create();
    await expectLater(file.readAsBytes(), throwsA(isA<FileSystemException>()));
    await keys.reload();
    expect(keys.config.mouseWheelAction, MouseWheelAction.seek);
    await obstacle.delete();
    final reload = keys.reload();
    await keys.setMouseDoubleClickAction(MouseDoubleClickAction.none);
    await reload;
    expect(keys.config.mouseWheelAction, MouseWheelAction.volume);
    expect(keys.config.mouseDoubleClickAction, MouseDoubleClickAction.none);
  });

  for (final (duringRead, changedFirst) in [
    (false, false), (true, false), (true, true),
  ]) {
    final scenario = changedFirst ? 'after changing accent' : 'duringRead=$duringRead';
    test('snapshot edit preserves rollback fields ($scenario)', () async {
      final file = File(data.child('vela_appearance.json'));
      final look = AppearanceStore(file: file);
      addTearDown(look.dispose);
      const preload = AppearancePreferences(
        accent: VelaAccentPalette.skyCyan,
        reduceMotion: true,
      );
      await look.update(preload);
      final gate = Completer<bool>();
      look.startupRecovery = gate.future;
      // Rollback removed a file which did not exist before import. The
      // preloaded snapshot remains visible until reload finishes reading.
      await file.delete();
      final reading = duringRead ? look.reload() : null;
      final base = look.preferences;
      expect(base, preload);
      final untouched = base.copyWith(followSystemBrightness: true);
      final reselected = untouched.copyWith(accent: VelaAccentPalette.skyCyan);
      // update(next) carries no intent mask. Reselecting the preloaded
      // accent is indistinguishable from never touching it.
      expect(reselected, untouched);
      const other = VelaAccentPalette.indigoViolet;
      final edits = [
        if (changedFirst) look.update(base.copyWith(accent: other)),
        look.update(reselected),
      ];
      await (reading ?? look.reload());
      expect(look.preferences, AppearancePreferences.defaults);
      expect(await file.exists(), isFalse);
      gate.complete(true);
      await Future.wait(edits);
      // An earlier queued change also survives a same-as-preload snapshot.
      final expected = AppearancePreferences(
        accent: changedFirst ? other : AppearancePreferences.defaults.accent,
        followSystemBrightness: true,
      );
      expect(look.preferences.toJson(), expected.toJson());
      final next = AppearanceStore(file: file);
      addTearDown(next.dispose);
      await next.load();
      expect(next.preferences, expected);
    });
  }

  for (final variant in [
    'both', 'missing', 'appearance', 'shortcuts', 'broken', 'stale', 'reselect',
  ]) {
    test('startup delivers recovered stores before edits: $variant', () async {
      final dir = Directory(data.rootPath);
      final missing = variant == 'missing';
      final broken = variant == 'broken';
      final stale = variant == 'stale';
      final reselect = variant == 'reselect';
      final withKeys = variant != 'appearance';
      final withLook = variant != 'shortcuts';
      final keyFile = File(data.child('vela_shortcuts.json'));
      final lookFile = File(data.child('vela_appearance.json'));
      if (broken) {
        await keyFile.writeAsString('{broken');
        await lookFile.writeAsString('{broken');
      } else if (!missing) {
        final keys = ShortcutCoordinator(directory: dir);
        final look = AppearanceStore(directory: dir);
        await keys.setMouseWheelAction(MouseWheelAction.none);
        await look.setOledPureBlack(true);
        keys.dispose();
        look.dispose();
      }
      const action = ShortcutAction.togglePlayPause;
      const chord = ShortcutChord(usbHidUsage: 0x0007001d, ctrl: true, alt: true);
      final importedKeys = ShortcutConfig.defaults.copyWith(
        mouseWheelAction: MouseWheelAction.seek,
      );
      final selectedKeys = importedKeys.rebind(
        action: action, isSecondary: false, chord: chord,
      ).config;
      const selectedLook = AppearancePreferences(
        accent: VelaAccentPalette.skyCyan,
        reduceMotion: true,
      );
      final profile = VelaProfileBackup.sanitized(
        schemaVersion: VelaProfileBackup.v2SchemaVersion,
        exportedAtUtcIso: '2026-12-12T00:00:00Z',
        appVersion: '1.0.0',
        shortcuts: reselect
            ? selectedKeys.copyWith(mouseDoubleClickAction: MouseDoubleClickAction.none)
            : (withKeys ? importedKeys : null),
        appearance: reselect
            ? selectedLook.copyWith(qualityTier: VisualQualityTier.cinema)
            : (withLook ? const AppearancePreferences(reduceMotion: true) : null),
      );
      final file = await File(data.child('pending.vela-profile'))
          .writeAsString(profile.encodePrettyJson());
      final crash = VelaProfileBackupService(
        directory: dir, repository: db,
        beforePhaseHook: (stage) {
          if (stage == 'before_committed_marker' || stage == 'during_rollback') {
            throw StateError(stage);
          }
        },
      );
      expect((await crash.importFromFile(file)).success, isFalse);
      expect((await db.readSnapshot((v) => v.pendingImport()))?.phase,
          LibraryImportPhase.rollingBack);
      await db.close();
      for (final first in [true, false]) {
        final keys = ShortcutCoordinator(directory: dir);
        final look = AppearanceStore(directory: dir);
        addTearDown(keys.dispose);
        addTearDown(look.dispose);
        final keyLoad = keys.load();
        final lookLoad = look.load();
        await Future.wait([keyLoad, lookLoad]);
        if (first) {
          expect(keys.config.mouseWheelAction, withKeys ? MouseWheelAction.seek : MouseWheelAction.none);
          expect(look.preferences.reduceMotion, withLook);
        }
        final timing = StartupTimingRecorder()..startMain();
        final library = DesktopLibrary(data, recorder: timing, endOfFrame: () async {});
        final provider = ControlCenterFakeMediaProvider();
        final settings = AppSettingsStore(persistToDisk: false);
        addTearDown(settings.dispose);
        final controller = VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig,
          playerBackend: _Backend(),
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: provider,
          identityResolver: provider,
          historyStore: library.history,
          library: library,
          settingsStore: settings,
          dataDir: data,
        );
        addTearDown(library.close);
        addTearDown(controller.dispose);
        var current = true;
        final startup = desktop.prepareDesktopController(
          controller, () => current, appearance: look, shortcuts: keys,
        );
        final writes = <Future<void>>[
          if (first && reselect) ...[
            look.setAccent(selectedLook.accent),
            look.setReduceMotion(true),
            look.setOledPureBlack(false),
            keys.setMouseWheelAction(MouseWheelAction.seek),
            keys.rebind(action: action, isSecondary: false, chord: chord)
                .then((result) => expect(result.accepted, isTrue)),
          ] else if (first) ...[
            keys.setMouseDoubleClickAction(MouseDoubleClickAction.none),
            look.setHomeAmbientTintEnabled(false),
            keys.rebind(action: action, isSecondary: false, chord: null),
          ],
        ];
        if (first && variant == 'both') {
          // The control center builds a full snapshot from the preloaded store.
          await look.load();
          writes.add(look.update(look.preferences.copyWith(followSystemBrightness: true)));
        }
        var completed = 0;
        final observed = [
          for (final write in writes)
            write.whenComplete(() {
              completed++;
            }),
        ];
        await pumpEventQueue();
        expect(completed, 0);
        expect(library.repository, isNull);
        if (first && reselect) {
          expect(look.preferences.qualityTier, VisualQualityTier.cinema);
          expect(keys.config.mouseDoubleClickAction, MouseDoubleClickAction.none);
          expect(keys.config.bindingFor(action).primary, chord);
          expect(look.preferences.accent, selectedLook.accent);
          expect(look.preferences.oledPureBlack, isFalse);
        } else if (first) {
          expect(keys.config.mouseDoubleClickAction, MouseDoubleClickAction.toggleFullscreen);
          expect(look.preferences.homeAmbientTintEnabled, isTrue);
          expect(keys.config.bindingFor(action).primary, isNotNull);
          expect(look.preferences.followSystemBrightness, isFalse);
        }
        if (stale) current = false;
        timing.markAppFirstFrame();
        await Future.wait([startup, ...observed]).timeout(const Duration(seconds: 10));
        expect(await library.repository!.readSnapshot((v) => v.pendingImport()), isNull);
        if (reselect) {
          // Neither cinema nor the disabled double click may leak through.
          expect(look.preferences.toJson(), selectedLook.toJson());
          expect(keys.config.toJson(), selectedKeys.toJson());
          controller.dispose();
          await library.close();
          continue;
        }
        if (broken || stale) {
          expect(keys.config.mouseWheelAction, MouseWheelAction.seek);
          expect(look.preferences.reduceMotion, isTrue);
          expect(keys.config.mouseDoubleClickAction, MouseDoubleClickAction.toggleFullscreen);
          expect(look.preferences.homeAmbientTintEnabled, isTrue);
          if (broken) {
            expect(await keyFile.readAsString(), '{broken');
            expect(await lookFile.readAsString(), '{broken');
          }
          return;
        }
        if (!first || !withKeys) expect(keys.load(), same(keyLoad));
        if (!first || !withLook) expect(look.load(), same(lookLoad));
        expect(keys.config.mouseWheelAction, missing ? MouseWheelAction.volume : MouseWheelAction.none);
        expect(keys.config.mouseDoubleClickAction, MouseDoubleClickAction.none);
        expect(keys.config.bindingFor(action).primary, isNull);
        expect(look.preferences.reduceMotion, isFalse);
        expect(look.preferences.oledPureBlack, !missing);
        expect(look.preferences.followSystemBrightness, variant == 'both');
        expect(look.preferences.homeAmbientTintEnabled, isFalse);
        controller.dispose();
        await library.close();
      }
    });
  }
}
