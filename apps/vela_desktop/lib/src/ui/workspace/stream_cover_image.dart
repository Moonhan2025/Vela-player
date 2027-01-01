import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart' show BangumiSubjectCandidate, MediaDisplayInfo;

import '../../app/playback_orchestrator/index.dart' show streamSubjectTitle;
import '../../app/stream_play/management_index.dart';
import '../../config/index.dart' show VelaNetworkSettingsStore;
import '../../media/bangumi/index.dart';
import '../appearance_tokens_ext.dart';
import '../motion/vela_matched_poster_flight.dart';
import '../motion/vela_spring_motion.dart';

/// Canonical cache width shared by poster cards, flight overlay, and detail hero
/// so Source -> Flight -> Detail achieves a 100% ImageCache hit across DPI scales.
int canonicalPosterCacheWidth(double devicePixelRatio) =>
    devicePixelRatio > 1.5 ? 640 : 480;

/// Returns a [ResizeImage] keyed at [cacheWidth] for [fileImage], or reuses
/// [fileImage] directly when that unresized provider is already pending/cached
/// in Flutter's [ImageCache].
ImageProvider canonicalPosterFileProvider(
  FileImage fileImage,
  int cacheWidth,
) {
  final status = PaintingBinding.instance.imageCache.statusForKey(fileImage);
  if (status.pending || status.keepAlive || status.live) {
    return fileImage;
  }
  return ResizeImage.resizeIfNeeded(cacheWidth, null, fileImage);
}

class StreamCoverImage extends StatefulWidget {
  const StreamCoverImage({
    super.key,
    required this.url,
    this.workKey,
    this.placeholder,
    this.onFailure,
    this.onResolved,
    this.onDecoded,
    this.showRim = true,
    this.cacheWidth = 640,
    this.fit = BoxFit.cover,
    this.alignment = Alignment.topCenter,
    this.gaplessPlayback = true,
    this.borderRadius = const BorderRadius.all(Radius.circular(10)),
  });

  @visibleForTesting
  static Future<File?> Function(String, StreamRequestCancellation)? resolveForTesting;
  @visibleForTesting
  static DateTime Function()? nowForTesting;

  final String? url;
  final String? workKey;
  final Widget? placeholder;
  final VoidCallback? onFailure;
  final ValueChanged<File>? onResolved;
  final ValueChanged<File>? onDecoded;
  final bool showRim;
  final int? cacheWidth;
  final BoxFit fit;
  final Alignment alignment;
  final bool gaplessPlayback;
  final BorderRadius borderRadius;

  /// Keep the source key aligned with stream_discovery_binding._workIdFor.
  static String workKeyFor(BangumiSubjectCandidate subject) => subject.id > 0
      ? 'bangumi:${subject.id}'
      : 'stream:${Uri.encodeComponent(streamSubjectTitle(subject) ?? '')}';

  /// Capture the same resized file used by the tile, without a new download.
  static void captureSource(
    BuildContext posterContext, {
    required String workKey,
    required String? url,
    int? cacheWidth,
    BorderRadius borderRadius = VelaVisualTokensFlutterX.controlRadius,
    ImageProvider? imageProvider,
    ImageProvider? fallback,
  }) {
    final flight = VelaPosterFlightScope.readOf(posterContext);
    if (flight == null) return;
    final file = imageProvider == null ? StreamCoverCache.instance.peek(url) : null;
    final effectiveCacheWidth =
        cacheWidth ??
        canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(posterContext));
    flight.captureSource(
      workKey: workKey,
      sourceContext: posterContext,
      borderRadius: borderRadius,
      imageProvider:
          imageProvider ??
          (file == null
              ? fallback
              : ResizeImage.resizeIfNeeded(
                  effectiveCacheWidth,
                  null,
                  FileImage(file),
                )),
    );
  }

  /// Keep the shimmer alive through local decoding, including a disk cache hit.
  static Widget frameBuilder(BuildContext context, Widget child, int? frame, bool synchronous) {
    final image = VelaImageFadeIn.frameBuilder(context, child, frame, synchronous);
    return frame == null ? _PendingCover(child: image) : image;
  }

  @override
  State<StreamCoverImage> createState() => _StreamCoverImageState();
}

