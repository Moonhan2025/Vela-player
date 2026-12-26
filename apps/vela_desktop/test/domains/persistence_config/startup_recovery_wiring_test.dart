import 'dart:async';
import 'dart:io';

import 'package:vela_desktop/main.dart' as desktop;
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late VelaDataDir data;
  late SqliteLibraryRepository db;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('vela-profile-');
    addTearDown(() => root.delete(recursive: true));
    data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    await Directory(data.rootPath).create(recursive: true);
    db = await SqliteLibraryRepository.open(data);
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
}
