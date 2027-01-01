import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import 'bangumi_poster_catalog.dart';
import '../quality/vela_http_client_factory.dart';
import 'bangumi_search_client.dart';
import 'local_file_media_source_provider.dart';

/// Bounded disk-backed home covers. Pixel scaling and the final disk commit of
/// oversized images run on a background isolate; decoding and PNG encoding use
/// the engine's asynchronous image codecs. Only prepared files reach the home
/// view, and every cache or platform failure is fail-open.
class RecentThumbCache {
  RecentThumbCache({
    VelaDataDir? dataDir,
    this.heroFrames = false,
    this.maxEntries = 60,
    this.maxTotalBytes = RecentThumbCache.defaultMaxTotalBytes,
    this.maxImageDimension = RecentThumbCache.defaultMaxImageDimension,
    this._coverClient,
    this._coverTimeout = const Duration(seconds: 5),
  }) : assert(maxEntries > 0),
       assert(maxTotalBytes > 0),
       assert(maxImageDimension > 0),
       _directory = Directory(
         (dataDir ?? VelaDataDir.current()).child('thumbs'),
       ) {
    final dirPath = _directory.path;
    _dirPrefix = dirPath.endsWith(Platform.pathSeparator)
        ? dirPath
        : '$dirPath${Platform.pathSeparator}';
  }

  static const int homeEntryLimit = 10;
  static const int defaultMaxTotalBytes = 32 * 1024 * 1024;
  static const int defaultMaxImageDimension = 720;

  static final _coverFileName = RegExp(r'^(?:bgm_|hero_)?[0-9a-f]{16}\.jpg$');
  static final Future<File?> _nullFileFuture = Future<File?>.value();
  static int _tempSequence = 0;

  final Directory _directory;
  late final String _dirPrefix;
  final bool heroFrames;
  final int maxEntries;
  final int maxTotalBytes;
  final int maxImageDimension;
  final http.Client? _coverClient;
  final Duration _coverTimeout;
  final _writes = <String, Future<File?>>{};
  final _failedCoverUrls = <String, DateTime>{};

  // Local episode evidence only. Never persist this URL or treat the
  // sidecar's anime ID as a Bangumi subject ID.
  final _matchedPosters = <String, String>{};
  static bool get alternatePostersEnabled => BangumiPosterCatalog.enabled;
  static set alternatePostersEnabled(bool value) => BangumiPosterCatalog.enabled = value;
  var _catalog = BangumiPosterCatalog();
  @visibleForTesting
  void overridePosterCatalog(BangumiPosterCatalog catalog) {
    _catalog.close();
    _catalog = catalog;
  }
  bool hasMatchedPoster(RecentWatchEntry entry) =>
      _matchedPosters.containsKey(entry.thumbnailSourceKey);

  void rememberMatchedPoster(RecentWatchEntry entry, String url) {
    final key = entry.thumbnailSourceKey;
    _matchedPosters.remove(key);
    _matchedPosters[key] = url;
    while (_matchedPosters.length > maxEntries) {
      _matchedPosters.remove(_matchedPosters.keys.first);
    }
  }

