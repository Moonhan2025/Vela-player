// Stage 1 v0.10.0 gate-2 final repairs — real local-provider identity
// inheritance, auto-resume gating, and confirmed Bangumi ID backfill.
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
const _twelveMinutes = Duration(minutes: 12);
const _fullLength = Duration(minutes: 24);

MediaEpisodeIdentity _identityFor(
  String hash, {
  String canonicalId = 'anime s1',
  String title = 'Anime S1',
  String? seriesKey = 'Anime S1',
  int? episodeNumber = 5,
  int? bangumiId,
}) {
  return MediaEpisodeIdentity(
    episodeKey: 'md5-$hash',
    series: MediaIdentity(
      canonicalId: canonicalId,
      title: title,
      bangumiId: bangumiId,
      seriesKey: seriesKey,
    ),
    episodeIndex: episodeNumber ?? 1,
    episodeNumber: episodeNumber,
    partialFileHash16Mb: hash,
  );
}

RecentWatchEntry _entry({
  required String locator,
  required String hash,
  String? seriesKey = 'Anime S1',
  int? episodeNumber = 5,
  int? bangumiId,
  int slot = 0,
  Duration position = _twelveMinutes,
}) {
  return RecentWatchEntry(
    locator: locator,
    displayTitle: p.basename(locator),
    episodeKey: 'md5-$hash',
    lastPosition: position,
    duration: _fullLength,
    lastOpenedAt: DateTime(2026, 12, 1, 10),
    lastSlot: slot,
    partialHash16Mb: hash,
    bangumiSubjectId: bangumiId,
    seriesKey: seriesKey,
    episodeNumber: episodeNumber,
  );
}

