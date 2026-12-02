import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'libmpv_thumbnail_worker.dart';

/// Immutable decoded seekbar thumbnail frame for a quantized timestamp bucket.
@immutable
class ThumbnailPreviewResult {
  const ThumbnailPreviewResult({
    required this.bucketSeconds,
    required this.width,
    required this.height,
    required this.rgbaBytes,
  });

  /// Quantized timestamp bucket in seconds (e.g. `0`, `2`, `4`, ...).
  final int bucketSeconds;
  final int width;
  final int height;
  final Uint8List rgbaBytes;
}

/// Low-level frame decoder contract used by [ThumbnailPreviewService].
abstract interface class ThumbnailFrameDecoder {
  Future<void> open(String locator);

  Future<Uint8List?> decodeFrameAt(
    Duration position, {
    required int width,
    required int height,
  });

  Future<void> close();

  Future<void> dispose();
}

/// Debounced, generation-fenced, fail-open thumbnail preview coordinator.
abstract interface class ThumbnailPreviewService {
  Future<void> setMediaSource(String? locator, {Duration? duration});

  Future<ThumbnailPreviewResult?> requestThumbnail(Duration position);

  void cancelPending();

  Future<void> dispose();
}

final class _PendingThumbnailRequest {
  _PendingThumbnailRequest({
    required this.bucketSeconds,
    required this.position,
    required this.generation,
    required this.completer,
  });

  final int bucketSeconds;
  final Duration position;
  final int generation;
  final Completer<ThumbnailPreviewResult?> completer;
  bool readyToDecode = false;
}

/// Default [ThumbnailPreviewService] with trailing hover debounce, single-slot
/// latest-wins coalescing, bucketed in-memory LRU cache, generation fencing,
/// idle decoder auto-release, and 100% fail-open error isolation.
class DefaultThumbnailPreviewService implements ThumbnailPreviewService {
  DefaultThumbnailPreviewService({
    ThumbnailFrameDecoder? decoder,
    String? libmpvPath,
    this.width = 224,
    this.height = 126,
    this.debounceDuration = const Duration(milliseconds: 70),
    int? bucketSeconds,
    this.maxCacheEntries = 60,
    this.idleTimeout = const Duration(seconds: 120),
  }) : _decoder =
           decoder ?? LibmpvThumbnailFrameDecoder(libmpvPath: libmpvPath),
       _configuredBucketSeconds = bucketSeconds;

  final ThumbnailFrameDecoder _decoder;
  final int width;
  final int height;
  final Duration debounceDuration;
  final int? _configuredBucketSeconds;
  final int maxCacheEntries;
  final Duration idleTimeout;

  // Dart map literals are LinkedHashMap instances preserving insertion order,
  // allowing O(1) LRU refresh/eviction without extra dependencies.
  final Map<int, ThumbnailPreviewResult> _cache =
      <int, ThumbnailPreviewResult>{};

  int _generation = 0;
  String? _activeLocator;
  String? _openedLocator;
  Duration? _mediaDuration;
  bool _decoderOpened = false;
  bool _decoding = false;
  bool _disposed = false;
  bool _enabled = true;

  Timer? _debounceTimer;
  Timer? _idleTimer;
  _PendingThumbnailRequest? _pendingSlot;
  Completer<ThumbnailPreviewResult?>? _inFlightCompleter;

  /// Effective quantization bucket step in seconds for the current media.
  int get bucketSeconds {
    final configured = _configuredBucketSeconds;
    if (configured != null) {
      return configured < 1 ? 1 : configured;
    }
    final duration = _mediaDuration;
    if (duration != null &&
        duration > Duration.zero &&
        duration < const Duration(minutes: 10)) {
      return 1;
    }
    return 2;
  }

  void setEnabled(bool enabled) {
    if (_enabled == enabled || _disposed) return;
    _enabled = enabled;
    if (!enabled) cancelPending();
  }

