import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show immutable;
import 'package:vela_core/vela_core.dart';

import '../../playback/libmpv_thumbnail_worker.dart';
import '../../playback/thumbnail_preview_service.dart';
import '../recent_thumb_cache.dart';

enum LibraryCoverSource {
  manual,
  remotePoster,
  diskCache,
  extractedFrame,
  placeholderGradient,
}

@immutable
final class CoverGradientSpec {
  const CoverGradientSpec({
    required this.startColorArgb,
    required this.endColorArgb,
    required this.accentColorArgb,
    required this.title,
  });

  final int startColorArgb;
  final int endColorArgb;
  final int accentColorArgb;
  final String title;

  static const List<({int start, int end, int accent})> _palettes = [
    (start: 0xFF1F2A44, end: 0xFF111622, accent: 0xFF5B8DEF),
    (start: 0xFF33203A, end: 0xFF16101B, accent: 0xFFFB7299),
    (start: 0xFF1A3537, end: 0xFF0E1B1D, accent: 0xFF2DD4BF),
    (start: 0xFF38291E, end: 0xFF19130F, accent: 0xFFF59E0B),
    (start: 0xFF252445, end: 0xFF121224, accent: 0xFF7C8CFF),
    (start: 0xFF3A2226, end: 0xFF1A1012, accent: 0xFFFF6B57),
  ];

  factory CoverGradientSpec.fromTitle(
    String title, {
    String? fallbackKey,
  }) {
    final seed = title.trim().isNotEmpty
        ? title.trim()
        : (fallbackKey ?? 'vela');
    final hashHex = deriveThumbnailCacheKey(seed);
    final bucket = int.parse(hashHex.substring(0, 4), radix: 16);
    final palette = _palettes[bucket % _palettes.length];
    return CoverGradientSpec(
      startColorArgb: palette.start,
      endColorArgb: palette.end,
      accentColorArgb: palette.accent,
      title: title.trim().isEmpty ? 'Vela' : title.trim(),
    );
  }
}

@immutable
final class LibraryCoverRequest {
  const LibraryCoverRequest({
    required this.seriesCanonicalId,
    required this.seriesTitle,
    this.manualCoverUri,
    this.remotePosterUrl,
    this.localVideoPath,
    this.mediaDuration,
    this.cacheKeySeed,
    this.allowRemoteFetch = true,
    this.allowFrameExtraction = true,
  });

  final String seriesCanonicalId;
  final String seriesTitle;
  final String? manualCoverUri;
  final String? remotePosterUrl;
  final String? localVideoPath;
  final Duration? mediaDuration;
  final String? cacheKeySeed;
  final bool allowRemoteFetch;
  final bool allowFrameExtraction;
}

@immutable
final class ResolvedLibraryCover {
  const ResolvedLibraryCover({
    required this.source,
    this.file,
    this.uri,
    this.lumaMetrics,
    this.sampledPosition,
    this.placeholder,
  });

  final LibraryCoverSource source;
  final File? file;
  final String? uri;
  final FrameLumaMetrics? lumaMetrics;
  final Duration? sampledPosition;
  final CoverGradientSpec? placeholder;
}

typedef LocalImageValidator = Future<bool> Function(File file);
typedef RemoteCoverFetcher = Future<File?> Function(
  RecentThumbCache cache,
  String key,
  String url,
);