DanmakuEpisodeBinding _binding({
  required String canonicalId,
  required String episodeKey,
  required int episodeId,
  bool isManual = true,
}) {
  return DanmakuEpisodeBinding(
    mediaCanonicalId: canonicalId,
    episodeKey: episodeKey,
    episodeId: episodeId,
    label: '第 5 话',
    serverUrl: 'http://sidecar.test',
    serverLabel: 'danmu_api',
    updatedAt: DateTime.now(),
    isManual: isManual,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_gate2_final_');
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

  test('the real resolver confirms only unambiguous season-scoped episodes',
      () async {
    final cases = <String, ({String? seriesKey, int? episode})>{
      'WEB/Anime S1 - 05.mkv': (seriesKey: 'Anime S1', episode: 5),
      'BD/Anime S1 - 05 BDRip.mkv': (seriesKey: 'Anime S1', episode: 5),
      'S2/Anime S2 - 05.mkv': (seriesKey: 'Anime S2', episode: 5),
      'S1/Anime S1 - 05v2.mkv': (seriesKey: 'Anime S1', episode: 5),
      'SP/Anime S1 - SP01.mkv': (seriesKey: null, episode: null),
      'Merged/Anime S1 - 05 & 06.mkv': (seriesKey: null, episode: null),
      'Merged/Anime S1 - 05 06.mkv': (seriesKey: null, episode: null),
      'Merged/Anime S1 - 01-12.mkv': (seriesKey: null, episode: null),
      'Half/Anime S1 - 5.5.mkv': (seriesKey: null, episode: null),
      'Ambiguous/Steins;Gate 0.mkv': (seriesKey: null, episode: null),
    };
    var seed = 0;
    for (final sample in cases.entries) {
      final path = await _videoFile(tempDir, sample.key, seed++);
      final identity =
          await LocalFileMediaSourceProvider.resolveLocalFileIdentity(path);
      expect(identity?.series.seriesKey, sample.value.seriesKey,
          reason: sample.key);
      expect(identity?.episodeNumber, sample.value.episode, reason: sample.key);
    }
  });

  test(
    'the real provider inherits WEB to BD only with confirmed same-version evidence and refuses another season or special',
    () async {
      final webPath = await _videoFile(tempDir, 'WEB/Anime S1 - 05.mkv', 1);
      final unverifiedPath =
          await _videoFile(tempDir, 'BD/Anime S1 - 05 Unverified.mkv', 5);
      final bdPath =
          await _videoFile(tempDir, 'BD/Anime S1 - 05 BDRip.mkv', 2);
      final s2Path = await _videoFile(tempDir, 'S2/Anime S2 - 05.mkv', 3);
      final spPath = await _videoFile(tempDir, 'SP/Anime S1 - SP01.mkv', 4);
      final webHash =
          (await LocalFileMediaSourceProvider.computePartial16MbMd5(webPath))!;
      final bdHash =
          (await LocalFileMediaSourceProvider.computePartial16MbMd5(bdPath))!;
      expect(bdHash, isNot(webHash));

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final bindings = DiskDanmakuBindingStore(persistToDisk: false);
      final provider = LocalFileMediaSourceProvider(historyStore: history);
      final backend = _RecordingBackend();
      final settings = AppSettingsStore(persistToDisk: false);
      final controller = _controller(
        backend: backend,
        history: history,
        bindings: bindings,
        provider: provider,
        pipeline: _pipeline(tempDir, settings),
        settings: settings,
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      await _open(
        controller,
        backend,
        provider,
        webPath,
        strongVersionKey: 'same-cut-v1',
      );
      backend.emit(PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: webPath,
        position: _twelveMinutes,
        duration: _fullLength,
      ));
      await pumpEventQueue(times: 12);
      await controller.switchQualitySlot(1);
      expect(controller.activeSlot, 1);
      expect(
        await controller.bindDanmakuEpisode(episodeId: 1001, label: '第 5 话'),
        isTrue,
      );
      final webKey = DanmakuBindingKey(
        mediaCanonicalId: 'anime s1',
        episodeKey: 'md5-$webHash',
      );
      await _pumpUntil(() => bindings.get(webKey)?.episodeId == 1001);

      await controller.closeCurrentMedia();
      await pumpEventQueue(times: 12);
      final webEntry = history.findByLocator(webPath)!;
      expect(webEntry.lastPosition, _twelveMinutes);
      expect(webEntry.seriesKey, 'Anime S1');
      expect(webEntry.episodeNumber, 5);
      expect(webEntry.lastSlot, 1);
      expect(webEntry.strongVersionKey, 'same-cut-v1');

      await controller.switchQualitySlot(0);
      expect(controller.activeSlot, 0);

      backend.seeks.clear();
      await _open(controller, backend, provider, unverifiedPath);
      await _pumpUntil(() => history.findByLocator(unverifiedPath) != null);
      await pumpEventQueue(times: 12);
      expect(backend.seeks, isEmpty,
          reason: 'WEB/BD without same-version evidence must not inherit');
      final unverifiedEntry = history.findByLocator(unverifiedPath)!;
      expect(unverifiedEntry.lastPosition, const Duration(milliseconds: 80));
      expect(controller.activeSlot, 0);
      await controller.closeCurrentMedia();
      await pumpEventQueue(times: 12);

      backend.seeks.clear();
      await _open(
        controller,
        backend,
        provider,
        bdPath,
        strongVersionKey: 'same-cut-v1',
      );
      await _pumpUntil(
        () => history.findByLocator(bdPath)?.lastPosition == _twelveMinutes,
      );
      expect(backend.seeks, contains(_twelveMinutes));
      final bdEntry = history.findByLocator(bdPath)!;
      expect(bdEntry.seriesKey, 'Anime S1');
      expect(bdEntry.episodeNumber, 5);
      expect(bdEntry.strongVersionKey, 'same-cut-v1');
      expect(controller.activeSlot, 1,
          reason: 'confirmed same-version inheritance restores the quality slot');
      final bdKey = DanmakuBindingKey(
        mediaCanonicalId: 'anime s1',
        episodeKey: 'md5-$bdHash',
      );
      await _pumpUntil(() => bindings.get(bdKey)?.episodeId == 1001);
      expect(bindings.get(bdKey)?.isManual, isTrue);

      backend.seeks.clear();
      await _open(controller, backend, provider, s2Path);
      await _pumpUntil(
        () => history.findByLocator(s2Path)?.episodeKey.isNotEmpty == true,
      );
      expect(backend.seeks, isEmpty);
      final s2Entry = history.findByLocator(s2Path)!;
      expect(s2Entry.lastPosition, const Duration(milliseconds: 80));
      expect(s2Entry.seriesKey, 'Anime S2');
      expect(
        bindings.get(DanmakuBindingKey(
          mediaCanonicalId: 'anime s2',
          episodeKey: 'md5-${await LocalFileMediaSourceProvider.computePartial16MbMd5(s2Path)}',
        )),
        isNull,
      );

      backend.seeks.clear();
      await _open(controller, backend, provider, spPath);
      await _pumpUntil(
        () => history.findByLocator(spPath)?.episodeKey.isNotEmpty == true,
      );
      expect(backend.seeks, isEmpty);
      final spEntry = history.findByLocator(spPath)!;
      expect(spEntry.lastPosition, const Duration(milliseconds: 80));
      expect(spEntry.seriesKey, isNull);
      expect(spEntry.episodeNumber, isNull);
    },
  );

  test('inheritance respects the auto-resume switch but keeps the binding',
      () async {
    final oldPath = await _videoFile(tempDir, 'WEB/Anime S1 - 05.mkv', 11);
    final newPath =
        await _videoFile(tempDir, 'BD/Anime S1 - 05 BDRip.mkv', 12);
    final oldHash =
        (await LocalFileMediaSourceProvider.computePartial16MbMd5(oldPath))!;
    final newHash =
        (await LocalFileMediaSourceProvider.computePartial16MbMd5(newPath))!;

    final history = LocalWatchHistoryStore(persistToDisk: false);
    final bindings = DiskDanmakuBindingStore(persistToDisk: false);

    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final backend = _RecordingBackend();
    final settings = AppSettingsStore(persistToDisk: false);
    final controller = _controller(
      backend: backend,
      history: history,
      bindings: bindings,
      provider: provider,
      pipeline: _pipeline(tempDir, settings),
      settings: settings,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    await history.upsert(_entry(
      locator: oldPath,
      hash: oldHash,
      slot: 1,
    ));
    await bindings.putWithIdentity(
      _binding(
        canonicalId: 'anime s1',
        episodeKey: 'md5-$oldHash',
        episodeId: 1001,
      ),
      _identityFor(oldHash),
    );
    await controller.setPlaybackPreferences(
      controller.playbackPreferencesNotifier.value
          .copyWith(autoResumeLastPosition: false),
    );

    await _open(controller, backend, provider, newPath);
    await _pumpUntil(() => history.findByLocator(newPath) != null);
    await pumpEventQueue(times: 12);

    expect(backend.seeks, isEmpty,
        reason: 'auto-resume off must not seek to the inherited position');
    final newEntry = history.findByLocator(newPath)!;
    expect(newEntry.lastPosition, const Duration(milliseconds: 80));
    expect(newEntry.seriesKey, 'Anime S1');
    expect(newEntry.episodeNumber, 5);
    expect(controller.activeSlot, 0,
        reason: 'auto-resume off restores identity and binding only');
    final newKey = DanmakuBindingKey(
      mediaCanonicalId: 'anime s1',
      episodeKey: 'md5-$newHash',
    );
    await _pumpUntil(() => bindings.get(newKey)?.episodeId == 1001);
  });

  test('only a Bangumi subject backfills metadata without inventing breakpoint inheritance',
      () async {
    final oldPath = await _videoFile(tempDir, 'WEB/Anime - 05.mkv', 21);
    final newPath =
        await _videoFile(tempDir, 'BD/Anime S1 - 05 BDRip.mkv', 22);
    final oldHash =
        (await LocalFileMediaSourceProvider.computePartial16MbMd5(oldPath))!;
    final newHash =
        (await LocalFileMediaSourceProvider.computePartial16MbMd5(newPath))!;

    final history = LocalWatchHistoryStore(persistToDisk: false);
    final bindings = DiskDanmakuBindingStore(persistToDisk: false);

    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final backend = _RecordingBackend();
    final settings = AppSettingsStore(persistToDisk: false);
    final reply = Completer<void>();
    final controller = _controller(
      backend: backend,
      history: history,
      bindings: bindings,
      provider: provider,
      pipeline:
          _pipeline(tempDir, settings, emptyCommentIds: const <int>{2002}),
      settings: settings,
      titleMatcher: BangumiTitleMatcher(
        client: _FakeBangumiClient(reply.future),
        overrideStore: history,
      ),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    await history.upsert(_entry(
      locator: oldPath,
      hash: oldHash,
      seriesKey: null,
      bangumiId: 21,
      slot: 1,
    ));
    await bindings.putWithIdentity(
      _binding(
        canonicalId: 'anime',
        episodeKey: 'md5-$oldHash',
        episodeId: 1001,
      ),
      _identityFor(
        oldHash,
        canonicalId: 'anime',
        title: 'Anime',
        seriesKey: null,
        bangumiId: 21,
      ),
    );

    await _open(controller, backend, provider, newPath);
    await _pumpUntil(() => history.findByLocator(newPath) != null);
    await pumpEventQueue(times: 12);
    expect(backend.seeks, isEmpty,
        reason: 'the filename key alone must not cross unconfirmed subjects');
    expect(history.findByLocator(newPath)!.lastPosition, const Duration(milliseconds: 80));

    backend.seeks.clear();
    expect(
      await controller.bindDanmakuEpisode(
        episodeId: 2002,
        label: '第 5 话',
        bangumiId: 21,
        bangumiTitle: 'Anime',
      ),
      isFalse,
      reason: 'the chosen episode has no comments',
    );
    await pumpEventQueue();
    expect(history.findByLocator(newPath)!.bangumiSubjectId, isNull);
    expect(backend.seeks, isEmpty, reason: 'a sidecar ID cannot confirm a subject');
    reply.complete();

    await _pumpUntil(
      () => history.findByLocator(newPath)?.bangumiSubjectId == 21,
    );
    expect(backend.seeks, isEmpty,
        reason: 'confirmed subject metadata is not same-version evidence');
    final newEntry = history.findByLocator(newPath)!;
    expect(newEntry.bangumiSubjectId, 21);
    expect(newEntry.seriesKey, 'Anime S1');
    expect(newEntry.episodeNumber, 5);
    expect(newEntry.lastPosition, const Duration(milliseconds: 80));
    expect(controller.activeSlot, 0);
    final newKey = DanmakuBindingKey(
      mediaCanonicalId: 'anime s1',
      episodeKey: 'md5-$newHash',
    );
    await _pumpUntil(() => bindings.get(newKey)?.episodeId == 1001);
    expect(bindings.get(newKey)?.isManual, isTrue);
  });

  test('a cached bangumiId merges metadata without inventing breakpoint inheritance',
      () async {
    final oldPath = await _videoFile(tempDir, 'WEB/Anime - 05.mkv', 41);
    final newPath =
        await _videoFile(tempDir, 'BD/Anime S1 - 05 BDRip.mkv', 42);
    final oldHash =
        (await LocalFileMediaSourceProvider.computePartial16MbMd5(oldPath))!;

    final history = _CountingHistoryStore();
    final bindings = DiskDanmakuBindingStore(persistToDisk: false);
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final matcher = BangumiTitleMatcher(
      client: const _FakeBangumiClient(),
      overrideStore: history,
    );
    await matcher.resolve(
      identityKey: 'seed',
      rawPathOrFileName: newPath,
      seriesFolderKey: p.dirname(newPath).toLowerCase(),
    );

    final backend = _RecordingBackend();
    final settings = AppSettingsStore(persistToDisk: false);
    final controller = _controller(
      backend: backend,
      history: history,
      bindings: bindings,
      provider: provider,
      pipeline: _pipeline(tempDir, settings),
      settings: settings,
      titleMatcher: matcher,
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    await history.upsert(_entry(
      locator: oldPath,
      hash: oldHash,
      seriesKey: null,
      bangumiId: 21,
      slot: 1,
    ));
    history.openWrites = 0;

    await _open(controller, backend, provider, newPath);
    await _pumpUntil(
      () => history.findByLocator(newPath)?.bangumiSubjectId == 21,
    );

    final entry = history.findByLocator(newPath)!;
    expect(entry.bangumiSubjectId, 21);
    expect(entry.lastPosition, const Duration(milliseconds: 80));
    expect(history.openWrites, 1,
        reason: 'a cached subject must fold into the single post-open write');
    expect(backend.seeks, isEmpty,
        reason: 'cached subject metadata is not same-version breakpoint evidence');
  });

  test('switching episodes never clears the running danmaku pipeline',
      () async {
    final firstPath = await _videoFile(tempDir, 'A/Anime S1 - 04.mkv', 31);
    final secondPath = await _videoFile(tempDir, 'A/Anime S1 - 05.mkv', 32);
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final provider = LocalFileMediaSourceProvider(historyStore: history);
    final backend = _RecordingBackend();
    final pipeline = _ClearRecordingPipeline();
    addTearDown(pipeline.dispose);
    final controller = _controller(
      backend: backend,
      history: history,
      bindings: DiskDanmakuBindingStore(persistToDisk: false),
      provider: provider,
      pipeline: pipeline,
      settings: AppSettingsStore(persistToDisk: false),
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    await controller.openMediaItem(
      provider.createLocalPlaybackItem(firstPath),
      showToast: false,
    );
    await controller.openMediaItem(
      provider.createLocalPlaybackItem(secondPath),
      showToast: false,
    );
    await pumpEventQueue(times: 12);

    expect(pipeline.clearCalls, 0,
        reason: 'Ep N -> Ep N+1 must keep the sidecar pipeline alive');
  });
}

VelaPlayerController _controller({
  required _RecordingBackend backend,
  required LocalWatchHistoryStore history,
  required DiskDanmakuBindingStore bindings,
  required LocalFileMediaSourceProvider provider,
  required DanmakuPipeline pipeline,
  required AppSettingsStore settings,
  BangumiTitleMatcher? titleMatcher,
}) {
  return VelaPlayerController(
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
    identityResolver: provider,
    historyStore: history,
    settingsStore: settings,
    danmakuBindingCache: bindings,
    titleMatcher: titleMatcher,
  );
}

VelaDanmakuPipeline _pipeline(
  Directory root,
  AppSettingsStore settings, {
  Set<int> emptyCommentIds = const <int>{},
}) {
  return VelaDanmakuPipeline(
    sidecarClient: _sidecarClient(emptyCommentIds: emptyCommentIds),
    runtimeSettings: settings,
    userDanmakuDir: p.join(root.path, 'user-danmaku'),
  );
}

DanmuApiSidecarClient _sidecarClient({
  Set<int> emptyCommentIds = const <int>{},
}) {
  return DanmuApiSidecarClient(
    baseEndpoint: 'http://sidecar.test',
    httpClient: MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/favorite/list')) {
        return http.Response('[]', 200);
      }
      final comment = RegExp(r'/comment/(\d+)').firstMatch(path);
      if (comment != null) {
        final episodeId = int.tryParse(comment.group(1)!);
        if (emptyCommentIds.contains(episodeId)) {
          return http.Response('[]', 200);
        }
        return http.Response(_commentResponse, 200);
      }
      if (path.endsWith('/match')) {
        return http.Response('{"isMatched":false,"matches":[]}', 200);
      }
      return http.Response('{"animes":[]}', 200);
    }),
  );
}

Future<void> _open(
  VelaPlayerController controller,
  _RecordingBackend backend,
  LocalFileMediaSourceProvider provider,
  String path, {
  String? strongVersionKey,
}) async {
  await controller.openMediaItem(
    provider.createLocalPlaybackItem(
      path,
      strongVersionKey: strongVersionKey,
    ),
    showToast: false,
  );
  await _pumpUntil(() => backend.opened.contains(path));
  await pumpEventQueue(times: 12);
  final initial = backend.currentState;
  if (backend.seeks.isEmpty) expect(initial.position, Duration.zero);
  for (final ms in [40, 80]) {
    backend.emit(initial.copyWith(
      position: initial.position + Duration(milliseconds: ms),
      tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
    ));
  }
  await pumpEventQueue(times: 12);
  if (controller.historyStore.findByLocator(path) == null) {
    await controller.playbackQueueCoordinator.persistCurrentWatchProgress(force: true);
  }
}

Future<String> _videoFile(Directory root, String relative, int seed) async {
  final file = File(p.join(root.path, p.fromUri(relative)));
  await file.create(recursive: true);
  await file.writeAsBytes(
    List<int>.generate(64, (index) => (index + seed) % 251),
  );
  return file.path.replaceAll('\\', '/');
}

Future<void> _pumpUntil(bool Function() predicate) async {
  for (var attempt = 0; attempt < 240; attempt++) {
    if (predicate()) return;
    await pumpEventQueue(times: 4);
    await Future<void>.delayed(Duration.zero);
  }
  fail('condition was not reached');
}

class _CountingHistoryStore extends LocalWatchHistoryStore {
  _CountingHistoryStore() : super(persistToDisk: false);

  int openWrites = 0;

  @override
  Future<void> upsert(RecentWatchEntry entry) {
    openWrites++;
    return super.upsert(entry);
  }
}

class _FakeBangumiClient implements BangumiSearchClient {
  const _FakeBangumiClient([this.gate]);
  final Future<void>? gate;

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) async {
    await gate;
    return const <BangumiSubjectCandidate>[
        BangumiSubjectCandidate(
          id: 21,
          name: 'Anime S1',
          nameCn: 'Anime S1',
        ),
    ];
  }
}

class _ClearRecordingPipeline extends VelaDanmakuPipeline {
  int clearCalls = 0;

  @override
  Future<void> clear() async {
    clearCalls++;
    await super.clear();
  }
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
      duration: _fullLength,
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