  @override
  Future<void> setMediaSource(String? locator, {Duration? duration}) async {
    if (_disposed) {
      return;
    }
    final normalized = _normalizeLocalLocator(locator);
    final previousLocator = _activeLocator;
    final previousBucket = bucketSeconds;

    _generation++;
    _cancelPendingInternal();
    _idleTimer?.cancel();
    _idleTimer = null;

    _activeLocator = normalized;
    _mediaDuration = duration;

    final sameActiveFile =
        normalized != null &&
        normalized == previousLocator &&
        previousBucket == bucketSeconds;

    if (!sameActiveFile) {
      _cache.clear();
    }

    if (normalized == null || normalized != _openedLocator) {
      if (_decoderOpened || _openedLocator != null || _decoding) {
        await _closeDecoderSafely();
      }
    }
  }

  @override
  Future<ThumbnailPreviewResult?> requestThumbnail(Duration position) =>
      _requestThumbnail(position, debounceDuration);

  /// Dragging already coalesces at the seek bar while a frame is in flight.
  Future<ThumbnailPreviewResult?> requestScrubThumbnail(Duration position) =>
      _requestThumbnail(position, Duration.zero);

  Future<ThumbnailPreviewResult?> _requestThumbnail(
    Duration position,
    Duration delay,
  ) async {
    if (_disposed ||
        !_enabled ||
        _activeLocator == null ||
        width <= 0 ||
        height <= 0) {
      return null;
    }

    final clamped = _clampPosition(position);
    final step = bucketSeconds;
    final bucket = (clamped.inSeconds ~/ step) * step;

    final cached = _cache.remove(bucket);
    if (cached != null) {
      _cancelPendingInternal();
      _cache[bucket] = cached;
      _touchIdleTimer();
      return cached;
    }

    _cancelPendingInternal();
    _touchIdleTimer();

    final req = _PendingThumbnailRequest(
      bucketSeconds: bucket,
      position: Duration(seconds: bucket),
      generation: _generation,
      completer: Completer<ThumbnailPreviewResult?>(),
    );
    _pendingSlot = req;
    _debounceTimer = Timer(delay, () => _onDebounceFired(req));
    return req.completer.future;
  }

  @override
  void cancelPending() {
    if (_disposed) {
      return;
    }
    _cancelPendingInternal();
  }

