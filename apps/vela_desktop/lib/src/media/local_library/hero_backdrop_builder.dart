import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show immutable, visibleForTesting;

@immutable
final class HeroBackdropResult {
  const HeroBackdropResult({
    required this.cacheKey,
    required this.revision,
    required this.width,
    required this.height,
    required this.thumbWidth,
    required this.thumbHeight,
    required this.rgbaBytes,
  });

  final String cacheKey;
  final String revision;
  final int width;
  final int height;
  final int thumbWidth;
  final int thumbHeight;
  final Uint8List rgbaBytes;

  int get byteLength => rgbaBytes.length;

  /// Converts [rgbaBytes] into a `ui.Image` for custom painting without any
  /// `BackdropFilter`. Caller owns and must dispose the returned image.
  Future<ui.Image> toUiImage() async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(rgbaBytes);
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
}

typedef _HeroCacheKey = ({String key, int width, int height});

final class _HeroCacheEntry {
  const _HeroCacheEntry(this.revision, this.result);
  final String revision;
  final HeroBackdropResult result;
}

/// Pure-CPU cinema Hero backdrop helper for vertical or missing landscape art.
///
/// Runs 32px area-average downsampling followed by bilinear stretch upscaling
/// inside a background Dart [Isolate] (`Isolate.run`), avoiding `BackdropFilter`
/// and bounding memory via revision-aware LRU eviction.
class HeroBackdropBuilder {
  HeroBackdropBuilder({
    this.maxEntries = 16,
    this.maxTotalBytes = 4 * 1024 * 1024,
    this.downsampleMaxDimension = 32,
  }) : assert(maxEntries > 0),
       assert(maxTotalBytes > 0),
       assert(downsampleMaxDimension > 0);

  final int maxEntries;
  final int maxTotalBytes;
  final int downsampleMaxDimension;

  final _cache = <_HeroCacheKey, _HeroCacheEntry>{};
  final _pending = <(_HeroCacheKey, String), Future<HeroBackdropResult?>>{};
  int _totalBytes = 0;

  @visibleForTesting
  int get cacheEntryCount => _cache.length;

  @visibleForTesting
  int get totalCachedBytes => _totalBytes;

  void invalidate(String cacheKey) {
    final keysToRemove = _cache.keys
        .where((k) => k.key == cacheKey)
        .toList(growable: false);
    for (final k in keysToRemove) {
      final removed = _cache.remove(k);
      if (removed != null) _totalBytes -= removed.result.byteLength;
    }
  }

  void clear() {
    _cache.clear();
    _totalBytes = 0;
  }

  /// Reads and decodes [file] on the root isolate (pre-capped at 128px for
  /// bounded memory), then downsamples to `<= 32px` and bilinearly upscales to
  /// `outputWidth x outputHeight` inside a background Isolate.
  Future<HeroBackdropResult?> buildFromFile(
    File file, {
    String? revision,
    int outputWidth = 160,
    int outputHeight = 90,
  }) async {
    if (outputWidth <= 0 || outputHeight <= 0) return null;
    final path = file.path;
    final FileStat stat;
    try {
      stat = await file.stat();
    } on FileSystemException {
      invalidate(path);
      return null;
    }
    if (stat.type != FileSystemEntityType.file || stat.size <= 0) {
      invalidate(path);
      return null;
    }

    final effectiveRevision =
        revision ?? '${stat.modified.millisecondsSinceEpoch}:${stat.size}';
    final cacheId = (key: path, width: outputWidth, height: outputHeight);
    final hit = _lookupCache(cacheId, effectiveRevision);
    if (hit != null) return hit;

    final pendingKey = (cacheId, effectiveRevision);
    final maxThumbDim = downsampleMaxDimension;
    return _pending.putIfAbsent(pendingKey, () async {
      try {
        final decoded = await _decodeFileToSmallRgba(file, maxPreDecodeDim: 128);
        if (decoded == null) return null;
        final built = await _runBackdropIsolate(
          decoded.rgba,
          sourceWidth: decoded.width,
          sourceHeight: decoded.height,
          downsampleMaxDimension: maxThumbDim,
          outputWidth: outputWidth,
          outputHeight: outputHeight,
        );
        if (built == null) return null;
        final result = HeroBackdropResult(
          cacheKey: path,
          revision: effectiveRevision,
          width: outputWidth,
          height: outputHeight,
          thumbWidth: built.thumbWidth,
          thumbHeight: built.thumbHeight,
          rgbaBytes: built.rgbaBytes,
        );
        _storeCache(cacheId, effectiveRevision, result);
        return result;
      } catch (_) {
        return null;
      } finally {
        _pending.remove(pendingKey);
      }
    });
  }

