import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show compute;

/// Samples local cover files on demand. Each revision is cached independently.
class CoverTintSampler {
  CoverTintSampler({this.capacity = 32}) : assert(capacity > 0);

  final int capacity;
  final _cache = <(String, int), int?>{};
  final _pending = <(String, int), Future<int?>>{};

  Future<int?> sample(File file) async {
    final FileStat stat;
    try {
      stat = await file.stat();
    } on FileSystemException {
      return null;
    }
    if (stat.type != FileSystemEntityType.file) return null;
    final key = (file.path, stat.modified.millisecondsSinceEpoch);
    if (_cache.containsKey(key)) {
      final hit = _cache.remove(key);
      _cache[key] = hit;
      return hit;
    }
    return _pending.putIfAbsent(key, () async {
      try {
        final tint = await _decode(file);
        _cache[key] = tint;
        while (_cache.length > capacity) {
          _cache.remove(_cache.keys.first);
        }
        return tint;
      } finally {
        _pending.remove(key);
      }
    });
  }

  Future<int?> _decode(File file) async {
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
      const maxSide = 24;
      final scale = math.min(1.0, maxSide / math.max(width, height));
      codec = await descriptor.instantiateCodec(
        targetWidth: math.max(1, (width * scale).round()),
        targetHeight: math.max(1, (height * scale).round()),
      );
      image = (await codec.getNextFrame()).image;
      final data = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      if (data == null) return null;
      return await compute(_extractTint, (
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        image.width,
        image.height,
      ));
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

int? _extractTint((Uint8List, int, int) image) =>
    extractMutedAmbientTintFromRgba(image.$1, image.$2, image.$3);

/// Extracts an opaque muted tint from straight (unpremultiplied) RGBA.
int? extractMutedAmbientTintFromRgba(Uint8List rgba, int width, int height) {
  if (width <= 0 || height <= 0 ||
      width > rgba.length ~/ 4 ~/ height || width * height * 4 != rgba.length) {
    return null;
  }
  var red = 0.0;
  var green = 0.0;
  var blue = 0.0;
  var total = 0.0;
  for (var i = 0; i < rgba.length; i += 4) {
    final r = rgba[i];
    final g = rgba[i + 1];
    final b = rgba[i + 2];
    final high = math.max(r, math.max(g, b));
    final low = math.min(r, math.min(g, b));
    final chroma = high - low;
    final alpha = rgba[i + 3];
    if (high < 36 || chroma < 16 || alpha < 32) continue;
    final weight = chroma * (alpha / 255) * (high / 255);
    red += (r - low) / chroma * weight;
    green += (g - low) / chroma * weight;
    blue += (b - low) / chroma * weight;
    total += weight;
  }
  if (total < width * height * 2) return null;
  int mute(double channel) => (46 + 34 * channel / total).round();
  return 0xFF000000 | (mute(red) << 16) | (mute(green) << 8) | mute(blue);
}
