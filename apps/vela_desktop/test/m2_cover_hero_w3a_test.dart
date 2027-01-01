import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/cover_tint_sampler.dart';
import 'package:vela_desktop/src/media/local_library/local_library.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';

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

Future<void> _writeSolidPng(
  File file,
  int width,
  int height,
  ui.Color color,
) async {
  final bytes = await _encodeSolidPngBytes(width, height, color);
  await file.parent.create(recursive: true);
  await file.writeAsBytes(bytes);
}

Uint8List _solidRgba(int width, int height, int r, int g, int b, {int a = 255}) {
  final out = Uint8List(width * height * 4);
  for (var i = 0; i < out.length; i += 4) {
    out[i] = r;
    out[i + 1] = g;
    out[i + 2] = b;
    out[i + 3] = a;
  }
  return out;
}

final class _FakeFrameDecoder implements ThumbnailFrameDecoder {
  _FakeFrameDecoder({required this.framesBySecond});

  final Map<int, Uint8List?> framesBySecond;

  final List<Duration> decodedPositions = <Duration>[];
  bool _open = false;
  int openCalls = 0;
  int closeCalls = 0;

  @override
  bool get isOpen => _open;

  @override
  Future<bool> open(String locator) async {
    openCalls++;
    _open = true;
    return true;
  }

  @override
  Future<Uint8List?> decodeFrameAt(
    Duration position, {
    required int width,
    required int height,
    bool exact = true,
  }) async {
    decodedPositions.add(position);
    return framesBySecond[position.inSeconds];
  }

  @override
  Future<void> close() async {
    closeCalls++;
    _open = false;
  }