  Future<File?> matchedPoster(RecentWatchEntry entry, {
    required bool online,
    int? expectedSeason,
    bool allowCatalog = false,
  }) async {
    if (_closed || entry.bangumiSubjectId != null || entry.bangumiCoverUrl != null ||
        entry.rejectedBangumiSubjectId != null ||
        entry.locator.replaceAll('\\', '/').startsWith('//') ||
        entry.locator.contains('://')) {
      return null;
    }
    // Check identity before using either a disk hit or an in-memory hint.
    final claims = MediaTitleSanitizer.parseFilename(entry.locator);
    final folderSeason = MediaTitleSanitizer.extractSeasonHint(p.basename(p.dirname(entry.locator)));
    final season = claims.seasonNumber ?? folderSeason ?? 1;
    if ((expectedSeason != null && expectedSeason != season) ||
        (folderSeason != null && folderSeason != season) || claims.isSpecialOrExtra) {
      return null;
    }
    final generation = BangumiPosterCatalog.generation;
    final key = deriveThumbnailCacheKey('matched-poster:${entry.thumbnailSourceKey}');
    final cached = await lookupUsableCover(key, bangumi: true);
    if (_closed || generation != BangumiPosterCatalog.generation) return null;
    if (cached != null || !online || !alternatePostersEnabled) return cached;
    final hint = _matchedPosters[entry.thumbnailSourceKey];
    if (hint != null) return _downloadCover(key, hint, alternate: true);
    if (!allowCatalog || !p.isAbsolute(entry.locator) ||
        season != (claims.seasonNumber ?? 1) ||
        !BangumiTitleMatcher.canAutoMatch(claims.cleanSeriesTitle)) {
      return null;
    }
    final client = _coverClient ?? await (_sharedClient ??=
        Future.value(VelaHttpClientFactory.create(bangumi: true)));
    if (_closed || generation != BangumiPosterCatalog.generation) return null;
    final url = await _catalog.lookup(client, claims,
        recordEvents: _coverClient == null);
    if (_closed || url == null || generation != BangumiPosterCatalog.generation ||
        _matchedPosters.containsKey(entry.thumbnailSourceKey)) {
      return null;
    }
    return _downloadCover(key, url, alternate: true);
  }
  Future<http.Client>? _sharedClient;
  int _downloads = 0;
  final _waiting = <Completer<void>>[];
  final _requests = <Completer<void>>{};
  bool _closed = false;
  int _posterWrites = 0;
  final _writers = {false: 0, true: 0};
  final _pendingPrunes = <bool>{};
  Future<void>? _pruning;
  void close() {
    if (_closed) return;
    _closed = true;
    _pendingPrunes.clear();
    _verifiedCovers.clear();
    for (final request in _requests) {
      if (!request.isCompleted) request.complete();
    }
    for (final waiter in _waiting) {
      waiter.complete();
    }
    _waiting.clear();
    _catalog.close();
    final owned = _sharedClient;
    _sharedClient = null;
    if (owned != null) unawaited(owned.then((c) => c.close()));
  }
  final _verifiedCovers = <String, FileStat>{};
  static final _validKey = RegExp(r'^[0-9a-f]{16}$');

  File? _fileFor(String key, {bool bangumi = false}) =>
      !_closed && _validKey.hasMatch(key)
      ? File('$_dirPrefix${bangumi ? 'bgm_' : heroFrames ? 'hero_' : ''}$key.jpg')
      : null;

  /// Returns an existing decodable cover file from disk cache without writing
  /// or fetching remotely, refreshing its LRU timestamp on hit.
  Future<File?> lookupUsableCover(String key, {bool bangumi = false}) async {
    final file = _fileFor(key, bangumi: bangumi);
    if (file == null) return null;
    final inFlight = _writes[file.path];
    if (inFlight != null) return inFlight;
    if (!await _isUsableCover(file) || _closed) return null;
    await _touch(file);
    return _closed ? null : file;
  }

  /// Calls the background encoder with a temporary path on the same volume.
  Future<File?> store(
    String key,
    Future<bool> Function(String tempPath) encode,
  ) {
    final file = _fileFor(key);
    if (file == null) return _nullFileFuture;
    return _store(file, encode);
  }

  /// Encodes raw RGBA8888 / RGB0 pixels (`width * height * 4` bytes) and
  /// commits them through the bounded LRU cache. Fail-open on invalid buffers.
  Future<File?> storeRgba(
    String key,
    Uint8List rgba,
    int width,
    int height,
  ) async {
    if (width <= 0 || height <= 0) return null;
    final expectedBytes = width * height * 4;
    if (rgba.length != expectedBytes) return null;
    final file = _fileFor(key);
    if (file == null) return null;
    return _store(file, (tempPath) async {
      ui.Image? image;
      try {
        // Ensure opaque alpha so straight/premultiplied RGBA8888 matches RGB0.
        final opaque = Uint8List.fromList(rgba);
        for (var i = 3; i < opaque.length; i += 4) {
          opaque[i] = 0xFF;
        }
        image = await _decodeRgba(opaque, width, height);
        return await _writePng(tempPath, image);
      } catch (_) {
        return false;
      } finally {
        image?.dispose();
      }
    });
  }

