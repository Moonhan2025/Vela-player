import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

final class _TintCacheEntry {
  const _TintCacheEntry(this.modifiedMs, this.tint);

  final int modifiedMs;
  final int? tint;
}

/// Samples local cover files on demand. Each revision is cached independently.
class CoverTintSampler {
  CoverTintSampler({this.capacity = 32}) : assert(capacity > 0);

  final int capacity;
  final _cache = <String, _TintCacheEntry>{};
  final _pending = <(String, int), Future<int?>>{};
  String? _mruPath;

  Future<int?> sample(File file) async {
    final path = file.path;
    final FileStat stat;
    try {
      stat = file.statSync();
    } on FileSystemException {
      _cache.remove(path);
      if (_mruPath == path) _mruPath = null;
      return null;
    }
    if (stat.type != FileSystemEntityType.file) {
      _cache.remove(path);
      if (_mruPath == path) _mruPath = null;
      return null;
    }

    final modifiedMs = stat.modified.millisecondsSinceEpoch;
    final cached = _cache[path];
    if (cached != null && cached.modifiedMs == modifiedMs) {
      if (_cache.length > 1 && _mruPath != path) {
        _cache.remove(path);
        _cache[path] = cached;
        _mruPath = path;
      }
      return cached.tint;
    }
    if (cached != null) {
      _cache.remove(path);
      if (_mruPath == path) _mruPath = null;
    }

    final pendingKey = (path, modifiedMs);
    return _pending.putIfAbsent(pendingKey, () async {
      try {
        final tint = await _decode(file);
        _cache.remove(path);
        _cache[path] = _TintCacheEntry(modifiedMs, tint);
        _mruPath = path;
        while (_cache.length > capacity) {
          final evicted = _cache.keys.first;
          _cache.remove(evicted);
          if (_mruPath == evicted) _mruPath = null;
        }
        return tint;
      } finally {
        _pending.remove(pendingKey);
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
      return extractMutedAmbientTintFromRgba(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        image.width,
        image.height,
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

/// Extracts an opaque muted tint from straight (unpremultiplied) RGBA.
int? extractMutedAmbientTintFromRgba(Uint8List rgba, int width, int height) {
  final len = rgba.length;
  if (width <= 0 || height <= 0 ||
      width > len ~/ 4 ~/ height || width * height * 4 != len) {
    return null;
  }
  var redSum = 0;
  var greenSum = 0;
  var blueSum = 0;
  var totalSum = 0;
  for (var i = 0; i < len; i += 4) {
    final alpha = rgba[i + 3];
    if (alpha < 32) continue;
    final r = rgba[i];
    final g = rgba[i + 1];
    final b = rgba[i + 2];
    final high = r >= g ? (r >= b ? r : b) : (g >= b ? g : b);
    if (high < 36) continue;
    final low = r <= g ? (r <= b ? r : b) : (g <= b ? g : b);
    final chroma = high - low;
    if (chroma < 16) continue;
    final ah = alpha * high;
    redSum += (r - low) * ah;
    greenSum += (g - low) * ah;
    blueSum += (b - low) * ah;
    totalSum += chroma * ah;
  }
  if (totalSum < width * height * 130050) return null;
  final invTotal = 34.0 / totalSum;
  final mr = (46 + redSum * invTotal).round();
  final mg = (46 + greenSum * invTotal).round();
  final mb = (46 + blueSum * invTotal).round();
  return 0xFF000000 | (mr << 16) | (mg << 8) | mb;
}
