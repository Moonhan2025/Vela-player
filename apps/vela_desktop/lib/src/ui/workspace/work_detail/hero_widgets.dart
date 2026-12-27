import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../../media/bangumi/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../motion/vela_matched_poster_flight.dart';
import '../../motion/vela_spring_motion.dart';
import '../../control_center/control_center_widgets.dart'
    show kControlCenterWarning;

import 'package:vela_core/vela_core.dart';

import '../workspace_transition.dart';

class CollectionStatsStrip extends StatelessWidget {
  const CollectionStatsStrip({
    super.key,
    required this.collect,
    required this.doing,
    required this.wish,
  });

  final int collect;
  final int doing;
  final int wish;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    Widget pair(String label, int value) => Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: <Widget>[
        Text(
          formatCount(value),
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: 13.5,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(width: 4),
        Text(
          label,
          style: TextStyle(color: tokens.textMutedColor, fontSize: 11.5),
        ),
      ],
    );
    return Wrap(
      spacing: 16,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        pair('看过', collect),
        pair('在看', doing),
        pair('想看', wish),
      ],
    );
  }
}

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
    final tokens = VelaAppearanceScope.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: 13,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: TextStyle(color: tokens.textMutedColor, fontSize: 10.5),
        ),
      ],
    );
  }
}

/// Feather the artwork and readability tint together into the host canvas.
class AtmosphericBackdrop extends StatefulWidget {
  const AtmosphericBackdrop({
    super.key,
    required this.file,
    required this.onCoverReady,
    required this.url,
    required this.gradientPlaceholder,
  });

  final File? file;
  final ValueChanged<File?> onCoverReady;
  final String? url;
  final CoverGradientSpec? gradientPlaceholder;

  @override
  State<AtmosphericBackdrop> createState() => _AtmosphericBackdropState();
}

