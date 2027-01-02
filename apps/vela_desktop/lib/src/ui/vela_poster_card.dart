import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../media/bangumi/index.dart';
import 'appearance_tokens_ext.dart';
import 'motion/vela_spring_motion.dart';
import 'vela_micro_widgets.dart';
import 'workspace/stream_cover_image.dart';

/// Display completed whole percent like the history and resume labels. Compare
/// ratios to avoid dropping an exact boundary such as 29/100 to 28.
String watchProgressLabel(double fraction) {
  final value = fraction.clamp(0.0, 1.0);
  final nearest = (value * 100).round();
  return '${nearest / 100 > value ? nearest - 1 : nearest}%';
}

/// Reusable edge-to-edge vertical poster card shared across the home shelf and
/// anime library poster wall.
class VelaPosterCard extends StatefulWidget {
  const VelaPosterCard({
    super.key,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.homeShelf = false,
    this.workKey,
    this.posterFile,
    this.remoteCoverUrl,
    this.fallbackThumbnailFile,
    this.progress,
    this.onDelete,
    this.onMorePressed,
    this.onQuickPlay,
    this.quickPlayHint,
    this.gradientPlaceholder,
    this.badgeText,
    this.topRightBadge,
    this.persistentBadgeText,
    this.posterAspectRatio = 2 / 3,
    this.enableCoverTransition = true,
    this.onSecondaryTapUp,
  });

  /// Home clips just the artwork and leaves captions on the stage.
  final bool homeShelf;
  final String? workKey;
  final String title;
  final VoidCallback onTap;
  final String? subtitle;
  final File? posterFile;
  final String? remoteCoverUrl;
  final File? fallbackThumbnailFile;
  final double? progress;
  final VoidCallback? onDelete;
  final VoidCallback? onMorePressed;
  final VoidCallback? onQuickPlay;
  final String? quickPlayHint;
  final CoverGradientSpec? gradientPlaceholder;
  final String? badgeText;
  final String? topRightBadge;
  final String? persistentBadgeText;
  final double posterAspectRatio;
  final bool enableCoverTransition;
  final GestureTapUpCallback? onSecondaryTapUp;

  @override
  State<VelaPosterCard> createState() => _VelaPosterCardState();
}

class _VelaPosterCardState extends State<VelaPosterCard> {
  static const _cardRadius = VelaVisualTokensFlutterX.posterRadius;

  final GlobalKey _coverKey = GlobalKey();
  bool _hovered = false;
  bool _focused = false;
  bool get _showActions => _hovered || _focused;
  FileImage? _posterProvider;
  FileImage? _fallbackProvider;

  @override
  void initState() {
    super.initState();
    _syncImageProviders();
  }

