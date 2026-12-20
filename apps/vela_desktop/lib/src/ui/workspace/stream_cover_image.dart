import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../quality/network_settings.dart';
import '../../media/remote/auth/stream_transport/request_context.dart';
import '../../media/stream_cover_cache.dart';
import '../appearance_tokens_ext.dart';

class StreamCoverImage extends StatefulWidget {
  const StreamCoverImage({
    super.key,
    required this.url,
    this.placeholder,
    this.onFailure,
    this.cacheWidth = 640,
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
      _instantInitial = true;
      return;
    }
    final cache = StreamCoverCache.instance;
    final hit = cache.peek(raw);
    _file = hit;
    _failed = false;
    _instantInitial = hit != null;
    if (hit != null || !_visible) return;
    unawaited(
      cache
          .resolve(raw, cancellation: _reader = StreamRequestCancellation())
          .then((file) {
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
    if (_instantInitial ||
        VelaAppearanceScope.of(context).reduceMotion ||
        (MediaQuery.maybeOf(context)?.disableAnimations ?? false)) {
      return content;
    }
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 180),
      switchInCurve: Curves.easeOut,
      switchOutCurve: Curves.easeIn,
      child: content,
    );
  }
}

class _CoverSkeleton extends StatelessWidget {
  const _CoverSkeleton({required this.borderRadius});
  final BorderRadius borderRadius;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      borderRadius: borderRadius,
      gradient: const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xFF1D2128), Color(0xFF242933)],
      ),
    ),
    child: const Center(
      child: Icon(Icons.image_outlined, color: Colors.white24, size: 26),
    ),
  );
}
