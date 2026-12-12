part of '../playback_osd_overlay.dart';

class _HeatmapSeekBar extends StatefulWidget {
  const _HeatmapSeekBar({
    required this.position,
    required this.duration,
    required this.chaptersListenable,
    required this.buffered,
    required this.buckets,
    required this.burstPeaks,
    required this.onSeek,
    required this.onScrubbingChanged,
    this.thumbnailService,
    required this.previewEnabled,
    this.mediaKey,
    this.osdVisible = true,
  });

  final Duration position;
  final Duration duration;
  final ValueListenable<List<MediaChapter>> chaptersListenable;
  final Duration buffered;
  final List<DanmakuDensityBucket> buckets;
  final List<DanmakuBurstPeak> burstPeaks;
  final ValueChanged<Duration> onSeek;
  final ValueChanged<bool> onScrubbingChanged;
  final ThumbnailPreviewService? thumbnailService;
  final bool previewEnabled;
  final String? mediaKey;
  final bool osdVisible;

  @override
  State<_HeatmapSeekBar> createState() => _HeatmapSeekBarState();
}

typedef _PreviewBucket = ({int position, int step});

class _HeatmapSeekBarState extends State<_HeatmapSeekBar> {
  static const _movementWindow = Duration(milliseconds: 120);
  static const _fastTravel = Duration(seconds: 3);
  static const _settleDelay = Duration(milliseconds: 180);

  double? _hoverFraction;
  double? _dragFraction;
  ui.Image? _previewImage;
  _PreviewBucket? _previewBucket;
  _PreviewBucket? _activeRequestBucket;
  int _session = 0;
  int _requestGeneration = 0;
  int _displayedGeneration = 0;
  final _images = <_PreviewBucket, ui.Image>{};
  int _previewStep = 1;
  Timer? _settleTimer;
  final _recentPositions = <({Duration time, Duration position})>[];