  @override
  void didUpdateWidget(covariant VelaPosterCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.posterFile?.path != widget.posterFile?.path ||
        oldWidget.fallbackThumbnailFile?.path != widget.fallbackThumbnailFile?.path) {
      _syncImageProviders();
    }
  }

  void _syncImageProviders() {
    final poster = widget.posterFile;
    if (poster == null) {
      _posterProvider = null;
    } else if (_posterProvider?.file.path != poster.path) {
      _posterProvider = FileImage(poster);
    }

    final fallback = widget.fallbackThumbnailFile;
    if (fallback == null) {
      _fallbackProvider = null;
    } else if (_fallbackProvider?.file.path != fallback.path) {
      _fallbackProvider = FileImage(fallback);
    }
  }

  void _capturePoster() {
    final posterContext = _coverKey.currentContext;
    final key = widget.workKey;
    if (posterContext == null || key == null || !widget.enableCoverTransition) return;
    final cacheWidth = canonicalPosterCacheWidth(
      MediaQuery.devicePixelRatioOf(posterContext),
    );
    final poster = _posterProvider;
    final fallback = _fallbackProvider;
    StreamCoverImage.captureSource(
      posterContext,
      workKey: key,
      url: widget.remoteCoverUrl,
      cacheWidth: cacheWidth,
      imageProvider: poster == null
          ? null
          : canonicalPosterFileProvider(poster, cacheWidth),
      fallback: fallback == null
          ? null
          : canonicalPosterFileProvider(fallback, cacheWidth),
      borderRadius: _cardRadius,
    );
  }

  void _handleTap() {
    _capturePoster();
    widget.onTap();
  }

  Widget _buildPosterVisual(VelaVisualTokens tokens, int cacheWidth) {
    final gradientSpec = widget.gradientPlaceholder;
    final Widget placeholder = gradientSpec != null
        ? DecoratedBox(
            key: const ValueKey<String>('recent-cover-placeholder'),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: <Color>[
                  Color(gradientSpec.startColorArgb),
                  Color(gradientSpec.endColorArgb),
                ],
              ),
            ),
            child: Padding(
              // Keep the caption clear of the hover action even before it appears.
              padding: !widget.homeShelf && widget.onMorePressed != null
                  ? const EdgeInsets.fromLTRB(12, 12, 46, 12)
                  : const EdgeInsets.all(12),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.end,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Container(
                    width: 24,
                    height: 3,
                    decoration: BoxDecoration(
                      color: Color(gradientSpec.accentColorArgb),
                      borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Flexible(
                    child: Text(
                      widget.title.trim().isEmpty ? gradientSpec.title : widget.title,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: tokens.playbackForeground,
                        fontSize: VelaTypographyTokens.title,
                        fontWeight: FontWeight.w700,
                        height: 1.25,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          )
        : ColoredBox(
            key: const ValueKey<String>('recent-cover-placeholder'),
            color: tokens.insetSurfaceColor,
            child: Center(child: Icon(Icons.movie_outlined, color: tokens.iconMutedColor)),
          );
    final fallbackProvider = _fallbackProvider;
    final fallbackImage = fallbackProvider == null
        ? null
        : canonicalPosterFileProvider(fallbackProvider, cacheWidth);
    final Widget fallback = fallbackImage == null
        ? placeholder
        : Image(
            key: ValueKey(fallbackImage),
            image: fallbackImage,
            fit: BoxFit.cover,
            alignment: Alignment.center,
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
            errorBuilder: (_, _, _) => placeholder,
            frameBuilder: (context, child, frame, synchronous) => DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: <Color>[
                    tokens.curtainColor.withValues(alpha: .22),
                    tokens.curtainColor.withValues(alpha: 0),
                    tokens.curtainColor.withValues(alpha: 0),
                    tokens.curtainColor.withValues(alpha: .44),
                  ],
                  stops: const <double>[0.0, 0.22, 0.62, 1.0],
                ),
              ),
              child: StreamCoverImage.frameBuilder(context, child, frame, synchronous),
            ),
          );

    final posterProvider = _posterProvider;
    if (posterProvider != null) {
      final posterImage = canonicalPosterFileProvider(posterProvider, cacheWidth);
      return Image(
        key: ValueKey(posterImage),
        image: posterImage,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        frameBuilder: StreamCoverImage.frameBuilder,
        errorBuilder: (_, _, _) => fallback,
      );
    }
    final remoteUrl = widget.remoteCoverUrl?.trim();
    if (remoteUrl != null && remoteUrl.isNotEmpty) {
      return StreamCoverImage(
        url: remoteUrl,
        workKey: widget.workKey,
        cacheWidth: cacheWidth,
        showRim: false,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        gaplessPlayback: true,
        borderRadius: BorderRadius.zero,
        placeholder: fallback,
      );
    }
    return fallback;
  }

  Widget _buildCoverBadge(VelaVisualTokens tokens, String label) => IgnorePointer(
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.curtainColor.withValues(alpha: .8),
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: tokens.playbackForeground.withValues(alpha: .16)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: tokens.playbackForeground,
            fontSize: VelaTypographyTokens.caption,
            fontWeight: FontWeight.w600,
            height: 1.1,
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final cacheWidth = canonicalPosterCacheWidth(
      MediaQuery.devicePixelRatioOf(context),
    );
    final subtitle = widget.subtitle;
    final progress = widget.progress;
    final badgeText = widget.badgeText;
    final topRightBadge = widget.topRightBadge;

    final home = widget.homeShelf;
    final artwork = Stack(
      fit: StackFit.expand,
      children: <Widget>[
        _buildPosterVisual(tokens, cacheWidth),
        if (widget.persistentBadgeText case final badge? when badge.trim().isNotEmpty)
          Positioned(left: 8, top: 8, child: _buildCoverBadge(tokens, badge.trim())),
        if (home && _showActions) ...[
          Positioned(
            left: 8,
            right: 8,
            top: widget.persistentBadgeText?.trim().isNotEmpty == true ? 34 : 8,
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                if (badgeText != null && badgeText.isNotEmpty) _buildCoverBadge(tokens, badgeText),
                if (topRightBadge != null && topRightBadge.isNotEmpty)
                  _buildCoverBadge(tokens, topRightBadge),
              ],
            ),
          ),
        ],
        if (!home && badgeText != null && badgeText.isNotEmpty)
          Positioned(top: 8, left: 8, child: _buildCoverBadge(tokens, badgeText)),
        if (!home &&
            topRightBadge != null &&
            topRightBadge.isNotEmpty &&
            !(_showActions && widget.onDelete != null))
          Positioned(top: 8, right: 8, child: _buildCoverBadge(tokens, topRightBadge)),
        if (home && progress != null)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: LinearProgressIndicator(
              value: progress.clamp(0.0, 1.0),
              semanticsValue: watchProgressLabel(progress),
              minHeight: 4,
              backgroundColor: tokens.playbackForeground.withValues(alpha: .24),
              valueColor: AlwaysStoppedAnimation<Color>(tokens.accentColor),
            ),
          ),
        if (_showActions && widget.onDelete != null)
          Positioned(
            top: 8,
            right: 8,
            child: VelaFocusableButton(
              label: '移除',
              onActivate: widget.onDelete,
              child: GestureDetector(
                excludeFromSemantics: true,
                behavior: HitTestBehavior.opaque,
                onTap: widget.onDelete,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: tokens.curtainColor.withValues(alpha: .72),
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    border: Border.all(color: tokens.playbackForeground.withValues(alpha: .18)),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(5),
                    child: Icon(Icons.close_rounded, size: 14, color: tokens.playbackForeground),
                  ),
                ),
              ),
            ),
          ),
        if (!home && _showActions && widget.onMorePressed != null)
          Positioned(
            bottom: 8,
            right: 8,
            child: VelaFocusableButton(
              onActivate: widget.onMorePressed,
              label: '更多操作',
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  excludeFromSemantics: true,
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onMorePressed,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: tokens.curtainColor.withValues(alpha: .76),
                      borderRadius: VelaVisualTokensFlutterX.controlRadius,
                      border: Border.all(color: tokens.playbackForeground.withValues(alpha: .22)),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(5),
                      child: Icon(
                        Icons.more_horiz_rounded,
                        size: 16,
                        color: tokens.playbackForeground,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );

    final quick = widget.onQuickPlay;
    final hint = widget.quickPlayHint ?? widget.title;
    final caption = Padding(
      padding: home ? const EdgeInsets.only(top: 10) : const EdgeInsets.fromLTRB(10, 8, 10, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            widget.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: home ? VelaTypographyTokens.title : 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (subtitle != null && subtitle.isNotEmpty) ...<Widget>[
            const SizedBox(height: 4),
            if (quick != null)
              VelaFocusableButton(
                key: const ValueKey('continue-quick-play'),
                label: hint,
                onActivate: quick,
                child: GestureDetector(
                  excludeFromSemantics: true,
                  behavior: HitTestBehavior.opaque,
                  onTap: quick,
                  child: Row(children: [
                    Icon(Icons.play_circle_outline_rounded, color: tokens.actionAccentColor, size: 16),
                    const SizedBox(width: 4),
                    Expanded(child: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: tokens.textSecondaryColor, fontSize: VelaTypographyTokens.label))),
                  ]),
                ),
              )
            else
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: home ? tokens.textSecondaryColor : tokens.textMutedColor,
                  fontSize: home ? VelaTypographyTokens.label : 11.5,
                ),
              ),
          ],
          if (!home && progress != null) ...<Widget>[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: LinearProgressIndicator(
                value: progress.clamp(0.0, 1.0),
                semanticsValue: watchProgressLabel(progress),
                minHeight: 3,
                backgroundColor: tokens.controlHoverFillColor,
                valueColor: AlwaysStoppedAnimation<Color>(tokens.accentColor),
              ),
            ),
          ],
        ],
      ),
    );

    final rim = tokens.glassRimDecoration(_cardRadius);
    final cover = AspectRatio(
      key: _coverKey,
      aspectRatio: widget.posterAspectRatio,
      child: Container(
        decoration: BoxDecoration(borderRadius: _cardRadius, boxShadow: rim.boxShadow),
        foregroundDecoration: BoxDecoration(borderRadius: _cardRadius, border: rim.border),
        child: ClipRRect(borderRadius: _cardRadius, child: artwork),
      ),
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // Older grid delegates may provide less height than a 2:3 poster.
        // Keep the caption legible and let the image shrink proportionally.
        Flexible(child: Align(heightFactor: 1, child: cover)),
        caption,
      ],
    );
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: VelaFocusableButton(
        onActivate: _handleTap,
        onFocusChange: (focused) => setState(() => _focused = focused),
        child: GestureDetector(
          excludeFromSemantics: true,
          behavior: HitTestBehavior.opaque,
          onTap: _handleTap,
          onSecondaryTapUp: widget.onSecondaryTapUp == null
              ? null
              : (details) {
                  _capturePoster();
                  widget.onSecondaryTapUp!(details);
                },
          child: VelaTactilePress(
            child: home
                ? content
                : DecoratedBox(
                    decoration: BoxDecoration(
                      color: _hovered ? tokens.elevatedSurfaceColor : tokens.cardSurfaceColor,
                      borderRadius: _cardRadius,
                    ),
                    child: content,
                  ),
          ),
        ),
      ),
    );
  }
}