  // Only public subject artwork has a verified equivalent on the website.
  // Match the raw string to reject userinfo, ports, signed or escaped paths.
  static final _officialPoster = RegExp(
    r'^https://lain\.bgm\.tv/(?:r/\d+/)?(pic/cover/l/[a-f0-9]{2}/[a-f0-9]{2}/\d+(?:_[A-Za-z0-9_-]+)?\.jpg)$',
  );

  static String? _lastPosterResult;
  static String get posterDiagnostics => _lastPosterResult ?? 'idle';

  Future<File?> ensureRemoteCover(String key, String coverUrl) =>
      _downloadCover(key, coverUrl);

  Future<File?> _downloadCover(String key, String coverUrl, {bool alternate = false}) async {
    final network = VelaNetworkSettingsStore.instance;
    if (network.loading) await network.ensureLoaded();
    final allowed = network.allowedCover(coverUrl);
    if (allowed == null) return null;
    final revision = network.revision;
    final generation = BangumiPosterCatalog.generation;
    bool cancelled() => !identical(network, VelaNetworkSettingsStore.instance) || network.revision != revision || _closed || (alternate && (!alternatePostersEnabled ||
        generation != BangumiPosterCatalog.generation));
    if (cancelled()) return null;
    final url = MediaDisplayInfo.normalizeCoverUrl(allowed);
    final file = _fileFor(key, bangumi: true);
    if (url == null || file == null) return null;
    final path = _officialPoster.firstMatch(url)?.group(1);
    // Share a failed connection's cooldown across resized variants. A
    // suppressed lookup must never extend the original failure deadline.
    var failureKey = url;
    var attempted = false;
    final cover = await _store(file, (tempPath) async {
      if (cancelled()) return false;
      final now = DateTime.now();
      _failedCoverUrls.removeWhere((_, until) => !until.isAfter(now));
      if (_failedCoverUrls.containsKey(url) || _failedCoverUrls.containsKey(path)) return false;
      if (_downloads >= 4) {
        final ready = Completer<void>();
        _waiting.add(ready);
        await ready.future;
        if (_closed) return false;
      } else {
        _downloads++;
      }
      try {
        if (cancelled()) return false;
        attempted = true;
        final client = _coverClient ?? await (_sharedClient ??=
            Future.value(VelaHttpClientFactory.create(bangumi: true)));
        final original = Uri.parse(url);
        final routes = [
          original,
          if (path != null) ...[Uri.https('bgm.tv', '/$path'), Uri.https('bangumi.tv', '/$path')],
        ];
        final results = <String>[];
        void record(int index, String outcome, {bool shared = false}) {
          if (path == null) return;
          if (shared) failureKey = path;
          results.add('${routes[index].host}=$outcome');
          _lastPosterResult = results.join(', ');
        }
        final clock = Stopwatch()..start();
        for (var i = 0; i < routes.length; i++) {
          if (cancelled()) return false;
          final settings = VelaNetworkSettingsStore.instance.value;
          if (!settings.allowsBangumiUri(routes[i])) continue;
          final route = routes[i].toString();
          if (i > 0 && _failedCoverUrls.containsKey(route)) continue;
          final left = _coverTimeout - clock.elapsed;
          if (left <= Duration.zero) break;
          final limit = i == routes.length - 1 ? left : left ~/ 2;
          var accepted = false;
          final abort = Completer<void>();
          void cancel() {
            if (!abort.isCompleted) abort.complete();
          }
          _requests.add(abort);
          network.revisionChanges.addListener(cancel);
          if (alternate) BangumiPosterCatalog.track(abort);
          final request = http.AbortableRequest('GET', routes[i], abortTrigger: abort.future)
            ..followRedirects = false
            ..headers['User-Agent'] = HttpBangumiSearchClient.userAgent;
          try {
            final response = await _readCover(client, request).timeout(limit);
            if (cancelled()) return false;
            if (_coverClient == null && (alternate || path != null)) {
              SessionEvents.network(alternate || i > 0
                  ? NetworkStage.alternatePoster : NetworkStage.poster, response.status);
            }
            if (settings.usesCustomBangumiBaseUrl && response.status ~/ 100 == 3) return false;
            final bytes = response.bytes;
            if (bytes == null || bytes.isEmpty) {
              final status = response.status;
              record(i, response.nonImage ? 'non-image' : 'http-$status', shared: status == 429 || (i == 0 && status >= 500));
              if (status == 429) break;
              continue;
            }
            await File(tempPath).writeAsBytes(bytes, flush: true);
            if ((path != null || alternate) && !await _coverIsDecodable(tempPath)) {
              record(i, 'invalid-image');
              continue;
            }
            if (cancelled()) return false;
            accepted = true;
            record(i, 'ok');
            return true;
          } on TimeoutException {
            record(i, 'timeout', shared: i == 0);
          } on http.ClientException {
            record(i, 'transport', shared: i == 0);
          } on IOException {
            record(i, 'io', shared: i == 0);
          } finally {
            if (alternate) BangumiPosterCatalog.untrack(abort);
            network.revisionChanges.removeListener(cancel);
            _requests.remove(abort);
            if (!abort.isCompleted) abort.complete();
            if (i > 0 && !accepted) {
              _failedCoverUrls[route] = DateTime.now().add(const Duration(seconds: 20));
            }
          }
        }
        return false;
      } finally {
        if (_waiting.isEmpty) {
          _downloads--;
        } else {
          _waiting.removeAt(0).complete();
        }
      }
    });
    if (cancelled()) return null;
    if (attempted && cover == null) {
      _failedCoverUrls[failureKey] = DateTime.now().add(const Duration(seconds: 20));
    }
    return cover;
  }

