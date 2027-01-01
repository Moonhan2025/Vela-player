import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

List<DanmakuComment> _comments(int count, {bool openingOnly = false}) =>
    List.generate(
      count,
      (i) => DanmakuComment(
        id: 'comment-$i',
        sourceId: 'danmu_api',
        timestamp: Duration(seconds: openingOnly ? i % 60 : i * 3),
        text: 'line $i',
        mode: DanmakuMode.scrollRtl,
        colorArgb: 0xffffffff,
      ),
    );

class _SessionPipeline extends VelaDanmakuPipeline {
  _SessionPipeline(String path) : super(userDanmakuDir: path);
  final requested = Completer<void>();
  final reply = Completer<DanmuMatchFetchResult?>();
  int? queryEpisode;
  int requests = 0;
  @override
  bool get canQuerySidecar => true;
  @override
  Future<bool> ensureSidecarAvailable() async => true;
  @override
  Future<DanmuMatchFetchResult?> matchSidecarEpisode({
    DanmuMatchRun? execution,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    DanmuSearchContext? context,
    Duration? deadlineOverride,
  }) async {
    queryEpisode = fallbackEpisodeNumber;
    return DanmuMatchFetchResult(
      trusted: true,
      label: 'primary',
      episodeId: 101,
      comments: _comments(14),
      serverUrl: 'http://localhost',
      serverLabel: 'test',
      fetchSupplement: () {
        requests++;
        requested.complete();
        return reply.future;
      },
    );
  }
}

class _Archive implements OfflineDanmakuArchive {
  Completer<void>? listingGate;
  final reads = <String>[];
  final writes = <DanmakuBindingKey>[];
  @override
  Future<List<OfflineDanmakuIndexEntry>> list(DanmakuBindingKey episode) async {
    reads.add(episode.episodeKey);
    if (listingGate != null) await listingGate!.future;
    return [];
  }

  @override
  Future<void> write(OfflineDanmakuIndexEntry entry, Uint8List body) async {
    writes.add(entry.episode);
  }

  @override
  Future<Uint8List?> read(OfflineDanmakuIndexEntry entry) async => null;
  @override
  Future<void> remove(DanmakuBindingKey episode, String sourceId) async {}
}

// Only bypass process startup. Exercise the actual client, matcher, session
// and archive path with the two catalogue formats emitted by the sidecar.
class _ManagedClient extends DanmuApiSidecarClient {
  _ManagedClient({bool single = false}) : super(
    baseEndpoint: 'http://localhost',
    launcherPath: 'managed',
    parentEnvironmentOverride: const {},
    httpClient: MockClient((request) async {
      final path = request.url.path;
      final id = int.tryParse(request.url.pathSegments.last);
      final data = path.contains('/search/') ? {
        'animes': [
          {'animeId': 51779, 'animeTitle': '至高之力(2026)【动漫】from bahamut',
            'type': '动漫', 'typeDescription': '动漫', 'episodeCount': 12},
          if (!single) {'animeId': 2, 'animeTitle': '至高之力(2026)【TV动画】from dandan'},
        ],
      } : path.contains('/bangumi/') ? {
        'bangumi': {'episodes': [
          if (id == 51779)
            {'episodeId': 10002, 'episodeTitle': '【bahamut】 第1集'}
          else
            {'episodeId': id, 'episodeNumber': 1, 'episodeTitle': '【dandan】 第1话'},
        ]},
      } : {
        'comments': [for (var i = 0; i < 300; i++) {'p': '$i,1,16777215', 'm': 'line-$i'}],
      };
      return http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
    }),
  );
  @override
  Future<bool> ensureSidecarAvailable() async => true;
}

class SessionTestClient extends DanmuApiSidecarClient {
  SessionTestClient() : super(baseEndpoint: 'https://default.example');
  int ensures = 0;
  int matches = 0;
  int emptyMatches = 0;
  final matchBudgets = <Duration?>[];
  Duration missDelay = Duration.zero;
  int? seriesNumber;
  Object? catalog;
  final boundRequests = <(int, String?)>[];

  @override
  Future<DanmuMatchFetchResult?> fetchEpisodeByBangumiId({
    DanmuMatchRun? execution,
    int? labelOffset,
    required String sourceId,
    required Object bangumiId,
    required int episodeNumber,
    String? bangumiTitle,
    String? serverUrl,
    String? serverLabel,
    Duration? deadlineOverride,
  }) async {
    seriesNumber = episodeNumber;
    catalog = bangumiId;
    return result(900 + episodeNumber);
  }

