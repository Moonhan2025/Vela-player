import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/stream_play/management_index.dart'
    show StreamRequestCancellation;
import '../../../config/index.dart' show VelaNetworkSettingsStore;
import '../../../media/bangumi/index.dart' show StreamCoverCache;
import '../workspace_transition.dart';
import 'models.dart';

/// One display batch. The owning grid supplies (profile, work, season, generation)
/// and the inclusive visible indices, in the supplied chapter range.
class EpisodeStillBatch extends StatefulWidget {
  const EpisodeStillBatch({
    super.key,
    required this.scope,
    this.pageStart,
    required this.chapters,
    required this.firstVisible,
    required this.lastVisible,
    required this.columns,
    required this.pixelWidth,
    required this.builder,
  }) : assert(pixelWidth > 0 && columns > 0);

  final Object scope;
  /// Season offset for paged series. A partial page is never a short season.
  final int? pageStart;
  final List<WorkChapterViewData> chapters;
  final int firstVisible;
  final int lastVisible;
  final int columns;
  final int pixelWidth;
  final Widget Function(BuildContext, EpisodeStillFrames) builder;

  @override
  State<EpisodeStillBatch> createState() => _EpisodeStillBatchState();
}

enum StillFailure { unavailable, decode, deadline }

/// Frames are borrowed for painting only. There is no second ImageProvider
/// resolution, per-card entrance or independent timer.
class EpisodeStillFrames {
  const EpisodeStillFrames._(
    this._urls,
    this._retained,
    this._images,
    this._opacity,
    this.failures,
  );
  final Map<String, String> _urls;
  final Map<String, ImageInfo> _retained;
  final Map<String, ImageInfo> _images;
  final Animation<double>? _opacity;
  final Map<String, StillFailure> failures;

  bool hasFrame(String key) =>
      _retained.containsKey(key) || _images.containsKey(_urls[key]);

  bool allowLocalRead(WorkChapterViewData chapter) {
    if (chapter.kind != WorkChapterKind.main) return true;
    final url = MediaDisplayInfo.normalizeCoverUrl(chapter.stillUrl);
    return url == null || (failures.containsKey(url) && !hasFrame(chapter.chapterKey));
  }

  Widget background(String key, Widget fallback) {
    final old = _retained[key];
    final frame = old ?? _images[_urls[key]];
    if (frame == null) return fallback;
    final still = RawImage(
      image: frame.image,
      scale: frame.scale,
      fit: BoxFit.cover,
    );
    final opacity = _opacity;
    return old != null || opacity == null
        ? still
        : FadeTransition(opacity: opacity, child: still);
  }
}

