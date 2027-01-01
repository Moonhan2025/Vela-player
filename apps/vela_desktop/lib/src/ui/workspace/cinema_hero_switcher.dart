// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart';
import '../appearance_tokens_ext.dart';
import '../vela_micro_widgets.dart';
import 'stream_cover_image.dart';
import 'workspace_models.dart';
import 'workspace_transition.dart';

String heroWorkKey(WorkspaceHeroItem item) => item.discoverySubject == null
    ? item.seriesCanonicalId
    : StreamCoverImage.workKeyFor(item.discoverySubject!);

bool heroHasLandscape(WorkspaceHeroItem item) =>
    item.officialLandscapeBackdropFile != null || item.qualifiedVideoFrameFile != null;

bool heroHasPortraitArt(WorkspaceHeroItem item) =>
    item.posterOrThumbFile != null || (item.remoteCoverUrl?.trim().isNotEmpty ?? false);

bool heroHasAnyArt(WorkspaceHeroItem item) =>
    heroHasLandscape(item) || heroHasPortraitArt(item) || item.landscapeBackdropFile != null;

Widget buildHeroGradient(
  CoverGradientSpec? spec,
  VelaVisualTokens tokens, {
  bool lightEditorial = false,
}) => DecoratedBox(
  decoration: BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: lightEditorial
          ? [
              tokens.surfaceColor,
              tokens.canvasColor,
              spec != null
                  ? Color.lerp(tokens.surfaceColor, Color(spec.accentColorArgb), .09)!
                  : tokens.accentHoverBgColor,
            ]
          : spec != null
          ? [Color(spec.startColorArgb), Color(spec.endColorArgb)]
          : [tokens.accentColor.withValues(alpha: .18), tokens.curtainColor],
    ),
  ),
);

/// Single-row, orientation-aware hero switcher strip aligned along one bottom
/// baseline. Scrolls horizontally when tight instead of wrapping onto 2 rows.
class CinemaHeroSwitcherStrip extends StatelessWidget {
  const CinemaHeroSwitcherStrip({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.lightEditorial,
    required this.onSelectIndex,
  });

  final List<WorkspaceHeroItem> items;
  final int selectedIndex;
  final bool lightEditorial;
  final ValueChanged<int> onSelectIndex;

  @override
  Widget build(BuildContext context) {
    if (items.length <= 1) return const SizedBox.shrink();
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      physics: const ClampingScrollPhysics(),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const SizedBox(width: 10),
            CinemaHeroSwitcherChip(
              key: ValueKey('workspace-hero-switcher-$i'),
              item: items[i],
              selected: i == selectedIndex,
              lightEditorial: lightEditorial,
              onTap: () => onSelectIndex(i),
            ),
          ],
        ],
      ),
    );
  }
}

class CinemaHeroSwitcherChip extends StatefulWidget {
  const CinemaHeroSwitcherChip({
    super.key,
    required this.item,
    required this.selected,
    required this.lightEditorial,
    required this.onTap,
  });

  final WorkspaceHeroItem item;
  final bool selected;
  final bool lightEditorial;
  final VoidCallback onTap;

  @override
  State<CinemaHeroSwitcherChip> createState() => _CinemaHeroSwitcherChipState();
}

class _CinemaHeroSwitcherChipState extends State<CinemaHeroSwitcherChip> {
  bool _hovered = false;
  bool _artFailed = false;

  Object _artIdentity(WorkspaceHeroItem i) => (
    i.switcherThumbFile?.path,
    i.officialLandscapeBackdropFile?.path,
    i.qualifiedVideoFrameFile?.path,
    i.highResPosterFile?.path,
    i.posterOrThumbFile?.path,
    i.remoteCoverUrl?.trim(),
  );

