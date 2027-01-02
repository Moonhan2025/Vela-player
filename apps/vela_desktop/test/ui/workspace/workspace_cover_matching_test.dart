import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_poster_catalog.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/local_library/local_library.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/media/remote/common/remote_credentials.dart';
import 'package:vela_desktop/src/media/remote/emby/emby_media_source_adapter.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';

import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';

import '../../control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

Future<Uint8List> _encodeSolidPngBytes(
  int width,
  int height,
  ui.Color color,
) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(color, ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  try {
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    return Uint8List.fromList(
      png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
  } finally {
    image.dispose();
    picture.dispose();
  }
}

Uint8List _solidRgba(int width, int height, int r, int g, int b) {
  final out = Uint8List(width * height * 4);
  for (var i = 0; i < out.length; i += 4) {
    out[i] = r;
    out[i + 1] = g;
    out[i + 2] = b;
    out[i + 3] = 255;
  }
  return out;
}

final class _FakeFrameDecoder implements ThumbnailFrameDecoder {
  _FakeFrameDecoder({required this.framesBySecond});

  final Map<int, Uint8List?> framesBySecond;
  int openCalls = 0;

  @override
  bool get isOpen => false;

  @override
  Future<bool> open(String locator) async {
    openCalls++;
    return true;
  }

  @override
  Future<Uint8List?> decodeFrameAt(
    Duration position, {
    required int width,
    required int height,
    bool exact = true,
  }) async => framesBySecond[position.inSeconds];

  @override
  Future<void> close() async {}

  @override
  Future<void> dispose() async {}
}

final class _FakeBangumiSearchClient implements AbortableBangumiSearchClient {
  _FakeBangumiSearchClient(this.handler);

  final Future<List<BangumiSubjectCandidate>> Function(String cleanKeyword)
      handler;
  final List<String> queries = <String>[];

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(
    String cleanKeyword, {
    Future<void>? abortTrigger,
  }) async {
    queries.add(cleanKeyword);
    return handler(cleanKeyword);
  }
}

Future<void> _pumpUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for async condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late VelaDataDir dataDir;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('vela_ws_cover_');
    dataDir = VelaDataDir.resolve({'LOCALAPPDATA': tempRoot.path});
  });

  tearDown(() async {
    if (tempRoot.existsSync()) {
      await tempRoot.delete(recursive: true);
    }
  });

  Future<({
    SqliteLibraryRepository repo,
    LocalWatchHistoryStore historyStore,
    RecentThumbCache thumbCache,
    VelaPlayerController controller,
    WorkspaceShellCoordinator shell,
  })> createHarness({
    required _FakeBangumiSearchClient searchClient,
    required http.Client coverHttpClient,
    ThumbnailFrameDecoder? frameDecoder,
    MemoryCredentialStore? credentialStore,
    RemoteAdapterFactory? remoteAdapterFactory,
    bool allowRemoteCoverFetch = true,
    bool allowFrameExtraction = false,
  }) async {
    final repo = await SqliteLibraryRepository.open(dataDir);
    final historyStore = LocalWatchHistoryStore(
      stateFilePath: dataDir.child('vela_state.json'),
      repository: repo,
    );
    final thumbCache = RecentThumbCache(
      dataDir: dataDir,
      coverClient: coverHttpClient,
    );
    final matcher = BangumiTitleMatcher(
      client: searchClient,
      overrideStore: historyStore,
      manualBindingStore: historyStore,
      minRequestInterval: Duration.zero,
    );
    final controller = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: ControlCenterFakePlayerBackend(),
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: historyStore,
      settingsStore: AppSettingsStore(persistToDisk: false),
      bangumiSearchClient: searchClient,
      titleMatcher: matcher,
      catalogRepository: repo,
      credentialStore: credentialStore ?? MemoryCredentialStore(),
      dataDir: dataDir,
      thumbCache: thumbCache,
      remoteAdapterFactory: remoteAdapterFactory,
    );
    if (frameDecoder != null) {
      // Ensure cover resolver uses our fake frame decoder while retaining
      // WorkspaceLibraryCoordinator's authenticated remote cover fetcher.
      final customResolver = LibraryCoverResolver(
        thumbCache: thumbCache,
        frameDecoder: frameDecoder,
        heroFrameCache: RecentThumbCache(dataDir: dataDir, maxImageDimension: 960),
        remoteCoverFetcher: controller.workspaceLibrary.fetchRemoteCover,
      );
      controller.workspaceLibrary.overrideCoverResolverForTesting(customResolver);
    }
    final appearance = AppearanceStore(
      file: File(dataDir.child('appearance.json')),
    );
    final shell = WorkspaceShellCoordinator(
      controller: controller,
      appearanceStore: appearance,
      allowRemoteCoverFetch: allowRemoteCoverFetch,
      allowFrameExtraction: allowFrameExtraction,
    );
    shell.attach();
    return (
      repo: repo,
      historyStore: historyStore,
      thumbCache: thumbCache,
      controller: controller,
      shell: shell,
    );
  }

  test('series titles, seasons and animation movie types follow catalog evidence', () async {
    final h = await createHarness(searchClient: _FakeBangumiSearchClient((_) async => []),
      coverHttpClient: MockClient((_) async => http.Response('', 404)), allowRemoteCoverFetch: false);
    addTearDown(() async { h.shell.dispose(); h.controller.dispose(); await h.repo.close(); });
    final now = DateTime.utc(2026);
    await h.repo.m4Transaction((tx) async {
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'local', displayName: 'local',
        kind: MediaSourceKind.localFile, baseUri: Uri.directory(tempRoot.path)));
      for (final (id, title, path) in [
        ('multi','远航 第二季','远航/第一季'),
        ('spin','远航 黎明','远航/剧场版'),
        ('film','飞行','飞行'),
        ('only','飞行 第二季','飞行/第二季'),
      ]) {
        await tx.putSeries(LibrarySeriesRecord(canonicalId: id, displayTitle: title, createdAt: now, updatedAt: now));
        for (final season in id == 'multi' ? [1,2,3] : [id == 'only' ? 2 : 0]) {
          final key = season == 0 ? 'movie-$id' : 's0${season}e01';
          await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: id, episodeKey: key,
            title: title, episodeNumber: season == 0 ? null : 1, seasonNumber: season == 0 ? null : season, updatedAt: now));
          await tx.putSourceItem(SourceItemRef(endpointId: 'local', providerItemId: '$id-$key',
            kind: MediaSourceKind.localFile, seriesCanonicalId: id, episodeKey: key,
            locator: '${tempRoot.path}/动漫/$path/$key.mkv'));
        }
      }
    });
    await h.shell.refresh();
    final cards = {for(final card in h.shell.libraryItems) card.canonicalId: card};
    expect(cards['multi']!.title, '远航');
    expect(cards['multi']!.librarySubtitle, '共 3 季 · 3 集');
    expect(cards['spin']!.librarySubtitle, '剧场版');
    expect(cards['film']!.librarySubtitle, '动画电影');
    expect(cards['only']!.title, '飞行 第二季');
    expect(cards['only']!.librarySubtitle, '共 1 集');
    final key = LogicalEpisodeKey('multi', 's02e01');
    final library = h.controller.workspaceLibrary;
    await library.recordOpened(key, now);
    await _pumpUntil(() => h.shell.continueItems.isNotEmpty);
    expect(h.shell.continueItems.single.action.episode?.episodeKey, 's02e01');
    expect((await h.shell.historyRows()).single.detail, '第 2 季 · 第 1 集');
    await h.repo.catalogTransaction((tx) => tx.commitProgress(ProgressCommit(
      episode: key, positionMs: 41000, durationMs: 1200000, watchedMs: 41000,
      revision: 1, updatedAt: now)));
    library.progressCommitted(key);
    await _pumpUntil(() => h.shell.continueItems.isNotEmpty);
    expect(h.shell.continueItems.single.action.episode?.episodeKey, 's02e01');
    expect(h.shell.heroItems.first.seriesCanonicalId, 'multi');
    await library.recordOpened(LogicalEpisodeKey('multi','s03e01'), now.add(const Duration(seconds: 1)));
    final history = await h.shell.historyRows();
    expect(history.map((e) => e.detail), ['第 3 季 · 第 1 集','第 2 季 · 第 1 集']);
    await _pumpUntil(() => h.shell.continueItems.single.action.episode?.episodeKey == 's03e01');
    expect((await library.resolveSeriesAction('multi')).episode?.episodeKey, 's03e01');
    await library.recordOpened(LogicalEpisodeKey('film','movie-film'), now.add(const Duration(seconds: 2)));
    await _pumpUntil(() => h.shell.heroItems.first.seriesCanonicalId == 'film');
    expect(h.shell.continueItems.first.seriesCanonicalId, 'film');
    await h.shell.refresh();
    expect(h.shell.continueItems.first.seriesCanonicalId, 'film');
    expect((await library.resolveSeriesAction('film')).showInContinueWatching, isTrue);
  });

  test('same-season chapter siblings only merge on complete official evidence', () async {
    const title = '奇幻故事';
    final h = await createHarness(searchClient: _FakeBangumiSearchClient((q) async =>
        q == title ? const [BangumiSubjectCandidate(id: 987, name: 'Saga Season 2',
          nameCn: '奇幻故事 第二季')] : []),
        coverHttpClient: MockClient((_) async => http.Response('', 404)));
    addTearDown(() async {
      h.shell.dispose();
      h.controller.dispose();
      await h.repo.close();
    });
    var offline = true;
    h.controller.workspaceLibrary.episodeLookupOverride = (id) async {
      if (offline) throw const HttpException('unavailable');
      return {
        1: '开端 一', 2: '开端 二', 3: '转折 一', 4: '转折 二', 5: '结局 一', 6: '结局 二',
      };
    };
    final now = DateTime.utc(2026);
    await h.repo.m4Transaction((tx) async {
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'local', displayName: 'local',
        kind: MediaSourceKind.localFile, protocol: MediaSourceProtocol.localDirectory,
        baseUri: Uri.directory(tempRoot.path)));
      for (final (index, chapter) in ['开端', '转折', '结局'].indexed) {
        final id = 'local_series_$index';
        await tx.putSeries(LibrarySeriesRecord(canonicalId: id, displayTitle: '开端.$chapter',
            createdAt: now, updatedAt: now));
        for (final n in [1, 2]) {
          final key = 's01e0$n';
          await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: id, episodeKey: key,
            title: '$chapter $n', episodeNumber: n, seasonNumber: 1,
            lastPositionMs: (index + 1) * 100, durationMs: 5000, updatedAt: now));
          await tx.putSourceItem(SourceItemRef(endpointId: 'local', providerItemId: '$id-$n',
            kind: MediaSourceKind.localFile, seriesCanonicalId: id, episodeKey: key,
            locator: '${tempRoot.path}/$title/开端.$chapter/[Team] Story 0$n [BD].mkv'));
        }
      }
    });
    await h.shell.refresh();
    await _pumpUntil(() => !h.shell.hasPendingMedia);
    expect(h.shell.libraryItems, hasLength(3));
    offline = false;
    await h.shell.refresh();
    await _pumpUntil(() => !h.shell.hasPendingMedia);
    expect(h.shell.libraryItems, hasLength(1));
    final episodes = await h.repo.readM4Snapshot((v) => v.allEpisodes());
    expect(episodes.map((e) => e.episodeKey), unorderedEquals(
      [for (var n = 1; n <= 6; n++) 's02e0$n']));
    expect(episodes.map((e) => e.lastPositionMs), unorderedEquals([100,100,200,200,300,300]));
  });

  test('later cour uses sort ranges and single movie uses release subtitle', () async {
    final h = await createHarness(searchClient: _FakeBangumiSearchClient((q) async =>
        q.contains('Story') ? const [
          BangumiSubjectCandidate(id: 41, name: 'Story', nameCn: '故事 第四季'),
          BangumiSubjectCandidate(id: 42, name: 'Story Part 2', nameCn: '故事 第四季 第2部分'),
          BangumiSubjectCandidate(id: 43, name: 'Story Part 3', nameCn: '故事 第四季 第3部分'),
        ] : const [BangumiSubjectCandidate(id: 44, name: 'Movie', nameCn: '电影 奇妙故事！新开始')]),
        coverHttpClient: MockClient((_) async => http.Response('', 404)));
    addTearDown(() async {
      h.shell.dispose();
      h.controller.dispose();
      await h.repo.close();
    });
    h.controller.workspaceLibrary.episodeLookupOverride = (id) async =>
      {for (int n = 1; n <= 12; n++) (id - 41) * 12 + n: 'ep'};
    final now = DateTime.utc(2026);
    await h.repo.m4Transaction((tx) async {
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'local', displayName: 'local',
          kind: MediaSourceKind.localFile, baseUri: Uri.directory(tempRoot.path)));
      for (final id in ['series','movie']) {
        await tx.putSeries(LibrarySeriesRecord(canonicalId: id,
            displayTitle: id == 'series' ? '故事' : 'Magic Adventure Movie',
            createdAt: now, updatedAt: now));
        for (final n in id == 'series' ? [25,26] : [1]) {
          final key = id == 'series' ? 's04e$n' : 'ep_movie';
          final file = id == 'series' ? '故事/第四季/下半部分/Story $n.mkv' :
              '奇妙故事/剧场版/新开始/[Release]/Magic Adventure Movie.mkv';
          await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: id, episodeKey: key,
              seasonNumber: id == 'series' ? 4 : null, title: key, updatedAt: now));
          await tx.putSourceItem(SourceItemRef(endpointId: 'local', providerItemId: key,
              kind: MediaSourceKind.localFile, seriesCanonicalId: id, episodeKey: key,
              locator: '${tempRoot.path}/$file'));
        }
      }
    });
    await h.shell.refresh();
    await _pumpUntil(() => !h.shell.hasPendingMedia);
    final rows = await h.repo.readM4Snapshot((v) => v.series());
    expect(rows.map((e) => e.externalIds['bangumi']), unorderedEquals(['43','44']));
  });

  test('legacy common poster upgrades to unscaled original without an episode frame', () async {
    const url = 'https://lain.bgm.tv/r/400/pic/cover/l/ab/cd/47_pic.jpg';
    final bytes = await _encodeSolidPngBytes(849, 1199, const ui.Color(0xff005588));
    final decoder = _FakeFrameDecoder(framesBySecond: {});
    final h = await createHarness(searchClient: _FakeBangumiSearchClient((_) async => []),
      coverHttpClient: MockClient((req) async {
        expect(req.url.path, '/pic/cover/l/ab/cd/47_pic.jpg');
        return http.Response.bytes(bytes, 200, headers: {'content-type': 'image/jpeg'});
      }), frameDecoder: decoder, allowFrameExtraction: true);
    addTearDown(() async {
      h.shell.dispose();
      h.controller.dispose();
      await h.repo.close();
    });
    final now = DateTime.utc(2026);
    await h.repo.m4Transaction((tx) async {
      await tx.putSeries(LibrarySeriesRecord(canonicalId: 'series',
        displayTitle: 'Example', coverUri: url, externalIds: {'bangumi':'47'},
        createdAt: now, updatedAt: now));
    });
    await h.shell.refresh();
    await _pumpUntil(() => !h.shell.hasPendingMedia);
    final hero = h.shell.heroItems.single;
    expect(hero.highResPosterFile, isNotNull);
    expect(await hero.highResPosterFile!.readAsBytes(), bytes);
    expect(hero.switcherThumbFile, hero.highResPosterFile);
    expect(decoder.openCalls, 0);
  });

  test('numbered films use the first poster without sharing a subject ID', () async {
    final h = await createHarness(searchClient: _FakeBangumiSearchClient((q) async =>
        q == '系列电影' ? [for (final (n, name) in ['Ⅰ','Ⅱ','Ⅲ'].indexed)
        BangumiSubjectCandidate(id: n+1, name: 'Film Part ${n+1}',
          nameCn: '系列电影〈$name 旅途〉', episodeCount: 1,
          coverUrl: 'https://images.example/${n+1}.jpg')] : []),
        coverHttpClient: MockClient((_) async => http.Response('', 404)));
    addTearDown(() async {
      h.shell.dispose();
      h.controller.dispose();
      await h.repo.close();
    });
    final now = DateTime.utc(2026);
    await h.repo.m4Transaction((tx) async {
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'local', displayName: 'local',
        kind: MediaSourceKind.localFile, baseUri: Uri.directory(tempRoot.path)));
      await tx.putSeries(LibrarySeriesRecord(canonicalId: 'films',
        displayTitle: '系列电影', createdAt: now, updatedAt: now));
      for (final n in [1,2,3]) {
        await tx.putSourceItem(SourceItemRef(endpointId: 'local', providerItemId: 'movie$n',
          kind: MediaSourceKind.localFile, seriesCanonicalId: 'films', episodeKey: 's01e0$n',
          locator: '${tempRoot.path}/系列电影/Adventure 0$n.mkv'));
      }
    });
    await h.shell.refresh();
    await _pumpUntil(() => !h.shell.hasPendingMedia);
    final row = await h.repo.readM4Snapshot((v) async => (await v.series()).single);
    expect(row.externalIds['bangumi'], isNull);
    expect(row.coverUri, 'https://images.example/1.jpg');
    expect(row.displayTitle, '系列电影');
  });

  test('an unqualified franchise search cannot replace a distinctive release', () async {
    final h = await createHarness(searchClient: _FakeBangumiSearchClient((q) async =>
        q == 'Mobile Suit Gundam GQuuuuuuX' ? const [
          BangumiSubjectCandidate(id: 2, name: 'Mobile Suit Gundam GQuuuuuuX',
              nameCn: '机动战士高达 GQuuuuuuX')] : const [
          BangumiSubjectCandidate(id: 1, name: 'Mobile Suit Gundam', nameCn: '机动战士高达')]),
      coverHttpClient: MockClient((_) async => http.Response('', 404)));
    addTearDown(() async {
      h.shell.dispose();
      h.controller.dispose();
      await h.repo.close();
    });
    final now = DateTime.utc(2026);
    await h.repo.m4Transaction((tx) async {
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'disk',
          displayName: 'local', kind: MediaSourceKind.localFile, baseUri: Uri.directory(tempRoot.path)));
      await tx.putSeries(LibrarySeriesRecord(canonicalId: 'g', displayTitle: '机动战士高达 GQuuuuuuX',
        createdAt: now, updatedAt: now));
      await tx.putSourceItem(SourceItemRef(endpointId: 'disk', providerItemId: 'release',
          seriesCanonicalId: 'g', episodeKey: 's01e01', kind: MediaSourceKind.localFile,
          locator: '${tempRoot.path}/机动战士高达 GQuuuuuuX/Mobile Suit Gundam GQuuuuuuX - 01.mkv'));
    });
    await h.shell.refresh();
    await _pumpUntil(() => !h.shell.hasPendingMedia);
    final row = await h.repo.readM4Snapshot((v) async => (await v.series()).single);
    expect(row.externalIds['bangumi'], '2');
  });

  test('post-frame repair replaces stale IDs, never uses a short folder as a probe', () async {
    final search = _FakeBangumiSearchClient((_) async => const [
      BangumiSubjectCandidate(id: 1, name: 'R-1', nameCn: 'Wrong'),
      BangumiSubjectCandidate(id: 2, name: 'Example Story', nameCn: '故事'),
      BangumiSubjectCandidate(id: 3, name: 'Example Story Part 2', nameCn: '故事 第2部分',
          aliases: ['Another Alias']),
    ]);
    final h = await createHarness(searchClient: search,
        coverHttpClient: MockClient((_) async => http.Response('', 404)));
    addTearDown(() async {
      h.shell.dispose();
      h.controller.dispose();
      await h.repo.close();
    });
    final now = DateTime.utc(2026);
    await h.repo.m4Transaction((tx) async {
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'local', displayName: 'local',
          kind: MediaSourceKind.localFile, protocol: MediaSourceProtocol.localDirectory,
          baseUri: Uri.directory(tempRoot.path)));
      for (final i in [1, 2]) {
        final id = 'stale$i';
        await tx.putSeries(LibrarySeriesRecord(canonicalId: id, displayTitle: 'R-1',
            createdAt: now, updatedAt: now, externalIds: {'bangumi': '1'}));
        await tx.putSourceItem(SourceItemRef(endpointId: 'local', providerItemId: id,
            kind: MediaSourceKind.localFile, seriesCanonicalId: id, episodeKey: 'ep_$id',
            locator: p.join(tempRoot.path, 'Series', '第二部分', 'Example Story 0$i.mkv')));
      }
    });
    h.shell.scheduleInitialSync();
    await _pumpUntil(() => h.shell.libraryItems.length == 1 && !h.shell.hasPendingMedia);
    expect(search.queries, isNot(contains('R-1')));
    expect(h.shell.libraryItems.single.title, '故事 第2部分');
    await h.shell.refresh();
    expect(h.shell.libraryItems.single.matchesQuery('another alias'), isTrue);
    await h.repo.readM4Snapshot((v) async {
      expect((await v.querySeries(LibrarySeriesQuery(search: 'Another Alias'))).items, hasLength(1));
    });
  });

  test('scanned unplayed TV episode uses only fixed catalog and public subject ID when offline', () async {
    final search = _FakeBangumiSearchClient((_) async => throw const HttpException('offline'));
    final image = await _encodeSolidPngBytes(400, 600, const ui.Color(0xff005588));
    final catalog = utf8.encode('{"items":[{"title":"Chobits","type":"tv","sites":[{"site":"bangumi","id":"12"}]}]}');
    final routes = <String>[];
    final h = await createHarness(searchClient: search, coverHttpClient: MockClient((r) async {
      routes.add(r.url.toString());
      expect(r.followRedirects, isFalse);
      if (r.url.host == 'cdn.jsdelivr.net') return http.Response.bytes(catalog, 200);
      if (r.url.host == 'bangumi.tv') {
        return http.Response('<a href="/subject/12" property="v:itemreviewed">Chobits</a>'
            '<a href="//lain.bgm.tv/pic/cover/l/c2/0a/12_a.jpg">', 200);
      }
      return http.Response.bytes(image, 200, headers: {'content-type': 'image/jpeg'});
    }));
    addTearDown(() async {
      h.shell.dispose();
      h.controller.dispose();
      await h.repo.close();
    });
    h.thumbCache.overridePosterCatalog(BangumiPosterCatalog.fixture(sha256.convert(catalog).toString()));
    final now = DateTime.utc(2026);
    final path = p.join(tempRoot.path, 'private', 'Chobits EP01.mkv');
    await h.repo.catalogTransaction((tx) async {
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'local', displayName: 'local',
          kind: MediaSourceKind.localFile, protocol: MediaSourceProtocol.localDirectory,
          baseUri: Uri.directory(tempRoot.path)));
      await tx.putSeries(LibrarySeriesRecord(canonicalId: 'chobits', displayTitle: 'Chobits',
          createdAt: now, updatedAt: now));
      await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: 'chobits', episodeKey: 's01e01',
          seasonNumber: 1, episodeNumber: 1, title: 'Chobits', lastPositionMs: 0,
          durationMs: 1440000, updatedAt: now));
      await tx.putSourceItem(SourceItemRef(endpointId: 'local', providerItemId: 'one',
          kind: MediaSourceKind.localFile, locator: path, seriesCanonicalId: 'chobits',
          episodeKey: 's01e01'));
    });
    await h.shell.refresh();
    h.shell.markSeriesVisible(['chobits']);
    await _pumpUntil(() => !h.shell.hasPendingMedia);
    expect(routes, [
      'https://cdn.jsdelivr.net/npm/bangumi-data@0.3.240/dist/data.json',
      'https://bangumi.tv/subject/12',
      'https://lain.bgm.tv/pic/cover/l/c2/0a/12_a.jpg',
    ]);
    expect(h.shell.libraryItems.single.posterFile, isNotNull);
    expect(h.historyStore.entries, isEmpty);
    final row = await h.repo.readM4Snapshot((v) async => (await v.series()).single);
    expect(row.externalIds['bangumi'], isNull);
    expect(row.coverUri, isNull);
  });

  test('offline Bangumi search shows same-episode art without writing subject metadata', () async {
    final search = _FakeBangumiSearchClient((_) async => throw const HttpException('offline'));
    final bytes = await _encodeSolidPngBytes(400, 600, const ui.Color(0xff005588));
    const url = 'https://assets.anixplayer.net/image/poster/medium/3-00000000000000000000000000000000.jpg';
    final h = await createHarness(searchClient: search, coverHttpClient: MockClient((r) async {
      expect(r.url.toString(), url);
      return http.Response.bytes(bytes, 200, headers: {'content-type': 'image/jpeg'});
    }));
    addTearDown(() async {
      h.shell.dispose();
      h.controller.dispose();
      await h.repo.close();
    });
    final now = DateTime.utc(2026);
    final path = p.join(tempRoot.path, 'S2', 'Unknown Show 01.mkv');
    await h.repo.catalogTransaction((tx) async {
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'local', displayName: 'local',
          kind: MediaSourceKind.localFile, protocol: MediaSourceProtocol.localDirectory,
          baseUri: Uri.directory(tempRoot.path)));
      await tx.putSeries(LibrarySeriesRecord(canonicalId: 'blue', displayTitle: '碧蓝之海',
          createdAt: now, updatedAt: now));
      await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: 'blue', episodeKey: 's02e01',
          seasonNumber: 2, episodeNumber: 1, title: 'Unknown Show', lastPositionMs: 90000,
          durationMs: 1440000, lastWatchedAt: now, updatedAt: now));
      await tx.putSourceItem(SourceItemRef(endpointId: 'local', providerItemId: 'one',
          kind: MediaSourceKind.localFile, locator: path, seriesCanonicalId: 'blue',
          episodeKey: 's02e01'));
    });
    await h.historyStore.upsert(RecentWatchEntry(locator: path, displayTitle: 'Unknown Show',
        episodeKey: 's02e01', lastPosition: const Duration(seconds: 90),
        duration: const Duration(minutes: 24), lastOpenedAt: now,
        seriesKey: 'blue'));
    await h.shell.refresh();
    h.shell.markSeriesVisible(['blue']);
    await _pumpUntil(() => !h.shell.hasPendingMedia);
    expect(search.queries, isNotEmpty);
    expect(h.shell.libraryItems.single.posterFile, isNull);
    h.thumbCache.rememberMatchedPoster(h.historyStore.findByLocator(path)!, url);
    h.shell.resumeHomeMedia();
    await _pumpUntil(() => !h.shell.hasPendingMedia);
    expect(h.shell.libraryItems.single.posterFile, isNotNull);
    final row = await h.repo.readM4Snapshot((v) async => (await v.series()).single);
    expect(row.externalIds['bangumi'], isNull);
    expect(row.coverUri, isNull);
  });

  test('W4 series fallback retains episode season and skips old warning thumbnail', () async {
    final search = _FakeBangumiSearchClient((kw) async => kw == '碧蓝之海' ? const [
      BangumiSubjectCandidate(id: 235130, name: 'ぐらんぶる', nameCn: '碧蓝之海'),
      BangumiSubjectCandidate(id: 515880, name: 'ぐらんぶる Season 2', nameCn: '碧蓝之海 第二季'),
    ] : []);
    final h = await createHarness(searchClient: search,
        coverHttpClient: MockClient((_) async => http.Response('', 404)));
    addTearDown(() async {
      h.shell.dispose();
      h.controller.dispose();
      await h.repo.close();
    });
    final now = DateTime.utc(2026);
    final key = deriveThumbnailCacheKey('old-warning');
    final warning = _solidRgba(320, 180, 0, 0, 0)..fillRange(320 * 80 * 4, 320 * 99 * 4, 255);
    expect(await h.thumbCache.storeRgba(key, warning, 320, 180), isNotNull);
    final path = p.join(tempRoot.path, 'S2', 'Unknown Show 01.mkv');
    await h.repo.catalogTransaction((tx) async {
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'local', displayName: 'local',
          kind: MediaSourceKind.localFile, protocol: MediaSourceProtocol.localDirectory,
          baseUri: Uri.directory(tempRoot.path)));
      await tx.putSeries(LibrarySeriesRecord(canonicalId: 'blue', displayTitle: '碧蓝之海',
          createdAt: now, updatedAt: now));
      await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: 'blue', episodeKey: 's02e01',
          seasonNumber: 2, episodeNumber: 1, title: 'Unknown Show', lastPositionMs: 90000,
          durationMs: 1440000, lastWatchedAt: now, updatedAt: now));
      await tx.putSourceItem(SourceItemRef(endpointId: 'local', providerItemId: 'one',
          kind: MediaSourceKind.localFile, locator: path, seriesCanonicalId: 'blue',
          episodeKey: 's02e01'));
    });
    await h.historyStore.upsert(RecentWatchEntry(locator: path, displayTitle: 'Unknown Show',
        episodeKey: 's02e01', lastPosition: const Duration(seconds: 90),
        duration: const Duration(minutes: 24), lastOpenedAt: now,
        thumbnailKey: key, seriesKey: 'blue'));
    await h.shell.refresh();
    h.shell.markSeriesVisible(['blue']);
    await _pumpUntil(() => !h.shell.hasPendingMedia);
    final row = await h.repo.readM4Snapshot((v) async => (await v.series()).single);
    expect(row.externalIds['bangumi'], '515880', reason: search.queries.toString());
    expect(h.shell.continueItems.single.thumbnailFile, isNull);
  });

  test('recent opens cannot displace the recent additions shelf from poster loading', () async {
    final h = await createHarness(
      searchClient: _FakeBangumiSearchClient((_) async => []),
      coverHttpClient: MockClient((_) async => http.Response('', 404)),
      allowRemoteCoverFetch: false,
    );
    addTearDown(() async { h.shell.dispose(); h.controller.dispose(); await h.repo.close(); });
    final now = DateTime.utc(2026);
    final poster = File(p.join(tempRoot.path, 'new.png'));
    await poster.writeAsBytes(await _encodeSolidPngBytes(120, 180, const ui.Color(0xff2299aa)));
    await h.repo.m4Transaction((tx) async {
      for (var i = 0; i < 15; i++) {
        await tx.putSeries(LibrarySeriesRecord(
          canonicalId: 'show$i', displayTitle: 'Show $i',
          createdAt: now.add(Duration(minutes: i)), updatedAt: now, coverUri: poster.path,
        ));
        await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: 'show$i', episodeKey: 'ep-1',
            title: 'Episode', episodeNumber: 1, updatedAt: now));
      }
    });
    for (var i = 0; i < 14; i++) {
      await h.controller.workspaceLibrary.recordOpened(
          LogicalEpisodeKey('show$i', 'ep-1'), now.add(Duration(hours: i + 1)));
    }
    await h.shell.refresh();
    await _pumpUntil(() => !h.shell.hasPendingMedia);
    expect(h.shell.libraryItems.last.canonicalId, 'show14');
    expect(h.shell.libraryItems.last.posterFile?.path, poster.path);
  });

  test('portrait and wide art outrank newer placeholders with distinct previews', () async {
    final h = await createHarness(
      searchClient: _FakeBangumiSearchClient((_) async => []),
      coverHttpClient: MockClient((_) async => http.Response('', 404)),
      allowRemoteCoverFetch: false,
    );
    addTearDown(() async {
      h.shell.dispose();
      h.controller.dispose();
      await h.repo.close();
    });
    final now = DateTime.utc(2026, 10, 1);
    final covers = <File>[];
    for (final size in [(720, 400), (480, 720), (320, 180), (320, 180)]) {
      final file = File(p.join(tempRoot.path, 'cover${covers.length}.png'));
      await file.writeAsBytes(await _encodeSolidPngBytes(
        size.$1, size.$2, const ui.Color(0xff0088cc),
      ));
      covers.add(file);
    }
    await h.repo.m4Transaction((tx) async {
      for (var i = 0; i < 5; i++) {
        await tx.putSeries(LibrarySeriesRecord(
          canonicalId: 'art$i', displayTitle: 'Art $i',
          createdAt: now.add(Duration(days: i)), updatedAt: now,
          coverUri: covers[i == 4 ? 2 : i].path,
        ));
      }
    });
    await h.shell.refresh();
    await _pumpUntil(() => h.shell.libraryItems.every((item) => item.posterFile != null));
    final heroes = h.shell.heroItems;
    expect(heroes.map((e) => e.seriesCanonicalId), ['art0', 'art1', 'art4', 'art3']);
    expect(heroes.first.officialLandscapeBackdropFile?.path, covers.first.path);
    expect(heroes[1].highResPosterFile?.path, covers[1].path);
    expect(heroes[2].landscapeBackdropFile, isNull);
    expect(heroes.map((e) => e.switcherThumbFile?.path),
        [covers[0].path, covers[1].path, covers[2].path, covers[3].path]);
    await h.repo.m4Transaction((tx) async {
      await tx.putEndpoint(MediaSourceEndpoint(
        endpointId: 'local', displayName: 'Local', kind: MediaSourceKind.localFile,
        baseUri: Uri.directory(tempRoot.path),
      ));
      await tx.putEpisode(LibraryEpisodeRecord(
        seriesCanonicalId: 'art3', episodeKey: 's01e01', title: 'Episode',
        episodeNumber: 1, durationMs: 1440000, lastPositionMs: 360000,
        lastWatchedAt: now, updatedAt: now,
      ));
      for (final name in ['A', 'B']) {
        await tx.putSourceItem(SourceItemRef(
          endpointId: 'local', providerItemId: name, kind: MediaSourceKind.localFile,
          seriesCanonicalId: 'art3', episodeKey: 's01e01',
          locator: p.join(tempRoot.path, name, 'episode.mkv'),
        ));
      }
    });
    await h.shell.refresh();
    expect(h.shell.continueItems.first.seriesCanonicalId, 'art3');
    expect(h.shell.heroItems.first.seriesCanonicalId, 'art3');
    await h.shell.openSeriesDrawer('art3');
    final labels = h.shell.drawerModel!.episodes.single.sources.map((s) => s.summaryLabel);
    expect(labels.toSet(), hasLength(2));
    expect(labels.join(), isNot(contains(tempRoot.path)));
    await _pumpUntil(() => !h.shell.hasPendingMedia);
  });

  test('only exposed series are matched and a new session skips the persisted miss', () async {
    Future<void> session(bool initial) async {
      final search = _FakeBangumiSearchClient((_) async => []);
      final h = await createHarness(
        searchClient: search,
        coverHttpClient: MockClient((_) async => http.Response('', 404)),
      );
      try {
        h.shell.selectTab(WorkspaceTab.library);
        if (initial) {
          final now = DateTime.utc(2026);
          await h.repo.m4Transaction((tx) async {
            for (var i = 0; i < 20; i++) {
              await tx.putSeries(LibrarySeriesRecord(
                canonicalId: 'id$i', displayTitle: 'UnknownShow$i',
                createdAt: now, updatedAt: now,
              ));
            }
          });
        }
        await h.shell.refresh();
        expect(search.queries, isEmpty);
        h.shell.markSeriesVisible(['id4', 'id4']);
        await _pumpUntil(() => !h.shell.hasPendingMedia);
        expect(search.queries, initial ? ['UnknownShow4'] : isEmpty);
        if (!initial) {
          await h.shell.resetAutoMatchedMetadata();
          h.shell.markSeriesVisible(['id4']);
          await _pumpUntil(() => !h.shell.hasPendingMedia);
          expect(search.queries, ['UnknownShow4']);
        }
      } finally {
        h.shell.dispose();
        h.controller.dispose();
        await h.repo.close();
      }
    }
    await session(true);
    await session(false);
  });

  test(
    'backfills Bangumi poster for local scan series with null coverUri without overwriting progress or preferences, and uses a frame only in cinema mode',
    () async {
      const bangumiPosterUrl = 'https://lain.bgm.tv/pic/cover/c/frieren_400600.jpg';
      final posterBytes = await _encodeSolidPngBytes(
        480,
        720,
        const ui.Color(0xFFE05288),
      );
      final videoFile = File(p.join(tempRoot.path, 'Frieren', 'Frieren - 01.mkv'));
      await videoFile.parent.create(recursive: true);
      await videoFile.writeAsString('stub-video');

      final searchClient = _FakeBangumiSearchClient((kw) async {
        if (kw.contains('芙莉莲') || kw.toLowerCase().contains('frieren')) {
          return const [
            BangumiSubjectCandidate(
              id: 400600,
              name: '葬送のフリーレン',
              nameCn: '葬送的芙莉莲',
              aliases: ['Frieren'],
              coverUrl: bangumiPosterUrl,
            ),
          ];
        }
        return const [];
      });

      final coverClient = MockClient((req) async {
        if (req.url.toString() == bangumiPosterUrl) {
          return http.Response.bytes(posterBytes, 200, headers: {'content-type': 'image/jpeg'});
        }
        return http.Response('not found', 404);
      });

      final frameDecoder = _FakeFrameDecoder(
        framesBySecond: {
          6 * 60: _solidRgba(960, 540, 90, 160, 220)
            ..setAll(960 * 270 * 4, _solidRgba(960, 270, 20, 30, 50)),
        },
      );

      final h = await createHarness(
        searchClient: searchClient,
        coverHttpClient: coverClient,
        frameDecoder: frameDecoder,
        allowRemoteCoverFetch: true,
        allowFrameExtraction: true,
      );
      addTearDown(() async {
        h.shell.dispose();
        h.controller.dispose();
        await h.repo.close();
      });

      await h.shell.appearanceStore.setHomeLayoutMode(HomeLayoutMode.cinemaFocus);
      final now = DateTime.utc(2026, 12, 10, 8);
      await h.repo.catalogTransaction((tx) async {
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'local-1',
            kind: MediaSourceKind.localFile,
            protocol: MediaSourceProtocol.localDirectory,
            displayName: 'Anime Disk',
            baseUri: Uri.directory(tempRoot.path),
          ),
        );
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: 'local:frieren',
            displayTitle: 'Frieren',
            coverUri: null,
            createdAt: now,
            updatedAt: now,
          ),
        );
        await tx.putEpisode(
          LibraryEpisodeRecord(
            seriesCanonicalId: 'local:frieren',
            episodeKey: 'ep-01',
            title: '冒険の終わり',
            episodeNumber: 1,
            lastPositionMs: 360000,
            durationMs: 1440000,
            watchedMs: 150000,
            lastWatchedAt: now,
            revision: 2,
            updatedAt: now,
          ),
        );
        await tx.putSourceItem(
          SourceItemRef(
            endpointId: 'local-1',
            providerItemId: 'item-1',
            kind: MediaSourceKind.localFile,
            locator: videoFile.path,
            seriesCanonicalId: 'local:frieren',
            episodeKey: 'ep-01',
          ),
        );
        await tx.setPreference(
          'local:frieren',
          const SeriesPreference(slotRef: '3', danmakuOffsetMs: 250),
        );
      });

      await h.shell.refresh();
      await _pumpUntil(() {
        final lib = h.shell.libraryItems.firstOrNull;
        final cont = h.shell.continueItems.firstOrNull;
        return lib?.posterFile != null &&
            cont?.posterFile != null;
      });

      await _pumpUntil(() => h.shell.heroItems.single.qualifiedVideoFrameFile != null);
      final seriesCard = h.shell.libraryItems.single;
      final continueCard = h.shell.continueItems.single;
      final hero = h.shell.heroItems.single;
      final endpointPreview = h.shell.endpointModels.single.previewSeries.single;

      expect(frameDecoder.openCalls, 1);
      expect(seriesCard.posterFile, isNotNull);
      expect(seriesCard.fallbackThumbnailFile, isNull);
      expect(endpointPreview.posterFile?.path, seriesCard.posterFile!.path);

      expect(continueCard.thumbnailFile, isNull);
      expect(continueCard.posterFile?.path, seriesCard.posterFile!.path);

      expect(hero.landscapeBackdropFile, isNotNull);
      expect(hero.highResPosterFile?.path, seriesCard.posterFile!.path);
      expect(seriesCard.matchesQuery('Frieren'), isTrue);
      expect(h.shell.paletteSeries.single.keywords, contains('葬送のフリーレン'));
      expect(hero.qualifiedVideoFrameFile, isNotNull);
      expect(hero.posterOrThumbFile?.path, seriesCard.posterFile!.path);
      expect(hero.switcherThumbFile?.path, hero.qualifiedVideoFrameFile!.path);

      // Drawer matches series card separation.
      await h.shell.openSeriesDrawer('local:frieren');
      expect(h.shell.drawerModel?.posterFile?.path, seriesCard.posterFile!.path);
      expect(h.shell.drawerModel?.fallbackThumbnailFile, isNull);
      expect(h.shell.drawerModel?.bangumiLabel, contains('400600'));

      // SQLite metadata backfilled without touching progress, title, or preferences.
      await h.repo.readCatalogSnapshot((view) async {
        final persisted = (await view.series()).single;
        expect(persisted.coverUri, bangumiPosterUrl);
        expect(persisted.externalIds['bangumi'], '400600');
        expect(persisted.displayTitle, '葬送的芙莉莲');
        expect(persisted.originalTitle, '葬送のフリーレン');

        final ep = (await view.episodes('local:frieren')).single;
        expect(ep.lastPositionMs, 360000);
        expect(ep.watchedMs, 150000);
        expect(ep.revision, 2);

        final pref = await view.preference('local:frieren');
        expect(pref?.slotRef, '3');
        expect(pref?.danmakuOffsetMs, 250);
      });
      h.shell.closeDrawer();
      h.shell.selectTab(WorkspaceTab.library);
      await h.shell.resetAutoMatchedMetadata();
      await h.repo.readM4Snapshot((view) async {
        final series = (await view.series()).single;
        expect(series.displayTitle, 'Frieren');
        expect(series.coverUri, isNull);
        expect(series.externalIds['bangumi'], isNull);
        expect((await view.allEpisodes()).single.lastPositionMs, 360000);
        expect((await view.allPreferences()).values.single.danmakuOffsetMs, 250);
      });
    },
  );

  test(
    'reuses existing HomeShelf/DisplayInfo cached bgm_* cover with zero network requests',
    () async {
      const cachedUrl = 'https://lain.bgm.tv/pic/cover/c/cached_bocchi.jpg';
      final posterBytes = await _encodeSolidPngBytes(
        60,
        90,
        const ui.Color(0xFFEE77AA),
      );
      final videoFile = File(p.join(tempRoot.path, 'Bocchi', '01.mkv'));
      await videoFile.parent.create(recursive: true);
      await videoFile.writeAsString('stub');

      var networkRequests = 0;
      final searchClient = _FakeBangumiSearchClient((_) async {
        networkRequests++;
        return const [];
      });
      final preseedCache = RecentThumbCache(
        dataDir: dataDir,
        coverClient: MockClient((_) async {
          networkRequests++;
          return http.Response.bytes(posterBytes, 200, headers: {'content-type': 'image/jpeg'});
        }),
      );
      // Pre-seed bgm_* on disk as HomeShelfCoverCoordinator would have done.
      final preseeded = await preseedCache.ensureRemoteCover(
        deriveThumbnailCacheKey(cachedUrl),
        cachedUrl,
      );
      expect(preseeded, isNotNull);
      networkRequests = 0;

      final h = await createHarness(
        searchClient: searchClient,
        coverHttpClient: MockClient((_) async {
          networkRequests++;
          return http.Response('unexpected network', 500);
        }),
        allowRemoteCoverFetch: false,
      );
      addTearDown(() async {
        h.shell.dispose();
        h.controller.dispose();
        await h.repo.close();
      });

      final now = DateTime.utc(2026, 12, 10, 9);
      await h.historyStore.upsert(
        RecentWatchEntry(
          locator: videoFile.path,
          displayTitle: '孤独摇滚！ 01',
          episodeKey: 'ep-bocchi-1',
          lastPosition: const Duration(minutes: 4),
          duration: const Duration(minutes: 24),
          lastOpenedAt: now,
          seriesKey: 'local:bocchi',
        ),
      );
      await h.historyStore.updateRecentMetadata(
        videoFile.path,
        bangumiSubjectId: 328609,
        bangumiChineseTitle: '孤独摇滚！',
        bangumiCoverUrl: cachedUrl,
      );

      await h.repo.catalogTransaction((tx) async {
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'local-1',
            kind: MediaSourceKind.localFile,
            protocol: MediaSourceProtocol.localDirectory,
            displayName: 'Local',
            baseUri: Uri.directory(tempRoot.path),
          ),
        );
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: 'local:bocchi',
            displayTitle: '孤独摇滚！',
            coverUri: null,
            createdAt: now,
            updatedAt: now,
          ),
        );
        await tx.putEpisode(
          LibraryEpisodeRecord(
            seriesCanonicalId: 'local:bocchi',
            episodeKey: 'ep-bocchi-1',
            title: '第 1 集',
            episodeNumber: 1,
            updatedAt: now,
          ),
        );
        await tx.putSourceItem(
          SourceItemRef(
            endpointId: 'local-1',
            providerItemId: 'item-bocchi',
            kind: MediaSourceKind.localFile,
            locator: videoFile.path,
            seriesCanonicalId: 'local:bocchi',
            episodeKey: 'ep-bocchi-1',
          ),
        );
      });

      await h.repo.catalogTransaction((tx) async {
        await tx.putSeries(LibrarySeriesRecord(
          canonicalId: 'other', displayTitle: 'Other', createdAt: now, updatedAt: now,
        ));
        await tx.putEpisode(LibraryEpisodeRecord(
          seriesCanonicalId: 'other', episodeKey: 'ep-bocchi-1',
          title: 'Other 01', updatedAt: now,
        ));
        await tx.putSourceItem(SourceItemRef(
          endpointId: 'local-1', providerItemId: 'other',
          kind: MediaSourceKind.localFile, seriesCanonicalId: 'other',
          locator: p.join(tempRoot.path, 'Other', '01.mkv'),
          episodeKey: 'ep-bocchi-1',
        ));
      });
      await h.shell.refresh();
      WorkspaceSeriesCardModel card(String id) =>
          h.shell.libraryItems.singleWhere((s) => s.canonicalId == id);
      await _pumpUntil(() => card('local:bocchi').posterFile != null);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(card('other').posterFile, isNull);
      expect(card('local:bocchi').posterFile?.path, preseeded!.path);
      expect(networkRequests, 0);
    },
  );

  test(
    'deduplicates Bangumi misses per session, caps CDN concurrency at four, and immediately refreshes poster after manual rebind',
    () async {
      const rebindPosterUrl = 'https://lain.bgm.tv/pic/cover/c/rebound_999.jpg';
      const batchPosterBase = 'https://lain.bgm.tv/pic/cover/c/batch_';
      final posterBytes = await _encodeSolidPngBytes(
        60,
        90,
        const ui.Color(0xFF44BB88),
      );

      var missSearchCount = 0;
      var activeDownloads = 0;
      var maxActiveDownloads = 0;
      final downloadGate = Completer<void>();

      final searchClient = _FakeBangumiSearchClient((kw) async {
        if (kw.contains('未知番剧')) {
          missSearchCount++;
          return const [];
        }
        if (kw.startsWith('BatchShow')) {
          final id = int.parse(kw.replaceAll(RegExp(r'[^0-9]'), ''));
          return [
            BangumiSubjectCandidate(
              id: 5000 + id,
              name: kw,
              nameCn: kw,
              coverUrl: '$batchPosterBase$id.jpg',
            ),
          ];
        }
        return const [];
      });

      final coverClient = MockClient((req) async {
        final url = req.url.toString();
        if (url.startsWith(batchPosterBase)) {
          activeDownloads++;
          if (activeDownloads > maxActiveDownloads) {
            maxActiveDownloads = activeDownloads;
          }
          await downloadGate.future;
          activeDownloads--;
          return http.Response.bytes(posterBytes, 200, headers: {'content-type': 'image/jpeg'});
        }
        if (url == rebindPosterUrl) {
          return http.Response.bytes(posterBytes, 200, headers: {'content-type': 'image/jpeg'});
        }
        return http.Response('not found', 404);
      });

      final h = await createHarness(
        searchClient: searchClient,
        coverHttpClient: coverClient,
        allowRemoteCoverFetch: true,
      );
      addTearDown(() async {
        if (!downloadGate.isCompleted) downloadGate.complete();
        h.shell.dispose();
        h.controller.dispose();
        await h.repo.close();
      });

      final now = DateTime.utc(2026, 12, 10, 10);
      await h.repo.catalogTransaction((tx) async {
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'webdav-1',
            kind: MediaSourceKind.privateCloud,
            protocol: MediaSourceProtocol.webdav,
            displayName: 'NAS',
            baseUri: Uri.parse('http://nas.local/anime'),
          ),
        );
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: 'webdav:unknown',
            displayTitle: '未知番剧XYZ',
            createdAt: now,
            updatedAt: now,
          ),
        );
        await tx.putEpisode(
          LibraryEpisodeRecord(
            seriesCanonicalId: 'webdav:unknown',
            episodeKey: 'ep-1',
            title: '01',
            episodeNumber: 1,
            updatedAt: now,
          ),
        );
        await tx.putSourceItem(
          SourceItemRef(
            endpointId: 'webdav-1',
            providerItemId: 'u1',
            kind: MediaSourceKind.privateCloud,
            seriesCanonicalId: 'webdav:unknown',
            episodeKey: 'ep-1',
          ),
        );

        for (var i = 1; i <= 5; i++) {
          final sid = 'webdav:batch-$i';
          await tx.putSeries(
            LibrarySeriesRecord(
              canonicalId: sid,
              displayTitle: 'BatchShow$i',
              createdAt: now,
              updatedAt: now,
            ),
          );
          await tx.putEpisode(
            LibraryEpisodeRecord(
              seriesCanonicalId: sid,
              episodeKey: 'ep-1',
              title: '01',
              episodeNumber: 1,
              updatedAt: now,
            ),
          );
          await tx.putSourceItem(
            SourceItemRef(
              endpointId: 'webdav-1',
              providerItemId: 'b-$i',
              kind: MediaSourceKind.privateCloud,
              seriesCanonicalId: sid,
              episodeKey: 'ep-1',
            ),
          );
        }
      });

      await h.shell.refresh();
      h.shell.markSeriesVisible(h.shell.libraryItems.map((s) => s.canonicalId));
      await _pumpUntil(() => activeDownloads > 0);
      // Let queued jobs attempt to start while gate is closed.
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(maxActiveDownloads, 4);
      downloadGate.complete();

      await _pumpUntil(() => h.shell.libraryItems
          .where((s) => s.canonicalId.startsWith('webdav:batch-'))
          .every((s) => s.posterFile != null));

      await _pumpUntil(() => missSearchCount > 0);
      final countAfterFirstRefresh = missSearchCount;
      expect(countAfterFirstRefresh, greaterThan(0));

      // Subsequent refresh() in the same session MUST NOT retry missed series.
      await h.shell.refresh();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(missSearchCount, countAfterFirstRefresh);

      // Tiny downloaded posters remain library-only.
      final batchHero = h.shell.heroItems
          .firstWhere((e) => e.seriesCanonicalId == 'webdav:batch-1');
      expect(batchHero.landscapeBackdropFile, isNull);
      expect(batchHero.highResPosterFile, isNull);

      // Manual Bangumi rebind clears negative mark & immediately fetches new poster!
      await h.shell.openSeriesDrawer('webdav:unknown');
      await h.shell.applyManualBangumiCandidate(
        'webdav:unknown',
        const BangumiSubjectCandidate(
          id: 999,
          name: 'Rebound Original',
          nameCn: '手动修正新番',
          coverUrl: rebindPosterUrl,
        ),
        currentTitleForDanmakuInvalidation: '未知番剧XYZ',
      );

      await _pumpUntil(() => h.shell.libraryItems
          .firstWhere((s) => s.canonicalId == 'webdav:unknown').posterFile != null);
      final reboundCard = h.shell.libraryItems
          .firstWhere((s) => s.canonicalId == 'webdav:unknown');
      expect(reboundCard.title, '手动修正新番');
      expect(reboundCard.posterFile, isNotNull);
      expect(h.shell.drawerModel?.posterFile?.path, reboundCard.posterFile!.path);
      expect(h.shell.drawerModel?.bangumiLabel, contains('999'));
    },
  );

  test(
    'WorkspaceShellCoordinator renders Emby series poster without leaking credentials anywhere',
    () async {
      const secretToken = 'emby-top-secret-token-42';
      final posterBytes = await _encodeSolidPngBytes(
        64,
        96,
        const ui.Color(0xFF5577FF),
      );
      final credStore = MemoryCredentialStore();
      final endpoint = MediaSourceEndpoint(
        endpointId: 'emby-ws',
        kind: MediaSourceKind.privateCloud,
        protocol: MediaSourceProtocol.emby,
        displayName: 'Emby Server',
        baseUri: Uri.parse('http://emby.local:8096'),
        credentialRef: 'cred-emby-ws',
      );
      await writeEndpointCredential(
        credStore,
        endpoint.credentialRef!,
        const RemoteCredentialPayload(accessToken: secretToken, userId: 'u-42'),
        endpoint: endpoint,
      );

      final h = await createHarness(
        searchClient: _FakeBangumiSearchClient((_) async => const []),
        coverHttpClient: MockClient((_) async => http.Response('forbidden', 403)),
        credentialStore: credStore,
        allowRemoteCoverFetch: true,
        remoteAdapterFactory: (ep, store) {
          if (ep.endpointId != 'emby-ws') return null;
          return EmbyMediaSourceAdapter(
            endpoint: ep,
            credentialStore: store,
            createClient: () => MockClient((req) async {
              if (req.headers['X-Emby-Token'] != secretToken) {
                return http.Response('Unauthorized', 401);
              }
              return http.Response.bytes(posterBytes, 200, headers: {'content-type': 'image/jpeg'});
            }),
          );
        },
      );
      addTearDown(() async {
        h.shell.dispose();
        h.controller.dispose();
        await h.repo.close();
      });

      final now = DateTime.utc(2026, 12, 10, 11);
      await h.repo.catalogTransaction((tx) async {
        await tx.putEndpoint(endpoint);
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: 'emby:emby-ws:series-1',
            displayTitle: 'Emby Show',
            coverUri: 'http://emby.local:8096/Items/series-1/Images/Primary',
            createdAt: now,
            updatedAt: now,
          ),
        );
        await tx.putEpisode(
          LibraryEpisodeRecord(
            seriesCanonicalId: 'emby:emby-ws:series-1',
            episodeKey: 'ep-1',
            title: 'Episode 1',
            episodeNumber: 1,
            updatedAt: now,
          ),
        );
        await tx.putSourceItem(
          SourceItemRef(
            endpointId: 'emby-ws',
            providerItemId: 'ep-item-1',
            kind: MediaSourceKind.privateCloud,
            seriesCanonicalId: 'emby:emby-ws:series-1',
            episodeKey: 'ep-1',
          ),
        );
      });

      await h.shell.refresh();
      await _pumpUntil(() => h.shell.libraryItems.firstOrNull?.posterFile != null);

      final card = h.shell.libraryItems.single;
      expect(card.posterFile, isNotNull);
      expect(card.posterFile!.existsSync(), isTrue);
      expect(card.posterFile!.path, isNot(contains(secretToken)));

      await h.repo.readCatalogSnapshot((view) async {
        final s = (await view.series()).single;
        expect(s.coverUri, isNot(contains(secretToken)));
      });
    },
  );

  test(
    'reuses HistoryStore 16:9 frame capture on Bangumi miss and looks up cover by externalIds[bangumi] via HttpBangumiSearchClient',
    () async {
      const lookupCoverUrl = 'https://lain.bgm.tv/pic/cover/c/subject_428735.jpg';
      final posterBytes = await _encodeSolidPngBytes(
        60,
        90,
        const ui.Color(0xFF8855CC),
      );
      final videoFile = File(p.join(tempRoot.path, 'MissShow', '01.mkv'));
      await videoFile.parent.create(recursive: true);
      await videoFile.writeAsString('stub');

      final repo = await SqliteLibraryRepository.open(dataDir);
      final historyStore = LocalWatchHistoryStore(
        stateFilePath: dataDir.child('vela_state.json'),
        repository: repo,
      );
      final thumbCache = RecentThumbCache(
        dataDir: dataDir,
        coverClient: MockClient((req) async {
          if (req.url.toString() == lookupCoverUrl) {
            return http.Response.bytes(posterBytes, 200, headers: {'content-type': 'image/jpeg'});
          }
          return http.Response('not found', 404);
        }),
      );

      // Seed a 16:9 video frame in RecentThumbCache matching HistoryStore entry.
      final frameKey = deriveThumbnailCacheKey('history-frame-seed');
      final frameFile = await thumbCache.storeRgba(
        frameKey,
        _solidRgba(320, 180, 100, 150, 200)
            ..setAll(320 * 90 * 4, _solidRgba(320, 90, 20, 30, 50)),
        320,
        180,
      );
      expect(frameFile, isNotNull);

      final now = DateTime.utc(2026, 12, 10, 12);
      await historyStore.upsert(
        RecentWatchEntry(
          locator: videoFile.path,
          displayTitle: 'UnmatchedShow - 01',
          episodeKey: 'ep-miss-1',
          lastPosition: const Duration(minutes: 5),
          duration: const Duration(minutes: 24),
          lastOpenedAt: now,
          thumbnailKey: frameKey,
          seriesKey: 'local:miss',
        ),
      );

      var subjectLookupCalls = 0;
      final httpSearchClient = HttpBangumiSearchClient(
        client: MockClient((req) async {
          if (req.url.path == '/v0/subjects/428735') {
            subjectLookupCalls++;
            return http.Response.bytes(
              utf8.encode(
                jsonEncode(<String, Object?>{
                  'id': 428735,
                  'type': 2,
                  'name': 'Ave Mujica',
                  'name_cn': 'BanG Dream! Ave Mujica',
                  'images': <String, Object?>{'common': lookupCoverUrl},
                }),
              ),
              200,
            );
          }
          return http.Response.bytes(
            utf8.encode(jsonEncode(<String, Object?>{'data': <Object?>[]})),
            200,
          );
        }),
      );

      final controller = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: historyStore,
        settingsStore: AppSettingsStore(persistToDisk: false),
        bangumiSearchClient: httpSearchClient,
        catalogRepository: repo,
        credentialStore: MemoryCredentialStore(),
        dataDir: dataDir,
        thumbCache: thumbCache,
      );
      final shell = WorkspaceShellCoordinator(
        controller: controller,
        appearanceStore: AppearanceStore(
          file: File(dataDir.child('appearance.json')),
        ),
        allowRemoteCoverFetch: true,
        allowFrameExtraction: false,
      );
      shell.attach();
      addTearDown(() async {
        shell.dispose();
        controller.dispose();
        await repo.close();
      });

      await repo.catalogTransaction((tx) async {
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'local-1',
            kind: MediaSourceKind.localFile,
            protocol: MediaSourceProtocol.localDirectory,
            displayName: 'Local',
            baseUri: Uri.directory(tempRoot.path),
          ),
        );
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: 'local:miss',
            displayTitle: 'UnmatchedShowXYZ',
            createdAt: now,
            updatedAt: now,
          ),
        );
        await tx.putEpisode(
          LibraryEpisodeRecord(
            seriesCanonicalId: 'local:miss',
            episodeKey: 'ep-miss-1',
            title: '01',
            episodeNumber: 1,
            lastPositionMs: 300000,
            durationMs: 1440000,
            updatedAt: now,
          ),
        );
        await tx.putSourceItem(
          SourceItemRef(
            endpointId: 'local-1',
            providerItemId: 'm1',
            kind: MediaSourceKind.localFile,
            locator: videoFile.path,
            seriesCanonicalId: 'local:miss',
            episodeKey: 'ep-miss-1',
          ),
        );

        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: 'emby:e1:ave',
            displayTitle: 'Ave Mujica',
            coverUri: null,
            externalIds: const {'bangumi': '428735'},
            createdAt: now,
            updatedAt: now,
          ),
        );
        await tx.putEpisode(
          LibraryEpisodeRecord(
            seriesCanonicalId: 'emby:e1:ave',
            episodeKey: 'ep-1',
            title: '01',
            episodeNumber: 1,
            updatedAt: now,
          ),
        );
        await tx.putSourceItem(
          SourceItemRef(
            endpointId: 'local-1',
            providerItemId: 'a1',
            kind: MediaSourceKind.privateCloud,
            seriesCanonicalId: 'emby:e1:ave',
            episodeKey: 'ep-1',
          ),
        );
      });

      await shell.refresh();
      await _pumpUntil(() {
        final missCard = shell.libraryItems
            .where((s) => s.canonicalId == 'local:miss')
            .firstOrNull;
        final aveCard = shell.libraryItems
            .where((s) => s.canonicalId == 'emby:e1:ave')
            .firstOrNull;
        return missCard?.fallbackThumbnailFile != null &&
            aveCard?.posterFile != null;
      });

      final missCard = shell.libraryItems
          .firstWhere((s) => s.canonicalId == 'local:miss');
      final missContinue = shell.continueItems
          .firstWhere((s) => s.seriesCanonicalId == 'local:miss');
      expect(missCard.posterFile, isNull);
      expect(missCard.fallbackThumbnailFile?.path, frameFile!.path);
      expect(missContinue.thumbnailFile, isNull);
      expect(missContinue.posterFile, isNull);

      final aveCard = shell.libraryItems
          .firstWhere((s) => s.canonicalId == 'emby:e1:ave');
      expect(aveCard.posterFile, isNotNull);
      expect(subjectLookupCalls, 1);
    },
  );
}