  @override
  void didUpdateWidget(covariant _HeatmapSeekBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mediaKey != widget.mediaKey ||
        oldWidget.thumbnailService != widget.thumbnailService) {
      oldWidget.thumbnailService?.cancelPending();
      _hoverFraction = null;
      _dragFraction = null;
      _clearPreview(release: true);
    } else if (oldWidget.osdVisible && !widget.osdVisible) {
      _hoverFraction = null;
      _dragFraction = null;
      _clearPreview(release: !widget.previewEnabled);
    } else if (oldWidget.previewEnabled && !widget.previewEnabled) {
      _clearPreview(release: true);
    }
  }

  @override
  void dispose() {
    _clearPreview(release: true);
    super.dispose();
  }

  void _clearPreview({bool release = false}) {
    _session++;
    _requestGeneration++;
    _activeRequestBucket = null;
    _resetPreviewMovement();
    widget.thumbnailService?.cancelPending();
    _previewBucket = null;
    _previewImage = null;
    if (release) {
      for (final image in _images.values) {
        image.dispose();
      }
      _images.clear();
    }
  }

  void _resetPreviewMovement() {
    _settleTimer?.cancel();
    _settleTimer = null;
    _recentPositions.clear();
    _previewStep = 1;
  }

  // The LRU owns every image, including the one shown by RawImage.
  void _display(_PreviewBucket key, ui.Image image, int generation) {
    final previous = _images.remove(key);
    if (previous != null && !identical(previous, image)) previous.dispose();
    _images[key] = image;
    _displayedGeneration = generation;
    _previewBucket = key;
    _previewImage = image;
    if (_images.length > 32) _images.remove(_images.keys.first)!.dispose();
  }

  void _onPreviewMoved(
    double fraction,
    Duration time, {
    required bool scrubbing,
    bool canSettle = true,
  }) {
    final service = widget.thumbnailService;
    final totalMs = widget.duration.inMilliseconds;
    if (!widget.previewEnabled ||
        !widget.osdVisible ||
        service == null ||
        totalMs <= 0) {
      return;
    }
    final position = Duration(milliseconds: (totalMs * fraction).round());

    // Pointer timestamps share the event clock and can be supplied by widget
    // tests. The settle timer uses the current zone's timer scheduler.
    _recentPositions.removeWhere(
      (sample) => time - sample.time >= _movementWindow,
    );
    if (_recentPositions.isEmpty) _previewStep = 1;
    final travelledFast = _recentPositions.any(
      (sample) => (position - sample.position).abs() > _fastTravel,
    );
    if (travelledFast || scrubbing) _previewStep = 2;
    _recentPositions.add((time: time, position: position));

    _settleTimer?.cancel();
    if (canSettle && _previewStep == 2) {
      _settleTimer = Timer(_settleDelay, () {
        _settleTimer = null;
        _previewStep = 1;
        _requestPreview(service, position, immediate: true);
      });
    }
    _requestPreview(
      service,
      position,
      immediate: scrubbing || _previewStep == 2,
    );
  }

  void _requestPreview(
    ThumbnailPreviewService service,
    Duration position, {
    required bool immediate,
  }) {
    final fine = (position: position.inSeconds, step: 1);
    final step = _images.containsKey(fine) ? 1 : _previewStep;
    final bucket = (position: (position.inSeconds ~/ step) * step, step: step);
    if (_activeRequestBucket == bucket) return;
    final gen = ++_requestGeneration;
    final cached = _images[bucket];
    if (cached != null) {
      _activeRequestBucket = null;
      if (_previewBucket != bucket) {
        setState(() => _display(bucket, cached, gen));
      } else {
        _displayedGeneration = gen;
      }
      service.cancelPending();
      return;
    }
    _activeRequestBucket = bucket;
    unawaited(
      _fetchAndDecodeThumbnail(service, position, _session, gen, bucket, immediate),
    );
  }

  Future<void> _fetchAndDecodeThumbnail(
    ThumbnailPreviewService service,
    Duration position,
    int session,
    int gen,
    _PreviewBucket bucket,
    bool immediate,
  ) async {
    bool stale() => !mounted || session != _session ||
        gen < _displayedGeneration ||
        (bucket.step == 1 && gen != _requestGeneration);

    try {
      final result = await service.requestThumbnail(
        position,
        exact: bucket.step == 1,
        bucketStepSeconds: bucket.step,
        immediate: immediate,
      );
      if (stale() ||
          result == null ||
          result.width <= 0 ||
          result.height <= 0 ||
          result.rgbaBytes.length < result.width * result.height * 4) {
        return;
      }
      final completer = Completer<ui.Image>();
      ui.decodeImageFromPixels(
        result.rgbaBytes,
        result.width,
        result.height,
        ui.PixelFormat.rgba8888,
        completer.complete,
      );
      final decoded = await completer.future;
      if (stale()) {
        decoded.dispose();
        return;
      }
      setState(() => _display(bucket, decoded, gen));
      if (service is DefaultThumbnailPreviewService) service.recordDisplay();
    } catch (_) {
      if (!stale() && service is DefaultThumbnailPreviewService) {
        service.recordPixelFailure();
      }
      // Keep the last usable image if the preview service or pixel decode fails.
    } finally {
      if (gen == _requestGeneration) _activeRequestBucket = null;
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<List<MediaChapter>>(
    valueListenable: widget.chaptersListenable,
    builder: (context, chapters, _) => _buildSeekBar(context, chapters),
  );

  Widget _buildSeekBar(BuildContext context, List<MediaChapter> chapters) {
    final tokens = VelaAppearanceScope.of(context);
    final accent = tokens.accentColor;
    final totalMs = widget.duration.inMilliseconds;
    final activeFraction = _dragFraction ??
        (totalMs > 0
            ? (widget.position.inMilliseconds / totalMs).clamp(0.0, 1.0)
            : 0.0);
    final bufferedFraction = totalMs > 0
        ? (widget.buffered.inMilliseconds / totalMs).clamp(0.0, 1.0)
        : 0.0;

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth <= 0 ? 1.0 : constraints.maxWidth;
        final hoverFraction = _hoverFraction;
        final previewFraction = _dragFraction ?? hoverFraction;
        final previewPosition = previewFraction != null && totalMs > 0
            ? Duration(milliseconds: (totalMs * previewFraction).round())
            : null;
        final hoverLabel = previewPosition == null
            ? null
            : _formatOsdTime(previewPosition);
        final chapter = previewPosition == null
            ? null
            : findActiveChapter(chapters, previewPosition);
        final chapterKind = chapter == null
            ? ChapterSegmentKind.regular
            : classifyChapterSegment(
                title: chapter.title,
                start: chapter.start,
                end: chapter.end,
                mediaDuration: widget.duration,
              );
        final chapterTitle = switch (chapterKind) {
          ChapterSegmentKind.opening ||
          ChapterSegmentKind.ending => chapter?.title.trim(),
          ChapterSegmentKind.regular => null,
        };
        final hasChapterTitle = chapterTitle != null && chapterTitle.isNotEmpty;
        final bubbleWidth = hasChapterTitle
            ? math.min(width, kSeekbarThumbnailPreviewSize.width)
            : 52.0;
        final previewImage = _previewImage;
        final peak = previewFraction == null || !widget.osdVisible
            ? null
            : DanmakuBurstPeakExtractor.findPeakNearFraction(
                peaks: widget.burstPeaks,
                mediaDuration: widget.duration,
                fraction: previewFraction,
              );
        final hotwords = peak?.hotwords ?? const <String>[];
        final hotwordWidth = math.min(width, kSeekbarThumbnailPreviewSize.width);

        Widget caption(Text timestamp) {
          if (!hasChapterTitle) return timestamp;
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              timestamp,
              Text(
                chapterTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70, fontSize: 10.5),
              ),
            ],
          );
        }

        const trackHeight = 30.0;
        final trackBounds = Offset.zero & Size(width, trackHeight);

        void moveDrag(Offset localPosition, Duration? timeStamp) {
          final f = (localPosition.dx / width).clamp(0.0, 1.0);
          setState(() => _dragFraction = f);
          _onPreviewMoved(
            f,
            timeStamp ?? WidgetsBinding.instance.currentSystemFrameTimeStamp,
            scrubbing: true,
            canSettle: trackBounds.contains(localPosition),
          );
        }

        void previewAt(Offset local, Duration timestamp) {
          if (_dragFraction != null || !mounted) return;
          final f = (local.dx / width).clamp(0.0, 1.0);
          setState(() => _hoverFraction = f);
          _onPreviewMoved(f, timestamp, scrubbing: false);
        }

        return MouseRegion(
          onEnter: (event) {
            // A stationary cursor can enter as the controls slide into view.
            if (event.buttons == 0) previewAt(event.localPosition, event.timeStamp);
          },
          onHover: (event) => previewAt(event.localPosition, event.timeStamp),
          onExit: (_) {
            setState(() {
              _hoverFraction = null;
              if (_dragFraction == null) {
                _clearPreview();
              } else {
                _resetPreviewMovement();
              }
            });
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) {
              if (totalMs <= 0) return;
              final f = (details.localPosition.dx / width).clamp(0.0, 1.0);
              // Windows can send down/up without a preceding hover event.
              if (details.kind == ui.PointerDeviceKind.mouse) {
                previewAt(details.localPosition,
                    WidgetsBinding.instance.currentSystemFrameTimeStamp);
              }
              widget.onSeek(Duration(milliseconds: (totalMs * f).round()));
            },
            onHorizontalDragStart: (details) {
              _resetPreviewMovement();
              _hoverFraction = null;
              widget.onScrubbingChanged(true);
              moveDrag(details.localPosition, details.sourceTimeStamp);
            },
            onHorizontalDragUpdate: (details) {
              moveDrag(details.localPosition, details.sourceTimeStamp);
            },
            onHorizontalDragEnd: (_) {
              final f = _dragFraction;
              setState(() {
                _dragFraction = null;
                _clearPreview();
              });
              widget.onScrubbingChanged(false);
              if (f != null && totalMs > 0) {
                widget.onSeek(Duration(milliseconds: (totalMs * f).round()));
              }
            },
            onHorizontalDragCancel: () {
              setState(() {
                _dragFraction = null;
                _clearPreview();
              });
              widget.onScrubbingChanged(false);
            },
            child: SizedBox(
              key: const ValueKey('osd-seekbar'),
              height: trackHeight,
              child: Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  Positioned.fill(
                    child: CustomPaint(
                      painter: _SeekBarPainter(
                        progress: activeFraction,
                        buffered: bufferedFraction,
                        hoverFraction: hoverFraction,
                        buckets: widget.buckets,
                        duration: widget.duration,
                        chapters: chapters,
                        accent: accent,
                      ),
                      size: Size(width, trackHeight),
                    ),
                  ),
                  if (hoverLabel != null && previewImage != null)
                    Positioned(
                      left: (previewFraction! * width -
                              kSeekbarThumbnailPreviewSize.width / 2)
                          .clamp(
                            0.0,
                            (width - kSeekbarThumbnailPreviewSize.width).clamp(
                              0.0,
                              double.infinity,
                            ),
                          ),
                      top: -(kSeekbarThumbnailPreviewSize.height + 2),
                      child: IgnorePointer(
                        child: Container(
                          key: const ValueKey<String>(
                            'seekbar-thumbnail-preview-card',
                          ),
                          width: kSeekbarThumbnailPreviewSize.width,
                          height: kSeekbarThumbnailPreviewSize.height,
                          decoration: BoxDecoration(
                            color: const Color(0xFF0E1016),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: const Color(0x40FFFFFF),
                              width: 1,
                            ),
                            boxShadow: const <BoxShadow>[
                              BoxShadow(
                                color: Color(0x88000000),
                                blurRadius: 16,
                                offset: Offset(0, 6),
                              ),
                            ],
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(9),
                            child: Stack(
                              fit: StackFit.expand,
                              children: <Widget>[
                                RawImage(
                                  image: previewImage,
                                  fit: BoxFit.cover,
                                ),
                                Align(
                                  alignment: Alignment.bottomCenter,
                                  child: Container(
                                    width: double.infinity,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    decoration: const BoxDecoration(
                                      gradient: LinearGradient(
                                        begin: Alignment.topCenter,
                                        end: Alignment.bottomCenter,
                                        colors: <Color>[
                                          Color(0x00000000),
                                          Color(0xCC000000),
                                        ],
                                      ),
                                    ),
                                    child: caption(Text(
                                      hoverLabel,
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        fontFeatures: <ui.FontFeature>[
                                          ui.FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    )),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    )
                  else if (hoverLabel != null)
                    Positioned(
                      left: (previewFraction! * width - bubbleWidth / 2)
                          .clamp(0.0, math.max(0.0, width - bubbleWidth)),
                      top: hasChapterTitle ? -36 : -22,
                      child: IgnorePointer(
                        child: Container(
                          width: hasChapterTitle ? bubbleWidth : null,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: const Color(0xE814161D),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: const Color(0x36FFFFFF),
                              width: 0.9,
                            ),
                          ),
                          child: caption(Text(
                            hoverLabel,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              fontFeatures: <ui.FontFeature>[
                                ui.FontFeature.tabularFigures(),
                              ],
                            ),
                          )),
                        ),
                      ),
                    ),
                  if (hotwords.isNotEmpty)
                    Positioned(
                      left: (previewFraction! * width - hotwordWidth / 2)
                          .clamp(0.0, width - hotwordWidth),
                      width: hotwordWidth,
                      bottom: 32 + (previewImage != null
                          ? kSeekbarThumbnailPreviewSize.height + 2
                          : hasChapterTitle ? 36 : 22),
                      child: IgnorePointer(
                        child: Wrap(
                          key: const ValueKey('osd-seekbar-hotwords'),
                          alignment: WrapAlignment.center,
                          spacing: 4,
                          runSpacing: 4,
                          children: [
                            for (final hotword in hotwords.take(3))
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  color: tokens.surfaceColor,
                                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                                  border: Border.all(color: accent.withValues(alpha: 0.45)),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                  child: Text(
                                    hotword,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: tokens.accentSoftColor,
                                      fontSize: VelaTypographyTokens.caption,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SeekBarPainter extends CustomPainter {
  _SeekBarPainter({
    required this.progress,
    required this.buffered,
    required this.hoverFraction,
    required this.buckets,
    required this.duration,
    required this.chapters,
    required this.accent,
  });

  final double progress;
  final double buffered;
  final double? hoverFraction;
  final List<DanmakuDensityBucket> buckets;
  final Duration duration;
  final List<MediaChapter> chapters;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final railY = size.height - 6.0;
    final hovered = hoverFraction != null;
    final heatmapHeight = hovered ? 18.0 : 13.0;
    final playedWidth = (size.width * progress).clamp(0.0, size.width);

    if (buckets.isNotEmpty) {
      final path = _buildSmoothHeatmapPath(
        buckets: buckets,
        width: size.width,
        railY: railY,
        heatmapHeight: heatmapHeight,
      );

      // Keep the unplayed wave subtle and tint the played region.
      canvas.drawPath(
        path,
        Paint()..color = const Color(0x36FFFFFF),
      );
      if (playedWidth > 1.0) {
        canvas.save();
        canvas.clipRect(
          Rect.fromLTWH(0, railY - heatmapHeight - 2, playedWidth, heatmapHeight + 3),
        );
        canvas.drawPath(
          path,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.bottomCenter,
              end: Alignment.topCenter,
              colors: [
                accent.withAlpha(0x24),
                accent.withAlpha(0x9E),
              ],
            ).createShader(
              Rect.fromLTWH(0, railY - heatmapHeight, size.width, heatmapHeight),
            ),
        );
        canvas.restore();
      }
    }

    final trackThickness = hovered ? 4.2 : 3.0;
    final halfTrack = trackThickness * 0.5;
    final trackRadius = Radius.circular(halfTrack);

    // Track base
    final baseRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, railY - halfTrack, size.width, trackThickness),
      trackRadius,
    );
    canvas.drawRRect(baseRect, Paint()..color = Colors.white24);

    // Buffered bar
    if (buffered > 0) {
      final bufRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(0, railY - halfTrack, size.width * buffered, trackThickness),
        trackRadius,
      );
      canvas.drawRRect(bufRect, Paint()..color = Colors.white38);
    }

    // Played progress bar
    if (playedWidth > 0) {
      final playedRect = RRect.fromRectAndRadius(
        Rect.fromLTWH(0, railY - halfTrack, playedWidth, trackThickness),
        trackRadius,
      );
      canvas.drawRRect(playedRect, Paint()..color = accent);
    }

    if (chapters.isNotEmpty && duration > Duration.zero && size.width >= 1) {
      final paint = Paint()
        ..color = Colors.white70
        ..strokeWidth = 1;
      for (final chapter in chapters) {
        if (chapter.start <= Duration.zero || chapter.start >= duration) {
          continue;
        }
        final fraction = chapter.start.inMicroseconds / duration.inMicroseconds;
        final x = (size.width * fraction).clamp(0.5, size.width - 0.5);
        canvas.drawLine(
          Offset(x, railY - halfTrack),
          Offset(x, railY + halfTrack),
          paint,
        );
      }
    }

    // Hover indicator line
    if (hoverFraction != null) {
      final hx = (size.width * hoverFraction!).clamp(0.0, size.width);
      canvas.drawLine(
        Offset(hx, railY - 8),
        Offset(hx, railY + 4),
        Paint()
          ..color = accent.withValues(alpha: 0.8)
          ..strokeWidth = 1.6,
      );
    }

    // Thumb
    canvas.drawCircle(
      Offset(playedWidth, railY),
      hovered ? 6.2 : 4.8,
      Paint()..color = accent,
    );
    canvas.drawCircle(
      Offset(playedWidth, railY),
      2.2,
      Paint()..color = Colors.white,
    );
  }

  static Path _buildSmoothHeatmapPath({
    required List<DanmakuDensityBucket> buckets,
    required double width,
    required double railY,
    required double heatmapHeight,
  }) {
    final path = Path()..moveTo(0, railY);
    if (buckets.length == 1) {
      final y = railY - buckets.first.normalizedIntensity * heatmapHeight;
      path
        ..lineTo(0, y)
        ..lineTo(width, y)
        ..lineTo(width, railY)
        ..close();
      return path;
    }

    final step = width / (buckets.length - 1);
    final points = <Offset>[
      for (var i = 0; i < buckets.length; i++)
        Offset(i * step, railY - buckets[i].normalizedIntensity * heatmapHeight),
    ];

    path.lineTo(points.first.dx, points.first.dy);
    for (var i = 0; i < points.length - 1; i++) {
      final p0 = points[i];
      final p1 = points[i + 1];
      final mid = Offset((p0.dx + p1.dx) * 0.5, (p0.dy + p1.dy) * 0.5);
      path.quadraticBezierTo(p0.dx, p0.dy, mid.dx, mid.dy);
    }
    path
      ..lineTo(points.last.dx, points.last.dy)
      ..lineTo(width, railY)
      ..close();
    return path;
  }

  @override
  bool shouldRepaint(covariant _SeekBarPainter oldDelegate) {
    return oldDelegate.accent != accent ||
        oldDelegate.progress != progress ||
        oldDelegate.buffered != buffered ||
        oldDelegate.hoverFraction != hoverFraction ||
        oldDelegate.buckets != buckets ||
        oldDelegate.chapters != chapters ||
        (chapters.isNotEmpty && oldDelegate.duration != duration);
  }
}