  Future<({int status, Uint8List? bytes, bool nonImage})> _readCover(
    http.Client client, http.AbortableRequest request,
  ) async {
    final response = await client.send(request);
    final status = response.statusCode;
    final isImage = (response.headers['content-type'] ?? '').trim().toLowerCase().startsWith('image/');
    const maxBytes = 16 * 1024 * 1024;
    if (status != 200 || !isImage || (response.contentLength ?? 0) > maxBytes) {
      unawaited(response.stream.listen((_) {}).cancel());
      return (status: status, bytes: null, nonImage: status == 200 && !isImage);
    }
    final data = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      if (data.length + chunk.length > maxBytes) return (status: status, bytes: null, nonImage: false);
      data.add(chunk);
    }
    return (status: status, bytes: data.takeBytes(), nonImage: false);
  }

  Future<File?> _store(
    File file,
    Future<bool> Function(String tempPath) encode,
  ) => _writes.putIfAbsent(file.path, () async {
    final poster = p.basename(file.path).startsWith('bgm_');
    _writers[poster] = _writers[poster]! + 1;
    final File? result;
    try {
      result = await _write(file, encode, poster);
    } finally {
      _writes.remove(file.path);
      // A pending download must never delay the thumbnail batch.
      _writers[poster] = _writers[poster]! - 1;
      if (_writers[poster] == 0 && _pendingPrunes.remove(poster)) {
        final task = _pruning?.then((_) => _prune(poster)) ?? _prune(poster);
        _pruning = task;
        try {
          await task;
        } finally {
          if (identical(_pruning, task)) _pruning = null;
        }
      }
    }
    return _closed ? null : result;
  });

  Future<File?> _write(
    File file,
    Future<bool> Function(String tempPath) encode,
    bool poster,
  ) async {
    final temp = File('${file.path}.$pid.${_tempSequence++}.tmp');
    final scaled = File('${file.path}.$pid.${_tempSequence++}.scaled.tmp');
    try {
      if (await _isUsableCover(file)) {
        if (_closed) return null;
        // A hit refreshes the LRU access order for this file only.
        await _touch(file);
        return file;
      }
      if (_closed) return null;
      await _directory.create(recursive: true);
      if (_closed || !await encode(temp.path) || _closed) return null;
      final result = await _prepareCover(
        temp.path,
        scaled.path,
        poster ? 4096 : maxImageDimension,
      );
      if (_closed || !result.ok) return null;
      await (result.downscaled ? scaled : temp).rename(file.path);
      if (!_closed && (!poster || _posterWrites++ % 8 == 0)) {
        _pendingPrunes.add(poster);
      }
      await _memoize(file);
      return file;
    } catch (_) {
      return null;
    } finally {
      await _deleteIfPresent(temp);
      await _deleteIfPresent(scaled);
    }
  }

  Future<void> _memoize(File file) async {
    try {
      final stat = await file.stat();
      if (stat.type == FileSystemEntityType.file && stat.size > 0) {
        _rememberVerified(file.path, stat);
      }
    } on FileSystemException {
      // Verification is optional after a successful write or touch.
    }
  }

  void _rememberVerified(String path, FileStat stat) {
    if (_closed) return;
    _verifiedCovers.remove(path);
    _verifiedCovers[path] = stat;
    while (_verifiedCovers.length > maxEntries * 2) {
      _verifiedCovers.remove(_verifiedCovers.keys.first);
    }
  }

  Future<bool> _isUsableCover(File file) async {
    final path = file.path;
    try {
      final stat = await file.stat();
      if (_closed) return false;
      if (stat.type != FileSystemEntityType.file) {
        _verifiedCovers.remove(path);
        return false;
      }
      if (stat.size <= 0) {
        _verifiedCovers.remove(path);
        await _deleteIfPresent(file);
        return false;
      }
      final verified = _verifiedCovers[path];
      if (verified != null &&
          verified.size == stat.size &&
          verified.modified == stat.modified) {
        return true;
      }
      final usable = await _coverIsDecodable(path);
      if (_closed) return false;
      if (!usable) {
        _verifiedCovers.remove(path);
        await _deleteIfPresent(file);
      } else {
        _rememberVerified(path, stat);
      }
      return usable;
    } catch (_) {
      _verifiedCovers.remove(path);
      return false;
    }
  }

  Future<void> _prune(bool poster) async {
    if (_closed) return;
    final entryLimit = poster ? 256 : heroFrames ? 12 : maxEntries;
    final byteLimit = poster ? 96 * 1024 * 1024 : heroFrames ? 24 * 1024 * 1024 : maxTotalBytes;
    try {
      final covers = <({File file, DateTime accessed, int size})>[];
      await for (final entity in _directory.list(followLinks: false)) {
        if (_closed) return;
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!_coverFileName.hasMatch(name) || name.startsWith('bgm_') != poster ||
            (!poster && name.startsWith('hero_') != heroFrames)) { continue; }
        final stat = await entity.stat();
        if (stat.type != FileSystemEntityType.file) continue;
        covers.add((file: entity, accessed: stat.modified, size: stat.size));
      }
      covers.sort((a, b) => b.accessed.compareTo(a.accessed));
      var kept = 0;
      var keptBytes = 0;
      for (final cover in covers) {
        if (_closed) return;
        final withinEntries = kept < entryLimit;
        // Always keep the newest entry so a single oversized cover is usable.
        final withinBytes =
            kept == 0 || keptBytes + cover.size <= byteLimit;
        if (withinEntries && withinBytes) {
          kept++;
          keptBytes += cover.size;
        } else {
          final current = await cover.file.stat();
          if (!_closed && current.modified == cover.accessed && current.size == cover.size) {
            await _deleteIfPresent(cover.file);
          }
        }
      }
    } on FileSystemException {
      // The next successful write can retry eviction.
    }
  }

  Future<void> _deleteIfPresent(File file) async {
    _verifiedCovers.remove(file.path);
    try {
      await file.delete();
    } on FileSystemException {
      // Already moved/removed, or temporarily in use.
    }
  }

  /// Starts first-page decodes together. The startup splash can take the
  /// ready subset at its deadline while the home view can wait in background.
  Future<Map<String, File>> precacheTopEntries(
    BuildContext context,
    Iterable<RecentWatchEntry> entries, {
    Duration? timeout = const Duration(milliseconds: 450),
  }) async {
    if (timeout != null && timeout <= Duration.zero) return const {};
    final files = <String, File>{};
    for (final entry in entries.take(homeEntryLimit)) {
      final screenshot = entry.thumbnailKey;
      final bangumiKey = entry.bangumiCoverKey;
      if (screenshot != null) {
        final file = _fileFor(screenshot);
        if (file != null) files[screenshot] = file;
      }
      if (bangumiKey != null) {
        final coverFile = _fileFor(bangumiKey, bangumi: true);
        if (coverFile != null) files['bgm_$bangumiKey'] = coverFile;
      }
    }
    if (files.isEmpty) return const {};

    final ready = <String, File>{};
    final decodes = Future.wait<void>(files.entries.map((entry) async {
      final file = entry.value;
      try {
        final stat = await file.stat();
        if (_closed) return;
        if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
          await _deleteIfPresent(file);
          return;
        }
        if (!context.mounted) return;
        var failed = false;
        await precacheImage(
          FileImage(file),
          context,
          onError: (_, _) => failed = true,
        );
        if (_closed) return;
        if (failed) {
          await _deleteIfPresent(file);
          return;
        }
        await _touch(file);
        if (!_closed) ready[entry.key] = file;
      } catch (_) {
        // Missing, unreadable or undecodable covers use the home placeholder.
      }
    }));
    if (timeout == null) {
      await decodes;
    } else {
      await decodes.timeout(timeout, onTimeout: () => <void>[]);
    }
    return _closed ? const {} : Map<String, File>.unmodifiable(ready);
  }

  Future<void> _touch(File file) async {
    try {
      await file.setLastModified(DateTime.now());
      if (_verifiedCovers.containsKey(file.path)) await _memoize(file);
    } on FileSystemException {
      // The cover may have been evicted after decoding.
    }
  }
}

