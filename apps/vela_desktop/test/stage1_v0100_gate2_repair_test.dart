// Stage 1 v0.10.0 gate-2 repairs — production wiring for W2 identity
// inheritance and the lossless same-path history upsert.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import 'control_center_ui_test.dart'
    show ControlCenterFakePlayerBackend, ControlCenterFakeQualityEngine;

const _commentResponse = '[{"timestampMs":1000,"text":"Episode five"}]';

MediaEpisodeIdentity _identity(String hash, {int number = 5}) {
  return MediaEpisodeIdentity(
    episodeKey: 'md5-$hash',
    series: const MediaIdentity(
      canonicalId: 'anime s1',
      title: 'Anime S1',
      bangumiId: 21,
      seriesKey: 'Anime S1',
    ),
    episodeIndex: number,
    episodeNumber: number,
    partialFileHash16Mb: hash,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_gate2_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('a repeated history upsert keeps confirmed seriesKey and episodeNumber',
      () async {
    final store = LocalWatchHistoryStore(persistToDisk: false);
    const locator = 'D:/WEB/Anime S1 - 05.mkv';
    await store.upsert(RecentWatchEntry(
      locator: locator,
      displayTitle: 'Anime S1 - 05.mkv',
      episodeKey: 'md5-${'a' * 32}',
      lastPosition: const Duration(minutes: 12),
      duration: const Duration(minutes: 24),
      lastOpenedAt: DateTime(2026, 12, 1, 10),
      lastSlot: 1,
      partialHash16Mb: 'a' * 32,
      bangumiSubjectId: 21,
      seriesKey: 'Anime S1',
      episodeNumber: 5,
    ));

    // The progress tick passes no identity evidence; the store must not erase
    // the confirmed row it already has.
    await store.upsert(RecentWatchEntry(
      locator: locator,
      displayTitle: 'Anime S1 - 05.mkv',
      episodeKey: 'md5-${'a' * 32}',
      lastPosition: const Duration(minutes: 13),
      duration: const Duration(minutes: 24),
      lastOpenedAt: DateTime(2026, 12, 1, 11),
      partialHash16Mb: 'a' * 32,
    ));

    final saved = store.findByLocator(locator)!;
    expect(saved.seriesKey, 'Anime S1');
    expect(saved.episodeNumber, 5);
    expect(saved.bangumiSubjectId, 21);
  });

  test(
    'the real controller inherits progress, slot and danmaku binding for a re-encoded episode',
    () async {
      final oldPath = await _videoFile(tempDir, 'WEB/Anime S1 - 05.mkv', 1);
      final newPath = await _videoFile(tempDir, 'BD/Anime S1 - 05 BDRip.mkv', 2);
      final oldHash =
          (await LocalFileMediaSourceProvider.computePartial16MbMd5(oldPath))!;
      final newHash =
          (await LocalFileMediaSourceProvider.computePartial16MbMd5(newPath))!;
      expect(newHash, isNot(oldHash));

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final bindings = DiskDanmakuBindingStore(persistToDisk: false);
      final provider = LocalFileMediaSourceProvider(historyStore: history);
      final backend = _RecordingBackend();
      final settings = AppSettingsStore(persistToDisk: false);
      final pipeline = VelaDanmakuPipeline(
        sidecarClient: _sidecarClient(),
        runtimeSettings: settings,
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
      );
      final resolver = _PathIdentityResolver(<String, MediaEpisodeIdentity>{
        _normalize(newPath): _identity(newHash),
      });
      final controller = VelaPlayerController(
        runtimeConfig: const VelaRuntimeConfig(
          ajiRuntimeRoot: '',
          animejanaiConfPath: '',
          defaultHwdec: 'nvdec',
          defaultMediaDir: '',
          danmuApiEndpoint: 'http://sidecar.test',
          danmuApiLauncherPath: '',
        ),
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: pipeline,
        mediaProvider: provider,
        identityResolver: resolver,
        historyStore: history,
        settingsStore: settings,
        danmakuBindingCache: bindings,
      );
      addTearDown(controller.dispose);

      await controller.initialize();
      await controller.openMediaItem(
        provider.createLocalPlaybackItem(
          oldPath,
          identity: _identity(oldHash),
        ),
        showToast: false,
      );
      await _pumpUntil(() => backend.opened.contains(oldPath));
      backend.emit(PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: oldPath,
        position: const Duration(minutes: 12),
        duration: const Duration(minutes: 24),
      ));
      await pumpEventQueue(times: 12);

      await controller.switchQualitySlot(1);
      expect(controller.activeSlot, 1);

      expect(
        await controller.bindDanmakuEpisode(
          episodeId: 1001,
          label: '第 5 话',
          bangumiId: 21,
          bangumiTitle: 'Anime S1',
        ),
        isTrue,
      );
      final oldKey = DanmakuBindingKey(
        mediaCanonicalId: 'anime s1',
        episodeKey: 'md5-$oldHash',
      );
      await _pumpUntil(() => bindings.get(oldKey)?.episodeId == 1001);

      await controller.closeCurrentMedia();
      await pumpEventQueue(times: 12);
      final oldEntry = history.findByLocator(oldPath)!;
      expect(oldEntry.lastPosition, const Duration(minutes: 12));
      expect(oldEntry.seriesKey, 'Anime S1');
      expect(oldEntry.episodeNumber, 5);
      expect(oldEntry.lastSlot, 1);

      await controller.switchQualitySlot(0);
      expect(controller.activeSlot, 0);

      backend.seeks.clear();
      await controller.openMediaItem(
        provider.createLocalPlaybackItem(newPath),
        showToast: false,
      );
      await _pumpUntil(() => backend.opened.contains(newPath));
      await _pumpUntil(
        () => history.findByLocator(newPath)?.lastPosition ==
            const Duration(minutes: 12),
      );

      expect(backend.seeks, contains(const Duration(minutes: 12)));
      final newEntry = history.findByLocator(newPath)!;
      expect(newEntry.seriesKey, 'Anime S1');
      expect(newEntry.episodeNumber, 5);
      expect(controller.activeSlot, 1,
          reason: 'the inherited quality slot must be restored');

      final newKey = DanmakuBindingKey(
        mediaCanonicalId: 'anime s1',
        episodeKey: 'md5-$newHash',
      );
      await _pumpUntil(() => bindings.get(newKey)?.episodeId == 1001);
      expect(bindings.get(newKey)?.isManual, isTrue,
          reason: 'the manual binding is re-keyed for the new file');
    },
  );
}