  int supplements = 0;
  int boundCalls = 0;
  bool empty = false;
  bool fail = false;
  bool limited = false;
  bool missingSupplement = false;
  int poolSize = 14;
  bool trusted = true;
  String? posterHintUrl;
  String? catalogue;
  String? title;
  final matching = Completer<void>();
  final coldStart = Completer<bool>();
  Completer<DanmuMatchFetchResult?>? recovery;
  @override
  Future<bool> ensureSidecarAvailable() async {
    if (++ensures == 1 && recovery != null) return coldStart.future;
    return true;
  }

  @override
  Future<List<DanmakuComment>> fetchCommentsByEpisodeId(
    int episodeId, {
    DanmuMatchRun? execution,
    required String sourceId,
    String? server,
    Duration? timeoutOverride,
  }) async {
    boundRequests.add((episodeId, server));
    boundCalls++;
    execution?.rateLimited = limited;
    if (fail) throw TimeoutException('bound');
    return empty || limited ? [] : _comments(20);
  }

  DanmuMatchFetchResult result(int id) => DanmuMatchFetchResult(
    sidecarSessionId: sidecarSessionId,
    trusted: trusted,
    posterHintUrl: posterHintUrl,
    bangumiTitle: catalogue,
    label: 'pool $id',
    episodeId: id,
    comments: _comments(poolSize),
    serverUrl: baseEndpoint,
    serverLabel: 'source',
    bangumiId: 88,
  );

  @override
  Future<DanmuMatchFetchResult?> matchAndFetch({
    DanmuSearchContext? context,
    DanmuMatchRun? execution,
    required String sourceId,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    int videoDurationSeconds = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    int? fallbackSeasonNumber,
    List<String> extraTitles = const [],
    Duration? deadlineOverride,
  }) async {
    matches++;
    matchBudgets.add(deadlineOverride);
    if (matches <= emptyMatches) {
      if (missDelay > Duration.zero) await Future<void>.delayed(missDelay);
      return null;
    }
    title = fallbackTitle;
    if (!matching.isCompleted) matching.complete();
    if (recovery != null) return recovery!.future;
    return result(100 + matches);
  }

  @override
  Future<DanmuMatchFetchResult?> fetchSupplementFor(
    DanmuMatchFetchResult primary, {
    DanmuSearchContext? context,
    required String sourceId,
    required String fileName,
    required String fallbackTitle,
    required int? episodeNumber,
    required int? seasonNumber,
    required List<String> extraTitles,
  }) async {
    supplements++;
    if (missingSupplement) return null;
    return result(200 + supplements);
  }
}

class _BindingPipeline extends VelaDanmakuPipeline {
  _BindingPipeline({
    required super.sidecarClient,
    required super.offlineArchive,
    required super.userDanmakuDir,
  });
  final offsetStarted = Completer<void>();
  Completer<void>? offsetGate;

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {
    if (!offsetStarted.isCompleted) offsetStarted.complete();
    if (offsetGate != null) await offsetGate!.future;
    await super.setSourceOffset(sourceId, offset);
  }
}

