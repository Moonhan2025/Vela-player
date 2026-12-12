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
    bool exact = true,
  });

  Future<void> close();

  Future<void> dispose();
}

/// Debounced, generation-fenced, fail-open thumbnail preview coordinator.
abstract interface class ThumbnailPreviewService {
  Future<void> setMediaSource(String? locator, {Duration? duration});

  Future<ThumbnailPreviewResult?> requestThumbnail(
    Duration position, {
    bool exact = true,
    int? bucketStepSeconds,
    bool immediate = false,
  });

  void cancelPending();

  Future<void> dispose();
}

typedef _ThumbnailKey = ({int bucket, int step, bool exact});

final class _PendingThumbnailRequest {
  _PendingThumbnailRequest(this.key, this.generation);

  final _ThumbnailKey key;
  final int generation;
  final completer = Completer<ThumbnailPreviewResult?>();
  bool readyToDecode = false;

  void discard() {
    if (!completer.isCompleted) completer.complete(null);
  }
}

/// Single-slot latest-wins decoding with an LRU cache and a resident decoder
/// that releases its file handle on session changes.
class DefaultThumbnailPreviewService implements ThumbnailPreviewService {
  DefaultThumbnailPreviewService({
    ThumbnailFrameDecoder? decoder,
    String? libmpvPath,
    this.width = 168,
    this.height = 94,
    this.debounceDuration = const Duration(milliseconds: 70),
    int? bucketSeconds,
    this.maxCacheEntries = 60,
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
  final Duration openRetryBackoff;

  // Map insertion order allows O(1) LRU refresh and eviction.
  final _cache = <_ThumbnailKey, ThumbnailPreviewResult>{};

  int _sessionGeneration = 0;
  int _opens = 0, _decodes = 0, _frames = 0, _displayed = 0;
  String? _failure;
  String _source = 'none';

  /// A pull-only snapshot. Never include locators, DLL paths or exception text.
  String get diagnostics =>
      'source=$_source enabled=$_enabled open=$_opens decode=$_decodes '
      'frames=$_frames displayed=$_displayed error=${_failure ?? 'none'}';

  void recordDisplay() => _displayed++;
  void recordPixelFailure() => _failure = 'decode.pixels';

  void _recordFailure(String stage) {
    final decoder = _decoder;
    _failure = decoder is LibmpvThumbnailFrameDecoder
        ? decoder.lastError ?? stage
        : stage;
  }

  String? _activeLocator;
  String? _openedLocator;
  Duration? _mediaDuration;
  Future<bool>? _opening;
  Future<void>? _releasing;
  Future<void>? _disposal;
  bool _decoding = false;
  bool _disposed = false;
  bool _enabled = true;
  int _consecutiveOpenFailures = 0;
  DateTime? _nextOpenRetryAt;

  Timer? _debounceTimer;
  _PendingThumbnailRequest? _pendingSlot;
  _PendingThumbnailRequest? _inFlight;

  /// Default step for callers that do not choose a bucket width.
  int get bucketSeconds {
    final configured = _configuredBucketSeconds;
    if (configured != null) return configured < 1 ? 1 : configured;
    final duration = _mediaDuration;
    return duration != null &&
            duration > Duration.zero &&
            duration < const Duration(minutes: 10)
        ? 1
        : 2;
  }

  int get scrubBucketSeconds {
    final configured = _configuredBucketSeconds;
    return configured == null || configured < 1 ? 1 : configured;
  }

  Future<void> setEnabled(bool enabled) {
    if (_disposed) return _disposal!;
    if (_enabled == enabled) return _releasing ?? Future<void>.value();
    _enabled = enabled;
    return enabled ? Future<void>.value() : _resetSession();
  }

  @override
  Future<void> setMediaSource(String? locator, {Duration? duration}) {
    if (_disposed) return _disposal!;
    final normalized = _normalizeLocalLocator(locator);
    _source = normalized != null
        ? 'local'
        : locator == null
        ? 'none'
        : 'unsupported';
    _mediaDuration = duration;
    if (normalized == _activeLocator) {
      return _releasing ?? Future<void>.value();
    }
    _activeLocator = normalized;
    return _resetSession();
  }

  /// Opens the current local source without fetching a frame.
  Future<void> prewarm() async {
    final locator = _activeLocator;
    if (locator != null) {
      await _ensureDecoderOpen(locator, _sessionGeneration);
    }
  }

  Future<void> _resetSession() {
    _sessionGeneration++;
    _opens = _decodes = _frames = _displayed = 0;
    _failure = null;
    cancelPending();
    _consecutiveOpenFailures = 0;
    _nextOpenRetryAt = null;
    _cache.clear();
    return _releaseDecoder();
  }

  @override
  Future<ThumbnailPreviewResult?> requestThumbnail(
    Duration position, {
    bool exact = true,
    int? bucketStepSeconds,
    bool immediate = false,
  }) async {
    if (_disposed ||
        !_enabled ||
        _activeLocator == null ||
        width <= 0 ||
        height <= 0) {
      return null;
    }
    final clamped = _clampPosition(position);
    final requestedStep = bucketStepSeconds ?? bucketSeconds;
    final step = requestedStep < 1 ? 1 : requestedStep;
    final key = (
      bucket: (clamped.inSeconds ~/ step) * step,
      step: step,
      exact: exact,
    );
    final delay = immediate ? Duration.zero : debounceDuration;

    final cached = _cache.remove(key);
    if (cached != null) {
      cancelPending();
      _cache[key] = cached;
      return cached;
    }

    // Keep the same future for micro-jitter inside a bucket.
    final inFlight = _inFlight;
    if (inFlight != null && inFlight.key == key) {
      _cancelPendingQueueOnly();
      return inFlight.completer.future;
    }

    final pending = _pendingSlot;
    if (pending != null && pending.key == key) {
      if (delay <= Duration.zero && !pending.readyToDecode) {
        _debounceTimer?.cancel();
        _onDebounceFired(pending);
      }
      return pending.completer.future;
    }

    // A moving keyframe already decoding is still useful. Only supersede
    // the queued bucket. Explicit cancellation still fences the whole session.
    if (inFlight != null && !inFlight.key.exact && immediate) {
      _cancelPendingQueueOnly();
    } else {
      cancelPending();
    }
    final request = _PendingThumbnailRequest(key, _sessionGeneration);
    _pendingSlot = request;
    if (delay <= Duration.zero) {
      _onDebounceFired(request);
    } else {
      _debounceTimer = Timer(delay, () => _onDebounceFired(request));
    }
    return request.completer.future;
  }

  Future<ThumbnailPreviewResult?> requestScrubThumbnail(
    Duration position, {
    bool exact = true,
  }) => requestThumbnail(
    position,
    exact: exact,
    bucketStepSeconds: scrubBucketSeconds,
    immediate: true,
  );

  @override
  void cancelPending() {
    _cancelPendingQueueOnly();
    _inFlight?.discard();
    _inFlight = null;
  }

  @override
  Future<void> dispose() => _disposal ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _activeLocator = null;
    await _resetSession();
    try {
      await _decoder.dispose();
    } catch (_) {
      // Fail-open: never surface decoder cleanup errors into UI.
    }
  }

  Duration _clampPosition(Duration position) {
    if (position < Duration.zero) return Duration.zero;
    final duration = _mediaDuration;
    if (duration != null && duration > Duration.zero && position > duration) {
      return duration;
    }
    return position;
  }

  void _cancelPendingQueueOnly() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _pendingSlot?.discard();
    _pendingSlot = null;
  }