  /// Processes raw RGBA8888 / straight-RGBA pixels in a background Isolate
  /// (32px downsample + bilinear stretch) with LRU + [revision] caching.
  Future<HeroBackdropResult?> buildFromRgba(
    Uint8List rgba, {
    required int sourceWidth,
    required int sourceHeight,
    required String cacheKey,
    String revision = '0',
    int outputWidth = 160,
    int outputHeight = 90,
  }) async {
    if (sourceWidth <= 0 ||
        sourceHeight <= 0 ||
        outputWidth <= 0 ||
        outputHeight <= 0 ||
        rgba.length != sourceWidth * sourceHeight * 4) {
      return null;
    }
    final cacheId = (key: cacheKey, width: outputWidth, height: outputHeight);
    final hit = _lookupCache(cacheId, revision);
    if (hit != null) return hit;

    final pendingKey = (cacheId, revision);
    final maxThumbDim = downsampleMaxDimension;
    return _pending.putIfAbsent(pendingKey, () async {
      try {
        final copy = Uint8List.fromList(rgba);
        final built = await _runBackdropIsolate(
          copy,
          sourceWidth: sourceWidth,
          sourceHeight: sourceHeight,
          downsampleMaxDimension: maxThumbDim,
          outputWidth: outputWidth,
          outputHeight: outputHeight,
        );
        if (built == null) return null;
        final result = HeroBackdropResult(
          cacheKey: cacheKey,
          revision: revision,
          width: outputWidth,
          height: outputHeight,
          thumbWidth: built.thumbWidth,
          thumbHeight: built.thumbHeight,
          rgbaBytes: built.rgbaBytes,
        );
        _storeCache(cacheId, revision, result);
        return result;
      } catch (_) {
        return null;
      } finally {
        _pending.remove(pendingKey);
      }
    });
  }

  HeroBackdropResult? _lookupCache(_HeroCacheKey key, String revision) {
    final entry = _cache.remove(key);
    if (entry == null) return null;
    if (entry.revision != revision) {
      _totalBytes -= entry.result.byteLength;
      return null;
    }
    _cache[key] = entry;
    return entry.result;
  }

  void _storeCache(
    _HeroCacheKey key,
    String revision,
    HeroBackdropResult result,
  ) {
    final previous = _cache.remove(key);
    if (previous != null) _totalBytes -= previous.result.byteLength;

    _cache[key] = _HeroCacheEntry(revision, result);
    _totalBytes += result.byteLength;

    while (_cache.length > maxEntries ||
        (_cache.length > 1 && _totalBytes > maxTotalBytes)) {
      final oldestKey = _cache.keys.first;
      final evicted = _cache.remove(oldestKey);
      if (evicted != null) _totalBytes -= evicted.result.byteLength;
    }
  }

  static Future<({Uint8List rgbaBytes, int thumbWidth, int thumbHeight})?>
  _runBackdropIsolate(
    Uint8List sourceRgba, {
    required int sourceWidth,
    required int sourceHeight,
    required int downsampleMaxDimension,
    required int outputWidth,
    required int outputHeight,
  }) => Isolate.run(
    () => build32pxBilinearBackdropPixels(
      sourceRgba,
      sourceWidth: sourceWidth,
      sourceHeight: sourceHeight,
      downsampleMaxDimension: downsampleMaxDimension,
      outputWidth: outputWidth,
      outputHeight: outputHeight,
    ),
  );

  static Future<({Uint8List rgba, int width, int height})?>
  _decodeFileToSmallRgba(File file, {required int maxPreDecodeDim}) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final width = descriptor.width;
      final height = descriptor.height;
      if (width <= 0 || height <= 0) return null;
      final scale = math.min(1.0, maxPreDecodeDim / math.max(width, height));
      codec = await descriptor.instantiateCodec(
        targetWidth: math.max(1, (width * scale).round()),
        targetHeight: math.max(1, (height * scale).round()),
      );
      image = (await codec.getNextFrame()).image;
      final data = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
      if (data == null) return null;
      return (
        rgba: Uint8List.fromList(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        ),
        width: image.width,
        height: image.height,
      );
    } catch (_) {
      return null;
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }
}

