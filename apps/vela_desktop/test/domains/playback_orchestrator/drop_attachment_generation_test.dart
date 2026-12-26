import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';

import '../../control_center_ui_test.dart';

class _Backend extends ControlCenterFakePlayerBackend {
  final mounted = <String>[];
  final opened = Completer<void>();
  bool fail = false;

  @override
  Future<void> open(MediaOpenRequest request) async {
    if (!opened.isCompleted) opened.complete();
    if (fail) throw StateError('cannot open');
    await super.open(request);
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    if (const {'sub-add', 'audio-add'}.contains(command.first)) {
      mounted.add(command[1]);
    }
  }
}

class _Comments extends VelaDanmakuPipeline {
  final files = <String>[];
  @override
  Future<DanmakuSourceInfo?> attachLocalDanmakuFile(String filePath) async {
    files.add(filePath);
    return null;
  }
}

class _Identity extends ControlCenterFakeMediaProvider {
  final pending = Completer<MediaEpisodeIdentity?>();

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) =>
      item.locator == 'show.mkv' ? pending.future : Future.value();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final scenario in [
    'cold',
    'warm',
    'failed',
    'home',
    'replace',
    'scan',
  ]) {
    test('mixed drop with DesktopLibrary - $scenario', () async {
      final dir = await Directory.systemTemp.createTemp('vela-drop-');
      addTearDown(() => dir.delete(recursive: true));
      final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
      final frame = Completer<void>();
      final library = DesktopLibrary(
        data,
        recorder: StartupTimingRecorder()
          ..startMain()
          ..markAppFirstFrame(),
        endOfFrame: () => frame.future,
      );
      addTearDown(library.close);
      final backend = _Backend()..fail = scenario == 'failed';
      final comments = _Comments();
      final identity = _Identity();
      final player = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: comments,
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: identity,
        settingsStore: AppSettingsStore(persistToDisk: false),
        dataDir: data,
        library: library,
        historyStore: library.history,
      );
      addTearDown(player.dispose);
      final initializing = player.initialize();
      if (scenario != 'cold') {
        frame.complete();
        await initializing;
        await player.ensureHistoryLoaded();
      }
      final dropped = player.handleDroppedPaths([
        'show.mkv',
        'dub.flac',
        'words.srt',
        'crowd.xml',
      ]);
      if (scenario == 'scan') {
        await player.closeCurrentMedia();
        identity.pending.complete(null);
        await dropped;
        expect(backend.opened.isCompleted, isFalse);
        expect(backend.mounted, isEmpty);
        expect(comments.files, isEmpty);
        return;
      }
      if (scenario == 'cold') {
        await pumpEventQueue();
        expect(backend.opened.isCompleted, isFalse);
        frame.complete();
        await initializing;
      }
      await backend.opened.future;
      expect(library.repository, isNotNull);
      if (scenario == 'home') await player.closeCurrentMedia();
      if (scenario == 'replace') {
        await player.openMediaItem(
          const MediaItem(
            id: 'new',
            providerId: 'fake',
            kind: MediaSourceKind.localFile,
            displayTitle: 'next',
            locator: 'next.mkv',
          ),
        );
      }
      identity.pending.complete(null);
      await dropped;
      final accepted = scenario == 'cold' || scenario == 'warm';
      expect(backend.mounted, accepted ? ['words.srt', 'dub.flac'] : isEmpty);
      expect(comments.files, accepted ? ['crowd.xml'] : isEmpty);
      await player.closeCurrentMedia();
    });
  }
}
