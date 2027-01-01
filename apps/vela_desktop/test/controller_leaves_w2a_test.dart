import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/chapter_coordinator.dart';
import 'package:vela_desktop/src/app/display_info_coordinator.dart';
import 'package:vela_desktop/src/app/track_presentation_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import 'control_center_ui_test.dart'
    show ControlCenterFakeDanmakuPipeline, ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend, ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

class _Backend extends ControlCenterFakePlayerBackend
    implements PlaybackTelemetryControl {
  final ready = Completer<void>();
  final started = Completer<void>();
  final released = Completer<void>();
  final observations = <bool>[];
  int releases = 0;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {
    started.complete();
    await ready.future;
  }

  @override
  void setTelemetryObserved(bool observed) => observations.add(observed);

  @override
  Future<PlaybackTelemetry?> pollTelemetry() async => null;

  @override
  Future<String?> getEngineProperty(String name) async => name == 'chapter-list'
      ? '[{"title":"OP","time":0},{"title":"Story","time":90}]'
      : '';

  @override
  Future<void> dispose() async {
    releases++;
    await super.dispose();
    released.complete();
  }
}

VelaPlayerController _controller(_Backend backend) {
  final media = ControlCenterFakeMediaProvider();
  return VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: backend,
    qualityEngine: ControlCenterFakeQualityEngine(),
    danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
    mediaProvider: media,
    identityResolver: media,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('all app siblings are standalone and cannot import the controller', () async {
    final reverse = RegExp(
      r'''\b(?:import|export)\b[^;]*['"][^'"]*vela_player_controller\.dart['"]''',
    );
    expect(reverse.hasMatch("import 'ok.dart' if (dart.library.io) "
        "'package:vela_desktop/src/app/vela_player_controller.dart';"), isTrue);
    final files = await Directory('lib/src/app').list(followLinks: false)
        .where((entry) => entry is File && entry.path.endsWith('.dart'))
        .cast<File>()
        .toList();
    final names = files.map((file) => file.uri.pathSegments.last);
    expect(names, containsAll([
      'vela_player_controller.dart',
      'playback_session.dart',
      'identity_evidence_sink.dart',
    ]));
    for (final file in files) {
      final name = file.uri.pathSegments.last;
      if (name == 'vela_player_controller.dart') continue;
      final source = await file.readAsString();
      expect(source, isNot(matches(reverse)), reason: name);
      expect(source, isNot(matches(RegExp(r'^\s*part\s+', multiLine: true))),
          reason: name);
    }
  });

  test('coalesced warmup releases once after dispose and closes telemetry gate', () async {
    final backend = _Backend();
    final player = _controller(backend);
    final first = player.initialize();
    expect(player.ensureBackendWarmedUp(), same(first));
    await backend.started.future;
    player.observeTelemetry(true);
    player.observeTelemetry(false);
    player.dispose();
    player.dispose();
    player.observeTelemetry(true);
    expect(backend.observations, [true, false]);
    expect(backend.releases, 0);
    backend.ready.complete();
    await first;
    await backend.released.future;
    expect(backend.releases, 1);
    expect(player.initialized, isFalse);
  });

  test('chapter dismissal lasts one episode and auto skip only seeks once', () async {
    final backend = _Backend();
    addTearDown(backend.dispose);
    await backend.open(const MediaOpenRequest(uri: 'episode'));
    final prefs = ValueNotifier(PlaybackPreferences.defaults.copyWith(autoSkipOpEd: false));
    addTearDown(prefs.dispose);
    final seeks = <Duration>[];
    final chapters = ChapterCoordinator(
      playerBackend: backend,
      readGeneration: () => 1,
      hasCurrentMedia: (token) => token == 1,
      serialize: (work) => work(),
      preferences: prefs,
      pushToast: (_, {subtitle, Object? kind}) {},
      readPlayback: () => backend.currentState,
      readOpeningUri: () => 'episode',
      seekTo: (position, {exact = false}) async {
        expect(exact, isTrue);
        seeks.add(position);
      },
    );
    addTearDown(chapters.dispose);
    await chapters.load(1, retryIfEmpty: false);
    expect(chapters.activeChapterListenable.value?.index, 0);
    expect(chapters.skipSuggestionListenable.value?.targetPosition,
        const Duration(seconds: 90));
    chapters.dismissCurrentSkipSuggestion();
    prefs.value = prefs.value.copyWith(autoSkipOpEd: true);
    chapters.onClockChanged(backend.currentState);
    expect(chapters.skipSuggestionListenable.value, isNull);
    expect(seeks, isEmpty);
    chapters.reset();
    await chapters.load(1, retryIfEmpty: false);
    chapters.onClockChanged(backend.currentState);
    expect(seeks, [const Duration(seconds: 90)]);
  });

  test('remote titles omit query parameters and never probe local fonts', () async {
    const item = MediaItem(
      id: 'remote',
      providerId: 'test',
      kind: MediaSourceKind.communityExtension,
      displayTitle: 'https://example.invalid/show/ep.mkv?private=1',
      locator: 'remote',
    );
    expect(DisplayInfoCoordinator.openingTitle(item), 'ep.mkv');
    final path = await IOOverrides.runZoned(
      () => TrackPresentationCoordinator.siblingFontsDirectory(
        item, SubtitlePresentationConfig.defaults, enabled: true,
      ),
      createDirectory: (_) => throw StateError('unexpected filesystem access'),
    );
    expect(path, isEmpty);
  });
}