class _EpisodeStillBatchState extends State<EpisodeStillBatch>
    with SingleTickerProviderStateMixin {
  final _network = VelaNetworkSettingsStore.instance;
  StreamCoverCache get _cache => StreamCoverCache.instance;
  final _images = <String, ImageInfo>{};
  final _retained = <String, ImageInfo>{};
  final _errors = <String, StillFailure>{};
  final _remaining = <String>{};
  final _cold = <String>{};
  Set<String> _visible = const {};
  final _revisited = <String>{};
  int _resolving = 0;
  final _detach = <String, VoidCallback>{};
  final _ready = <String, File>{};
  late final _fade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 160),
  );
  Map<String, String> _urls = const {};
  Object? _identity;
  StreamRequestCancellation? _reader;
  Timer? _deadline;
  Timer? _settle;
  bool _recovering = false;
  bool _published = false;
  bool _syncing = false;
  bool _animate = false;
  bool _reduced = false;

  @override
  void initState() {
    super.initState();
    _network.revisionChanges.addListener(_networkChanged);
  }

  void _networkChanged() {
    _cache.syncNetwork();
    setState(_clear);
  }

  void _finishReading() {
    _settle?.cancel();
    _settle = null;
    _recovering = false;
    _deadline?.cancel();
    _deadline = null;
    final reader = _reader;
    _reader = null;
    for (final detach in _detach.values) {
      detach();
    }
    _detach.clear();
    _ready.clear();
    _cold.clear();
    _resolving = 0;
    reader?.cancel();
  }

  void _clear() {
    _finishReading();
    _identity = null;
    _fade.stop();
    _remaining.clear();
    _revisited.clear();
    _retried.clear();
    _errors.clear();
    for (final frame in _images.values) {
      frame.dispose();
    }
    _images.clear();
    for (final frame in _retained.values) {
      frame.dispose();
    }
    _retained.clear();
    _animate = false;
    _published = false;
  }

  @override
  void dispose() {
    _network.revisionChanges.removeListener(_networkChanged);
    _clear();
    _fade.dispose();
    super.dispose();
  }

  Map<String, String> _targets() {
    final all = widget.chapters;
    final first = widget.firstVisible, last = widget.lastVisible;
    if (!TickerMode.valuesOf(context).enabled ||
        first > last ||
        last < 0 ||
        first >= all.length) {
      return const {};
    }
    final short = widget.pageStart == null &&
        all.where((c) => c.kind == WorkChapterKind.main).take(17).length <= 16;
    final start = short ? 0 : (first - widget.columns).clamp(0, all.length);
    final end = short
        ? all.length
        : (last + 1 + widget.columns).clamp(0, all.length);
    final urls = <String, String>{};
    void include(int i) {
      final c = all[i];
      if (c.kind != WorkChapterKind.main) return;
      final url = MediaDisplayInfo.normalizeCoverUrl(c.stillUrl);
      if (url != null) urls[c.chapterKey] = url;
    }

    final low = first.clamp(start, end), high = (last + 1).clamp(start, end);
    for (var i = low; i < high; i++) {
      include(i);
    }
    for (var i = start; i < low; i++) {
      include(i);
    }
    for (var i = high; i < end; i++) {
      include(i);
    }
    return urls;
  }

  void _sync() {
    final identity = (
      widget.scope,
      widget.pageStart,
      _cache,
      widget.pixelWidth,
      widget.columns,
      _network.revision,
    );
    final urls = _targets();
    final previous = _visible;
    _visible = {
      for (var i = widget.firstVisible.clamp(0, widget.chapters.length);
          i <= widget.lastVisible && i < widget.chapters.length; i++)
        ?urls[widget.chapters[i].chapterKey],
    };
    if (_identity == identity && mapEquals(urls, _urls)) {
      _urls = urls;
      _retryReturning(previous);
      return;
    }
    // An overlapping row keeps its already painted frame. A pending
    // overlap inherits the old deadline even during a long scroll gesture.
    final retained = <String, ImageInfo>{};
    Timer? pending;
    if (_identity == identity) {
      for (final entry in urls.entries) {
        if (_urls[entry.key] != entry.value) continue;
        final old =
            _retained[entry.key] ?? (_published ? _images[entry.value] : null);
        if (old != null) retained[entry.key] = old.clone();
        if (!_recovering && _remaining.contains(entry.value)) pending = _deadline;
      }
    }
    if (pending != null) _deadline = null;
    _clear();
    _identity = identity;
    _urls = urls;
    _retained.addAll(retained);
    for (final entry in urls.entries) {
      if (!retained.containsKey(entry.key)) _remaining.add(entry.value);
    }
    if (_remaining.isEmpty) {
      pending?.cancel();
      return;
    }
    final reader = _startReading(pending);
    _syncing = true;
    for (final url in _remaining.toList()) {
      final file = _cache.peek(url);
      if (file != null) {
        _ready[url] = file;
      } else {
        _cold.add(url);
      }
    }
    _requestVisible(reader);
    _drain(reader);
    _syncing = false;
    // A synchronous decoded hit never has to wait for a cold neighbour.
    if (!_published && _images.isNotEmpty) _retainReady();
  }

  StreamRequestCancellation _startReading(Timer? pending) {
    _deadline = pending ?? Timer(const Duration(milliseconds: 2500), _firstPaint);
    return _reader = StreamRequestCancellation();
  }

  // Short seasons keep an unchanged target map across scrolls. Retain the
  // successful images and give each returning miss one more bounded read.
  void _retryReturning(Set<String> previous) {
    if (!_published && _revisited.isEmpty) return;
    for (final url in _visible.difference(previous)) {
      if (!_errors.containsKey(url) ||
          _errors[url] == StillFailure.decode ||
          !_cache.canRetryStill(url) ||
          !_revisited.add(url)) {
        continue;
      }
      if (_published) {
        _retainReady();
        _animate = _published = false;
        _startReading(null);
      }
      _remaining.add(url);
      _cold.add(url);
    }
    if (_cold.isNotEmpty) _requestVisible(_reader!);
  }

  void _retainReady() {
    for (final entry in _urls.entries) {
      final frame = _images[entry.value];
      if (frame != null) _retained.putIfAbsent(entry.key, frame.clone);
    }
    for (final frame in _images.values) {
      frame.dispose();
    }
    _images.clear();
  }

  // The first paint deadline bounds waiting, not the lifetime of every
  // in-flight image. Keep one reader and one final batch for the misses.
  void _firstPaint() {
    _retainReady();
    for (final url in _remaining) {
      _errors[url] = StillFailure.deadline;
    }
    _recovering = true;
    _settle = Timer(const Duration(milliseconds: 700), () {
      _settle = null;
      if (_remaining.isEmpty) {
        _publish();
      } else if (_images.isNotEmpty) {
        _errors.removeWhere((url, _) => _images.containsKey(url));
        _retainReady();
        setState(() {});
      }
    });
    _deadline = Timer(const Duration(seconds: 8), () {
      _remaining.clear();
      _publish();
    });
    setState(() {});
  }

  // Disk checks complete out of order. Submit at most one download window
  // so offscreen files cannot occupy all four slots on a cold start.
  void _requestVisible(StreamRequestCancellation reader) {
    if (_cold.isEmpty) return;
    for (final url in _urls.values) {
      if (_resolving >= StreamCoverCache.maxConcurrentStills) return;
      if (!_cold.remove(url)) continue;
      _resolving++;
      unawaited(_read(url, reader));
    }
  }

  Future<void> _read(String url, StreamRequestCancellation reader) async {
    final file = await _cache.resolve(url, cancellation: reader, still: true);
    if (!identical(reader, _reader)) return;
    _resolving--;
    _requestVisible(reader);
    if (file == null) {
      _errors[url] = StillFailure.unavailable;
      _done(url);
    } else {
      _ready[url] = file;
      _drain(reader);
    }
  }

  final _retried = <String>{};
  bool _draining = false;
  void _drain(StreamRequestCancellation reader) {
    if (_draining) return;
    _draining = true;
    try {
      while (identical(_reader, reader) &&
          _ready.isNotEmpty &&
          _detach.length < 4) {
        final url = _urls.values.firstWhere(_ready.containsKey);
        final file = _ready.remove(url)!;
        final provider = ResizeImage(FileImage(file), width: widget.pixelWidth);
        final stream = provider.resolve(ImageConfiguration.empty);
        late final ImageStreamListener listener;
        listener = ImageStreamListener(
          (frame, synchronous) {
            if (!identical(_reader, reader) || !_remaining.contains(url)) {
              frame.dispose();
              return;
            }
            _detach.remove(url)?.call();
            _images[url] = frame;
            _done(url);
            _drain(reader);
          },
          onError: (Object error, StackTrace? stack) {
            if (!identical(_reader, reader)) return;
            _detach.remove(url)?.call();
            unawaited(_failedDecode(url, file, reader));
            _drain(reader);
          },
        );
        _detach[url] = () => stream.removeListener(listener);
        stream.addListener(listener);
      }
    } finally {
      _draining = false;
    }
  }

  Future<void> _failedDecode(
    String url,
    File file,
    StreamRequestCancellation reader,
  ) async {
    final retry = _retried.add(url);
    await _cache.evict(
      url,
      failedFile: file,
      recordDecodeFailureCooldown: !retry,
    );
    if (!identical(_reader, reader)) return;
    if (retry) {
      _cold.add(url);
      _requestVisible(reader);
    } else {
      _errors[url] = StillFailure.decode;
      _done(url);
    }
  }

  void _done(String url) {
    _remaining.remove(url);
    if (_remaining.isEmpty && _settle == null) _publish();
  }

  void _publish() {
    _finishReading();
    _errors.removeWhere((url, _) => _images.containsKey(url));
    _published = true;
    _animate = !_syncing && !_reduced && _images.isNotEmpty;
    if (_syncing) return;
    if (_animate) _fade.forward(from: 0);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    _reduced = workspaceMotionDisabled(context);
    _sync();
    if (_reduced && _animate) {
      _fade.stop();
      _animate = false;
    }
    return widget.builder(
      context,
      EpisodeStillFrames._(
        _urls,
        _retained,
        _published ? _images : const {},
        _animate ? _fade.view : null,
        _published || _recovering || _revisited.isNotEmpty ? Map.unmodifiable(_errors) : const {},
      ),
    );
  }
}
