import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../../media/local_library/library_cover_resolver.dart';
import '../../../media/stream_cover_cache.dart';
import '../../appearance_tokens_ext.dart';
import '../workspace_transition.dart';

class CollectionStatCell extends StatelessWidget {
  const CollectionStatCell({
    super.key,
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 13,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: const TextStyle(color: Colors.white54, fontSize: 10.5),
        ),
      ],
    );
  }
}

/// Zero-BackdropFilter soft-focus atmospheric header using a downsampled
/// [ResizeImage] (`width: 64`, [FilterQuality.medium]) under a multi-stop dark
/// scrim so Plan B transparency and idle GPU budgets remain untouched.
class AtmosphericBackdrop extends StatefulWidget {
  const AtmosphericBackdrop({
    super.key,
    required this.file,
    required this.url,
    required this.gradientPlaceholder,
    required this.surfaceColor,
    required this.insetSurfaceColor,
  });

  final File? file;
  final String? url;
  final CoverGradientSpec? gradientPlaceholder;
  final Color surfaceColor;
  final Color insetSurfaceColor;

  @override
  State<AtmosphericBackdrop> createState() => _AtmosphericBackdropState();
}

class _AtmosphericBackdropState extends State<AtmosphericBackdrop> {
  File? _resolvedFile;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _syncSource();
  }

  @override
  void didUpdateWidget(covariant AtmosphericBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file?.path != widget.file?.path ||
        oldWidget.url != widget.url) {
      _syncSource();
    }
  }

  void _syncSource() {
    final generation = ++_generation;
    if (widget.file != null) {
      _resolvedFile = widget.file;
      return;
    }
    final rawUrl = widget.url?.trim() ?? '';
    if (rawUrl.isEmpty) {
      _resolvedFile = null;
      return;
    }
    final cache = StreamCoverCache.instance;
    final hit = cache.peek(rawUrl);
    _resolvedFile = hit;
    if (hit != null) return;
    unawaited(
      cache.resolve(rawUrl).then((file) {
        if (!mounted || generation != _generation || file == null) return;
        setState(() => _resolvedFile = file);
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final file = _resolvedFile;
    final spec = widget.gradientPlaceholder;
    return ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          if (file != null)
            Opacity(
              opacity: 0.50,
              child: ImageFiltered(
                imageFilter: ui.ImageFilter.blur(sigmaX: 26, sigmaY: 26),
                child: Image(
                  image: ResizeImage(FileImage(file), width: 240),
                  fit: BoxFit.cover,
                  alignment: const Alignment(0, -0.25),
                  filterQuality: FilterQuality.medium,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            )
          else
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: spec != null
                      ? <Color>[
                          Color(spec.startColorArgb).withValues(alpha: 0.46),
                          Color(spec.endColorArgb).withValues(alpha: 0.26),
                        ]
                      : <Color>[widget.insetSurfaceColor, widget.surfaceColor],
                ),
              ),
            ),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: const <double>[0.0, 0.58, 1.0],
                colors: <Color>[
                  widget.surfaceColor.withValues(alpha: 0.36),
                  widget.surfaceColor.withValues(alpha: 0.78),
                  widget.surfaceColor,
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class RatingHistogram extends StatelessWidget {
  const RatingHistogram({
    super.key,
    required this.workId,
    required this.counts,
    required this.barColor,
  });
  final String workId;
  final Map<int, int> counts;
  final Color barColor;

  @override
  Widget build(BuildContext context) {
    final disabled = workspaceMotionDisabled(context);
    return TweenAnimationBuilder<double>(
      key: ValueKey((workId, disabled)),
      duration: disabled ? Duration.zero : const Duration(milliseconds: 360),
      tween: Tween(begin: disabled ? 1 : 0, end: 1),
      builder: (context, progress, _) => CustomPaint(
        key: const ValueKey<String>('work-detail-rating-histogram'),
        painter: RatingDistributionPainter(
          counts: counts,
          barColor: barColor,
          progress: progress,
        ),
      ),
    );
  }
}

class RatingDistributionPainter extends CustomPainter {
  const RatingDistributionPainter({
    required this.counts,
    required this.barColor,
    this.progress = 1,
  });
  final double progress;

  double growth(int index) => Interval(
    index * .04,
    .64 + index * .04,
    curve: Curves.easeOutCubic,
  ).transform(progress);

  final Map<int, int> counts;
  final Color barColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    const buckets = 10;
    final slotWidth = size.width / buckets;
    if (slotWidth <= 2) return;
    final barWidth = math.min(11.0, slotWidth * 0.46).clamp(4.0, 12.0);

    var maxCount = 0;
    for (var i = 1; i <= buckets; i++) {
      final count = counts[i] ?? 0;
      if (count > maxCount) maxCount = count;
    }
    if (maxCount <= 0) return;

    const labelAreaHeight = 14.0;
    final chartHeight = math.max(8.0, size.height - labelAreaHeight);

    for (var i = 1; i <= buckets; i++) {
      final index = i - 1;
      final slotLeft = index * slotWidth;
      final barLeft = slotLeft + (slotWidth - barWidth) / 2;
      final count = counts[i] ?? 0;
      final ratio = count / maxCount;
      final isPeak = count == maxCount && count > 0;
      final barHeight =
          (count > 0 ? math.max(3.5, chartHeight * ratio) : 2.5) *
          growth(index);

      final fillPaint = Paint()
        ..color = isPeak
            ? barColor
            : (count > 0
                  ? Color.lerp(
                      Colors.white.withValues(alpha: 0.24),
                      barColor.withValues(alpha: 0.54),
                      ratio,
                    )!
                  : Colors.white.withValues(alpha: 0.10));
      final fillRect = RRect.fromRectAndCorners(
        Rect.fromLTWH(barLeft, chartHeight - barHeight, barWidth, barHeight),
        topLeft: const Radius.circular(4),
        topRight: const Radius.circular(4),
      );
      canvas.drawRRect(fillRect, fillPaint);

      final tp = TextPainter(
        text: TextSpan(
          text: '$i',
          style: TextStyle(
            color: isPeak ? Colors.white70 : Colors.white38,
            fontSize: 9.5,
            fontWeight: isPeak ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(
        canvas,
        Offset(slotLeft + (slotWidth - tp.width) / 2, chartHeight + 2),
      );
    }
  }

  @override
  bool shouldRepaint(covariant RatingDistributionPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.barColor != barColor ||
      oldDelegate.counts != counts;
}

class WorkTag extends StatelessWidget {
  const WorkTag({super.key, required this.label, this.color});

  final String label;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color == null
            ? const Color(0x14FFFFFF)
            : color!.withValues(alpha: 0.14),
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(
          color: color == null
              ? const Color(0x26FFFFFF)
              : color!.withValues(alpha: 0.5),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          label,
          style: TextStyle(
            color: color ?? Colors.white70,
            fontSize: 10,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}
