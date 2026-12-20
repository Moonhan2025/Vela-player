import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../media/local_library/library_cover_resolver.dart';
import 'appearance_tokens_ext.dart';
import 'vela_micro_widgets.dart';
import 'workspace/stream_cover_image.dart';

/// Reusable edge-to-edge vertical poster card shared across the home shelf and
/// anime library poster wall.
class VelaPosterCard extends StatefulWidget {
  const VelaPosterCard({
    super.key,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.homeShelf = false,
    this.posterFile,
    this.remoteCoverUrl,
    this.fallbackThumbnailFile,
    this.progress,
    this.onDelete,
    this.onMorePressed,
    this.onQuickPlay,
    this.gradientPlaceholder,
    this.badgeText,
    this.topRightBadge,
    this.persistentBadgeText,
    this.posterAspectRatio = 0.72,
    this.enableCoverTransition = true,
    this.onSecondaryTapUp,
  });

  /// Home clips just the artwork and leaves captions on the stage.
  final bool homeShelf;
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
  static const BorderRadius _cardRadius = VelaVisualTokensFlutterX.cardRadius;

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
        oldWidget.fallbackThumbnailFile?.path !=
            widget.fallbackThumbnailFile?.path) {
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

  void _handleTap() {
    widget.onTap();
  }

  Widget _buildPosterVisual() {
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
              padding: const EdgeInsets.all(12),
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
                      gradientSpec.title,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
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
        : const ColoredBox(
            key: ValueKey<String>('recent-cover-placeholder'),
            color: Color(0xFF1B1D23),
            child: Center(
              child: Icon(Icons.movie_outlined, color: Colors.white24),
            ),
          );
    final fallbackProvider = _fallbackProvider;
    final Widget fallback = fallbackProvider == null
        ? placeholder
        : Stack(
            fit: StackFit.expand,
            children: <Widget>[
              Image(
                image: fallbackProvider,
                fit: BoxFit.cover,
                alignment: Alignment.center,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => placeholder,
              ),
              const IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: <Color>[
                        Color(0x38000000),
                        Color(0x00000000),
                        Color(0x00000000),
                        Color(0x7014161D),
                      ],
                      stops: <double>[0.0, 0.22, 0.62, 1.0],
                    ),
                  ),
                ),
              ),
            ],
          );

    final posterProvider = _posterProvider;
    if (posterProvider != null) {
      return Image(
        image: posterProvider,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => fallback,
      );
    }
    final remoteUrl = widget.remoteCoverUrl?.trim();
    if (remoteUrl != null && remoteUrl.isNotEmpty) {
      return StreamCoverImage(
        url: remoteUrl,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        gaplessPlayback: true,
        borderRadius: BorderRadius.zero,
        placeholder: fallback,
      );
    }
    return fallback;
  }

  Widget _buildCoverBadge(String label) => IgnorePointer(
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: const Color(0xBD0D0F14),
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: const Color(0x28FFFFFF)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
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
    final subtitle = widget.subtitle;
    final progress = widget.progress;
    final badgeText = widget.badgeText;
    final topRightBadge = widget.topRightBadge;

    final home = widget.homeShelf;
    final cover = AspectRatio(
      key: _coverKey,
      aspectRatio: home ? 3 / 4 : widget.posterAspectRatio,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          _buildPosterVisual(),
          if (widget.persistentBadgeText case final badge?
              when badge.trim().isNotEmpty)
            Positioned(
              left: 8,
              top: 8,
              child: _buildCoverBadge(badge.trim()),
            ),
          if (home && _showActions) ...[
            Positioned(
              left: 8,
              right: 8,
              top: widget.persistentBadgeText?.trim().isNotEmpty == true
                  ? 34
                  : 8,
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  if (badgeText != null && badgeText.isNotEmpty)
                    _buildCoverBadge(badgeText),
                  if (topRightBadge != null && topRightBadge.isNotEmpty)
                    _buildCoverBadge(topRightBadge),
                ],
              ),
            ),
          ],
          if (!home && badgeText != null && badgeText.isNotEmpty)
            Positioned(top: 8, left: 8, child: _buildCoverBadge(badgeText)),
          if (!home && topRightBadge != null && topRightBadge.isNotEmpty &&
              !(_showActions && widget.onDelete != null))
            Positioned(top: 8, right: 8, child: _buildCoverBadge(topRightBadge)),
          if (home && progress != null)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: LinearProgressIndicator(
                value: progress.clamp(0.0, 1.0),
                minHeight: 4,
                backgroundColor: Colors.white24,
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
                      color: const Color(0x9E0D0F14),
                      borderRadius:
                          VelaVisualTokensFlutterX.controlRadius,
                      border: Border.all(
                        color: const Color(0x2EFFFFFF),
                      ),
                    ),
                    child: const Padding(
                      padding: EdgeInsets.all(5),
                      child: Icon(
                        Icons.close_rounded,
                        size: 14,
                        color: Colors.white70,
                      ),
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
                        color: const Color(0xC20D0F14),
                        borderRadius:
                            VelaVisualTokensFlutterX.controlRadius,
                        border: Border.all(
                          color: const Color(0x38FFFFFF),
                        ),
                      ),
                      child: const Padding(
                        padding: EdgeInsets.all(5),
                        child: Icon(
                          Icons.more_horiz_rounded,
                          size: 16,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );

    final caption = Padding(
      padding: home
          ? const EdgeInsets.only(top: 10)
          : const EdgeInsets.fromLTRB(10, 8, 10, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            widget.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: Colors.white,
              fontSize: home ? VelaTypographyTokens.title : 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (subtitle != null && subtitle.isNotEmpty) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: home ? Colors.white70 : Colors.white54,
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
                minHeight: 3,
                backgroundColor: Colors.white12,
                valueColor: AlwaysStoppedAnimation<Color>(
                  tokens.accentColor,
                ),
              ),
            ),
          ],
        ],
      ),
    );

    Widget frame(Widget child) => AnimatedContainer(
      duration: tokens.effectiveDuration(const Duration(milliseconds: 140)),
      decoration: BoxDecoration(
        color: home ? null : _hovered ? const Color(0xFF1B1F2A) : tokens.surfaceColor,
        borderRadius: _cardRadius,
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: _cardRadius,
        border: Border.all(
          color: _hovered
              ? tokens.accentColor.withAlpha(0x88)
              : home ? Colors.transparent : tokens.hairlineBorderColor,
        ),
      ),
      child: ClipRRect(borderRadius: _cardRadius, child: child),
    );

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [home ? frame(cover) : cover, caption],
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
          behavior: home ? HitTestBehavior.opaque : null,
          onTap: _handleTap,
          onSecondaryTapUp: widget.onSecondaryTapUp,
          child: home ? content : frame(content),
        ),
      ),
    );
  }
}