  @override
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _generation++;
    _cancelPendingInternal();
    _idleTimer?.cancel();
    _idleTimer = null;
    _cache.clear();
    _activeLocator = null;
    _openedLocator = null;
    _decoderOpened = false;
    try {
      await _decoder.dispose();
    } catch (_) {
      // Fail-open: never surface decoder cleanup errors into UI.
    }
  }

  Duration _clampPosition(Duration position) {
    var clamped = position < Duration.zero ? Duration.zero : position;
    final maxDuration = _mediaDuration;
    if (maxDuration != null &&
        maxDuration > Duration.zero &&
        clamped > maxDuration) {
      clamped = maxDuration;
    }
    return clamped;
  }

  void _cancelPendingInternal() {
    _debounceTimer?.cancel();
    _debounceTimer = null;

    final pending = _pendingSlot;
    _pendingSlot = null;
    if (pending != null) {
      _completeNull(pending.completer);
    }

    final inFlight = _inFlightCompleter;
    _inFlightCompleter = null;
    if (inFlight != null) {
      _completeNull(inFlight);
    }
  }

  void _onDebounceFired(_PendingThumbnailRequest req) {
    _debounceTimer = null;
    if (_disposed ||
        !identical(_pendingSlot, req) ||
        req.generation != _generation ||
        _activeLocator == null) {
      _completeNull(req.completer);
      if (identical(_pendingSlot, req)) {
        _pendingSlot = null;
      }
      return;
    }
    req.readyToDecode = true;
    if (!_decoding) {
      unawaited(_runDecodeLoop());
    }
  }

  Future<void> _runDecodeLoop() async {
    if (_decoding) {
      return;
    }
    _decoding = true;
    try {
      while (!_disposed) {
        final req = _pendingSlot;
        if (req == null || !req.readyToDecode) {
          break;
        }
        _pendingSlot = null;

        if (req.generation != _generation || _activeLocator == null) {
          _completeNull(req.completer);
          continue;
        }

        final cached = _cache.remove(req.bucketSeconds);
        if (cached != null) {
          _cache[req.bucketSeconds] = cached;
          _completeValue(req.completer, cached);
          continue;
        }

        final locator = _activeLocator!;
        final gen = req.generation;
        _inFlightCompleter = req.completer;

        try {
          if (!_decoderOpened || _openedLocator != locator) {
            if (_decoderOpened || _openedLocator != null) {
              await _closeDecoderSafely();
            }
            if (_disposed ||
                gen != _generation ||
                _activeLocator != locator) {
              _completeNull(req.completer);
              continue;
            }
            await _decoder.open(locator);
            if (_disposed ||
                gen != _generation ||
                _activeLocator != locator) {
              await _closeDecoderSafely();
              _completeNull(req.completer);
              continue;
            }
            _decoderOpened = true;
            _openedLocator = locator;
          }

          final bytes = await _decoder.decodeFrameAt(
            req.position,
            width: width,
            height: height,
          );

          if (_disposed ||
              gen != _generation ||
              _activeLocator != locator) {
            _completeNull(req.completer);
            continue;
          }

          final expectedLength = width * height * 4;
          if (bytes == null || bytes.length != expectedLength) {
            _completeNull(req.completer);
            continue;
          }

          final result = ThumbnailPreviewResult(
            bucketSeconds: req.bucketSeconds,
            width: width,
            height: height,
            rgbaBytes: bytes,
          );
          _putCache(req.bucketSeconds, result);
          _completeValue(req.completer, result);
        } catch (_) {
          _completeNull(req.completer);
        } finally {
          if (identical(_inFlightCompleter, req.completer)) {
            _inFlightCompleter = null;
          }
        }
      }
    } finally {
      _decoding = false;
      _touchIdleTimer();
    }
  }

  void _putCache(int bucket, ThumbnailPreviewResult result) {
    if (maxCacheEntries <= 0) {
      return;
    }
    _cache.remove(bucket);
    while (_cache.length >= maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[bucket] = result;
  }

  void _touchIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = null;
    if (_disposed || idleTimeout <= Duration.zero) {
      return;
    }
    if (!_decoderOpened && _pendingSlot == null && !_decoding) {
      return;
    }
    _idleTimer = Timer(idleTimeout, _onIdleTimeout);
  }

  void _onIdleTimeout() {
    _idleTimer = null;
    if (_disposed) {
      return;
    }
    if (_decoding || _pendingSlot != null) {
      _touchIdleTimer();
      return;
    }
    if (_decoderOpened || _openedLocator != null) {
      unawaited(_closeDecoderSafely());
    }
  }

  Future<void> _closeDecoderSafely() async {
    _decoderOpened = false;
    _openedLocator = null;
    try {
      await _decoder.close();
    } catch (_) {
      // Fail-open: swallow close failures.
    }
  }

  static void _completeNull(Completer<ThumbnailPreviewResult?> completer) {
    if (!completer.isCompleted) {
      completer.complete(null);
    }
  }

  static void _completeValue(
    Completer<ThumbnailPreviewResult?> completer,
    ThumbnailPreviewResult value,
  ) {
    if (!completer.isCompleted) {
      completer.complete(value);
    }
  }

  /// Accepts local filesystem paths (Windows drive, UNC, POSIX/relative) and
  /// `file://` URIs; rejects remote/unsupported schemes by returning `null`.
  static String? _normalizeLocalLocator(String? locator) {
    if (locator == null) {
      return null;
    }
    final trimmed = locator.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    if (trimmed.startsWith(r'\\')) {
      return trimmed;
    }
    if (trimmed.length >= 3 &&
        _isAsciiAlpha(trimmed.codeUnitAt(0)) &&
        trimmed.codeUnitAt(1) == 58 &&
        (trimmed.codeUnitAt(2) == 92 || trimmed.codeUnitAt(2) == 47)) {
      return trimmed;
    }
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
      return null;
    }
    return trimmed;
  }

  static bool _isAsciiAlpha(int codeUnit) {
    return (codeUnit >= 65 && codeUnit <= 90) ||
        (codeUnit >= 97 && codeUnit <= 122);
  }
}
