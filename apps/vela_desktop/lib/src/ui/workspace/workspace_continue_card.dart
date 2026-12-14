// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import 'workspace_models.dart';

/// 16:9 landscape card for the Home "Continue Watching" shelf.
///
/// Strictly follows the 6-state display table:
/// - `watching`: `第 N 集 · X%` + thin progress bar
/// - `upNext`: `待看第 N+1 集` + ZERO progress bar
/// - `movie`: remaining time / `已看完`
/// - Original resolution badge and enhancement status badge are rendered as
///   separate chips.
class WorkspaceContinueCard extends StatefulWidget {
  const WorkspaceContinueCard({
    super.key,
    required this.model,
    required this.onTap,
    required this.onOpenDrawer,
  });

  final WorkspaceContinueCardModel model;
  final VoidCallback onTap;
  final VoidCallback onOpenDrawer;

  @override
  State<WorkspaceContinueCard> createState() => _WorkspaceContinueCardState();
}

class _WorkspaceContinueCardState extends State<WorkspaceContinueCard> {
  bool _hovered = false;
  FileImage? _thumbProvider;
  FileImage? _posterProvider;

  @override
  void initState() {
    super.initState();
    _syncProviders();
  }

  @override
  void didUpdateWidget(covariant WorkspaceContinueCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.model.thumbnailFile?.path !=
            widget.model.thumbnailFile?.path ||
        oldWidget.model.posterFile?.path != widget.model.posterFile?.path) {
      _syncProviders();
    }
  }

  void _syncProviders() {
    final thumb = widget.model.thumbnailFile;
    _thumbProvider = thumb == null ? null : FileImage(thumb);
    final poster = widget.model.posterFile;
    _posterProvider = poster == null ? null : FileImage(poster);
  }

  Widget _buildMediaPreview(VelaVisualTokens tokens) {
    final spec = widget.model.gradientPlaceholder;
    final placeholder = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: spec != null
              ? <Color>[Color(spec.startColorArgb), Color(spec.endColorArgb)]
              : const <Color>[Color(0xFF1E2230), Color(0xFF12141C)],
        ),
      ),
      child: Center(
        child: Icon(
          Icons.play_circle_outline_rounded,
          size: 30,
          color: Colors.white.withValues(alpha: 0.25),
        ),
      ),
    );

    final imageProvider = _thumbProvider ?? _posterProvider;
    if (imageProvider == null) return placeholder;

    return Image(
      image: imageProvider,
      fit: BoxFit.cover,
      alignment: _thumbProvider != null ? Alignment.center : Alignment.topCenter,
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => placeholder,
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final model = widget.model;
    final action = model.action;
    final showProgress =
        action.state != SeriesPlaybackState.upNext &&
        action.showProgressBar &&
        action.progress != null;
    final progressValue = showProgress ? action.progress!.clamp(0.0, 1.0) : null;
    final statusLabel = action.label ?? '';
    final resLabel = model.originalResolutionLabel?.trim();
    final enhLabel = model.enhancementStatusLabel?.trim();

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        onSecondaryTapUp: (_) => widget.onOpenDrawer(),
        child: AnimatedContainer(
          duration: tokens.effectiveDuration(const Duration(milliseconds: 140)),
          decoration: BoxDecoration(
            color: _hovered ? const Color(0xFF1B1F2A) : tokens.surfaceColor,
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
          ),
          foregroundDecoration: BoxDecoration(
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            border: Border.all(
              color: _hovered
                  ? tokens.accentColor.withAlpha(0x99)
                  : tokens.hairlineBorderColor,
            ),
          ),
          child: ClipRRect(
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                AspectRatio(
                  aspectRatio: 16 / 9,
                  child: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      _buildMediaPreview(tokens),
                      const IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: <Color>[
                                Color(0x18000000),
                                Color(0x00000000),
                                Color(0x990D0F14),
                              ],
                              stops: <double>[0.0, 0.55, 1.0],
                            ),
                          ),
                        ),
                      ),
                      if (_hovered)
                        IgnorePointer(
                          child: Center(
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: const Color(0xB30D0F14),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: const Color(0x45FFFFFF),
                                ),
                              ),
                              child: const Padding(
                                padding: EdgeInsets.all(10),
                                child: Icon(
                                  Icons.play_arrow_rounded,
                                  size: 26,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ),
                        ),
                      if (_hovered)
                        Positioned(
                          top: 8,
                          right: 8,
                          child: Semantics(
                            button: true,
                            label: '打开剧集详情 ${model.title}',
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: widget.onOpenDrawer,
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
                      if (progressValue != null)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: LinearProgressIndicator(
                            value: progressValue,
                            minHeight: 3,
                            backgroundColor: Colors.white24,
                            valueColor: AlwaysStoppedAnimation<Color>(
                              tokens.accentColor,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 9, 12, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        model.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: VelaTypographyTokens.body,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 5),
                      Row(
                        children: <Widget>[
                          if (statusLabel.isNotEmpty)
                            Flexible(
                              child: Text(
                                statusLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white60,
                                  fontSize: VelaTypographyTokens.caption,
                                ),
                              ),
                            ),
                          if (resLabel != null && resLabel.isNotEmpty) ...<Widget>[
                            const SizedBox(width: 6),
                            _InfoBadge(
                              label: resLabel,
                              backgroundColor: const Color(0x14FFFFFF),
                              borderColor: const Color(0x26FFFFFF),
                              textColor: Colors.white70,
                            ),
                          ],
                          if (enhLabel != null && enhLabel.isNotEmpty) ...<Widget>[
                            const SizedBox(width: 6),
                            _InfoBadge(
                              label: enhLabel,
                              backgroundColor: tokens.accentColor.withValues(
                                alpha: 0.16,
                              ),
                              borderColor: tokens.accentColor.withValues(
                                alpha: 0.45,
                              ),
                              textColor: tokens.accentSoftColor,
                              leadingIcon: Icons.auto_awesome_rounded,
                            ),
                          ],
                        ],
                      ),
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

class _InfoBadge extends StatelessWidget {
  const _InfoBadge({
    required this.label,
    required this.backgroundColor,
    required this.borderColor,
    required this.textColor,
    this.leadingIcon,
  });

  final String label;
  final Color backgroundColor;
  final Color borderColor;
  final Color textColor;
  final IconData? leadingIcon;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(color: borderColor),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (leadingIcon != null) ...<Widget>[
              Icon(leadingIcon, size: 10, color: textColor),
              const SizedBox(width: 3),
            ],
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: textColor,
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                height: 1.1,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