  @override
  Future<void> dispose() async {
    await close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late VelaDataDir dataDir;
  late Directory thumbsDir;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('vela_w3a_cover_');
    dataDir = VelaDataDir.resolve({'LOCALAPPDATA': tempRoot.path});
    thumbsDir = Directory(dataDir.child('thumbs'));
  });

  tearDown(() async {
    if (tempRoot.existsSync()) {
      await tempRoot.delete(recursive: true);
    }
  });

  test('W4 thumbnail bypasses cached warning, new warning and flat frames', () async {
    final warning = _solidRgba(320, 180, 0, 0, 0)..fillRange(320 * 80 * 4, 320 * 99 * 4, 255);
    final scene = _solidRgba(320, 180, 20, 40, 100)
      ..setAll(320 * 90 * 4, _solidRgba(320, 90, 200, 190, 60));
    final decoder = _FakeFrameDecoder(framesBySecond: {
      25: warning, 40: _solidRgba(320, 180, 140, 110, 90), 55: scene,
    });
    final cache = RecentThumbCache(dataDir: dataDir);
    await cache.storeRgba(deriveThumbnailCacheKey('legacy'), warning, 320, 180);
    final resolver = LibraryCoverResolver(thumbCache: cache, frameDecoder: decoder);
    addTearDown(resolver.dispose);
    final request = LibraryCoverRequest(
      seriesCanonicalId: 'one', seriesTitle: '示例', cacheKeySeed: 'legacy',
      localVideoPath: p.join(tempRoot.path, 'episode.mkv'),
      mediaDuration: const Duration(seconds: 100),
    );
    final result = await resolver.resolveFrameThumbnail(request);
    expect(result.sampledPosition?.inSeconds, 55);
    expect((await resolver.resolveFrameThumbnail(request)).source, LibraryCoverSource.diskCache);
    expect(decoder.openCalls, 1);
  });

  test('Hero sampling rejects black and warning screens and caches only HD separately', () async {
    final warning = _solidRgba(960, 540, 0, 0, 0);
    warning.fillRange(960 * 240 * 4, 960 * 270 * 4, 255);
    final scene = _solidRgba(960, 540, 20, 40, 100);
    scene.setAll(960 * 270 * 4, _solidRgba(960, 270, 200, 190, 60));
    final decoder = _FakeFrameDecoder(framesBySecond: {
      25: _solidRgba(960, 540, 0, 0, 0), 45: warning, 65: scene,
    });
    final resolver = LibraryCoverResolver(
      thumbCache: RecentThumbCache(dataDir: dataDir), frameDecoder: decoder,
      heroFrameCache: RecentThumbCache(dataDir: dataDir, maxImageDimension: 960),
    );
    addTearDown(resolver.dispose);
    final request = LibraryCoverRequest(
      seriesCanonicalId: 'one', seriesTitle: '示例',
      localVideoPath: p.join(tempRoot.path, 'episode.mkv'),
      mediaDuration: const Duration(seconds: 100),
    );
    final result = await resolver.resolveHeroBackdropFrame(request);
    expect(decoder.decodedPositions.map((p) => p.inSeconds), [25, 45, 65]);
    expect(result.sampledPosition?.inSeconds, 65);
    final codec = await ui.instantiateImageCodec(await result.file!.readAsBytes());
    final image = (await codec.getNextFrame()).image;
    expect(image.width, greaterThanOrEqualTo(960));
    image.dispose();
    codec.dispose();
    expect((await resolver.resolveHeroBackdropFrame(request)).file?.path, result.file!.path);
    expect(decoder.openCalls, 1);
    expect((await resolver.resolveFrameThumbnail(request)).file, isNull);
  });

  test('cover priority: manual > remote poster > valid disk cache > frame > placeholder', () async {
    final manualFile = File(p.join(tempRoot.path, 'manual.png'));
    await _writeSolidPng(manualFile, 40, 60, const ui.Color(0xFF4488CC));
    final videoFile = File(p.join(tempRoot.path, 'show.mkv'))..writeAsStringSync('stub');

    const posterUrl = 'https://cdn.example/poster.jpg';
    final posterBytes = await _encodeSolidPngBytes(40, 60, const ui.Color(0xFFEE6688));
    var posterRequests = 0;
    final cache = RecentThumbCache(
      dataDir: dataDir,
      coverClient: MockClient((request) async {
        posterRequests++;
        expect(request.url.toString(), posterUrl);
        return http.Response.bytes(posterBytes, 200, headers: {'content-type': 'image/jpeg'});
      }),
    );
    final decoder = _FakeFrameDecoder(
      framesBySecond: {6 * 60: _solidRgba(320, 180, 120, 160, 200)
            ..setAll(320 * 90 * 4, _solidRgba(320, 90, 20, 30, 50))},
    );
    final resolver = LibraryCoverResolver(
      thumbCache: cache,
      frameDecoder: decoder,
    );
    addTearDown(resolver.dispose);

    // 1. Manual wins over everything.
    final manualRes = await resolver.resolveCover(
      LibraryCoverRequest(
        seriesCanonicalId: 's1',
        seriesTitle: 'Frieren',
        manualCoverUri: manualFile.path,
        remotePosterUrl: posterUrl,
        localVideoPath: videoFile.path,
        mediaDuration: const Duration(minutes: 24),
      ),
    );
    expect(manualRes.source, LibraryCoverSource.manual);
    expect(manualRes.file?.path, manualFile.path);
    expect(posterRequests, 0);
    expect(decoder.openCalls, 0);

    // 2. Missing manual falls through to remote poster.
    final posterRes = await resolver.resolveCover(
      LibraryCoverRequest(
        seriesCanonicalId: 's1',
        seriesTitle: 'Frieren',
        manualCoverUri: p.join(tempRoot.path, 'missing_manual.png'),
        remotePosterUrl: posterUrl,
        localVideoPath: videoFile.path,
        mediaDuration: const Duration(minutes: 24),
      ),
    );
    expect(posterRes.source, LibraryCoverSource.remotePoster);
    expect(posterRes.file, isNotNull);
    expect(posterRequests, 1);
    expect(decoder.openCalls, 0);

    // 2b. Cached remote poster still resolves offline (allowRemoteFetch: false).
    final offlinePoster = await resolver.resolveCover(
      LibraryCoverRequest(
        seriesCanonicalId: 's1',
        seriesTitle: 'Frieren',
        remotePosterUrl: posterUrl,
        localVideoPath: videoFile.path,
        allowRemoteFetch: false,
      ),
    );
    expect(offlinePoster.source, LibraryCoverSource.remotePoster);
    expect(posterRequests, 1);

    // 3 & 4. No manual/poster -> extracts non-black frame, caches it, then hits disk cache!
    final extracted = await resolver.resolveCover(
      LibraryCoverRequest(
        seriesCanonicalId: 's2',
        seriesTitle: 'Bocchi',
        localVideoPath: videoFile.path,
        mediaDuration: const Duration(minutes: 24),
      ),
    );
    expect(extracted.source, LibraryCoverSource.extractedFrame);
    expect(extracted.file?.existsSync(), isTrue);
    expect(decoder.openCalls, 1);
    expect(decoder.closeCalls, 1);

    final cachedHit = await resolver.resolveCover(
      LibraryCoverRequest(
        seriesCanonicalId: 's2',
        seriesTitle: 'Bocchi',
        localVideoPath: videoFile.path,
        mediaDuration: const Duration(minutes: 24),
      ),
    );
    expect(cachedHit.source, LibraryCoverSource.diskCache);
    expect(cachedHit.file?.path, extracted.file?.path);
    expect(decoder.openCalls, 1);
  });

  test('avoids OP/ED sample positions and strictly rejects near-black frames without dirty disk cache', () async {
    final cache = RecentThumbCache(dataDir: dataDir);
    final videoFile = File(p.join(tempRoot.path, 'dark_show.mkv'))..writeAsStringSync('stub');

    // Case A: 25% is pure black, 40% is bright -> rejects 25%, accepts 40%.
    final mixedDecoder = _FakeFrameDecoder(
      framesBySecond: {
        360: _solidRgba(320, 180, 2, 2, 2), // 25% of 24m = 360s -> near black
        576: _solidRgba(320, 180, 140, 110, 90)
            ..setAll(320 * 90 * 4, _solidRgba(320, 90, 20, 30, 50)), // 40% of 24m = 576s -> bright
      },
    );
    final mixedResolver = LibraryCoverResolver(
      thumbCache: cache,
      frameDecoder: mixedDecoder,
    );
    addTearDown(mixedResolver.dispose);

    final mixed = await mixedResolver.resolveCover(
      LibraryCoverRequest(
        seriesCanonicalId: 's_mixed',
        seriesTitle: 'Mixed',
        localVideoPath: videoFile.path,
        mediaDuration: const Duration(minutes: 24),
      ),
    );
    expect(mixed.source, LibraryCoverSource.extractedFrame);
    expect(mixed.sampledPosition, const Duration(seconds: 576));
    expect(mixedDecoder.decodedPositions, [
      const Duration(seconds: 360),
      const Duration(seconds: 576),
    ]);

    // Case B: ALL 4 OP/ED-avoiding positions (25%, 40%, 55%, 70%) are near-black!
    // Must reject all 4, write ZERO files to a fresh cache, and return gradient placeholder.
    final isolatedDir = await Directory.systemTemp.createTemp('vela_w3a_black_');
    addTearDown(() => isolatedDir.delete(recursive: true));
    final cleanDataDir = VelaDataDir.resolve({'LOCALAPPDATA': isolatedDir.path});
    final cleanThumbs = Directory(cleanDataDir.child('thumbs'));
    final cleanCache = RecentThumbCache(dataDir: cleanDataDir);

    final allBlackDecoder = _FakeFrameDecoder(
      framesBySecond: {
        360: _solidRgba(320, 180, 0, 0, 0),
        576: _solidRgba(320, 180, 8, 8, 8),
        792: _solidRgba(320, 180, 10, 12, 10),
        1008: _solidRgba(320, 180, 5, 5, 5),
      },
    );
    final blackResolver = LibraryCoverResolver(
      thumbCache: cleanCache,
      frameDecoder: allBlackDecoder,
    );
    addTearDown(blackResolver.dispose);

    final fallback = await blackResolver.resolveCover(
      LibraryCoverRequest(
        seriesCanonicalId: 's_black',
        seriesTitle: 'Dark Show',
        localVideoPath: videoFile.path,
        mediaDuration: const Duration(minutes: 24),
      ),
    );
    expect(fallback.source, LibraryCoverSource.placeholderGradient);
    expect(fallback.file, isNull);
    expect(fallback.placeholder?.title, 'Dark Show');
    expect(allBlackDecoder.decodedPositions, [
      const Duration(seconds: 360),
      const Duration(seconds: 576),
      const Duration(seconds: 792),
      const Duration(seconds: 1008),
    ]);
    expect(
      cleanThumbs.existsSync() ? cleanThumbs.listSync() : const <FileSystemEntity>[],
      isEmpty,
    );
  });

  test('RecentThumbCache lookupUsableCover / storeRgba and CoverTintSampler extensions preserve behavior', () async {
    final cache = RecentThumbCache(dataDir: dataDir);
    final key = deriveThumbnailCacheKey('rgba_test');
    final rgba = _solidRgba(16, 16, 200, 80, 40);

    final stored = await cache.storeRgba(key, rgba, 16, 16);
    expect(stored, isNotNull);
    expect(stored!.existsSync(), isTrue);

    final hit = await cache.lookupUsableCover(key);
    expect(hit?.path, stored.path);

    // Corrupt file on disk is purged and returns null.
    await stored.writeAsBytes([1, 2, 3]);
    expect(await cache.lookupUsableCover(key), isNull);
    expect(thumbsDir.listSync(), isEmpty);

    final sampler = CoverTintSampler();
    expect(sampler.sampleRgba(rgba, 16, 16), isNotNull);
    sampler.invalidate('nonexistent');
  });

  test('HeroBackdropBuilder downsamples vertical covers to <=32px and bilinearly upscales in background isolate with revision invalidation and LRU cap', () async {
    // 1. Pure Isolate pixel math: vertical 64x128 (top half black, bottom half white)
    //    -> downsampled to 16x32, bilinearly upscaled to 160x90.
    const srcW = 64;
    const srcH = 128;
    final verticalRgba = Uint8List(srcW * srcH * 4);
    for (var y = 0; y < srcH; y++) {
      final v = y < srcH ~/ 2 ? 0 : 255;
      for (var x = 0; x < srcW; x++) {
        final idx = (y * srcW + x) * 4;
        verticalRgba[idx] = v;
        verticalRgba[idx + 1] = v;
        verticalRgba[idx + 2] = v;
        verticalRgba[idx + 3] = 255;
      }
    }

    final builder = HeroBackdropBuilder(
      maxEntries: 2,
      maxTotalBytes: 200 * 1024,
    );
    final res = await builder.buildFromRgba(
      verticalRgba,
      sourceWidth: srcW,
      sourceHeight: srcH,
      cacheKey: 'hero_vertical',
      revision: 'v1',
      outputWidth: 160,
      outputHeight: 90,
    );
    expect(res, isNotNull);
    expect(res!.thumbWidth, 16);
    expect(res.thumbHeight, 32);
    expect(res.width, 160);
    expect(res.height, 90);
    expect(res.rgbaBytes.length, 160 * 90 * 4);

    // Top row is black, bottom row is white, middle transition rows have smooth
    // bilinear intermediate values (neither 0 nor 255).
    expect(res.rgbaBytes[0], 0);
    expect(res.rgbaBytes[(89 * 160) * 4], 255);
    final midRowR = res.rgbaBytes[(44 * 160) * 4];
    expect(midRowR, greaterThan(0));
    expect(midRowR, lessThan(255));

    final uiImage = await res.toUiImage();
    expect(uiImage.width, 160);
    expect(uiImage.height, 90);
    uiImage.dispose();

    // 2. File-based build + mtime/revision invalidation + LRU eviction.
    final posterA = File(p.join(tempRoot.path, 'poster_a.png'));
    final posterB = File(p.join(tempRoot.path, 'poster_b.png'));
    final posterC = File(p.join(tempRoot.path, 'poster_c.png'));
    await _writeSolidPng(posterA, 120, 180, const ui.Color(0xFFCC3344));
    await _writeSolidPng(posterB, 120, 180, const ui.Color(0xFF2288AA));
    await _writeSolidPng(posterC, 120, 180, const ui.Color(0xFF44AA55));
    await posterA.setLastModified(DateTime.utc(2026, 1, 1));

    final heroA1 = await builder.buildFromFile(posterA, outputWidth: 160, outputHeight: 90);
    expect(heroA1, isNotNull);
    expect(heroA1!.thumbWidth, 21);
    expect(heroA1.thumbHeight, 32);
    // Red channel dominant
    expect(heroA1.rgbaBytes[0], greaterThan(180));
    expect(heroA1.rgbaBytes[1], lessThan(80));

    // Modify posterA content & mtime -> revision invalidates cache and regenerates!
    await _writeSolidPng(posterA, 120, 180, const ui.Color(0xFF11AAEE));
    await posterA.setLastModified(DateTime.utc(2026, 1, 2));
    final heroA2 = await builder.buildFromFile(posterA, outputWidth: 160, outputHeight: 90);
    expect(heroA2, isNotNull);
    expect(heroA2!.revision, isNot(heroA1.revision));
    expect(heroA2.rgbaBytes[2], greaterThan(200)); // Blue channel dominant now

    // Fill LRU beyond maxEntries (2) -> cache stays bounded at 2.
    await builder.buildFromFile(posterB, outputWidth: 160, outputHeight: 90);
    await builder.buildFromFile(posterC, outputWidth: 160, outputHeight: 90);
    expect(builder.cacheEntryCount, 2);

    // Missing / corrupt files fail open cleanly.
    final badFile = File(p.join(tempRoot.path, 'bad.png'))..writeAsBytesSync([1, 2, 3]);
    expect(await builder.buildFromFile(badFile), isNull);
    expect(await builder.buildFromFile(File(p.join(tempRoot.path, 'nope.png'))), isNull);
  });
}