class _StreamCoverImageState extends State<StreamCoverImage> {
  final _network = VelaNetworkSettingsStore.instance;
  final _cache = StreamCoverCache.instance;
  static final _live = <_StreamCoverImageState>{};
  static final _decoded = Expando<Map<String, (String, File)>>();
  Map<String, (String, File)> get _byWork => _decoded[_cache] ??= {};
  StreamRequestCancellation? _reader;
  bool _visible = false;
  File? _file;
  String? _source;
  late String? _url = MediaDisplayInfo.normalizeCoverUrl(widget.url);
  String? get _work => widget.workKey?.trim();
  DateTime? _failedAt;
  Timer? _retryTimer;
  DateTime get _now => StreamCoverImage.nowForTesting?.call() ?? DateTime.now();
  int _retries = 0;
  int _generation = 0;
  int _fileRevision = 0;
  bool _retried = false;
  File? _invalid;
  File? _published;

  @override
  void initState() {
    super.initState();
    _live.add(this);
    _network.listenable.addListener(_networkChanged);
  }

  @override
  void dispose() {
    _live.remove(this);
    _network.listenable.removeListener(_networkChanged);
    _cancel();
    super.dispose();
  }

  void _cancel() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _generation++;
    _reader?.cancel();
    _reader = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (_visible == visible) return;
    _visible = visible;
    if (visible) {
      _retries = 0;
      _refresh();
    } else {
      if (_reader != null || _file == null) _cancel();
    }
  }

  void _networkChanged() {
    _cache.syncNetwork();
    _retries = 0;
    if (_file == null || _invalid != null) setState(_syncFromWidget);
  }

  @override
  void didUpdateWidget(covariant StreamCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url || oldWidget.workKey != widget.workKey) {
      _url = MediaDisplayInfo.normalizeCoverUrl(widget.url);
      _retries = 0;
      _syncFromWidget();
    } else {
      _refresh();
    }
  }

  void _refresh() {
    if (!_visible || _peek() || _reader != null || _invalid != null && _file != null) return;
    if (_failedAt != null) return _scheduleRetry();
    // A grid can pass through several rows in one drag. Cache hits above
    // stay immediate. Give only unseen work posters a short dwell time.
    if (_retryTimer != null) return;
    if (_work != null && _url != null &&
        Scrollable.maybeOf(context, axis: Axis.vertical)?.position.isScrollingNotifier.value == true) {
      _retryTimer = Timer(const Duration(milliseconds: 96), () {
        // _cancel also cancels this timer on disposal, hide or URL change.
        setState(_syncFromWidget);
      });
      return;
    }
    _syncFromWidget();
  }

  void _scheduleRetry() {
    final url = _url;
    if (!_visible || _retryTimer != null || _retries >= 2) return;
    if (url == null || _network.allowedCover(url) == null) return;
    // Respect StreamCoverCache's negative cache even across short tab switches.
    final remaining = const Duration(seconds: 15) - _now.difference(_failedAt!);
    void retry() {
      _retries++;
      _syncFromWidget();
    }
    if (remaining <= Duration.zero) return retry();
    _retryTimer = Timer(remaining, () => setState(retry));
  }

  void _accept(String url, File file) {
    _cancel();
    _fileRevision = _network.revision;
    _file = file;
    _source = url;
    _failedAt = null;
    _invalid = null;
    _published = null;
  }

  void _acceptDuringBuild(String url, File file, {bool broadcast = false}) {
    final notify = _reader != null;
    _accept(url, file);
    if (!notify && !broadcast) return;
    final generation = _generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _generation || _invalid != null) return;
      if (broadcast) _broadcast(url, file);
      if (notify) widget.onResolved?.call(file);
    });
  }

  bool _peek() {
    if (_published != null && _invalid == null && _file != null) return true;
    final url = _url;
    if (!_visible || url == null) return false;
    final hit = _cache.peek(url);
    if (hit != null && !identical(hit, _invalid) && _file == null) {
      _acceptDuringBuild(url, hit, broadcast: true);
      return true;
    }
    final key = _work;
    final pending = _file != null && _invalid == null;
    if (key == null || key.isEmpty || _network.allowedCover(url) == null) return pending;
    final entry = _byWork.remove(key);
    if (entry == null) return pending;
    _byWork[key] = entry;
    if (identical(entry.$2, _invalid) ||
        identical(entry.$2, _file) ||
        _network.allowedCover(entry.$1) == null) {
      return pending;
    }
    _acceptDuringBuild(entry.$1, entry.$2);
    return true;
  }

  void _broadcast(String url, File file, {String? work}) {
    for (final peer in _live.toList()) {
      if (peer == this ||
          peer._cache != _cache ||
          !peer._visible ||
          peer._published != null ||
          identical(peer._file, file) ||
          (peer._file != null && work == null)) {
        continue;
      }
      final target = peer._url;
      if (target == null || (target != url && (work == null || peer._work != work))) continue;
      if (peer._network.allowedCover(target) == null) continue;
      peer.setState(() => peer._accept(url, file));
      peer.widget.onResolved?.call(file);
    }
  }

  void _decodedFrame(File file, int generation) {
    if (generation != _generation || identical(file, _published)) return;
    _published = file;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _generation || _invalid != null) return;
      widget.onDecoded?.call(file);
      final url = _source!;
      final key = _work;
      if (key == null || key.isEmpty || _network.allowedCover(url) == null) return;
      _byWork.remove(key);
      _byWork[key] = (url, file);
      if (_byWork.length > 256) _byWork.remove(_byWork.keys.first);
      _broadcast(url, file, work: key);
    });
  }

  void _fail() {
    setState(() {
      _file = null;
      _reader = null;
      _failedAt = _now;
      _scheduleRetry();
    });
    widget.onFailure?.call();
  }

  void _decodeFailed(File file, int generation) {
    if (generation != _generation || identical(file, _invalid)) return;
    final revision = _fileRevision;
    _invalid = file;
    _published = null;
    _byWork.removeWhere((_, entry) => identical(entry.$2, file));
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || generation != _generation) return;
      if (revision != _network.revision) return setState(_syncFromWidget);
      final url = _source;
      final provider = ResizeImage.resizeIfNeeded(widget.cacheWidth, null, FileImage(file));
      await provider.evict();
      if (!mounted || generation != _generation) return;
      if (revision != _network.revision) return setState(_syncFromWidget);
      await _cache.evict(url, failedFile: file, recordDecodeFailureCooldown: _retried);
      if (!mounted || generation != _generation) return;
      if (revision != _network.revision) return setState(_syncFromWidget);
      if (_retried) return _fail();
      _retried = true;
      setState(() => _syncFromWidget(retry: true));
    });
  }

  void _syncFromWidget({bool retry = false}) {
    _cancel();
    if (!retry) _retried = false;
    _invalid = null;
    _file = null;
    _published = null;
    _failedAt = null;
    if (!_visible || _peek()) return;
    final generation = _generation;
    final url = _url;
    if (url == null) {
      // A missing cover needs no request. A malformed one must still let
      // chapter cards start their local frame fallback after the build.
      if (widget.url?.trim().isNotEmpty == true) {
        scheduleMicrotask(() {
          if (mounted && generation == _generation) _fail();
        });
      }
      return;
    }
    if (_network.loading) {
      _afterLoad(generation);
      return;
    }
    unawaited(_resolve(url, generation, _reader = StreamRequestCancellation()));
  }

  void _afterLoad(int generation) {
    unawaited(
      _network.ensureLoaded().whenComplete(() {
        if (mounted && generation == _generation) setState(_syncFromWidget);
      }),
    );
  }

  Future<void> _resolve(String url, int generation, StreamRequestCancellation reader) async {
    File? file;
    try {
      file =
          await (StreamCoverImage.resolveForTesting?.call(url, reader) ??
              _cache.resolve(url, cancellation: reader));
    } catch (_) {
      // A resolver can also throw synchronously during mount. Finish outside build.
      await Future<void>.value();
      file = null;
    }
    if (!mounted || generation != _generation) return;
    final result = file;
    if (result == null) {
      if (_network.loading) return _afterLoad(generation);
      return _fail();
    }
    setState(() => _accept(url, result));
    _broadcast(url, result);
    widget.onResolved?.call(result);
  }

  Widget _errorFallback() =>
      widget.placeholder ?? _CoverSkeleton(borderRadius: widget.borderRadius);

  @override
  Widget build(BuildContext context) {
    _peek();
    final file = _file;
    final generation = _generation;
    final Widget content;
    if (file != null) {
      final provider = ResizeImage.resizeIfNeeded(
        widget.cacheWidth,
        null,
        FileImage(file),
      );
      content = Image(
        image: provider,
        key: ValueKey<String>('cover-image-$generation-${file.path}'),
        fit: widget.fit,
        alignment: widget.alignment,
        gaplessPlayback: widget.gaplessPlayback,
        filterQuality: FilterQuality.medium,
        frameBuilder: (context, child, frame, synchronous) {
          if (frame != null) _decodedFrame(file, generation);
          final image = VelaImageFadeIn.frameBuilder(context, child, frame, synchronous);
          return frame == null
              ? _PendingCover(placeholder: widget.placeholder, child: image)
              : image;
        },
        errorBuilder: (_, _, _) {
          _decodeFailed(file, generation);
          return _errorFallback();
        },
      );
    } else if (_failedAt != null || _url == null) {
      content = KeyedSubtree(
        key: const ValueKey<String>('cover-image-error'),
        child: _errorFallback(),
      );
    } else {
      content = _PendingCover(
        key: ValueKey(generation),
        placeholder: widget.placeholder,
        borderRadius: widget.borderRadius,
        child: _CoverSkeleton(borderRadius: widget.borderRadius),
      );
    }
    if (!widget.showRim) return content;
    final radius = widget.borderRadius;
    final rim = VelaAppearanceScope.of(context).glassRimDecoration(radius);
    // Only the stroke belongs above the artwork, never the glass fill or shadow.
    return Container(
      foregroundDecoration: BoxDecoration(borderRadius: radius, border: rim.border),
      child: ClipRRect(borderRadius: radius, child: content),
    );
  }
}