final class _CoverPrepResult {
  const _CoverPrepResult(this.ok, [this.downscaled = false]);

  final bool ok;
  final bool downscaled;
}

/// Validates an encoded cover and downsamples oversized images before they
/// reach the disk cache. Engine codecs stay on the root isolate; pixel scaling
/// and the final file write run on a worker isolate.
///
/// Downsampled covers are re-encoded as PNG; the `.jpg` suffix is a stable
/// cache-key name, not a format marker.
Future<_CoverPrepResult> _prepareCover(
  String sourcePath,
  String scaledPath,
  int maxDimension,
) async {
  ui.Codec? codec;
  ui.Image? frame;
  ui.Image? scaled;
  try {
    final bytes = await File(sourcePath).readAsBytes();
    if (bytes.isEmpty) return const _CoverPrepResult(false);
    codec = await ui.instantiateImageCodec(bytes);
    frame = (await codec.getNextFrame()).image;
    final width = frame.width;
    final height = frame.height;
    if (width <= 0 || height <= 0) return const _CoverPrepResult(false);
    final longest = math.max(width, height);
    if (longest <= maxDimension) return const _CoverPrepResult(true);

    final scale = maxDimension / longest;
    final targetWidth = math.max(
      1,
      math.min(maxDimension, (width * scale).round()),
    );
    final targetHeight = math.max(
      1,
      math.min(maxDimension, (height * scale).round()),
    );
    final rgba = await frame.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (rgba == null || rgba.lengthInBytes != width * height * 4) {
      return const _CoverPrepResult(false);
    }
    final source = rgba.buffer.asUint8List(
      rgba.offsetInBytes,
      rgba.lengthInBytes,
    );
    final pixels = await Isolate.run(
      () => _scaleRgbaArea(source, width, height, targetWidth, targetHeight),
    );
    scaled = await _decodeRgba(pixels, targetWidth, targetHeight);
    final written = await _writePng(scaledPath, scaled);
    return _CoverPrepResult(written, written);
  } catch (_) {
    return const _CoverPrepResult(false);
  } finally {
    frame?.dispose();
    scaled?.dispose();
    codec?.dispose();
  }
}

