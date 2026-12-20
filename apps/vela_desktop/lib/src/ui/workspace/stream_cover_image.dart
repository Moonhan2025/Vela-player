import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../media/stream_cover_cache.dart';
import '../appearance_tokens_ext.dart';

class StreamCoverImage extends StatefulWidget {
  const StreamCoverImage({
    super.key,
    required this.url,
    this.placeholder,
    this.onFailure,
    this.cacheWidth,
    this.fit = BoxFit.cover,
    this.alignment = Alignment.topCenter,
    this.gaplessPlayback = true,
    this.borderRadius = const BorderRadius.all(Radius.circular(10)),
  });

  final String? url;
  final Widget? placeholder;
  final VoidCallback? onFailure;
  final int? cacheWidth;
  final BoxFit fit;
  final Alignment alignment;
  final bool gaplessPlayback;
  final BorderRadius borderRadius;

  @override
  State<StreamCoverImage> createState() => _StreamCoverImageState();
}

class _StreamCoverImageState extends State<StreamCoverImage> {
  File? _file;
  bool _failed = false;
  bool _instantInitial = false;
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
      final provider = ResizeImage.resizeIfNeeded(
        widget.cacheWidth,
        null,
        FileImage(file),
      );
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
    _syncFromWidget();
  }

  @override
  void didUpdateWidget(covariant StreamCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _syncFromWidget();
    }
  }

  void _syncFromWidget({bool retry = false}) {
    if (!retry) _retried = false;
    _invalid = null;
    final generation = ++_generation;
    final raw = widget.url?.trim() ?? '';
    if (raw.isEmpty) {
      _file = null;
      _failed = false;
      _instantInitial = true;
      return;
    }
    final cache = StreamCoverCache.instance;
    final hit = cache.peek(raw);
    _file = hit;
    _failed = false;
    _instantInitial = hit != null;
    if (hit != null) return;
    unawaited(
      cache.resolve(raw).then((file) {
        if (!mounted || generation != _generation) return;
        setState(() {
          _file = file;
          _failed = file == null;
        });
        if (file == null) widget.onFailure?.call();
      }),
    );
  }

  Widget _errorFallback() =>
      widget.placeholder ??
      _CoverSkeleton(
        borderRadius: widget.borderRadius,
        staticOnly: true,
      );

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
        errorBuilder: (_, _, _) {
          _decodeFailed(file, generation);
          return _errorFallback();
        },
      );
    } else if (_failed) {
      content = KeyedSubtree(
        key: const ValueKey<String>('cover-image-error'),
        child: _errorFallback(),
      );
    } else {
      content = _CoverSkeleton(borderRadius: widget.borderRadius);
    }
    if (_instantInitial) return content;
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 180),
      switchInCurve: Curves.easeOut,
      switchOutCurve: Curves.easeIn,
      child: content,
    );
  }
}

class _CoverSkeleton extends StatefulWidget {
  const _CoverSkeleton({
    required this.borderRadius,
    this.staticOnly = false,
  });

  final BorderRadius borderRadius;
  final bool staticOnly;

  @override
  State<_CoverSkeleton> createState() => _CoverSkeletonState();
}

class _CoverSkeletonState extends State<_CoverSkeleton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );
  bool _animating = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduceMotion =
        VelaAppearanceScope.of(context).reduceMotion ||
        (MediaQuery.maybeOf(context)?.disableAnimations ?? false);
    final shouldAnimate = !widget.staticOnly && !reduceMotion;
    if (shouldAnimate == _animating) return;
    _animating = shouldAnimate;
    if (shouldAnimate) {
      _controller.repeat(reverse: true);
    } else {
      _controller.stop();
      _controller.value = 0.35;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final t = _animating
            ? Curves.easeInOut.transform(_controller.value)
            : 0.35;
        final start = Color.lerp(
          const Color(0xFF191C22),
          const Color(0xFF242A34),
          t,
        )!;
        final end = Color.lerp(
          const Color(0xFF1F232B),
          const Color(0xFF2C3440),
          t,
        )!;
        return DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: widget.borderRadius,
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: <Color>[start, end],
            ),
          ),
          child: child,
        );
      },
      child: Center(
        child: Icon(
          Icons.image_outlined,
          color: Colors.white24,
          size: 26,
        ),
      ),
    );
  }
}
