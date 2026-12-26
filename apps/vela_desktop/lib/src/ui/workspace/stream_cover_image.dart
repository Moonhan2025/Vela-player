import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart' show BangumiSubjectCandidate;

import '../../app/playback_orchestrator/index.dart' show streamSubjectTitle;
import '../../app/stream_play/management_index.dart';
import '../../config/index.dart' show VelaNetworkSettingsStore;
import '../../media/bangumi/index.dart';
import '../appearance_tokens_ext.dart';
import '../motion/vela_matched_poster_flight.dart';
import '../motion/vela_spring_motion.dart';

class StreamCoverImage extends StatefulWidget {
  const StreamCoverImage({
    super.key,
    required this.url,
    this.placeholder,
    this.onFailure,
    this.onResolved,
    this.showRim = true,
    this.cacheWidth = 640,
    this.fit = BoxFit.cover,
    this.alignment = Alignment.topCenter,
    this.gaplessPlayback = true,
    this.borderRadius = const BorderRadius.all(Radius.circular(10)),
  });

  final String? url;
  final Widget? placeholder;
  final VoidCallback? onFailure;
  final ValueChanged<File>? onResolved;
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
    int? cacheWidth = 640,
    BorderRadius borderRadius = VelaVisualTokensFlutterX.controlRadius,
    ImageProvider? imageProvider,
    ImageProvider? fallback,
  }) {
    final flight = VelaPosterFlightScope.maybeOf(posterContext);
    if (flight == null) return;
    final file = imageProvider == null ? StreamCoverCache.instance.peek(url) : null;
    flight.captureSource(
      workKey: workKey,
      sourceContext: posterContext,
      borderRadius: borderRadius,
      imageProvider:
          imageProvider ??
          (file == null ? fallback : ResizeImage.resizeIfNeeded(cacheWidth, null, FileImage(file))),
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
  StreamRequestCancellation? _reader;
  bool _visible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (_visible == visible) return;
    _visible = visible;
    if (visible) {
      if (_file == null || _invalid != null) _syncFromWidget();
    } else {
      _generation++;
      _reader?.cancel();
      _reader = null;
    }
  }

  void _networkChanged() {
    StreamCoverCache.instance.syncNetwork();
    if (_file == null || _invalid != null) setState(_syncFromWidget);
  }

  @override
  void dispose() {
    _network.listenable.removeListener(_networkChanged);
    _reader?.cancel();
    super.dispose();
  }

  File? _file;
  bool _failed = false;
  int _generation = 0;
  bool _retried = false;
  File? _invalid;

  void _decodeFailed(File file, int generation) {
    if (generation != _generation || identical(file, _invalid)) return;
    _invalid = file;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || generation != _generation) return;
      final cache = StreamCoverCache.instance;
      final url = widget.url;
      final provider = ResizeImage.resizeIfNeeded(widget.cacheWidth, null, FileImage(file));
      await provider.evict();
      await cache.evict(url, failedFile: file);
      if (!mounted || generation != _generation) return;
      if (_retried) {
        setState(() {
          _file = null;
          _failed = true;
        });
        widget.onFailure?.call();
        return;
      }
      _retried = true;
      setState(() => _syncFromWidget(retry: true));
    });
  }

  @override
  void initState() {
    super.initState();
    _network.listenable.addListener(_networkChanged);
  }

  @override
  void didUpdateWidget(covariant StreamCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _syncFromWidget();
    }
  }

  void _syncFromWidget({bool retry = false}) {
    _reader?.cancel();
    _reader = null;
    if (!retry) _retried = false;
    _invalid = null;
    final generation = ++_generation;
    final raw = widget.url?.trim() ?? '';
    if (raw.isEmpty) {
      _file = null;
      _failed = false;
      return;
    }
    final cache = StreamCoverCache.instance;
    final hit = cache.peek(raw);
    _file = hit;
    _failed = false;
    if (hit != null || !_visible) return;
    unawaited(
      cache.resolve(raw, cancellation: _reader = StreamRequestCancellation()).then((file) {
        if (!mounted || generation != _generation) return;
        setState(() {
          _file = file;
          _failed = file == null;
        });
        if (file == null) {
          widget.onFailure?.call();
        } else {
          widget.onResolved?.call(file);
        }
      }),
    );
  }

  Widget _errorFallback() =>
      widget.placeholder ?? _CoverSkeleton(borderRadius: widget.borderRadius);

  @override
  Widget build(BuildContext context) {
    final file = _file;
    final generation = _generation;
    final Widget content;
    if (file != null) {
      content = Image.file(
        file,
        key: ValueKey<String>('cover-image-$generation-${file.path}'),
        fit: widget.fit,
        alignment: widget.alignment,
        cacheWidth: widget.cacheWidth,
        gaplessPlayback: widget.gaplessPlayback,
        frameBuilder: StreamCoverImage.frameBuilder,
        errorBuilder: (_, _, _) {
          _decodeFailed(file, generation);
          return _errorFallback();
        },
      );
    } else if (_failed || (widget.url?.trim().isEmpty ?? true)) {
      content = KeyedSubtree(
        key: const ValueKey<String>('cover-image-error'),
        child: _errorFallback(),
      );
    } else {
      content = _PendingCover(
        key: ValueKey(generation),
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
  const _PendingCover({super.key, this.borderRadius = BorderRadius.zero, required this.child});

  final BorderRadius borderRadius;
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
    if (TickerMode.valuesOf(context).enabled && VelaMotionPolicy.of(context).allowShimmer) {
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
    child: widget.child,
  );
}

class _CoverSkeleton extends StatelessWidget {
  const _CoverSkeleton({required this.borderRadius});
  final BorderRadius borderRadius;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(color: tokens.controlFillColor, borderRadius: borderRadius),
      child: Center(child: Icon(Icons.image_outlined, color: tokens.iconMutedColor, size: 26)),
    );
  }
}