class _AtmosphericBackdropState extends State<AtmosphericBackdrop>
    with SingleTickerProviderStateMixin {
  File? _resolvedFile;
  int _generation = 0;
  VelaPosterFlightController? _flight;
  bool _didInitFlight = false;
  bool _waitingForFlight = false;
  bool _reduceMotion = false;
  late final AnimationController _reveal = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 160),
  );
  late final CurvedAnimation _revealCurve = CurvedAnimation(
    parent: _reveal,
    curve: Curves.easeOut,
  );

  @override
  void initState() {
    super.initState();
    _syncSource();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = VelaAppearanceScope.of(context).reduceMotion || workspaceMotionDisabled(context);
    final flight = VelaPosterFlightScope.readOf(context);
    if (!_didInitFlight) {
      _didInitFlight = true;
      if (flight != null && flight.isTransitioning) {
        _waitingForFlight = true;
        _reveal.value = 0.0;
        _attachFlight(flight);
      } else {
        _reveal.value = 1.0;
      }
    } else if (flight != _flight && _waitingForFlight) {
      _detachFlight();
      if (flight != null && flight.isTransitioning) {
        _attachFlight(flight);
      } else {
        _waitingForFlight = false;
        _startReveal();
      }
    }
  }

  void _attachFlight(VelaPosterFlightController flight) {
    _flight = flight;
    flight.transitioningListenable.addListener(_onFlightChanged);
  }

  void _detachFlight() {
    _flight?.transitioningListenable.removeListener(_onFlightChanged);
    _flight = null;
  }

  void _onFlightChanged() {
    if (!mounted || !_waitingForFlight || (_flight?.isTransitioning ?? false)) return;
    _waitingForFlight = false;
    _detachFlight();
    _startReveal();
    setState(() {});
  }

  void _startReveal() => _reduceMotion ? _reveal.value = 1.0 : _reveal.forward(from: 0.0);

  @override
  void dispose() {
    _detachFlight();
    _revealCurve.dispose();
    _reveal.dispose();
    super.dispose();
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
    if (_waitingForFlight) return const SizedBox.shrink();
    final file = _resolvedFile;
    final generation = _generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && generation == _generation) widget.onCoverReady(file);
    });
    final spec = widget.gradientPlaceholder;
    final tokens = VelaAppearanceScope.of(context);
    if (file == null && tokens.isLight) return const SizedBox.shrink();
    final canvas = tokens.canvasColor;
    final artwork = file != null
        ? ImageFiltered(
            imageFilter: ui.ImageFilter.blur(sigmaX: 22, sigmaY: 22, tileMode: ui.TileMode.clamp),
            child: Image(
              image: ResizeImage(FileImage(file), width: 160),
              fit: BoxFit.cover,
              alignment: const Alignment(0, -0.25),
              filterQuality: FilterQuality.medium,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
          )
        : DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: spec != null
                    ? [Color(spec.startColorArgb), Color(spec.endColorArgb)]
                    : [tokens.insetSurfaceColor, canvas],
              ),
            ),
          );
    // Keep the antialiased dstIn edge outside the clip during fractional scrolling.
    const bleed = EdgeInsets.only(bottom: 2);
    // Fold light (8%) and dark (44%) intensity into alpha to avoid an Opacity layer.
    final maskGradient = tokens.isLight
        ? const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: [0.0, 0.25, 0.56, 0.86, 1.0],
            colors: [Color(0x14000000), Color(0x10000000), Color(0x05000000), Color(0x01000000), Color(0x00000000)],
          )
        : const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: [0, .36, .72, 1],
            colors: [Color(0x70000000), Color(0x62000000), Color(0x24000000), Color(0x00000000)],
          );
    return FadeTransition(
      opacity: _revealCurve,
      child: RepaintBoundary(
        child: ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: [
              Positioned.fill(
                bottom: -bleed.bottom,
                child: ShaderMask(
                  blendMode: BlendMode.dstIn,
                  shaderCallback: (rect) => maskGradient.createShader(bleed.deflateRect(rect)),
                  child: Padding(padding: bleed, child: artwork),
                ),
              ),
              if (!tokens.isLight)
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [canvas.withValues(alpha: .16), canvas.withAlpha(0)],
                    ),
                  ),
                ),
            ],
          ),
        ),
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
    final disabled =
        workspaceMotionDisabled(context) ||
        !VelaMotionPolicy.of(context).allowFirstScreenStagger;
    return TweenAnimationBuilder<double>(
      key: ValueKey((workId, disabled)),
      duration: disabled
          ? Duration.zero
          : const Duration(milliseconds: VelaMotionTokens.chartRevealMs),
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

    final chartHeight = size.height;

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
                      barColor.withValues(alpha: 0.24),
                      barColor.withValues(alpha: 0.54),
                      ratio,
                    )!
                  : barColor.withValues(alpha: 0.10));
      final fillRect = RRect.fromRectAndCorners(
        Rect.fromLTWH(barLeft, chartHeight - barHeight, barWidth, barHeight),
        topLeft: const Radius.circular(4),
        topRight: const Radius.circular(4),
      );
      canvas.drawRRect(fillRect, fillPaint);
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
    final tokens = VelaAppearanceScope.of(context);
    final status = color == null ? null : tokens.statusColors(color!);
    final flatLight = status == null && tokens.isLight;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: status?.bg ?? (flatLight ? tokens.insetSurfaceColor : tokens.cardSurfaceColor),
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: flatLight
            ? null
            : Border.all(color: status?.border ?? tokens.hairlineBorderColor),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          label,
          style: TextStyle(
            color: status?.fg ?? (flatLight ? tokens.textSecondaryColor : tokens.textPrimaryColor),
            fontSize: 10,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

String formatCount(int value) {
  if (value >= 10000) {
    return '${(value / 10000).toStringAsFixed(1)}万';
  }
  return '$value';
}

Widget buildRatingPanel(
  VelaVisualTokens tokens,
  BangumiSubjectRating rating,
  String workId,
) {
  final fullStars = (rating.score / 2.0).floor().clamp(0, 5);
  final hasHalf = (rating.score / 2.0) - fullStars >= 0.5;
  final hasCounts = rating.counts.values.any((c) => c > 0);

  return Align(
    alignment: Alignment.centerLeft,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 468),
      child: Padding(
        key: const ValueKey<String>('work-detail-rating-panel'),
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: <Widget>[
                    Text(
                      rating.score > 0 ? rating.score.toStringAsFixed(1) : '--',
                      style: TextStyle(
                        color: tokens.statusFg(kControlCenterWarning),
                        fontSize: 28,
                        fontWeight: FontWeight.w800,
                        height: 1.0,
                      ),
                    ),
                    if (rating.rank != null) ...<Widget>[
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: tokens.statusBg(tokens.accentColor),
                          borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                          border: Border.all(
                            color: tokens.statusBorder(tokens.accentColor),
                          ),
                        ),
                        child: Text(
                          '#${rating.rank}',
                          style: TextStyle(
                            color: tokens.focusRingColor,
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 5),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    for (var i = 0; i < 5; i++)
                      Icon(
                        i < fullStars
                            ? Icons.star_rounded
                            : (i == fullStars && hasHalf
                                  ? Icons.star_half_rounded
                                  : Icons.star_border_rounded),
                        size: 14,
                        color: tokens.statusFg(kControlCenterWarning),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '${formatCount(rating.total)} 人评分',
                  style: TextStyle(color: tokens.textMutedColor, fontSize: 11),
                ),
              ],
            ),
            if (hasCounts) ...<Widget>[
              const SizedBox(width: 26),
              Flexible(
                child: SizedBox(
                  width: 256,
                  height: 58,
                  child: Column(
                    children: [
                      Expanded(
                        child: SizedBox.expand(
                          // One 360ms spring for the plot. The painter staggers
                          // each bucket within the same time budget.
                          child: VelaStaggeredBarReveal(
                            key: ValueKey(workId),
                            index: 0,
                            child: RatingHistogram(
                              workId: workId,
                              counts: rating.counts,
                              barColor: tokens.actionAccentColor,
                            ),
                          ),
                        ),
                      ),
                      SizedBox(
                        height: 14,
                        child: Row(
                          children: [
                            for (var i = 1; i <= 10; i++)
                              Expanded(
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    '$i',
                                    style: TextStyle(
                                      fontSize: 9.5,
                                      color: tokens.textSecondaryColor,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    ),
  );
}
