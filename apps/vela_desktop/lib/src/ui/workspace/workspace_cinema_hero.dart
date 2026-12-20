import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/local_library/hero_backdrop_builder.dart';
import '../../media/local_library/library_cover_resolver.dart';
import '../appearance_tokens_ext.dart';
import '../vela_micro_widgets.dart';
import 'stream_cover_image.dart';
import 'workspace_models.dart';
import 'workspace_transition.dart';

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
  WorkspaceHeroItem? get _activeItem {
    if (widget.items.isEmpty) return null;
    final clamped = widget.selectedIndex.clamp(0, widget.items.length - 1);
    return widget.items[clamped];
  }

  WorkspaceHeroItem? _displayed;
  int _index = 0;
  int _token = 0;
  Object? _pending;

  Object _key(WorkspaceHeroItem item) => (
    item.seriesCanonicalId,
    item.landscapeBackdropFile?.path,
    item.highResPosterFile?.path,
    item.remoteCoverUrl,
  );

  @override
  void initState() {
    super.initState();
    _displayed = _activeItem;
    _index = widget.selectedIndex;
  }

  @override
  void didUpdateWidget(WorkspaceCinemaHero oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = _activeItem;
    if (next != null && _pending == _key(next)) return;
    final token = ++_token;
    _pending = null;
    final file = next?.landscapeBackdropFile ?? next?.highResPosterFile;
    if (next == null || file == null || _displayed == null ||
        _key(_displayed!) == _key(next)) {
      _displayed = next;
      _index = widget.selectedIndex;
      return;
    }
    _pending = _key(next);
    // Keep the previous artwork mounted until the incoming image is decoded.
    unawaited(precacheImage(FileImage(file), context, onError: (_, _) {}).then((_) {
      if (!mounted || token != _token) return;
      setState(() {
        _pending = null;
        _displayed = _activeItem;
        _index = widget.selectedIndex;
      });
    }));
  }


  @override
  Widget build(BuildContext context) {
    final active = _activeItem;
    if (active == null) return const SizedBox.shrink();

    final tokens = VelaAppearanceScope.of(context);
    final buttonLabel = Theme.of(context).textTheme.labelLarge;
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
              Positioned.fill(child: WorkspaceTransition(
                identity: _key(_displayed ?? active), index: _index, distance: 60,
                durationMs: 380, child: _HeroArtwork(_displayed ?? active, widget.backdropBuilder),
              )),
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

                                WorkspaceTransition(
                                  identity: active.seriesCanonicalId, index: selectedClamped,
                                  expand: false, distance: 16, incomingKey: const ValueKey('hero-title-in'),
                                  child: MouseRegion(
                                    cursor: SystemMouseCursors.click,
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: () => widget.onOpenDrawer(active),
                                      child: Text(
                                        active.title,
                                        key: const ValueKey<String>(
                                          'workspace-hero-title',
                                        ),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize:
                                              VelaTypographyTokens.heroDisplay,
                                          fontWeight: FontWeight.w700,
                                          height: 1.2,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                if (active.statusText.trim().isNotEmpty) ...<Widget>[
                                  const SizedBox(height: 8),
                                  WorkspaceTransition(
                                    identity: active.seriesCanonicalId, index: selectedClamped,
                                    expand: false, distance: 12, durationMs: 220, delayMs: 40,
                                    child: Text(
                                      active.statusText,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white70,
                                        fontSize: VelaTypographyTokens.body,
                                      ),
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
                                        textStyle: buttonLabel?.copyWith(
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
                                          textStyle: buttonLabel?.copyWith(
                                            fontSize: VelaTypographyTokens.body,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                        onPressed: () =>
                                            widget.onOpenDrawer(active),
                                        child: const Text('选集'),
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

class _HeroArtwork extends StatefulWidget {
  const _HeroArtwork(this.item, this.backdropBuilder);
  final WorkspaceHeroItem item;
  final HeroBackdropBuilder? backdropBuilder;

  @override
  State<_HeroArtwork> createState() => _HeroArtworkState();
}

class _HeroArtworkState extends State<_HeroArtwork> {
  HeroBackdropBuilder? _ownedBuilder;
  ui.Image? _stretchedBackdropImage;
  String? _activeImageKey;
  int _requestToken = 0;

  HeroBackdropBuilder get _builder =>
      widget.backdropBuilder ?? (_ownedBuilder ??= HeroBackdropBuilder());

  @override
  void initState() {
    super.initState();
    _syncBackdrop();
  }

  @override
  void didUpdateWidget(covariant _HeroArtwork oldWidget) {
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
    final active = widget.item;
    if (active.officialLandscapeBackdropFile != null ||
        active.qualifiedVideoFrameFile != null ||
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
    final remoteUrl = active.remoteCoverUrl?.trim();
    final hasRemoteCover = remoteUrl != null && remoteUrl.isNotEmpty;
    final Widget base;
    if (official != null || frame != null) {
      base = Image.file(
        official ?? frame!,
        key: ValueKey(official != null ? 'workspace-hero-official' : 'workspace-hero-frame'),
        fit: BoxFit.cover,
        alignment: const Alignment(0, -0.24),
        filterQuality: FilterQuality.high,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => fallbackGradient,
      );
    } else {
      base = Stack(
        fit: StackFit.expand,
        children: [
          if (poster == null && !hasRemoteCover)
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
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Image.file(
                  poster,
                  key: const ValueKey('workspace-hero-poster'),
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.high,
                  alignment: const Alignment(0, -0.25),
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => fallbackGradient,
                ),
              ),
            )
          else if (hasRemoteCover)
            FractionallySizedBox(
              alignment: Alignment.centerRight,
              widthFactor: 0.54,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: StreamCoverImage(
                  key: const ValueKey('workspace-hero-remote-cover'),
                  url: remoteUrl,
                  fit: BoxFit.contain,
                  alignment: const Alignment(0, -0.25),
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  placeholder: fallbackGradient,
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
  Widget build(BuildContext context) => _buildBackdropVisual(widget.item, VelaAppearanceScope.of(context));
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

    final reduced = VelaAppearanceScope.of(context).reduceMotion ||
        MediaQuery.disableAnimationsOf(context);
    final hoverTime = Duration(milliseconds: reduced ? 0 : 140);
    return VelaFocusableButton(
      onActivate: widget.onTap,
      label: widget.item.title, selected: widget.selected,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: AnimatedScale(
          scale: _hovered && !reduced ? 1.035 : 1,
          duration: hoverTime, curve: Curves.easeOutCubic,
          child: GestureDetector(
            excludeFromSemantics: true,
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: AnimatedContainer(
              width: 96, height: 54,
              duration: Duration(milliseconds: reduced ? 0 : 220),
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
                        fit: widget.item.highResPosterFile?.path == thumb.path
                            ? BoxFit.contain : BoxFit.cover,
                        filterQuality: FilterQuality.high,
                        gaplessPlayback: true,
                        errorBuilder: (_, _, _) => _fallbackTile(spec),
                      )
                    else if (widget.item.remoteCoverUrl != null &&
                        widget.item.remoteCoverUrl!.trim().isNotEmpty)
                      StreamCoverImage(
                        url: widget.item.remoteCoverUrl,
                        fit: BoxFit.cover,
                        alignment: Alignment.topCenter,
                        borderRadius: VelaVisualTokensFlutterX.controlRadius,
                        placeholder: _fallbackTile(spec),
                      )
                    else
                      _fallbackTile(spec),
                    AnimatedOpacity(
                      duration: hoverTime, opacity: widget.selected || _hovered ? 0 : 1,
                      child: const ColoredBox(color: Color(0x45000000)),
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