/// Resolves library series/episode covers in strict priority order:
/// 1. Manual cover (`coverUri` local file or URL)
/// 2. Server / Bangumi poster (`remotePosterUrl`)
/// 3. Valid disk cache (`RecentThumbCache`, 32 MiB / 720px LRU)
/// 4. Offscreen frame extraction (`ThumbnailFrameDecoder` + `frame_luma.dart`
///    strict black-frame rejection, sampling 25%/40%/55%/70% to avoid OP/ED,
///    never writing near-black frames to disk)
/// 5. Deterministic title gradient placeholder card.
class LibraryCoverResolver {
  LibraryCoverResolver({
    required this.thumbCache,
    ThumbnailFrameDecoder? frameDecoder,
    RecentThumbCache? heroFrameCache,
    String? libmpvPath,
    LocalImageValidator? localImageValidator,
    RemoteCoverFetcher? remoteCoverFetcher,
    this.frameWidth = 320,
    this.frameHeight = 180,
    this.samplePercentages = defaultSamplePercentages,
    this.fallbackSamplePositions = defaultFallbackSamplePositions,
  }) : assert(frameWidth > 0 && frameHeight > 0),
       _heroCache = heroFrameCache ?? (thumbCache.maxImageDimension >= 960
           ? thumbCache : RecentThumbCache(maxImageDimension: 960)),
       _decoder =
           frameDecoder ?? LibmpvThumbnailFrameDecoder(libmpvPath: libmpvPath),
       _ownsDecoder = frameDecoder == null,
       _localImageValidator = localImageValidator ?? _defaultValidateImageFile,
       _remoteCoverFetcher =
           remoteCoverFetcher ??
           ((cache, key, url) => cache.ensureRemoteCover(key, url));

  static const List<double> defaultSamplePercentages = <double>[
    0.25, 0.40, 0.55, 0.70,
  ];
  static const List<Duration> defaultFallbackSamplePositions = <Duration>[
    Duration.zero,
  ];

  final RecentThumbCache thumbCache;
  final RecentThumbCache _heroCache;
  final ThumbnailFrameDecoder _decoder;
  final bool _ownsDecoder;
  final LocalImageValidator _localImageValidator;
  final RemoteCoverFetcher _remoteCoverFetcher;
  final int frameWidth;
  final int frameHeight;
  final List<double> samplePercentages;
  final List<Duration> fallbackSamplePositions;

  final _inFlight = <String, Future<ResolvedLibraryCover>>{};
  Future<void> _decoderLock = Future<void>.value();
  bool _disposed = false;

  Future<ResolvedLibraryCover> resolveCover(LibraryCoverRequest request) =>
      _dedupResolve('cover', request, (frameKey) => _resolveInternal(request, frameKey));

  /// Resolves strictly vertical/official poster artwork (manual cover or
  /// Bangumi / media-server poster). Never extracts video frames.
  Future<ResolvedLibraryCover> resolvePoster(LibraryCoverRequest request) =>
      _dedupResolve('poster', request, (_) => _resolvePosterInternal(request));

  /// Resolves strictly 16:9 video frame thumbnails (valid disk cache or
  /// offscreen non-black frame extraction). Never downloads remote posters.
  Future<ResolvedLibraryCover> resolveFrameThumbnail(
    LibraryCoverRequest request,
  ) => _dedupResolve(
    'frame',
    request,
    (frameKey) => _resolveFrameInternal(request, frameKey),
  );

  Future<ResolvedLibraryCover> resolveHeroBackdropFrame(
    LibraryCoverRequest request,
  ) => _dedupResolve('hero', request, (key) => _resolveFrameInternal(
    request, deriveThumbnailCacheKey('hero-hd-v2:$key'), hero: true,
  ));

