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
  /// Whether the decoder currently holds an open media session ready to decode.
  bool get isOpen;

  /// Opens [locator] for frame extraction. Returns `true` only when the worker
  /// successfully initialized and verified a decodable video stream.
  Future<bool> open(String locator);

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
    this.width = 168,
    this.height = 94,
    this.debounceDuration = const Duration(milliseconds: 70),
    int? bucketSeconds,
    this.maxCacheEntries = 60,
    this.idleTimeout = const Duration(seconds: 120),
    this.openRetryBackoff = const Duration(milliseconds: 350),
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
  final Duration openRetryBackoff;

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
  int _consecutiveOpenFailures = 0;
  DateTime? _nextOpenRetryAt;

  Timer? _debounceTimer;
  Timer? _idleTimer;
  _PendingThumbnailRequest? _pendingSlot;
  int? _inFlightBucket;
  Completer<ThumbnailPreviewResult?>? _inFlightCompleter;

  /// Effective quantization bucket step in seconds for hover previews.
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

  /// Quantization bucket step in seconds while actively dragging the seekbar.
  /// Uses crisp 1s granularity unless an explicit [bucketSeconds] was configured.
  int get scrubBucketSeconds {
    final configured = _configuredBucketSeconds;
    if (configured != null) {
      return configured < 1 ? 1 : configured;
    }
    return 1;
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

    _activeLocator = normalized;
    _mediaDuration = duration;

    final sameActiveFile =
        normalized != null &&
        normalized == previousLocator &&
        previousBucket == bucketSeconds;

    if (sameActiveFile) {
      return;
    }

    _generation++;
    _cancelPendingInternal();
    _idleTimer?.cancel();
    _idleTimer = null;
    _consecutiveOpenFailures = 0;
    _nextOpenRetryAt = null;
    _cache.clear();

    if (normalized == null || normalized != _openedLocator) {
      if (_decoderOpened || _openedLocator != null || _decoding) {
        await _closeDecoderSafely();
      }
    }
  }

  @override
  Future<ThumbnailPreviewResult?> requestThumbnail(Duration position) =>
      _requestThumbnail(position, debounceDuration);

  /// Dragging already coalesces at the seek bar while a frame is in flight
  /// and uses 1s bucket granularity for responsive scrubbing.
  Future<ThumbnailPreviewResult?> requestScrubThumbnail(Duration position) =>
      _requestThumbnail(
        position,
        Duration.zero,
        stepOverride: scrubBucketSeconds,
      );

  Future<ThumbnailPreviewResult?> _requestThumbnail(
    Duration position,
    Duration delay, {
    int? stepOverride,
  }) async {
    if (_disposed ||
        !_enabled ||
        _activeLocator == null ||
        width <= 0 ||
        height <= 0) {
      return null;
    }

    final clamped = _clampPosition(position);
    final step = stepOverride ?? bucketSeconds;
    final bucket = (clamped.inSeconds ~/ step) * step;

    final cached = _cache.remove(bucket);
    if (cached != null) {
      _cancelPendingInternal();
      _cache[bucket] = cached;
      _touchIdleTimer();
      return cached;
    }

    // Do not kill an active decode or pending debounce for the exact same
    // bucket when the pointer moves a few pixels inside it.
    final inFlight = _inFlightCompleter;
    if (inFlight != null &&
        !inFlight.isCompleted &&
        _inFlightBucket == bucket) {
      _cancelPendingQueueOnly();
      _touchIdleTimer();
      return inFlight.future;
    }

    final existingPending = _pendingSlot;
    if (existingPending != null &&
        existingPending.bucketSeconds == bucket &&
        existingPending.generation == _generation &&
        !existingPending.completer.isCompleted) {
      if (delay <= Duration.zero && !existingPending.readyToDecode) {
        _debounceTimer?.cancel();
        _onDebounceFired(existingPending);
      }
      _touchIdleTimer();
      return existingPending.completer.future;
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
    if (delay <= Duration.zero) {
      _onDebounceFired(req);
    } else {
      _debounceTimer = Timer(delay, () => _onDebounceFired(req));
    }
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

  void _cancelPendingQueueOnly() {
    _debounceTimer?.cancel();
    _debounceTimer = null;

    final pending = _pendingSlot;
    _pendingSlot = null;
    if (pending != null) {
      _completeNull(pending.completer);
    }
  }

  void _cancelPendingInternal() {
    _cancelPendingQueueOnly();

    final inFlight = _inFlightCompleter;
    _inFlightCompleter = null;
    _inFlightBucket = null;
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
        _inFlightBucket = req.bucketSeconds;
        _inFlightCompleter = req.completer;

        try {
          final ready = await _ensureDecoderOpen(locator, gen);
          if (!ready ||
              _disposed ||
              gen != _generation ||
              _activeLocator != locator) {
            _completeNull(req.completer);
            continue;
          }

          var bytes = await _decoder.decodeFrameAt(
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

          // If the worker crashed or timed out mid-decode, clear stale open
          // state and retry opening once so the next frame self-heals.
          if (bytes == null && !_decoder.isOpen) {
            await _closeDecoderSafely();
            final reopened = await _ensureDecoderOpen(locator, gen);
            if (reopened &&
                !_disposed &&
                gen == _generation &&
                _activeLocator == locator) {
              bytes = await _decoder.decodeFrameAt(
                req.position,
                width: width,
                height: height,
              );
            }
          }

          if (_disposed ||
              gen != _generation ||
              _activeLocator != locator) {
            _completeNull(req.completer);
            continue;
          }

          final expectedLength = width * height * 4;
          if (bytes == null || bytes.length != expectedLength) {
            if (!_decoder.isOpen) {
              _decoderOpened = false;
              _openedLocator = null;
            }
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
          if (!_decoder.isOpen) {
            _decoderOpened = false;
            _openedLocator = null;
          }
          _completeNull(req.completer);
        } finally {
          if (identical(_inFlightCompleter, req.completer)) {
            _inFlightCompleter = null;
            _inFlightBucket = null;
          }
        }
      }
    } finally {
      _decoding = false;
      _touchIdleTimer();
    }
  }

  Future<bool> _ensureDecoderOpen(String locator, int gen) async {
    if (_decoderOpened && _openedLocator == locator && _decoder.isOpen) {
      return true;
    }
    if (_decoderOpened || _openedLocator != null) {
      await _closeDecoderSafely();
    }
    if (_disposed || gen != _generation || _activeLocator != locator) {
      return false;
    }
    final retryAt = _nextOpenRetryAt;
    if (retryAt != null && DateTime.now().isBefore(retryAt)) {
      return false;
    }

    bool opened = false;
    try {
      opened = await _decoder.open(locator);
    } catch (_) {
      opened = false;
    }
    if (_disposed || gen != _generation || _activeLocator != locator) {
      await _closeDecoderSafely();
      return false;
    }
    if (!opened) {
      await _closeDecoderSafely();
      _consecutiveOpenFailures++;
      if (_consecutiveOpenFailures >= 2 && openRetryBackoff > Duration.zero) {
        _nextOpenRetryAt = DateTime.now().add(openRetryBackoff);
      }
      return false;
    }

    _decoderOpened = true;
    _openedLocator = locator;
    _consecutiveOpenFailures = 0;
    _nextOpenRetryAt = null;
    return true;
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