  @override
  void didUpdateWidget(CinemaHeroSwitcherChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_artIdentity(oldWidget.item) != _artIdentity(widget.item)) _artFailed = false;
  }

  void _markArtFailed() {
    if (_artFailed || !mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_artFailed) setState(() => _artFailed = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final hasLandscape = heroHasLandscape(item);
    final thumb = item.switcherThumbFile ?? item.landscapeBackdropFile ?? item.posterOrThumbFile;
    final remoteUrl = item.remoteCoverUrl?.trim();
    final hasArt = !_artFailed && (thumb != null || (remoteUrl != null && remoteUrl.isNotEmpty));
    final isPoster = thumb != null &&
        (item.highResPosterFile?.path == thumb.path ||
            (!hasLandscape && thumb.path == item.posterOrThumbFile?.path));
    final width = !hasArt ? 104.0 : (hasLandscape ? 84.0 : 40.0);
    final height = !hasArt ? 52.0 : (hasLandscape ? 48.0 : 60.0);
    final tokens = VelaAppearanceScope.of(context);
    final cacheWidth = canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(context));
    final reduced = workspaceMotionDisabled(context);
    final hoverTime = Duration(milliseconds: reduced ? 0 : 140);
    final borderColor = widget.selected
        ? tokens.actionAccentColor
        : widget.lightEditorial
        ? (_hovered ? tokens.textMutedColor.withValues(alpha: .5) : tokens.hairlineBorderColor)
        : tokens.playbackForeground.withValues(alpha: _hovered ? .55 : .24);
    final darkBase = tokens.isLight ? tokens.curtainColor : tokens.surfaceColor;
    final missingBg = widget.lightEditorial
        ? (widget.selected
              ? tokens.accentSelectedBgColor
              : (_hovered ? tokens.controlHoverFillColor : tokens.insetSurfaceColor))
        : (widget.selected
              ? Color.alphaBlend(tokens.accentColor.withValues(alpha: .28), darkBase)
              : (_hovered
                    ? Color.alphaBlend(tokens.playbackForeground.withValues(alpha: .14), darkBase)
                    : darkBase.withValues(alpha: .86)));
    final missingInk = widget.lightEditorial
        ? (widget.selected ? tokens.accentTextColor : tokens.textPrimaryColor)
        : tokens.playbackForeground;
    final fallback = buildHeroGradient(item.gradientPlaceholder, tokens, lightEditorial: widget.lightEditorial);

    return VelaFocusableButton(
      onActivate: widget.onTap,
      label: item.title,
      selected: widget.selected,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: AnimatedScale(
          scale: _hovered && !reduced ? 1.035 : 1,
          duration: hoverTime,
          curve: Curves.easeOutCubic,
          child: GestureDetector(
            excludeFromSemantics: true,
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: AnimatedContainer(
              width: width,
              height: height,
              duration: Duration(milliseconds: reduced ? 0 : 200),
              decoration: BoxDecoration(
                color: hasArt ? null : missingBg,
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                border: Border.all(color: borderColor, width: widget.selected ? 2 : 1),
                boxShadow: (widget.selected || _hovered) && !tokens.oledPureBlack ? tokens.cardDropShadows : null,
              ),
              child: ClipRRect(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                child: hasArt
                    ? Stack(
                        fit: StackFit.expand,
                        children: [
                          if (thumb != null)
                            Image(
                              image: isPoster ? canonicalPosterFileProvider(FileImage(thumb), cacheWidth) : FileImage(thumb),
                              fit: BoxFit.cover,
                              alignment: isPoster ? Alignment.topCenter : Alignment.center,
                              filterQuality: FilterQuality.medium,
                              gaplessPlayback: true,
                              errorBuilder: (_, _, _) {
                                _markArtFailed();
                                return fallback;
                              },
                            )
                          else
                            StreamCoverImage(
                              url: remoteUrl,
                              workKey: heroWorkKey(item),
                              cacheWidth: cacheWidth,
                              showRim: false,
                              fit: BoxFit.cover,
                              alignment: Alignment.topCenter,
                              borderRadius: VelaVisualTokensFlutterX.controlRadius,
                              placeholder: fallback,
                              onFailure: _markArtFailed,
                            ),
                          if (!widget.lightEditorial)
                            AnimatedOpacity(
                              duration: hoverTime,
                              opacity: widget.selected || _hovered ? 0 : 1,
                              child: ColoredBox(color: tokens.curtainColor.withValues(alpha: .27)),
                            ),
                        ],
                      )
                    : Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
                        child: Center(
                          child: Text(
                            item.title,
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: missingInk,
                              fontSize: 11.5,
                              fontWeight: widget.selected ? FontWeight.w700 : FontWeight.w600,
                              height: 1.2,
                            ),
                          ),
                        ),
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