  /// History frames predate quality filtering. Validate before exposing a
  /// FileImage, even while new extraction is disabled or pending.
  static Future<bool> isUsableHistoryFrame(File file) async {
    ui.Codec? codec;
    ui.Image? image;
    try {
      codec = await ui.instantiateImageCodec(await file.readAsBytes(),
          targetWidth: 320, allowUpscaling: false);
      image = (await codec.getNextFrame()).image;
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return false;
      return evaluateHeroFrameRgba(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        width: image.width, height: image.height,
      )?.isSuitableForHero ?? false;
    } catch (_) {
      return false;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  /// Inspect encoded dimensions without decoding a full poster into memory.
  static Future<({bool landscape, bool poster})> classifyHeroArtwork(File file, {bool official = false}) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    try {
      buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final w = descriptor.width;
      final h = descriptor.height;
      return (landscape: w >= 720 && h > 0 && w / h >= 1.4,
          poster: h >= (official ? 480 : 600) && w >= 360 && h > w);
    } catch (_) {
      return (landscape: false, poster: false);
    } finally {
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  Future<ResolvedLibraryCover> _dedupResolve(
    String kind,
    LibraryCoverRequest request,
    Future<ResolvedLibraryCover> Function(String frameKey) runner,
  ) {
    if (_disposed) {
      return Future<ResolvedLibraryCover>.value(_placeholder(request));
    }

    final frameKey = _deriveFrameKey(request);
    final dedupKey = [
      kind,
      frameKey,
      request.manualCoverUri ?? '',
      request.remotePosterUrl ?? '',
      request.localVideoPath ?? '',
      request.mediaDuration?.inMicroseconds,
      request.allowRemoteFetch ? '1' : '0',
      request.allowFrameExtraction ? '1' : '0',
    ].join('\n');

    return _inFlight.putIfAbsent(dedupKey, () async {
      try {
        final result = await runner(frameKey);
        return _disposed ? _placeholder(request) : result;
      } finally {
        _inFlight.remove(dedupKey);
      }
    });
  }

  ResolvedLibraryCover _placeholder(LibraryCoverRequest request) =>
      ResolvedLibraryCover(
        source: LibraryCoverSource.placeholderGradient,
        placeholder: CoverGradientSpec.fromTitle(
          request.seriesTitle,
          fallbackKey: request.seriesCanonicalId,
        ),
      );

  Future<ResolvedLibraryCover> _resolvePosterInternal(
    LibraryCoverRequest request,
  ) async {
    final manual = await _tryResolveManual(
      request.manualCoverUri,
      allowRemoteFetch: request.allowRemoteFetch,
    );
    if (manual != null) return manual;

    final remote = await _tryResolveRemotePoster(
      request.remotePosterUrl,
      allowRemoteFetch: request.allowRemoteFetch,
    );
    if (remote != null) return remote;

    return _placeholder(request);
  }

  Future<ResolvedLibraryCover> _resolveFrameInternal(
    LibraryCoverRequest request,
    String frameKey, {
    bool hero = false,
  }) async {
    final cache = hero ? _heroCache : thumbCache;
    if (hero && cache.maxImageDimension < 960) return _placeholder(request);
    // The cache deliberately preserves decodable entries on store. Use a
    // separate key so a legacy warning frame cannot win a re-extraction.
    if (!hero) frameKey = deriveThumbnailCacheKey('frame-quality-v2:$frameKey');
    final cached = await cache.lookupUsableCover(frameKey);
    if (cached != null) {
      return ResolvedLibraryCover(
        source: LibraryCoverSource.diskCache,
        file: cached,
      );
    }

    if (request.allowFrameExtraction && !_disposed) {
      final videoPath = _normalizeLocalPath(request.localVideoPath);
      if (videoPath != null) {
        final extracted = await _tryExtractNonBlackFrame(
          videoPath: videoPath,
          frameKey: frameKey,
          mediaDuration: request.mediaDuration,
          hero: hero,
        );
        if (extracted != null) return extracted;
      }
    }

    return _placeholder(request);
  }

  Future<ResolvedLibraryCover> _resolveInternal(
    LibraryCoverRequest request,
    String frameKey,
  ) async {
    // 1. Manual cover (`coverUri`: local path, file://, or http(s)://)
    // 2. Server / Bangumi poster
    final poster = await _resolvePosterInternal(request);
    if (poster.file != null) return poster;

    // 3. Valid disk cache (32 MiB / 720px LRU)
    // 4. Offscreen frame extraction with strict black-frame rejection
    // 5. Title gradient placeholder card
    return _resolveFrameInternal(request, frameKey);
  }

  Future<File?> siblingPoster(String videoPath) async {
    final parent = File(videoPath).parent;
    // One directory, exact filenames, no recursive listing or network URLs.
    for (final base in ['poster', 'cover', 'folder']) {
      for (final ext in ['jpg', 'png', 'webp']) {
        final file = File('${parent.path}${Platform.pathSeparator}$base.$ext');
        if (await file.exists() && await _localImageValidator(file)) return file;
      }
    }
    return null;
  }

  // Only canonical, unsigned Bangumi CDN paths can be upgraded without a
  // subject lookup. Never rewrite arbitrary server or authenticated URLs.
  static List<String> posterVariants(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host != 'lain.bgm.tv' || uri.scheme != 'https' ||
        uri.hasQuery || uri.hasFragment || uri.userInfo.isNotEmpty ||
        !RegExp(r'^/(?:r/\d+/)?pic/cover/l/[a-f0-9]{2}/[a-f0-9]{2}/[^/]+$')
            .hasMatch(uri.path)) { return [url]; }
    final path = uri.path.replaceFirst(RegExp(r'^/r/\d+/'), '/');
    return {uri.replace(path: path).toString(),
      for (final width in [800, 400]) uri.replace(path: '/r/$width$path').toString(),
      url}.toList();
  }

  Future<ResolvedLibraryCover?> _tryResolveManual(
    String? rawCoverUri, {
    required bool allowRemoteFetch,
  }) async {
    final trimmed = rawCoverUri?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;

    final remoteUrl = MediaDisplayInfo.normalizeCoverUrl(trimmed);
    if (remoteUrl != null) {
      final key = deriveThumbnailCacheKey(remoteUrl);
      final cached =
          await thumbCache.lookupUsableCover(key, bangumi: true) ??
          await thumbCache.lookupUsableCover(key);
      if (cached != null) {
        return ResolvedLibraryCover(
          source: LibraryCoverSource.manual,
          file: cached,
          uri: remoteUrl,
        );
      }
      if (!allowRemoteFetch) return null;
      final fetched = await _remoteCoverFetcher(thumbCache, key, remoteUrl);
      if (fetched != null) {
        return ResolvedLibraryCover(
          source: LibraryCoverSource.manual,
          file: fetched,
          uri: remoteUrl,
        );
      }
      return null;
    }

    final localPath = _normalizeLocalPath(trimmed);
    if (localPath == null) return null;
    final file = File(localPath);
    try {
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
        return null;
      }
    } on FileSystemException {
      return null;
    }
    if (_disposed || !await _localImageValidator(file)) return null;
    return ResolvedLibraryCover(
      source: LibraryCoverSource.manual,
      file: file,
      uri: localPath,
    );
  }

  Future<ResolvedLibraryCover?> _tryResolveRemotePoster(
    String? rawPosterUrl, {
    required bool allowRemoteFetch,
  }) async {
    if (_disposed) return null;
    final url = MediaDisplayInfo.normalizeCoverUrl(rawPosterUrl);
    if (url == null) return null;
    for (final variant in posterVariants(url)) {
      final key = deriveThumbnailCacheKey(variant);
      final cached = await thumbCache.lookupUsableCover(key, bangumi: true) ??
          await thumbCache.lookupUsableCover(key);
      final file = cached ?? (allowRemoteFetch
          ? await _remoteCoverFetcher(thumbCache, key, variant) : null);
      if (file != null) {
        return ResolvedLibraryCover(
          source: LibraryCoverSource.remotePoster, file: file, uri: variant);
      }
    }
    return null;
  }

  Future<ResolvedLibraryCover?> _tryExtractNonBlackFrame({
    required String videoPath,
    required String frameKey,
    required Duration? mediaDuration,
    required bool hero,
  }) {
    final completer = Completer<ResolvedLibraryCover?>();
    _decoderLock = _decoderLock.then((_) async {
      if (_disposed) {
        completer.complete(null);
        return;
      }
      try {
        final result = await _extractSerialized(
          videoPath: videoPath,
          frameKey: frameKey,
          mediaDuration: mediaDuration,
          hero: hero,
        );
        completer.complete(result);
      } catch (_) {
        completer.complete(null);
      }
    });
    return completer.future;
  }

  Future<ResolvedLibraryCover?> _extractSerialized({
    required String videoPath,
    required String frameKey,
    required Duration? mediaDuration,
    required bool hero,
  }) async {
    final opened = await _decoder.open(videoPath);
    if (!opened) return null;
    try {
      final width = hero ? (_heroCache.maxImageDimension >= 1920 ? 1920 : 960) : frameWidth;
      final height = hero ? width * 9 ~/ 16 : frameHeight;
      final duration = mediaDuration != null && mediaDuration > Duration.zero
          ? mediaDuration : await _fileDuration(videoPath);
      final positions = _samples(duration, hero ? const [0.25, 0.45, 0.65] : samplePercentages);
      ({Uint8List pixels, FrameQualityAssessment quality, Duration position})? best;
      double bestScore = -1;
      for (final pos in positions) {
        if (_disposed) return null;
        final rgba = await _decoder.decodeFrameAt(
          pos, width: width, height: height, exact: true,
        );
        if (rgba == null || rgba.length != width * height * 4) continue;
        final quality = evaluateHeroFrameRgba(rgba, width: width, height: height, sampleStep: hero ? 32 : 4);
        if (quality == null || !quality.isSuitableForHero) continue;
        final score = hero ? _sceneScore(rgba, width, height, quality) : quality.lumaVariance;
        if (score > bestScore) {
          bestScore = score;
          best = (pixels: rgba, quality: quality, position: pos);
        }
        if (!hero && quality.lumaVariance >= 1600) break;
      }
      if (best == null || _disposed) return null;
      final cache = hero ? _heroCache : thumbCache;
      final cachedFile = await cache.storeRgba(frameKey, best.pixels, width, height);
      if (cachedFile == null) return null;
      return ResolvedLibraryCover(
        source: LibraryCoverSource.extractedFrame,
        file: cachedFile,
        lumaMetrics: best.quality.luma,
        sampledPosition: best.position,
      );
    } finally {
      await _decoder.close();
    }
  }

  // Prefer detail in the central crop. Dense white outlines near the lower
  // edge often indicate hard subtitles or credit cards.
  static double _sceneScore(Uint8List pixels, int width, int height, FrameQualityAssessment q) {
    var detail = 0;
    var captions = 0;
    for (int y = height ~/ 4; y < height * .95; y += 5) {
      for (int x = width ~/ 8; x < width * .875; x += 5) {
        final i = (y * width + x) * 4;
        final diff = (pixels[i + 1] - pixels[i + 9]).abs();
        if (y < height * .7 && diff > 28) detail++;
        if (y > height * .78 && diff > 100 && pixels[i] > 205 &&
            pixels[i + 1] > 205 && pixels[i + 2] > 205) { captions++; }
      }
    }
    return (q.lumaVariance.clamp(0, 4000) / 4000 + q.saturatedRatio +
        (detail - captions * 12) * 120 / (width * height) - q.darkRatio).clamp(0, 5).toDouble();
  }

  /// A decoder seek is integral milliseconds, strictly before EOF.
  List<Duration> buildSamplePositions({Duration? mediaDuration}) =>
      _samples(mediaDuration, samplePercentages);

  List<Duration> _samples(Duration? duration, List<double> ratios) {
    if (duration == null || duration <= Duration.zero) {
      return List.unmodifiable(fallbackSamplePositions);
    }
    final ms = duration.inMilliseconds;
    return List.unmodifiable({
      for (final ratio in ratios)
        Duration(milliseconds: (ms * ratio).round().clamp(0, ms > 0 ? ms - 1 : 0)),
    });
  }

  // The RGBA worker has no public duration. Inspect only box headers or
  // bounded Segment.Info before seeking, never scan media payloads for tags.
  static Future<Duration?> _fileDuration(String path) async {
    RandomAccessFile? file;
    try {
      file = await File(path).open();
      var end = await file.length();
      var offset = 0;
      var movie = false;
      for (var boxes = 0; boxes < 64 && end - offset >= 8; boxes++) {
        await file.setPosition(offset);
        final header = ByteData.sublistView(await file.read(48));
        final type = header.getUint32(4);
        if (offset == 0 && header.getUint32(0) == 0x1a45dfa3) {
          await file.setPosition(0);
          return _segmentDuration(await file.read(65536));
        }
        final wide = header.getUint32(0) == 1;
        final size = wide ? header.getUint64(8) : header.getUint32(0);
        final start = wide ? 16 : 8;
        if (size < start || size > end - offset) return null;
        if (movie && type == 0x6d766864) { // mvhd
          final version = header.getUint8(start);
          final scaleAt = start + (version == 1 ? 20 : 12);
          if (version > 1 || size < scaleAt + (version == 1 ? 12 : 8)) return null;
          final scale = header.getUint32(scaleAt);
          final ticks = version == 1 ? header.getUint64(scaleAt + 4) : header.getUint32(scaleAt + 4);
          if (scale == 0 || ticks <= 0 || (version == 0 && ticks == 0xffffffff)) return null;
          return _durationMs(ticks / scale * 1000);
        }
        if (!movie && type == 0x6d6f6f76) { // moov
          movie = true;
          end = offset + size;
          offset += start;
        } else {
          offset += size;
        }
      }
    } on FileSystemException {
      return null;
    } on RangeError {
      return null; // truncated header
    } finally {
      await file?.close();
    }
    return null;
  }

  static Duration? _durationMs(double ms) => ms >= 1 && ms <= 0x7fffffff
      ? Duration(milliseconds: ms.floor()) : null;

  static Duration? _segmentDuration(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    var i = 0, end = bytes.length, level = 0, scale = 1000000;
    double ticks = 0;
    int read(int count, [int value = 0]) {
      for (var n = 0; n < count; n++) {
        value = (value << 8) | bytes[i++];
      }
      return value;
    }
    for (var tags = 0; tags < 256 && i < end; tags++) {
      final width = 9 - bytes[i].bitLength;
      if (width > 4) return null;
      final id = read(width);
      final extra = 8 - bytes[i].bitLength;
      if (extra > 7) return null;
      final size = read(extra, bytes[i++] & (0x7f >> extra));
      final next = i + size;
      if (level == 0 && id == 0x18538067) { // Segment
        if (next < end) end = next;
        level++;
        continue;
      }
      if (next > end) return null;
      if (level == 1 && id == 0x1549a966) { // Info
        end = next;
        level++;
        continue;
      }
      if (level == 2 && id == 0x2ad7b1) {
        if (size < 1 || size > 8) return null;
        scale = read(size);
      }
      if (level == 2 && id == 0x4489) {
        if (size != 4 && size != 8) return null;
        ticks = size == 4 ? data.getFloat32(i) : data.getFloat64(i);
      }
      i = next;
    }
    return i == end && scale > 0 ? _durationMs(ticks * scale / 1e6) : null;
  }

  String _deriveFrameKey(LibraryCoverRequest request) {
    final seed = request.cacheKeySeed?.trim();
    final video = _normalizeLocalPath(request.localVideoPath);
    final work = request.seriesCanonicalId;
    if (seed != null && seed.isNotEmpty) {
      if (seed.startsWith('["episode_still_v1",')) {
        return deriveThumbnailCacheKey('episode-v2:$work\n$video\n$seed');
      }
      return deriveThumbnailCacheKey(seed);
    }
    return deriveThumbnailCacheKey(video == null ? work : '$work\n${video.toLowerCase()}');
  }

  static String? _normalizeLocalPath(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.hasScheme) {
      if (uri.scheme.toLowerCase() == 'file') {
        try {
          final filePath = uri.toFilePath(windows: Platform.isWindows);
          return filePath.trim().isEmpty ? null : filePath;
        } catch (_) {
          return null;
        }
      }
      if (trimmed.length >= 3 &&
          trimmed[1] == ':' &&
          (trimmed[2] == r'\' || trimmed[2] == '/')) {
        return trimmed;
      }
      return null;
    }
    return trimmed;
  }

  static Future<bool> _defaultValidateImageFile(File file) async {
    ui.Codec? codec;
    ui.Image? image;
    try {
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) return false;
      codec = await ui.instantiateImageCodec(bytes);
      image = (await codec.getNextFrame()).image;
      return image.width > 0 && image.height > 0;
    } catch (_) {
      return false;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await _decoderLock;
    if (_ownsDecoder) {
      await _decoder.dispose();
    }
  }
}
