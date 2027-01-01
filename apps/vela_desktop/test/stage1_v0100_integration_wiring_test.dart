import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/platform/win32_wake_lock.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

const _episode = MediaItem(
  id: 'stage1-v0100-integration-episode',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: '第1话 测试',
  locator: 'stage1-v0100-episode-01.mkv',
);

VelaPlayerController _controller({
  required PlayerBackend backend,
  AppSettingsStore? settings,
  DanmakuPipeline? pipeline,
  Win32WakeLock? wakeLock,
}) {
  final provider = ControlCenterFakeMediaProvider();
  return VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: backend,
    qualityEngine: ControlCenterFakeQualityEngine(),
    danmakuPipeline: pipeline ?? ControlCenterFakeDanmakuPipeline(),
    mediaProvider: provider,
    identityResolver: provider,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
    settingsStore: settings,
    wakeLock: wakeLock,
  );
}

void main() {
  test('controller drives the wake lock from playback state and releases on dispose', () async {
    final backend = _RecordingBackend();
    final wakeBackend = _RecordingWakeBackend();
    final lock = Win32WakeLock(backend: wakeBackend);
    final controller = _controller(backend: backend, wakeLock: lock);

    await controller.initialize();
    await controller.openMediaItem(_episode, showToast: false);
    await pumpEventQueue(times: 6);
    expect(lock.isActive, isTrue);
    expect(wakeBackend.calls.last, Win32WakeLock.playbackFlags);

    backend.emit(backend.currentState.copyWith(status: PlaybackStatus.paused));
    await pumpEventQueue(times: 6);
    expect(lock.isActive, isFalse);
    expect(wakeBackend.calls.last, Win32WakeLock.continuousFlags);

    backend.emit(backend.currentState.copyWith(status: PlaybackStatus.playing));
    await pumpEventQueue(times: 6);
    expect(lock.isActive, isTrue);

    await controller.closeCurrentMedia();
    await pumpEventQueue(times: 6);
    expect(lock.isActive, isFalse,
        reason: 'returning to the empty home must release the wake lock');
    expect(wakeBackend.calls.last, Win32WakeLock.continuousFlags);

    controller.dispose();
    expect(lock.isActive, isFalse);
    expect(wakeBackend.calls.last, Win32WakeLock.continuousFlags);
    await pumpEventQueue(times: 2);
  });

  test('media activity, danmaku visibility and low memory reach the sidecar lifecycle', () async {
    final settings = AppSettingsStore(persistToDisk: false);
    var probes = 0;
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'http://sidecar.test',
      httpClient: MockClient((request) async {
        probes++;
        return http.Response('{"animes":[]}', 200);
      }),
      probePort: () async {
        probes++;
        return true;
      },
    );
    final pipeline = VelaDanmakuPipeline(
      sidecarClient: client,
      runtimeSettings: settings,
    );
    final backend = _RecordingBackend();
    final controller = _controller(
      backend: backend,
      settings: settings,
      pipeline: pipeline,
    );

    await controller.loadPlaybackUiSettings();
    expect(controller.sidecarLifecycle, same(client));
    await controller.initialize();

    await controller.openMediaItem(_episode, showToast: false);
    await pumpEventQueue(times: 8);
    expect(pipeline.canQuerySidecar, isTrue);
    expect(client.state, SidecarLifecycleState.external);

    await controller.closeCurrentMedia();
    await pumpEventQueue(times: 4);
    expect(pipeline.canQuerySidecar, isFalse);

    await settings.setLowMemoryMode(true);
    await pipeline.refreshRuntimePreferences();
    final probesBeforeLowMemoryOpen = probes;
    await controller.openMediaItem(_episode, showToast: false);
    await pumpEventQueue(times: 8);
    expect(pipeline.canQuerySidecar, isFalse);
    expect(probes, probesBeforeLowMemoryOpen);

    controller.toggleDanmakuVisible();
    await pumpEventQueue(times: 4);
    expect(controller.danmakuVisible, isFalse);
    controller.toggleDanmakuVisible();
    await pumpEventQueue(times: 4);
    expect(controller.danmakuVisible, isTrue);

    await settings.setLowMemoryMode(false);
    await pipeline.refreshRuntimePreferences();
    await pumpEventQueue(times: 8);
    expect(pipeline.canQuerySidecar, isTrue);
    // M3 Ruling 1A: exiting low-memory mode must NOT unconditionally prewarm/probe.
    expect(probes, probesBeforeLowMemoryOpen);
    expect(await pipeline.ensureSidecarAvailable(), isTrue);
    expect(probes, greaterThan(probesBeforeLowMemoryOpen));
    expect(client.state, SidecarLifecycleState.external);

    controller.dispose();
    await pumpEventQueue(times: 2);
  });

  test('dual-instance switch persists through the shared settings store', () async {
    final settings = AppSettingsStore(persistToDisk: false);
    final pipeline = VelaDanmakuPipeline(runtimeSettings: settings);
    final controller = _controller(
      backend: _RecordingBackend(),
      settings: settings,
      pipeline: pipeline,
    );
    expect(identical(pipeline.runtimeSettings, settings), isTrue);

    var notified = 0;
    controller.addListener(() => notified++);
    expect(settings.allowMultiInstance, isFalse);
    await controller.setAllowMultiInstance(true);
    expect(settings.allowMultiInstance, isTrue);
    expect(notified, greaterThan(0));
    await controller.setAllowMultiInstance(false);
    expect(settings.allowMultiInstance, isFalse);

    controller.dispose();
    await pumpEventQueue(times: 2);
  });
}

class _RecordingWakeBackend implements WakeLockBackend {
  final calls = <int>[];

  @override
  bool setExecutionState(int flags) {
    calls.add(flags);
    return true;
  }
}

class _RecordingBackend extends ControlCenterFakePlayerBackend {
  final _playback = StreamController<PlaybackState>.broadcast();
  PlaybackState _state = const PlaybackState();

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _playback.stream;

  void emit(PlaybackState state) {
    _state = state;
    if (!_playback.isClosed) _playback.add(state);
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    emit(PlaybackState(
      currentUri: request.uri,
      status: PlaybackStatus.playing,
      duration: const Duration(seconds: 100),
    ));
  }

  @override
  Future<void> stop() async => emit(const PlaybackState());

  @override
  Future<void> dispose() async {
    await _playback.close();
    await super.dispose();
  }
}