DanmuApiSidecarClient _sidecarClient() {
  return DanmuApiSidecarClient(
    baseEndpoint: 'http://sidecar.test',
    httpClient: MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/favorite/list')) {
        return http.Response('[]', 200);
      }
      if (path.contains('/comment/')) {
        return http.Response(_commentResponse, 200);
      }
      if (path.endsWith('/match')) {
        return http.Response('{"isMatched":false,"matches":[]}', 200);
      }
      return http.Response('{"animes":[]}', 200);
    }),
  );
}

Future<String> _videoFile(Directory root, String relative, int seed) async {
  final file = File(p.join(root.path, p.fromUri(relative)));
  await file.create(recursive: true);
  await file.writeAsBytes(
    List<int>.generate(64, (index) => (index + seed) % 251),
  );
  return file.path.replaceAll('\\', '/');
}

String _normalize(String path) => path.replaceAll('\\', '/').toLowerCase();

Future<void> _pumpUntil(bool Function() predicate) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    if (predicate()) return;
    await pumpEventQueue(times: 4);
    await Future<void>.delayed(Duration.zero);
  }
  fail('condition was not reached');
}

class _PathIdentityResolver implements MediaIdentityResolver {
  _PathIdentityResolver(this.byPath);

  final Map<String, MediaEpisodeIdentity> byPath;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async =>
      byPath[_normalize(item.locator)];

  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) async =>
      byPath[_normalize(filePath)];
}

class _RecordingBackend extends ControlCenterFakePlayerBackend {
  final _states = StreamController<PlaybackState>.broadcast();
  PlaybackState _state = const PlaybackState();
  final opened = <String>[];
  final seeks = <Duration>[];

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _states.stream;

  void emit(PlaybackState state) {
    _state = state;
    if (!_states.isClosed) _states.add(state);
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    opened.add(request.uri);
    emit(PlaybackState(
      currentUri: request.uri,
      status: PlaybackStatus.playing,
      position: request.startPosition,
      duration: const Duration(minutes: 24),
    ));
  }

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    seeks.add(position);
    emit(_state.copyWith(position: position));
  }

  @override
  Future<void> stop() async => emit(const PlaybackState());

  @override
  Future<void> dispose() async {
    await _states.close();
    await super.dispose();
  }
}