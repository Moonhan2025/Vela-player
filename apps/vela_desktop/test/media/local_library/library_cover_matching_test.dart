import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_library/local_library.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/media/remote/common/remote_credentials.dart';
import 'package:vela_desktop/src/media/remote/emby/emby_media_source_adapter.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late VelaDataDir dataDir;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('vela_cover_match_');
    dataDir = VelaDataDir.resolve({'LOCALAPPDATA': tempRoot.path});
  });

  tearDown(() async {
    if (tempRoot.existsSync()) {
      await tempRoot.delete(recursive: true);
    }
  });

  test(
    'resolvePoster and resolveFrameThumbnail keep vertical posters and 16:9 frames strictly separated',
    () async {
      final videoFile = File(p.join(tempRoot.path, 'ep01.mkv'))
        ..writeAsStringSync('stub');
      const posterUrl = 'https://lain.bgm.tv/pic/cover/c/frieren.jpg';
      final posterBytes = await _encodeSolidPngBytes(
        60,
        90,
        const ui.Color(0xFFDD5577),
      );
      final cache = RecentThumbCache(
        dataDir: dataDir,
        coverClient: MockClient((request) async {
          expect(request.url.toString(), posterUrl);
          return http.Response.bytes(posterBytes, 200, headers: {'content-type': 'image/jpeg'});
        }),
      );
      final decoder = _FakeFrameDecoder(
        framesBySecond: {6 * 60: _solidRgba(320, 180, 110, 150, 210)
            ..setAll(320 * 90 * 4, _solidRgba(320, 90, 20, 30, 50))},
      );
      final resolver = LibraryCoverResolver(
        thumbCache: cache,
        frameDecoder: decoder,
      );
      addTearDown(resolver.dispose);

      // Without poster URL, resolvePoster MUST NOT extract video frames.
      final emptyPoster = await resolver.resolvePoster(
        LibraryCoverRequest(
          seriesCanonicalId: 's1',
          seriesTitle: 'Frieren',
          localVideoPath: videoFile.path,
          mediaDuration: const Duration(minutes: 24),
        ),
      );
      expect(emptyPoster.source, LibraryCoverSource.placeholderGradient);
      expect(emptyPoster.file, isNull);
      expect(decoder.openCalls, 0);

      // resolveFrameThumbnail extracts frame and never consumes remotePosterUrl.
      final frame = await resolver.resolveFrameThumbnail(
        LibraryCoverRequest(
          seriesCanonicalId: 's1',
          seriesTitle: 'Frieren',
          remotePosterUrl: posterUrl,
          localVideoPath: videoFile.path,
          mediaDuration: const Duration(minutes: 24),
        ),
      );
      expect(frame.source, LibraryCoverSource.extractedFrame);
      expect(frame.file, isNotNull);
      expect(decoder.openCalls, 1);

      // resolvePoster fetches Bangumi poster into a distinct file from frame.
      final poster = await resolver.resolvePoster(
        LibraryCoverRequest(
          seriesCanonicalId: 's1',
          seriesTitle: 'Frieren',
          remotePosterUrl: posterUrl,
          localVideoPath: videoFile.path,
          mediaDuration: const Duration(minutes: 24),
        ),
      );
      expect(poster.source, LibraryCoverSource.remotePoster);
      expect(poster.file, isNotNull);
      expect(poster.file!.path, isNot(frame.file!.path));
    },
  );

  test(
    'SqliteLibraryRepository.patchSeriesCoverAndIdentity only updates allowlisted cover/external_ids without overwriting watch progress or manual title/preferences',
    () async {
      final repo = await SqliteLibraryRepository.open(dataDir);
      addTearDown(repo.close);

      final createdAt = DateTime.utc(2026, 12, 1, 10);
      await repo.catalogTransaction((tx) async {
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: 'local:frieren',
            displayTitle: '人工自定义番名',
            originalTitle: '葬送のフリーレン',
            createdAt: createdAt,
            updatedAt: createdAt,
          ),
        );
        await tx.putEpisode(
          LibraryEpisodeRecord(
            seriesCanonicalId: 'local:frieren',
            episodeKey: 'ep-01',
            title: '冒険の終わり',
            episodeNumber: 1,
            lastPositionMs: 420000,
            durationMs: 1440000,
            watchedMs: 180000,
            lastWatchedAt: createdAt,
            revision: 3,
            updatedAt: createdAt,
          ),
        );
        await tx.setPreference(
          'local:frieren',
          const SeriesPreference(
            slotRef: '2',
            danmakuOffsetMs: -500,
            audioLanguage: 'jpn',
          ),
        );
        await tx.setDisplayOverride('local:frieren', '标题覆盖');
      });

      const patchedCover = 'https://lain.bgm.tv/pic/cover/c/400600.jpg';
      final changed = await repo.patchSeriesCoverAndIdentity(
        canonicalId: 'local:frieren',
        coverUri: patchedCover,
        bangumiId: '400600',
      );
      expect(changed, isTrue);

      // Second auto-patch with overwriteCover=false must NOT overwrite existing cover/bangumiId.
      final overwritten = await repo.patchSeriesCoverAndIdentity(
        canonicalId: 'local:frieren',
        coverUri: 'https://lain.bgm.tv/pic/cover/c/other.jpg',
        bangumiId: '999999',
      );
      expect(overwritten, isFalse);

      await repo.readCatalogSnapshot((view) async {
        final series = (await view.series()).single;
        expect(series.displayTitle, '人工自定义番名');
        expect(series.originalTitle, '葬送のフリーレン');
        expect(series.coverUri, patchedCover);
        expect(series.externalIds['bangumi'], '400600');

        final ep = (await view.episodes('local:frieren')).single;
        expect(ep.lastPositionMs, 420000);
        expect(ep.watchedMs, 180000);
        expect(ep.revision, 3);
        expect(ep.completed, isFalse);

        final pref = await view.preference('local:frieren');
        expect(pref?.slotRef, '2');
        expect(pref?.danmakuOffsetMs, -500);
        expect(pref?.audioLanguage, 'jpn');

        final overrides = await view.displayOverrides();
        expect(overrides['local:frieren'], '标题覆盖');
      });
    },
  );

  test(
    'WorkspaceLibraryCoordinator fetches Emby/Jellyfin primary cover with header auth only and caches in RecentThumbCache with zero secret leak',
    () async {
      const tokenSentinel = 'emby-secret-token-xyz-987';
      final repo = await SqliteLibraryRepository.open(dataDir);
      addTearDown(repo.close);

      final credStore = MemoryCredentialStore();
      final endpoint = MediaSourceEndpoint(
        endpointId: 'emby-1',
        kind: MediaSourceKind.privateCloud,
        protocol: MediaSourceProtocol.emby,
        displayName: 'Home Emby',
        baseUri: Uri.parse('http://emby.local:8096'),
        credentialRef: 'cred-emby-1',
      );
      await repo.catalogTransaction((tx) => tx.putEndpoint(endpoint));
      await writeEndpointCredential(
        credStore,
        endpoint.credentialRef!,
        const RemoteCredentialPayload(accessToken: tokenSentinel, userId: 'user-1'),
        endpoint: endpoint,
      );

      final posterBytes = await _encodeSolidPngBytes(
        100,
        150,
        const ui.Color(0xFF33AAEE),
      );
      var imageRequestCount = 0;
      String? observedHeaderToken;
      String? observedRequestUrl;

      final thumbCache = RecentThumbCache(dataDir: dataDir);
      final coordinator = WorkspaceLibraryCoordinator(
        catalogRepository: repo,
        credentialStore: credStore,
        dataDir: dataDir,
        thumbCache: thumbCache,
        remoteAdapterFactory: (ep, store) {
          if (ep.endpointId != 'emby-1') return null;
          return EmbyMediaSourceAdapter(
            endpoint: ep,
            credentialStore: store,
            createClient: () => MockClient((request) async {
              imageRequestCount++;
              observedRequestUrl = request.url.toString();
              observedHeaderToken = request.headers['X-Emby-Token'];
              if (observedHeaderToken != tokenSentinel) {
                return http.Response('Unauthorized', 401);
              }
              return http.Response.bytes(posterBytes, 200, headers: {'content-type': 'image/jpeg'});
            }),
          );
        },
      );
      addTearDown(coordinator.dispose);

      final resolver = coordinator.getCoverResolver();
      const embyCoverUrl = 'http://emby.local:8096/Items/series-99/Images/Primary';
      final resolved = await resolver.resolvePoster(
        const LibraryCoverRequest(
          seriesCanonicalId: 'emby:emby-1:series-99',
          seriesTitle: 'MyGO!!!!!',
          manualCoverUri: embyCoverUrl,
          allowRemoteFetch: true,
        ),
      );
      expect(resolved.source, LibraryCoverSource.manual);
      expect(resolved.file, isNotNull);
      expect(resolved.file!.existsSync(), isTrue);
      expect(imageRequestCount, 1);
      expect(observedHeaderToken, tokenSentinel);
      expect(observedRequestUrl, isNot(contains(tokenSentinel)));
      expect(resolved.file!.path, isNot(contains(tokenSentinel)));
      expect(resolved.uri, embyCoverUrl);

      // Offline hit uses RecentThumbCache without issuing another HTTP request.
      final offline = await resolver.resolvePoster(
        const LibraryCoverRequest(
          seriesCanonicalId: 'emby:emby-1:series-99',
          seriesTitle: 'MyGO!!!!!',
          manualCoverUri: embyCoverUrl,
          allowRemoteFetch: false,
        ),
      );
      expect(offline.source, LibraryCoverSource.manual);
      expect(offline.file?.path, resolved.file?.path);
      expect(imageRequestCount, 1);
    },
  );
}