/// Pure-Dart pixel pipeline executed inside a worker Isolate:
/// 1. Area-average downsample to `<= downsampleMaxDimension` (default 32px)
///    preserving aspect ratio.
/// 2. Bilinear stretch upscale to `outputWidth x outputHeight`.
({Uint8List rgbaBytes, int thumbWidth, int thumbHeight})?
build32pxBilinearBackdropPixels(
  Uint8List sourceRgba, {
  required int sourceWidth,
  required int sourceHeight,
  int downsampleMaxDimension = 32,
  required int outputWidth,
  required int outputHeight,
}) {
  if (sourceWidth <= 0 ||
      sourceHeight <= 0 ||
      downsampleMaxDimension <= 0 ||
      outputWidth <= 0 ||
      outputHeight <= 0 ||
      sourceRgba.length != sourceWidth * sourceHeight * 4) {
    return null;
  }

  final longest = math.max(sourceWidth, sourceHeight);
  final int thumbWidth;
  final int thumbHeight;
  final Uint8List thumbPixels;
  if (longest <= downsampleMaxDimension) {
    thumbWidth = sourceWidth;
    thumbHeight = sourceHeight;
    thumbPixels = sourceRgba;
  } else {
    final scale = downsampleMaxDimension / longest;
    thumbWidth = math.max(
      1,
      math.min(downsampleMaxDimension, (sourceWidth * scale).round()),
    );
    thumbHeight = math.max(
      1,
      math.min(downsampleMaxDimension, (sourceHeight * scale).round()),
    );
    thumbPixels = _areaAverageDownsampleRgba(
      sourceRgba,
      sourceWidth,
      sourceHeight,
      thumbWidth,
      thumbHeight,
    );
  }

  final stretched = _bilinearUpscaleRgba(
    thumbPixels,
    thumbWidth,
    thumbHeight,
    outputWidth,
    outputHeight,
  );
  return (
    rgbaBytes: stretched,
    thumbWidth: thumbWidth,
    thumbHeight: thumbHeight,
  );
}

Uint8List _areaAverageDownsampleRgba(
  Uint8List source,
  int sourceWidth,
  int sourceHeight,
  int targetWidth,
  int targetHeight,
) {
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
    final syStart = (y * yRatio).floor();
    final syEnd = math.min(
      sourceHeight,
      math.max(syStart + 1, ((y + 1) * yRatio).ceil()),
    );
    for (var x = 0; x < targetWidth; x++) {
      final sxStart = xStarts[x];
      final sxEnd = xEnds[x];
      var r = 0;
      var g = 0;
      var b = 0;
      var a = 0;
      var count = 0;
      for (var sy = syStart; sy < syEnd; sy++) {
        var idx = (sy * sourceWidth + sxStart) * 4;
        for (var sx = sxStart; sx < sxEnd; sx++) {
          r += source[idx];
          g += source[idx + 1];
          b += source[idx + 2];
          a += source[idx + 3];
          idx += 4;
          count++;
        }
      }
      final outIdx = (y * targetWidth + x) * 4;
      target[outIdx] = r ~/ count;
      target[outIdx + 1] = g ~/ count;
      target[outIdx + 2] = b ~/ count;
      target[outIdx + 3] = a ~/ count;
    }
  }
  return target;
}

Uint8List _bilinearUpscaleRgba(
  Uint8List source,
  int sourceWidth,
  int sourceHeight,
  int targetWidth,
  int targetHeight,
) {
  final out = Uint8List(targetWidth * targetHeight * 4);
  final maxX = (sourceWidth - 1).toDouble();
  final maxY = (sourceHeight - 1).toDouble();

  for (var y = 0; y < targetHeight; y++) {
    final gy =
        (targetHeight == 1 || sourceHeight == 1)
            ? 0.0
            : ((y + 0.5) * sourceHeight / targetHeight - 0.5).clamp(0.0, maxY);
    final y0 = gy.floor();
    final y1 = math.min(y0 + 1, sourceHeight - 1);
    final fy = gy - y0;
    final row0Offset = y0 * sourceWidth;
    final row1Offset = y1 * sourceWidth;

    for (var x = 0; x < targetWidth; x++) {
      final gx =
          (targetWidth == 1 || sourceWidth == 1)
              ? 0.0
              : ((x + 0.5) * sourceWidth / targetWidth - 0.5).clamp(0.0, maxX);
      final x0 = gx.floor();
      final x1 = math.min(x0 + 1, sourceWidth - 1);
      final fx = gx - x0;

      final i00 = (row0Offset + x0) * 4;
      final i10 = (row0Offset + x1) * 4;
      final i01 = (row1Offset + x0) * 4;
      final i11 = (row1Offset + x1) * 4;
      final outIdx = (y * targetWidth + x) * 4;

      for (var c = 0; c < 4; c++) {
        final top = source[i00 + c] + (source[i10 + c] - source[i00 + c]) * fx;
        final bot = source[i01 + c] + (source[i11 + c] - source[i01 + c]) * fx;
        out[outIdx + c] = (top + (bot - top) * fy).round().clamp(0, 255);
      }
    }
  }
  return out;
}
