import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/local_library/hero_backdrop_builder.dart';
import '../../media/local_library/library_cover_resolver.dart';
import '../appearance_tokens_ext.dart';
import 'workspace_models.dart';

/// Cinema Focus Hero banner:
/// - Displays title (`fontSizeHeroDisplay = 24`), brief status, primary CTA
///   (`accentColor` + `onAccentColor`), and secondary drawer button.
/// - Strictly forbids any technical parameter row (no subtitle/danmaku/upscale
///   parameters).
/// - Bottom-right 4-item switcher strip ONLY switches the focused Hero item and
///   NEVER starts playback.
class WorkspaceCinemaHero extends StatefulWidget {
  const WorkspaceCinemaHero({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.onSelectIndex,
    required this.onPlay,
    required this.onOpenDrawer,
    this.backdropBuilder,
    this.height = 356,
  });

  final List<WorkspaceHeroItem> items;
  final int selectedIndex;
  final ValueChanged<int> onSelectIndex;
  final ValueChanged<WorkspaceHeroItem> onPlay;
  final ValueChanged<WorkspaceHeroItem> onOpenDrawer;
  final HeroBackdropBuilder? backdropBuilder;
  final double height;

  @override
  State<WorkspaceCinemaHero> createState() => _WorkspaceCinemaHeroState();
}

class _WorkspaceCinemaHeroState extends State<WorkspaceCinemaHero> {
  HeroBackdropBuilder? _ownedBuilder;
  ui.Image? _stretchedBackdropImage;
  String? _activeImageKey;
  int _requestToken = 0;

  HeroBackdropBuilder get _builder =>
      widget.backdropBuilder ?? (_ownedBuilder ??= HeroBackdropBuilder());

  WorkspaceHeroItem? get _activeItem {
    if (widget.items.isEmpty) return null;
    final clamped = widget.selectedIndex.clamp(0, widget.items.length - 1);
    return widget.items[clamped];
  }

  @override
  void initState() {
    super.initState();
    _syncBackdrop();
  }

  @override
  void didUpdateWidget(covariant WorkspaceCinemaHero oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncBackdrop();
  }

  @override
  void dispose() {
    _requestToken++;
    _stretchedBackdropImage?.dispose();
    _stretchedBackdropImage = null;
    _ownedBuilder?.clear();
    super.dispose();
  }

  void _syncBackdrop() {
    final active = _activeItem;
    if (active == null ||
        active.officialLandscapeBackdropFile != null ||
        (active.highResPosterFile == null && active.qualifiedVideoFrameFile != null) ||
        active.posterOrThumbFile == null) {
      _requestToken++;
      _activeImageKey = null;
      _stretchedBackdropImage?.dispose();
      _stretchedBackdropImage = null;
      return;
    }

    final file = active.posterOrThumbFile!;
    final key = '${active.seriesCanonicalId}:${file.path}';
    if (key == _activeImageKey) return;
    _stretchedBackdropImage?.dispose();
    _stretchedBackdropImage = null;
    _activeImageKey = key;
    final token = ++_requestToken;
    unawaited(_loadStretchedBackdrop(file, key, token));
  }

  Future<void> _loadStretchedBackdrop(
    File file,
    String key,
    int token,
  ) async {
    final built = await _builder.buildFromFile(file);
    if (!mounted || token != _requestToken || built == null) return;
    ui.Image? image;
    try {
      image = await built.toUiImage();
    } catch (_) {
      return;
    }
    if (!mounted || token != _requestToken) {
      image.dispose();
      return;
    }
    final previous = _stretchedBackdropImage;
    setState(() {
      _stretchedBackdropImage = image;
    });
    previous?.dispose();
  }