void main() {
  for (final (online, single, preload) in [
    (false, false, false), (true, false, false),
    (true, true, false), (true, true, true),
  ]) {
    test('managed match binds and archives (online=$online, single=$single, preload=$preload)', () async {
      final temp = await Directory.systemTemp.createTemp('vela_consensus_');
      addTearDown(() => temp.delete(recursive: true));
      final archive = _Archive();
      final client = _ManagedClient(single: single);
      addTearDown(client.dispose);
      final pipeline = VelaDanmakuPipeline(sidecarClient: client,
          offlineArchive: archive, userDanmakuDir: temp.path);
      addTearDown(pipeline.dispose);
      final cache = InMemoryDanmakuBindingCacheStore();
      const identity = MediaEpisodeIdentity(
        series: MediaIdentity(canonicalId: 'series', title: '至高之力'),
        episodeKey: 's01e01', episodeIndex: 1, episodeNumber: 1,
      );
      final item = MediaItem(
        id: 'ep1', providerId: online ? 'stream' : 'local',
        kind: online ? MediaSourceKind.communityExtension : MediaSourceKind.localFile,
        locator: online ? 'vela-stream://series/1' : '${temp.path}/至高之力 S01E01.mkv',
        displayTitle: '至高之力【第1集】',
        episodeIdentity: identity,
        metadata: const {'year': '2026', 'seasonNumber': '1', 'seasonEpisodeNumber': '1'},
      );
      final toasts = <String>[];
      final session = DanmakuSessionCoordinator(
        danmakuPipeline: pipeline,
        mediaProvider: LocalFileMediaSourceProvider(
          historyStore: LocalWatchHistoryStore(persistToDisk: false)),
        bindingCache: cache,
        autoLoad: DanmakuAutoLoadCoordinator(bindingCache: cache),
        readSession: () => (generation: 1, item: item, identity: identity,
          playback: const PlaybackState(status: PlaybackStatus.playing), visible: true),
        readDisplayInfo: (_, _) => null,
        readInterpolatedPosition: () => Duration.zero,
        seekTo: (_) async {},
        publishToast: (text, {subtitle, kind = VelaToastKind.info}) => toasts.add(text),
        onChanged: () {},
        persistToDisk: false,
      );
      addTearDown(session.dispose);
      if (preload) session.preloadStream(item, () => true);
      session.loadForCurrent(item, 1);
      for (var i = 0; i < 100 && archive.writes.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final expected = single ? 10002 : 2;
      expect(pipeline.lastMatchedEpisodeId, expected);
      expect(archive.writes, isNotEmpty);
      expect(cache.get(archive.writes.first)?.episodeId, expected);
      expect(cache.getSeries('series')?.catalogId, single ? '51779' : '2');
      expect(toasts.join(), contains('弹幕加载成功'));
      expect(toasts.join(), isNot(contains('待确认')));
    });
  }

  group('binding and late remote work', () {
    const key = DanmakuBindingKey(
      mediaCanonicalId: 'series',
      episodeKey: 'ep1',
    );
    const info = MediaDisplayInfo(
      identityKey: 'series',
      primaryTitle: 'Bangumi Title',
      originalFileName: 'test.mkv',
      source: DisplayTitleSource.bangumiMatched,
    );
    late SessionTestClient client;
    late _Archive archive;
    late _BindingPipeline pipeline;
    late DanmakuSessionCoordinator session;
    late InMemoryDanmakuBindingCacheStore cache;
    late MediaItem item;
    late int generation;
    late List<String> toasts;
    late PlaybackState playback;

    setUp(() async {
      final temp = await Directory.systemTemp.createTemp('vela_binding_');
      addTearDown(() => temp.delete(recursive: true));
      client = SessionTestClient();
      archive = _Archive();
      pipeline = _BindingPipeline(
        sidecarClient: client,
        offlineArchive: archive,
        userDanmakuDir: temp.path,
      );
      addTearDown(pipeline.dispose);
      final provider = LocalFileMediaSourceProvider(
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      generation = 1;
      toasts = [];
      playback = const PlaybackState(status: PlaybackStatus.playing);
      item = provider.createLocalPlaybackItem('${temp.path}/Show - 01.mkv');
      cache = InMemoryDanmakuBindingCacheStore();
      session = DanmakuSessionCoordinator(
        danmakuPipeline: pipeline,
        mediaProvider: provider,
        bindingCache: cache,
        autoLoad: DanmakuAutoLoadCoordinator(
          bindingCache: cache,
          budgets: const DanmakuLoadBudgetConfig(
            sidecarReadyBudget: Duration(milliseconds: 150),
            totalRemoteBudget: Duration(milliseconds: 150),
          ),
        ),
        readSession: () => (
          generation: generation,
          item: item,
          identity:
              item.episodeIdentity ??
              MediaEpisodeIdentity(
                series: const MediaIdentity(
                  canonicalId: 'series',
                  title: 'Raw',
                ),
                episodeKey: 'ep$generation',
                episodeIndex: generation,
              ),
          playback: playback,
          visible: true,
        ),
        readDisplayInfo: (_, _) => info,
        readInterpolatedPosition: () => Duration.zero,
        seekTo: (_) async {},
        publishToast: (text, {subtitle, kind = VelaToastKind.info}) =>
            toasts.add(text),
        onChanged: () {},
        persistToDisk: false,
      );
      addTearDown(session.dispose);
    });

    Future<void> seed({bool manual = true}) => cache.put(
      DanmakuEpisodeBinding(
        mediaCanonicalId: key.mediaCanonicalId,
        episodeKey: key.episodeKey,
        episodeId: 77,
        sidecarSessionId: client.sidecarSessionId,
        label: 'user',
        serverUrl: 'https://bound.example',
        serverLabel: 'bound',
        updatedAt: DateTime.now(),
        isManual: manual,
      ),
    );

    Future<bool> bind() => session.bindDanmakuEpisode(
      episodeId: 77,
      label: 'user',
      serverUrl: 'https://bound.example',
      bangumiId: 91,
    );

    Future<void> settle() async {
      await session.retryWithDisplayInfo(info: info, rawPath: item.locator);
      await pumpEventQueue();
    }

    MediaItem online(int number, {bool special = false, bool dual = false}) => MediaItem(
      id: 'ep$number',
      providerId: 'stream',
      kind: MediaSourceKind.communityExtension,
      locator: 'vela-stream://series/$number',
      displayTitle: 'Orbit',
      metadata: {
        'seasonNumber': '2',
        if(dual) 'absoluteEpisodeNumber':'$number',
        'seasonEpisodeNumber': '${number - 25}',
        if (special) 'nonMain': 'true',
      },
      episodeIdentity: MediaEpisodeIdentity(
        series: const MediaIdentity(canonicalId: 'series', title: 'Orbit'),
        episodeNumber: number,
        episodeIndex: number,
        episodeKey: 'ep$number',
        episodeTitle: special ? 'OVA 1' : '第$number话',
      ),
    );

    test('library aliases and both W1 clocks reach the search context', () {
      item = MediaItem(
        id: 'orbit',
        providerId: 'library',
        kind: MediaSourceKind.localFile,
        locator: item.locator,
        displayTitle: 'Orbit',
        metadata: const {
          'catalogComplete': 'true',
          'year': '2024',
          'originalTitle': 'Original',
          'seasonNumber': '2',
          'seasonEpisodeNumber': '1',
          'absoluteEpisodeNumber': '29',
          'alias_auto_1': 'Alias A',
        },
        episodeIdentity: const MediaEpisodeIdentity(
          series: MediaIdentity(
            canonicalId: 'series',
            librarySeriesId: 'series',
            title: 'Orbit',
            externalIds: {'alias_auto_2': 'Alias B', 'bangumi': '42'},
          ),
          episodeIndex: 1,
          episodeNumber: 1,
          episodeKey: 's02e01',
        ),
      );
      final titles = session.danmakuSearchContext!;
      expect(titles.bangumiId, 42);
      expect(titles.aliases, containsAll(['Original', 'Alias A', 'Alias B']));
      expect((titles.season, titles.seasonEpisode, titles.absolute), (2, 1, 29));
      expect(titles.complete, isTrue);
      expect(titles.year, 2024);
    });

    test('D10 only confirms local saves after a successful write', () async {
      session.loadForCurrent(item, generation);
      await settle();
      await session.sendDanmaku(text: 'saved');
      expect(toasts.last, '已保存到本地');
      final file = File(item.locator).parent.listSync().whereType<File>().single;
      final original = await file.readAsString();
      await Directory('${file.path}.tmp').create();
      toasts.clear();
      await session.sendDanmaku(text: 'unsaved');
      expect(toasts, ['弹幕保存失败，请重试']);
      expect(await file.readAsString(), original);
      expect(pipeline.mergedComments.where((c) => c.isSelf).single.text, 'saved');
    });

    test('unverified automatic pool persists only this episode across refresh', () async {
      client.trusted = false;
      client.missingSupplement = true;
      session.loadForCurrent(item, generation);
      await settle();
      expect(pipeline.lastMatchedEpisodeId, 101);
      expect(toasts, contains('弹幕加载成功 · 共 14 条'));
      expect(cache.get(key)?.episodeId, 101);
      expect(cache.getSeries('series'), isNull);
      expect(archive.writes, [key]);
      final refresh = await session.refreshCurrentDanmaku();
      await pumpEventQueue();
      expect(refresh.failed, isFalse);
      expect(client.boundRequests.single.$1, 101);
      expect(cache.get(key)?.episodeId, 101);
      expect(cache.getSeries('series'), isNull);
      expect(archive.writes, [key, key]);
      expect(toasts.join(), isNot(contains('待确认')));
      expect(toasts.join(), isNot(contains('预览')));
    });

    test('restore auto admits a smaller verified pool after manual selection', () async {
      session.loadForCurrent(item, generation);
      await settle();
      expect(await bind(), isTrue);
      expect(cache.get(key)?.isManual, isTrue);
      client.poolSize = 3;
      expect(await session.restoreAutomaticMatch(), isTrue);
      expect(pipeline.activeRemotePool?.comments, hasLength(3));
      expect(cache.get(key)?.isManual, isFalse);
    });

    test('confirmed late subject conflict rechecks the automatic pool', () async {
      client.catalogue = 'Wrong version';
      session.loadForCurrent(item, generation);
      await settle();
      client.catalogue = 'Bangumi Title';
      await session.retryWithDisplayInfo(
        info: info.copyWith(bangumiSubjectId: 42), rawPath: item.locator,
      );
      await settle();
      expect(client.matches, 2);
      expect(cache.get(key)?.episodeId, 102);
    });

    test('manual 26 to 1 carries to 27 but not OVA', () async {
      item = online(26);
      expect(
        await session.bindDanmakuEpisode(
          episodeId: 77,
          label: '第1话',
          serverUrl: 'https://bound.example',
          bangumiId: 91,
          providerEpisodeNumber: 1,
        ),
        isTrue,
      );
      await pumpEventQueue();
      expect(cache.getSeries('series')?.episodeOffset, 0);
      expect(cache.getSeries('series')?.numberingMode, 'season');
      expect(cache.getSeries('series')?.startEpisode, 1);
      session.cancelLoad();
      item = online(27);
      await cache.put(DanmakuEpisodeBinding(
        mediaCanonicalId: 'series',
        episodeKey: 'ep27',
        episodeId: 12,
        label: 'old automatic choice',
        serverUrl: 'https://old.example',
        serverLabel: 'old',
        updatedAt: DateTime.now().subtract(const Duration(days: 1)),
      ));
      session.loadForCurrent(item, ++generation);
      await settle();
      expect(client.seriesNumber, 2);
      session.cancelLoad();
      client.seriesNumber = null;
      item = online(28, special: true);
      session.loadForCurrent(item, ++generation);
      await settle();
      expect(client.seriesNumber, isNull);
    });

    test('local E01 never probes absolute E26 in the same season', () async {
      item = online(26, dual: true);
      session.loadForCurrent(item, generation);
      await settle();
      expect(archive.reads, isNot(contains('s02e26')));
    });

    test('adoption releases the speculative attempt', () async {
      item = online(26);
      var owns = true;
      session.preloadStream(item, () => owns);
      session.loadForCurrent(item, generation);
      owns = false;
      await pumpEventQueue(times: 50);
      expect(pipeline.lastMatchedEpisodeId, 101);
      expect(client.matches, 1);
    });

    test('preload transfers ownership before an outstanding archive lookup returns', () async {
      item = online(26);
      final listing = archive.listingGate = Completer<void>();
      final merged = Completer<int>();
      var owns = true, staleCalls = 0;
      void inspect() {
        final id = pipeline.lastMatchedEpisodeId;
        if (id != null && !merged.isCompleted) merged.complete(id);
      }
      pipeline.timelineChanges.addListener(inspect);
      try {
        session.preloadStream(item, () {
          if (!owns) staleCalls++;
          return owns;
        });
        session.loadForCurrent(item, generation);
        owns = false;
        await pumpEventQueue(times: 50);
        expect(archive.reads, isNotEmpty);
        expect(client.matches, 0);
        expect(pipeline.lastMatchedEpisodeId, isNull);
        listing.complete();
        expect(await merged.future.timeout(const Duration(milliseconds: 150)), 101);
        await pumpEventQueue(times: 50);
        expect(pipeline.lastMatchedEpisodeId, 101);
        expect(pipeline.totalMergedCount, isPositive);
        expect(staleCalls, 0);
        expect(client.matches, 1);
      } finally {
        if (!listing.isCompleted) listing.complete();
        pipeline.timelineChanges.removeListener(inspect);
      }
    });

    test('failed logical navigation keeps the playing pool', () async {
      item = online(26);
      session.loadForCurrent(item, generation);
      await settle();
      expect(pipeline.totalMergedCount, isPositive);
      session.cancelLoad();
      expect(pipeline.totalMergedCount, isPositive);
    });

    test(
      'next episode inherits opaque catalogue while offsets are blocked',
      () async {
        item = online(26);
        await session.setGlobalDanmakuOffsetMs(500);
        pipeline.offsetGate = Completer<void>();
        final pending = session.bindDanmakuEpisode(
          episodeId: 77,
          label: 'Orbit · 第1话',
          catalogId: 'ss42',
          bangumiTitle: 'Orbit',
          providerEpisodeNumber: 1,
        );
        await pipeline.offsetStarted.future.timeout(const Duration(seconds: 2));
        item = online(27);
        generation++;
        session.cancelLoad();
        session.loadForCurrent(item, generation);
        pipeline.offsetGate!.complete();
        expect(await pending, isFalse);
        await settle();
        expect(client.catalog, 'ss42');
        expect(client.seriesNumber, 2);
        expect(pipeline.lastMatchedEpisodeId, 902);
      },
    );

    test('manual series is visible before offset sync finishes', () async {
      item = online(26);
      await session.setGlobalDanmakuOffsetMs(500);
      pipeline.offsetGate = Completer<void>();
      final pending = session.bindDanmakuEpisode(
        episodeId: 77,
        label: 'Orbit · 第1话',
        bangumiId: 91,
        bangumiTitle: 'Orbit',
        providerEpisodeNumber: 1,
      );
      await pipeline.offsetStarted.future.timeout(const Duration(seconds: 2));
      final early = cache.getSeries('series');
      pipeline.offsetGate!.complete();
      await pending;
      expect(early?.bangumiId, 91);
    });

    test('restored numeric id cannot be used as remote authority', () async {
      item = online(26);
      await cache.put(
        DanmakuEpisodeBinding.fromJson({
          'mediaCanonicalId': 'series',
          'episodeKey': 'ep26',
          'episodeId': 77,
          'label': 'Orbit · 第1话',
          'serverUrl': 'https://example.invalid',
          'serverLabel': 'source',
          'updatedAt': DateTime.now().toIso8601String(),
          'isManual': true,
          'catalogId': '91',
          'providerEpisodeNumber': 1,
          'bangumiTitle': 'Orbit',
        })!,
      );
      session.preloadStream(item, () => true);
      session.loadForCurrent(item, generation);
      await settle();
      expect(client.boundRequests, isEmpty);
      expect(pipeline.lastMatchedEpisodeId, 901);
    });

    test('preload miss preserves the formal remote budget', () async {
      item = online(26);
      client.emptyMatches = 1;
      client.missDelay = const Duration(milliseconds: 70);
      session.preloadStream(item, () => true);
      session.loadForCurrent(item, generation);
      await client.matching.future.timeout(const Duration(seconds: 2));
      expect(client.matchBudgets, hasLength(2));
      expect(
        client.matchBudgets.last!.inMilliseconds,
        inInclusiveRange(125, 150),
      );
    });

    test('empty speculative match is retried by formal stream load', () async {
      item = online(26);
      client.emptyMatches = 1;
      session.preloadStream(item, () => true);
      session.loadForCurrent(item, generation);
      await client.matching.future.timeout(const Duration(seconds: 2));
      await pumpEventQueue();
      expect(client.matches, 2);
      expect(pipeline.lastMatchedEpisodeId, 102);
    });

    test('late stream display metadata can rescue once', () async {
      item = online(26);
      client.emptyMatches = 3;
      session.loadForCurrent(item, generation);
      await settle();
      await settle();
      expect(client.matches, 2);
    });

    test(
      'manual cold timeout only retries the original endpoint and id',
      () async {
        await seed();
        client.recovery = Completer();
        session.loadForCurrent(item, generation);
        await Future<void>.delayed(const Duration(milliseconds: 230));
        client.coldStart.complete(true);
        await pumpEventQueue();
        expect(client.boundRequests, [(77, 'https://bound.example')]);
        expect(client.matches, 0);
        expect(pipeline.lastMatchedEpisodeId, 77);
        expect(cache.get(key)?.isManual, isTrue);
      },
    );

    test('turning comments back on reacquires a missing pool', () async {
      session.toggleDanmakuVisible();
      session.loadForCurrent(item, generation);
      await settle();
      expect(client.matches, 0);
      session.toggleDanmakuVisible();
      await client.matching.future.timeout(const Duration(seconds: 2));
      await pumpEventQueue();
      expect(client.matches, 1);
      expect(generation, 1);
    });

    test(
      'refresh distinguishes additions, current pool and fallback',
      () async {
        await seed();
        final added = await session.refreshCurrentDanmaku();
        expect(added.addedEffectiveCount, 20);
        expect(added.isLatest, isFalse);
        final current = await session.refreshCurrentDanmaku();
        expect(current.isLatest, isTrue);
        expect(current.lastUpdatedAt, isNotNull);
        client.empty = true;
        final failed = await session.refreshCurrentDanmaku();
        expect(failed.usedFallback, isTrue);
        expect(failed.failed, isTrue);
        expect(failed.isLatest, isFalse);
        expect(failed.lastUpdatedAt, current.lastUpdatedAt);
      },
    );

    for (final mode in ['empty', 'throw', '429']) {
      test(
        'bound failure $mode never switches or archives another pool',
        () async {
          await seed(manual: mode != '429');
          client.empty = mode == 'empty';
          client.fail = mode == 'throw';
          client.limited = mode == '429';
          session.loadForCurrent(item, generation);
          await settle();
          expect(client.boundCalls, 1);
          expect(client.matches, 0);
          expect(cache.get(key)?.episodeId, 77);
          expect(archive.writes, isEmpty);
          expect(pipeline.lastMatchedEpisodeId, isNull);
          expect(session.danmakuSearchPromptVersion, 0);
          expect(toasts, isNotEmpty);
        },
      );
    }

    for (final success in [true, false]) {
      test(
        'manual pick wins during cold-start recovery, success=$success',
        () async {
          client.recovery = Completer<DanmuMatchFetchResult?>();
          session.loadForCurrent(item, generation);
          await client.matching.future.timeout(const Duration(seconds: 3));
          expect(await bind(), isTrue);
          client.recovery!.complete(success ? client.result(999) : null);
          client.coldStart.complete(true);
          await pumpEventQueue();
          expect(pipeline.lastMatchedEpisodeId, 77);
          expect(cache.get(key)?.isManual, isTrue);
          expect(archive.writes, [key]);
          expect(cache.exportAllSeries().single.bangumiId, 91);
          expect(cache.exportAllSeries().single.isManual, isTrue);
          expect(session.danmakuSearchPromptVersion, 0);
        },
      );
    }

    test(
      'switching during offset sync drops stale binding and toast',
      () async {
        await session.setGlobalDanmakuOffsetMs(500);
        pipeline.offsetGate = Completer<void>();
        final pending = bind();
        await pipeline.offsetStarted.future.timeout(const Duration(seconds: 3));
        generation++;
        session.cancelLoad();
        pipeline.offsetGate!.complete();
        expect(await pending, isFalse);
        expect(cache.length, 0);
        expect(cache.seriesLength, 0);
        expect(toasts, isEmpty);
      },
    );

    test('switch clears the painted timeline before next metadata or HTTP', () async {
      session.loadForCurrent(item, generation);
      await settle();
      expect(pipeline.totalMergedCount, greaterThan(0));
      expect(pipeline.currentSources, isNotEmpty);
      final before = pipeline.timelineRevision;
      final old = pipeline.currentFence;
      generation++;
      session.cancelLoad();
      session.onMediaOpening();
      expect(pipeline.matchesFence(old), isFalse);
      // First frame of the next video may beat identity lookup and local load.
      expect(pipeline.mergedComments, isEmpty);
      expect(pipeline.timelineRevision, greaterThan(before));
      expect(pipeline.currentSources, isEmpty);
      expect(pipeline.currentDensityBuckets, isEmpty);
      expect(pipeline.lastMatchedEpisodeId, isNull);
      expect(cache.get(key)?.episodeId, 101);
      await pumpEventQueue();
      expect(pipeline.totalMergedCount, 0);
    });

    test('an empty manual response cannot bind the existing pool', () async {
      session.loadForCurrent(item, generation);
      await settle();
      client.empty = true;
      expect(await bind(), isFalse);
      expect(cache.get(key)?.isManual, isFalse);
      expect(pipeline.lastMatchedEpisodeId, 101);
      // The stub confirms only the current episode, with no series mapping.
      expect(cache.exportAllSeries(), isEmpty);
    });

    test('disabled sidecar is not woken on display info retry', () async {
      await pipeline.setSourceEnabled('danmu_api', false);
      session.loadForCurrent(item, generation);
      await settle();
      expect(client.ensures, 0);
      expect(client.matches, 0);
    });

    test(
      'fresh sparse primary gets a new supplement and preferred title',
      () async {
        session.loadForCurrent(item, generation);
        await settle();
        expect(client.supplements, 1);
        client.title = null;
        await session.refreshCurrentDanmaku(reconsiderSparsePool: true);
        await pumpEventQueue();
        expect(pipeline.lastMatchedEpisodeId, 102);
        expect(client.title, info.primaryTitle);
        expect(client.supplements, 2);
        expect(
          pipeline.currentSources.map((s) => s.sourceId),
          contains(VelaDanmakuPipeline.supplementalSourceId),
        );
      },
    );

    test(
      'explicit refresh retries a missing supplement on the same primary',
      () async {
        client.missingSupplement = true;
        session.loadForCurrent(item, generation);
        await settle();
        expect(client.supplements, 1);
        client.missingSupplement = false;
        await session.refreshCurrentDanmaku();
        await pumpEventQueue();
        expect(pipeline.lastMatchedEpisodeId, 101);
        expect(client.supplements, 2);
      },
    );

    test('explicit refresh stops on a bound endpoint rate limit', () async {
      await seed(manual: false);
      client.limited = true;
      await session.refreshCurrentDanmaku();
      expect(client.boundCalls, 1);
      expect(client.matches, 0);
      expect(archive.writes, isEmpty);
    });

    test(
      'duration becoming known rechecks sparse coverage exactly once',
      () async {
        client.poolSize = 300;
        session.loadForCurrent(item, generation);
        await settle();
        expect(client.supplements, 0);
        playback = const PlaybackState(
          status: PlaybackStatus.playing,
          duration: Duration(hours: 2),
        );
        session.onPlaybackSample(playback);
        session.onPlaybackSample(playback);
        await pumpEventQueue();
        expect(client.supplements, 1);
      },
    );
  });

  test('supplement depends on usable density and timeline coverage', () {
    const duration = Duration(minutes: 24);
    bool needs(List<DanmakuComment> pool) =>
        DanmakuSessionCoordinator.needsSupplement(pool, duration);
    expect(needs(_comments(19)), isTrue);
    expect(needs(_comments(400, openingOnly: true)), isTrue);
    expect(needs(_comments(400)), isFalse);
    expect(
      DanmakuSessionCoordinator.needsSupplement(
        _comments(400),
        const Duration(minutes: 120),
      ),
      isTrue,
    );
  });

  for (final cancel in [false, true]) {
    test(
      'movie without confirmed number displays first source before supplement, cancel=$cancel',
      () async {
        final temp = await Directory.systemTemp.createTemp('vela_session_b_');
        addTearDown(() => temp.delete(recursive: true));
        final pipeline = _SessionPipeline(temp.path);
        addTearDown(pipeline.dispose);
        final provider = LocalFileMediaSourceProvider(
          historyStore: LocalWatchHistoryStore(persistToDisk: false),
        );
        final item = provider.createLocalPlaybackItem(
          '${temp.path}/[Feibanyama] Gekijouban Overlord Sei Oukoku Hen [BDRip 2160p HEVC-10bit FLAC&AC3].mkv',
        );
        const title = '剧场版 OVERLORD 圣王国篇';
        const identity = MediaEpisodeIdentity(
          episodeKey: 'feature',
          series: MediaIdentity(canonicalId: 'feature', title: title),
          episodeIndex: 1,
        );
        final session = DanmakuSessionCoordinator(
          danmakuPipeline: pipeline,
          mediaProvider: provider,
          readSession: () => (
            generation: 1,
            item: item,
            identity: identity,
            playback: const PlaybackState(
              status: PlaybackStatus.playing,
              duration: Duration(minutes: 134),
            ),
            visible: true,
          ),
          readDisplayInfo: (_, _) => null,
          readInterpolatedPosition: () => Duration.zero,
          seekTo: (_) async {},
          publishToast: (_, {subtitle, kind = VelaToastKind.info}) {},
          onChanged: () {},
          persistToDisk: false,
        );
        addTearDown(session.dispose);
        session.attach();
        session.onMediaOpening();
        session.openManualDanmakuSearch();
        expect(session.suggestedSearchKeyword, title);
        session.loadForCurrent(item, 1);
        await pipeline.requested.future.timeout(const Duration(seconds: 3));
        expect(pipeline.queryEpisode, isNull);
        expect(pipeline.totalMergedCount, greaterThan(0));
        expect(pipeline.requests, 1);
        if (cancel) session.cancelLoad();
        pipeline.reply.complete(
          DanmuMatchFetchResult(
            label: 'reserve',
            episodeId: 102,
            comments: _comments(400),
            serverUrl: 'http://localhost',
            serverLabel: 'test',
          ),
        );
        await Future<void>.delayed(Duration.zero);
        final candidates = pipeline.currentSources.where(
          (s) => s.sourceId == VelaDanmakuPipeline.supplementalSourceId,
        );
        expect(candidates, hasLength(cancel ? 0 : 1));
        if (!cancel) expect(candidates.single.enabled, isFalse);
      },
    );
  }
}
