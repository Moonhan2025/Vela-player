import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:vela_core/vela_core.dart';

typedef CoverTintPalette = ({int? whole, int? left, int? right});

final class _TintCacheEntry {
  const _TintCacheEntry(this.modifiedMs, this.tint);

  final int modifiedMs;
  final CoverTintPalette? tint;
}

/// Samples local cover files on demand. Each revision is cached independently.
class CoverTintSampler {
  CoverTintSampler({this.capacity = 32}) : assert(capacity > 0);

  final int capacity;
  final _cache = <String, _TintCacheEntry>{};
  final _pending = <(String, int), Future<CoverTintPalette?>>{};
  String? _mruPath;

  /// Extracts an ambient tint directly from straight RGBA pixels without disk I/O.
  int? sampleRgba(Uint8List rgba, int width, int height) =>
      extractMutedAmbientTintFromRgba(rgba, width, height);

  /// Evicts any cached tint for [path] so a subsequent sample reloads from disk.
  void invalidate(String path) {
    _cache.remove(path);
    if (_mruPath == path) _mruPath = null;
  }

  Future<int?> sample(File file) async => (await samplePalette(file))?.whole;

  Future<CoverTintPalette?> samplePalette(File file) async {
    final path = file.path;
    final FileStat stat;
    try {
      stat = await file.stat();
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

  Future<CoverTintPalette?> _decode(File file) async {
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
      final pixels = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      final w = image.width;
      final h = image.height;
      final whole = sampleRgba(pixels, w, h);
      // Keep both halves from this same 24px decode. Neutral regions borrow
      // the full artwork's tint instead of inventing a complementary hue.
      int? region(int start, int end) {
        final stride = (end - start) * 4;
        if (stride == 0 || end - start == w) return whole;
        final bytes = Uint8List(stride * h);
        for (var y = 0; y < h; y++) {
          bytes.setRange(y * stride, (y + 1) * stride, pixels, (y * w + start) * 4);
        }
        return sampleRgba(bytes, end - start, h) ?? whole;
      }

      return (whole: whole, left: region(0, w ~/ 2), right: region(w ~/ 2, w));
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

/// Extracts an ambient tint ARGB (`0xFFRRGGBB`) from straight (unpremultiplied)
/// RGBA pixels by delegating to [AmbientTintColor.extractFromRgba].
int? extractMutedAmbientTintFromRgba(Uint8List rgba, int width, int height) =>
    AmbientTintColor.extractFromRgba(rgba, width, height);