  Widget _buildBackdropVisual(WorkspaceHeroItem active, VelaVisualTokens tokens) {
    final spec = active.gradientPlaceholder;
    final fallbackGradient = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: spec != null
              ? <Color>[
                  Color(spec.startColorArgb),
                  Color(spec.endColorArgb),
                ]
              : <Color>[
                  tokens.accentColor.withValues(alpha: 0.18),
                  tokens.surfaceColor,
                ],
        ),
      ),
    );

    final official = active.officialLandscapeBackdropFile;
    final poster = active.highResPosterFile;
    final frame = active.qualifiedVideoFrameFile;
    final Widget base;
    if (official != null || (poster == null && frame != null)) {
      base = Image.file(
        official ?? frame!,
        key: ValueKey(official != null ? 'workspace-hero-official' : 'workspace-hero-frame'),
        fit: BoxFit.cover,
        alignment: Alignment.centerRight,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => fallbackGradient,
      );
    } else {
      base = Stack(
        fit: StackFit.expand,
        children: [
          if (poster == null)
            KeyedSubtree(key: const ValueKey('workspace-hero-gradient'), child: fallbackGradient)
          else
            fallbackGradient,
          if (_stretchedBackdropImage != null)
            Opacity(
              opacity: 0.28,
              child: RawImage(
                key: const ValueKey('workspace-hero-32px-backdrop'),
                image: _stretchedBackdropImage,
                fit: BoxFit.cover,
                filterQuality: FilterQuality.medium,
              ),
            ),
          if (poster != null)
            FractionallySizedBox(
              alignment: Alignment.centerRight,
              widthFactor: 0.54,
              child: ShaderMask(
                blendMode: BlendMode.dstIn,
                shaderCallback: (bounds) => const LinearGradient(
                  colors: [Colors.transparent, Colors.white],
                  stops: [0, 0.42],
                ).createShader(bounds),
                child: Image.file(
                  poster,
                  key: const ValueKey('workspace-hero-poster'),
                  fit: BoxFit.cover,
                  alignment: const Alignment(0, -0.25),
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => fallbackGradient,
                ),
              ),
            ),
        ],
      );
    }

    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        base,
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
              colors: <Color>[
                tokens.stageMaskColor,
                tokens.stageMaskColor.withValues(alpha: 0.86),
                tokens.stageMaskColor.withValues(alpha: 0.28),
                Colors.transparent,
              ],
              stops: const <double>[0.0, 0.34, 0.68, 1.0],
            ),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.bottomCenter,
              end: Alignment.topCenter,
              colors: <Color>[
                tokens.stageMaskColor,
                tokens.stageMaskColor.withValues(alpha: 0.55),
                Colors.transparent,
              ],
              stops: const <double>[0.0, 0.32, 0.82],
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final active = _activeItem;
    if (active == null) return const SizedBox.shrink();

    final tokens = VelaAppearanceScope.of(context);
    final switcherItems = widget.items.take(4).toList(growable: false);
    final selectedClamped = widget.selectedIndex.clamp(0, widget.items.length - 1);

    return ClipRRect(
      borderRadius: VelaVisualTokensFlutterX.cardRadius,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: tokens.surfaceColor,
          borderRadius: VelaVisualTokensFlutterX.cardRadius,
          border: Border.all(color: tokens.hairlineBorderColor),
        ),
        child: SizedBox(
          height: widget.height,
          width: double.infinity,
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              Positioned.fill(child: _buildBackdropVisual(active, tokens)),
              Padding(
                padding: const EdgeInsets.fromLTRB(32, 28, 28, 24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: <Widget>[
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: <Widget>[
                        Expanded(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 520),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: <Widget>[
                                    Container(
                                      width: 3,
                                      height: 12,
                                      decoration: BoxDecoration(
                                        color: tokens.accentColor,
                                        borderRadius:
                                            VelaVisualTokensFlutterX.badgeRadius,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      '焦点推荐',
                                      style: TextStyle(
                                        color: tokens.accentSoftColor,
                                        fontSize: VelaTypographyTokens.label,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  active.title,
                                  key: const ValueKey<String>(
                                    'workspace-hero-title',
                                  ),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: VelaTypographyTokens.heroDisplay,
                                    fontWeight: FontWeight.w700,
                                    height: 1.2,
                                  ),
                                ),
                                if (active.statusText.trim().isNotEmpty) ...<Widget>[
                                  const SizedBox(height: 8),
                                  Text(
                                    active.statusText,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white70,
                                      fontSize: VelaTypographyTokens.body,
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 18),
                                Wrap(
                                  spacing: 12,
                                  runSpacing: 8,
                                  children: <Widget>[
                                    FilledButton.icon(
                                      key: const ValueKey<String>(
                                        'workspace-hero-primary-cta',
                                      ),
                                      style: FilledButton.styleFrom(
                                        backgroundColor: tokens.accentColor,
                                        foregroundColor: tokens.onAccentColor,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 18,
                                          vertical: 12,
                                        ),
                                        shape: const RoundedRectangleBorder(
                                          borderRadius:
                                              VelaVisualTokensFlutterX
                                                  .controlRadius,
                                        ),
                                        textStyle: const TextStyle(
                                          fontSize: VelaTypographyTokens.body,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                      onPressed: () => widget.onPlay(active),
                                      icon: const Icon(
                                        Icons.play_arrow_rounded,
                                        size: 18,
                                      ),
                                      label: Text(active.primaryButtonLabel),
                                    ),
                                    OutlinedButton(
                                      key: const ValueKey<String>(
                                        'workspace-hero-drawer-button',
                                      ),
                                      style: OutlinedButton.styleFrom(
                                        foregroundColor: Colors.white,
                                        backgroundColor:
                                            const Color(0x400F1117),
                                        side: BorderSide(
                                          color: tokens.hairlineBorderColor,
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 16,
                                          vertical: 12,
                                        ),
                                        shape: const RoundedRectangleBorder(
                                          borderRadius:
                                              VelaVisualTokensFlutterX
                                                  .controlRadius,
                                        ),
                                        textStyle: const TextStyle(
                                          fontSize: VelaTypographyTokens.body,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      onPressed: () =>
                                          widget.onOpenDrawer(active),
                                      child: const Text('选集与偏好'),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (switcherItems.length > 1) ...<Widget>[
                          const SizedBox(width: 24),
                          Flexible(
                            fit: FlexFit.loose,
                            child: Align(
                              alignment: Alignment.bottomRight,
                              child: Wrap(
                                spacing: 10,
                                runSpacing: 8,
                                alignment: WrapAlignment.end,
                                children: <Widget>[
                                  for (var i = 0; i < switcherItems.length; i++)
                                    _HeroSwitcherChip(
                                      key: ValueKey<String>(
                                        'workspace-hero-switcher-$i',
                                      ),
                                      item: switcherItems[i],
                                      selected: i == selectedClamped,
                                      accentColor: tokens.accentColor,
                                      onTap: () => widget.onSelectIndex(i),
                                    ),
                                ],
                              ),
                            ),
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
    );
  }
}

class _HeroSwitcherChip extends StatefulWidget {
  const _HeroSwitcherChip({
    super.key,
    required this.item,
    required this.selected,
    required this.accentColor,
    required this.onTap,
  });

  final WorkspaceHeroItem item;
  final bool selected;
  final Color accentColor;
  final VoidCallback onTap;

  @override
  State<_HeroSwitcherChip> createState() => _HeroSwitcherChipState();
}

class _HeroSwitcherChipState extends State<_HeroSwitcherChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final thumb =
        widget.item.switcherThumbFile ??
        widget.item.landscapeBackdropFile ??
        widget.item.posterOrThumbFile;
    final spec = widget.item.gradientPlaceholder;

    return Tooltip(
      message: widget.item.title,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: SizedBox(
            width: 96,
            height: 54,
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                border: Border.all(
                  color: widget.selected
                      ? widget.accentColor
                      : (_hovered
                            ? Colors.white54
                            : const Color(0x36FFFFFF)),
                  width: widget.selected ? 2 : 1,
                ),
              ),
              child: ClipRRect(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                child: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    if (thumb != null)
                      Image.file(
                        thumb,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                        errorBuilder: (_, _, _) => _fallbackTile(spec),
                      )
                    else
                      _fallbackTile(spec),
                    if (!widget.selected)
                      const ColoredBox(color: Color(0x45000000)),
                    Align(
                      alignment: Alignment.bottomLeft,
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.fromLTRB(6, 10, 6, 4),
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: <Color>[
                              Color(0x00000000),
                              Color(0xCC0D0F14),
                            ],
                          ),
                        ),
                        child: Text(
                          widget.item.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _fallbackTile(CoverGradientSpec? spec) => DecoratedBox(
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: spec != null
            ? <Color>[Color(spec.startColorArgb), Color(spec.endColorArgb)]
            : const <Color>[Color(0xFF1F2433), Color(0xFF12141C)],
      ),
    ),
  );
}