  void _onDebounceFired(_PendingThumbnailRequest request) {
    _debounceTimer = null;
    if (!identical(_pendingSlot, request)) return;
    request.readyToDecode = true;
    if (!_decoding) unawaited(_runDecodeLoop());
  }

  Future<void> _runDecodeLoop() async {
    _decoding = true;
    try {
      while (!_disposed) {
        final request = _pendingSlot;
        final locator = _activeLocator;
        if (request == null || !request.readyToDecode || locator == null) break;
        _pendingSlot = null;
        _inFlight = request;
        final gen = request.generation;
        final key = request.key;
        final position = Duration(seconds: key.bucket);

        try {
          if (!await _ensureDecoderOpen(locator, gen) ||
              !_isCurrentRequest(request)) {
            request.discard();
            continue;
          }
          _decodes++;
          var bytes = await _decoder.decodeFrameAt(
            position,
            width: width,
            height: height,
            exact: key.exact,
          );

          // Reopen a lost worker once while this request is still current.
          if (bytes == null && _isCurrentRequest(request) && !_decoder.isOpen) {
            await _releaseDecoder();
            if (await _ensureDecoderOpen(locator, gen) &&
                _isCurrentRequest(request)) {
              _decodes++;
              bytes = await _decoder.decodeFrameAt(
                position,
                width: width,
                height: height,
                exact: key.exact,
              );
            }
          }

          if (!_isCurrentRequest(request)) {
            request.discard();
            continue;
          }
          if (bytes == null || bytes.length != width * height * 4) {
            _recordFailure('decode.invalid-frame');
            request.discard();
            continue;
          }

          final result = ThumbnailPreviewResult(
            bucketSeconds: key.bucket,
            width: width,
            height: height,
            rgbaBytes: bytes,
          );
          _frames++;
          _failure = null;
          _putCache(key, result);
          request.completer.complete(result);
        } catch (_) {
          if (_isCurrentRequest(request)) _failure = 'decode.exception';
          request.discard();
        } finally {
          if (identical(_inFlight, request)) _inFlight = null;
        }
      }
    } finally {
      _decoding = false;
    }
  }

