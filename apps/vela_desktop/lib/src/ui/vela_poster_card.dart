import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'appearance_tokens_ext.dart';
import 'home_cover_transition_overlay.dart';

/// Reusable edge-to-edge vertical poster card shared across the home shelf and
/// future anime library poster wall.
class VelaPosterCard extends StatefulWidget {
  const VelaPosterCard({
    super.key,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.posterFile,
    this.fallbackThumbnailFile,
    this.progress,
    this.onDelete,
    this.posterAspectRatio = 0.72,
    this.enableCoverTransition = true,
    this.onSecondaryTapUp,
  });

  final String title;
  final VoidCallback onTap;
  final String? subtitle;
  final File? posterFile;
  final File? fallbackThumbnailFile;
  final double? progress;
  final VoidCallback? onDelete;
  final double posterAspectRatio;
  final bool enableCoverTransition;
  final GestureTapUpCallback? onSecondaryTapUp;

  @override
  State<VelaPosterCard> createState() => _VelaPosterCardState();
}

class _VelaPosterCardState extends State<VelaPosterCard> {
  static const BorderRadius _cardRadius = BorderRadius.all(Radius.circular(12));
  static const BorderRadius _posterTopRadius = BorderRadius.vertical(
    top: Radius.circular(12),
  );

  final GlobalKey _coverKey = GlobalKey();
  bool _hovered = false;
  FileImage? _posterProvider;
  FileImage? _fallbackProvider;
  bool _posterLoadFailed = false;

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
      _posterLoadFailed = false;
    } else if (_posterProvider?.file.path != poster.path) {
      _posterProvider = FileImage(poster);
      _posterLoadFailed = false;
    }

    final fallback = widget.fallbackThumbnailFile;
    if (fallback == null) {
      _fallbackProvider = null;
    } else if (_fallbackProvider?.file.path != fallback.path) {
      _fallbackProvider = FileImage(fallback);
    }
  }

  void _handleTap() {
    final tokens = VelaAppearanceScope.of(context);
    final overlay = (widget.enableCoverTransition && !tokens.reduceMotion)
        ? Overlay.maybeOf(context)
        : null;
    Rect? sourceRect;
    if (overlay != null) {
      final coverBox =
          _coverKey.currentContext?.findRenderObject() as RenderBox?;
      final overlayBox = overlay.context.findRenderObject() as RenderBox?;
      if (coverBox != null && coverBox.attached && coverBox.hasSize) {
        final origin = coverBox.localToGlobal(
          Offset.zero,
          ancestor: overlayBox,
        );
        sourceRect = origin & coverBox.size;
      }
    }
    widget.onTap();
    if (overlay != null && sourceRect != null && !sourceRect.isEmpty) {
      final usePoster = _posterProvider != null && !_posterLoadFailed;
      final coverFile = usePoster
          ? widget.posterFile
          : (widget.fallbackThumbnailFile ?? widget.posterFile);
      final coverProvider = usePoster
          ? _posterProvider
          : (_fallbackProvider ?? _posterProvider);
      HomeCoverTransitionOverlay.show(
        overlay: overlay,
        sourceRect: sourceRect,
        coverFile: coverFile,
        coverImageProvider: coverProvider,
        alignTopCenter: usePoster,
        accentColor: tokens.accentColor,
        borderRadius: _posterTopRadius,
      );
    }
  }

  Widget _buildPosterVisual() {
    const placeholder = ColoredBox(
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
    if (posterProvider == null) {
      return fallback;
    }
    return Image(
      image: posterProvider,
      fit: BoxFit.cover,
      alignment: Alignment.topCenter,
      gaplessPlayback: true,
      errorBuilder: (_, _, _) {
        _posterLoadFailed = true;
        return fallback;
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final subtitle = widget.subtitle;
    final progress = widget.progress;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: _handleTap,
        onSecondaryTapUp: widget.onSecondaryTapUp,
        child: AnimatedContainer(
          duration: tokens.effectiveDuration(const Duration(milliseconds: 140)),
          decoration: BoxDecoration(
            color: _hovered ? const Color(0xFF1B1F2A) : const Color(0xFF14161D),
            borderRadius: _cardRadius,
          ),
          foregroundDecoration: BoxDecoration(
            borderRadius: _cardRadius,
            border: Border.all(
              color: _hovered
                  ? tokens.accentColor.withAlpha(0x88)
                  : const Color(0x18FFFFFF),
            ),
          ),
          child: ClipRRect(
            borderRadius: _cardRadius,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                AspectRatio(
                  key: _coverKey,
                  aspectRatio: widget.posterAspectRatio,
                  child: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      _buildPosterVisual(),
                      if (_hovered && widget.onDelete != null)
                        Positioned(
                          top: 8,
                          right: 8,
                          child: MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: widget.onDelete,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: const Color(0x9E0D0F14),
                                  borderRadius: BorderRadius.circular(8),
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
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (subtitle != null && subtitle.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 4),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                      if (progress != null) ...<Widget>[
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
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