/// Stop animating a stalled read after the cache's normal wait budget. This
/// affects painting only. A late frame still replaces the placeholder.
class _PendingCover extends StatefulWidget {
  const _PendingCover({
    super.key,
    this.placeholder,
    this.borderRadius = BorderRadius.zero,
    required this.child,
  });

  final BorderRadius borderRadius;
  final Widget? placeholder;
  final Widget child;

  @override
  State<_PendingCover> createState() => _PendingCoverState();
}

class _PendingCoverState extends State<_PendingCover> {
  Timer? _deadline;
  bool _expired = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (TickerMode.valuesOf(context).enabled) {
      if (!_expired) {
        _deadline ??= Timer(
          StreamCoverCache.instance.timeout,
          () => setState(() => _expired = true),
        );
      }
    } else {
      _deadline?.cancel();
      _deadline = null;
    }
  }

  @override
  void dispose() {
    _deadline?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => VelaSkeletonShimmer(
    active: !_expired,
    mediaVisible: false,
    borderRadius: widget.borderRadius,
    child: _expired ? widget.placeholder ?? widget.child : widget.child,
  );
}

class _CoverSkeleton extends StatelessWidget {
  const _CoverSkeleton({required this.borderRadius});
  final BorderRadius borderRadius;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.isLight ? tokens.insetSurfaceColor : tokens.controlFillColor,
        gradient: tokens.isLight
            ? LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [tokens.insetSurfaceColor, tokens.canvasColor],
              )
            : null,
        borderRadius: borderRadius,
      ),
      child: Center(
        child: Icon(
          Icons.image_outlined,
          color: tokens.iconMutedColor.withValues(alpha: tokens.isLight ? .52 : 1),
          size: 24,
        ),
      ),
    );
  }
}