/// A cache hit must decode cleanly or the file is discarded.
Future<bool> _coverIsDecodable(String path) async {
  ui.Codec? codec;
  ui.Image? image;
  try {
    final bytes = await File(path).readAsBytes();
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

Future<ui.Image> _decodeRgba(Uint8List pixels, int width, int height) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(pixels);
  final descriptor = ui.ImageDescriptor.raw(
    buffer,
    width: width,
    height: height,
    rowBytes: width * 4,
    pixelFormat: ui.PixelFormat.rgba8888,
  );
  ui.Codec? codec;
  try {
    codec = await descriptor.instantiateCodec();
    return (await codec.getNextFrame()).image;
  } finally {
    codec?.dispose();
    descriptor.dispose();
    buffer.dispose();
  }
}

/// Area-average downsample. Runs on a worker isolate and averages all four
/// channels together, preserving premultiplied alpha.
Uint8List _scaleRgbaArea(
  Uint8List source,
  int sourceWidth,
  int sourceHeight,
  int targetWidth,
  int targetHeight,
) {
  if (targetWidth <= 0 ||
      targetHeight <= 0 ||
      sourceWidth <= 0 ||
      sourceHeight <= 0) {
    return Uint8List(0);
  }
  final target = Uint8List(targetWidth * targetHeight * 4);
  final xRatio = sourceWidth / targetWidth;
  final yRatio = sourceHeight / targetHeight;
  final xStarts = Int32List(targetWidth);
  final xEnds = Int32List(targetWidth);
  for (var x = 0; x < targetWidth; x++) {
    final sx = (x * xRatio).floor();
    xStarts[x] = sx;
    xEnds[x] = math.min(
      sourceWidth,
      math.max(sx + 1, ((x + 1) * xRatio).ceil()),
    );
  }
  for (var y = 0; y < targetHeight; y++) {
    final sourceYStart = (y * yRatio).floor();
    final sourceYEnd = math.min(
      sourceHeight,
      math.max(sourceYStart + 1, ((y + 1) * yRatio).ceil()),
    );
    for (var x = 0; x < targetWidth; x++) {
      final sourceXStart = xStarts[x];
      final sourceXEnd = xEnds[x];
      var red = 0;
      var green = 0;
      var blue = 0;
      var alpha = 0;
      var count = 0;
      for (var sourceY = sourceYStart; sourceY < sourceYEnd; sourceY++) {
        var index = (sourceY * sourceWidth + sourceXStart) * 4;
        for (var sourceX = sourceXStart; sourceX < sourceXEnd; sourceX++) {
          red += source[index];
          green += source[index + 1];
          blue += source[index + 2];
          alpha += source[index + 3];
          index += 4;
          count++;
        }
      }
      final offset = (y * targetWidth + x) * 4;
      target[offset] = red ~/ count;
      target[offset + 1] = green ~/ count;
      target[offset + 2] = blue ~/ count;
      target[offset + 3] = alpha ~/ count;
    }
  }
  return target;
}

Future<bool> _writePng(String path, ui.Image image) async {
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  if (png == null || png.lengthInBytes == 0) return false;
  final bytes = png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
  return Isolate.run(() {
    File(path).writeAsBytesSync(bytes, flush: true);
    return true;
  });
}