  bool _isCurrentRequest(_PendingThumbnailRequest request) =>
      identical(_inFlight, request) && request.generation == _sessionGeneration;

  bool _isCurrentSession(String locator, int gen) =>
      !_disposed &&
      _enabled &&
      gen == _sessionGeneration &&
      _activeLocator == locator;

  Future<bool> _ensureDecoderOpen(String locator, int gen) async {
    final releasing = _releasing;
    if (releasing != null) await releasing;
    if (!_isCurrentSession(locator, gen)) return false;
    if (_openedLocator == locator && _decoder.isOpen) return true;
    final retryAt = _nextOpenRetryAt;
    if (retryAt != null && DateTime.now().isBefore(retryAt)) return false;
    return _opening ??= _openDecoder(locator, gen).whenComplete(() {
      _opening = null;
    });
  }

  Future<bool> _openDecoder(String locator, int gen) async {
    bool opened = false;
    try {
      _opens++;
      opened = await _decoder.open(locator);
    } catch (_) {
      // Fail-open: allow a later request to retry.
    }
    if (!_isCurrentSession(locator, gen)) return false;
    if (!opened) {
      _recordFailure('open.failed');
      _consecutiveOpenFailures++;
      if (_consecutiveOpenFailures >= 2 && openRetryBackoff > Duration.zero) {
        _nextOpenRetryAt = DateTime.now().add(openRetryBackoff);
      }
      return false;
    }
    _failure = null;
    _openedLocator = locator;
    _consecutiveOpenFailures = 0;
    _nextOpenRetryAt = null;
    return true;
  }

  void _putCache(_ThumbnailKey key, ThumbnailPreviewResult result) {
    if (maxCacheEntries <= 0) return;
    _cache.remove(key);
    if (_cache.length >= maxCacheEntries) _cache.remove(_cache.keys.first);
    _cache[key] = result;
  }

  Future<void> _releaseDecoder() {
    final releasing = _releasing;
    if (releasing != null) return releasing;
    final opening = _opening;
    if (opening == null && _openedLocator == null && !_decoder.isOpen) {
      return Future<void>.value();
    }
    _openedLocator = null;
    return _releasing = _finishRelease(opening).whenComplete(() {
      _releasing = null;
    });
  }

  Future<void> _finishRelease(Future<bool>? opening) async {
    // Schedule close immediately, then fence any open that was already running.
    await _closeDecoderSafely();
    if (opening != null) {
      await opening;
      if (_decoder.isOpen) await _closeDecoderSafely();
    }
  }

  Future<void> _closeDecoderSafely() async {
    try {
      await _decoder.close();
    } catch (_) {
      // Fail-open: swallow close failures.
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
