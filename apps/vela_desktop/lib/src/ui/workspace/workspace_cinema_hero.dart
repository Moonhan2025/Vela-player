import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart';
import '../appearance_tokens_ext.dart';
import '../chromatic_mist_background.dart';
import '../vela_micro_widgets.dart';
import 'stream_cover_image.dart';
import 'workspace_models.dart';
import 'workspace_transition.dart';

/// The switcher changes focus only. Playback always requires an explicit CTA.
class WorkspaceCinemaHero extends StatefulWidget {
  const WorkspaceCinemaHero({
    super.key,
    required this.items,
    required this.selectedIndex,
    required this.onSelectIndex,
    required this.onPlay,
    required this.onOpenDrawer,
    this.backdropBuilder,
    this.ambientTintEnabled = true,
    this.height = 356,
  });

  final List<WorkspaceHeroItem> items;
  final int selectedIndex;
  final ValueChanged<int> onSelectIndex;
  final ValueChanged<WorkspaceHeroItem> onPlay, onOpenDrawer;
  final HeroBackdropBuilder? backdropBuilder;
  final double height;
  final bool ambientTintEnabled;

  @override
  State<WorkspaceCinemaHero> createState() => _WorkspaceCinemaHeroState();
}

class _WorkspaceCinemaHeroState extends State<WorkspaceCinemaHero> {
  WorkspaceHeroItem? get _activeItem => widget.items.isEmpty
      ? null
      : widget.items[widget.selectedIndex.clamp(0, widget.items.length - 1)];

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
    if (next == null || file == null || _displayed == null || _key(_displayed!) == _key(next)) {
      _displayed = next;
      _index = widget.selectedIndex;
      return;
    }
    _pending = _key(next);
    final provider = next.landscapeBackdropFile != null
        ? FileImage(file)
        : canonicalPosterFileProvider(FileImage(file), canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(context)));
    // Keep the previous artwork mounted until the incoming image is decoded.
    unawaited(
      precacheImage(provider, context, onError: (_, _) {}).then((_) {
        if (!mounted || token != _token) return;
        setState(() {
          _pending = null;
          _displayed = _activeItem;
          _index = widget.selectedIndex;
        });
      }),
    );
  }

  ChromaticAmbientController? _ambient;
  BuildContext? _scope;
  String? _sourceId;

  void _release() {
    final id = _sourceId, controller = _ambient, scope = _scope;
    if (id == null || controller == null) return;
    _sourceId = null;
    // Avoid notifying the background while the outgoing tree is being removed.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (scope?.mounted == true) controller.clearCoverSource(id);
    });
  }

  void _syncAmbient() {
    final active = _activeItem;
    final controller = ChromaticAmbientScope.maybeOf(context);
    final enabled =
        widget.ambientTintEnabled &&
        TickerMode.valuesOf(context).enabled &&
        !VelaAppearanceScope.of(context).oledPureBlack;
    if (!enabled || controller != _ambient || active == null) _release();
    _ambient = controller;
    _scope = context.getElementForInheritedWidgetOfExactType<ChromaticAmbientScope>();
    if (active == null || !enabled || controller == null) return;
    final file =
        active.posterOrThumbFile ??
        StreamCoverCache.instance.peek(active.remoteCoverUrl) ??
        active.landscapeBackdropFile;
    final id = active.seriesCanonicalId;
    final source = file == null ? id : '$id:${file.path.hashCode}';
    final fallback = active.gradientPlaceholder?.accentColorArgb;
    _sourceId = source;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || controller != _ambient || source != _sourceId) return;
      controller.setCoverSource(
        sourceId: source,
        imageProvider: file == null ? null : FileImage(file),
        fallbackColor: fallback == null ? null : Color(fallback),
      );
    });
  }

  @override
  void deactivate() {
    // Queue cleanup before a replacement hero can publish the same work.
    _release();
    super.deactivate();
  }

  @override
  Widget build(BuildContext context) {
    _syncAmbient();
    final active = _activeItem;
    if (active == null) return const SizedBox.shrink();
    final tokens = VelaAppearanceScope.of(context);
    final items = widget.items.take(4).toList(growable: false);
    final index = widget.selectedIndex.clamp(0, widget.items.length - 1);
    final art = _displayed ?? active;
    final editorial = _isLightEditorial(active, tokens);
    const radius = VelaVisualTokensFlutterX.cardRadius;
    return Container(
      key: const ValueKey('workspace-hero-card'),
      decoration: BoxDecoration(
        color: editorial ? tokens.surfaceColor : tokens.curtainColor,
        borderRadius: radius,
        boxShadow: tokens.cardDropShadows,
      ),
      foregroundDecoration: editorial
          ? BoxDecoration(borderRadius: radius, border: Border.all(color: tokens.hairlineBorderColor))
          : null,
      child: ClipRRect(
        borderRadius: radius,
        child: SizedBox(
          height: widget.height,
          width: double.infinity,
          child: Stack(
            fit: StackFit.expand,
            children: [
              // WorkspaceTransition uses the shared VelaMotionTokens.smooth spring.
              WorkspaceTransition(
                identity: _key(art),
                index: _index,
                distance: 60,
                durationMs: 380,
                child: _HeroArtwork(art, widget.backdropBuilder, _syncAmbient, hasSwitcher: items.length > 1),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(32, 28, 28, 24),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(child: _caption(active, tokens, index, editorial)),
                    if (items.length > 1) ...[
                      const SizedBox(width: 24),
                      Flexible(
                        child: Align(
                          alignment: Alignment.bottomRight,
                          child: Wrap(
                            spacing: 10,
                            runSpacing: 8,
                            alignment: WrapAlignment.end,
                            children: [
                              for (var i = 0; i < items.length; i++)
                                _HeroSwitcherChip(
                                  key: ValueKey('workspace-hero-switcher-$i'),
                                  item: items[i],
                                  selected: i == index,
                                  lightEditorial: editorial,
                                  onTap: () => widget.onSelectIndex(i),
                                ),
                            ],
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
    );
  }

  Widget _caption(WorkspaceHeroItem item, VelaVisualTokens tokens, int index, bool editorial) {
    const shape = RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius);
    final label = Theme.of(context).textTheme.labelLarge
        ?.copyWith(fontSize: VelaTypographyTokens.body, fontWeight: FontWeight.w700);
    final ink = editorial ? tokens.textPrimaryColor : tokens.playbackForeground;
    void open({bool play = false}) {
      final file = item.posterOrThumbFile ?? item.landscapeBackdropFile;
      final cacheWidth = canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(context));
      StreamCoverImage.captureSource(
        context,
        workKey: _heroWorkKey(item),
        url: item.remoteCoverUrl,
        cacheWidth: cacheWidth,
        imageProvider: file == null ? null : canonicalPosterFileProvider(FileImage(file), cacheWidth),
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
      );
      (play ? widget.onPlay : widget.onOpenDrawer)(item);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        WorkspaceTransition(
          identity: item.seriesCanonicalId,
          index: index,
          expand: false,
          distance: 16,
          incomingKey: const ValueKey('hero-title-in'),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: open,
              child: Text(
                item.title,
                key: const ValueKey('workspace-hero-title'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: ink, fontSize: VelaTypographyTokens.heroDisplay, fontWeight: FontWeight.w700, height: 1.2),
              ),
            ),
          ),
        ),
        if (item.statusText.trim().isNotEmpty) ...[
          const SizedBox(height: 8),
          WorkspaceTransition(
            identity: item.seriesCanonicalId,
            index: index,
            expand: false,
            distance: 12,
            durationMs: 220,
            delayMs: 40,
            child: Text(
              item.statusText,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: editorial ? tokens.textSecondaryColor : ink.withValues(alpha: .86),
                fontSize: VelaTypographyTokens.body,
              ),
            ),
          ),
        ],
        const SizedBox(height: 18),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              key: const ValueKey('workspace-hero-primary-cta'),
              style: FilledButton.styleFrom(
                backgroundColor: tokens.actionAccentColor,
                foregroundColor: tokens.onActionAccentColor,
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                shape: shape,
                textStyle: label,
              ),
              onPressed: () => item.isOnlineDiscovery ? open(play: true) : widget.onPlay(item),
              icon: const Icon(Icons.play_arrow_rounded, size: 18),
              label: Text(item.primaryButtonLabel),
            ),
            OutlinedButton(
              key: const ValueKey('workspace-hero-drawer-button'),
              style: OutlinedButton.styleFrom(
                foregroundColor: ink,
                backgroundColor: editorial ? tokens.insetSurfaceColor : tokens.scrimColor,
                side: BorderSide(color: editorial ? tokens.hairlineBorderColor : ink.withValues(alpha: .26)),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                shape: shape,
                textStyle: label?.copyWith(fontWeight: FontWeight.w600),
              ),
              onPressed: open,
              child: const Text('选集'),
            ),
          ],
        ),
      ],
    );
  }
}

class _HeroArtwork extends StatefulWidget {
  const _HeroArtwork(this.item, this.backdropBuilder, this.onResolved, {required this.hasSwitcher});
  final VoidCallback onResolved;
  final WorkspaceHeroItem item;
  final HeroBackdropBuilder? backdropBuilder;
  final bool hasSwitcher;
  @override
  State<_HeroArtwork> createState() => _HeroArtworkState();
}

class _HeroArtworkState extends State<_HeroArtwork> {
  HeroBackdropBuilder? _ownedBuilder;
  ui.Image? _stretchedBackdropImage;
  String? _activeImageKey;
  int _requestToken = 0;
  HeroBackdropBuilder get _builder => widget.backdropBuilder ?? (_ownedBuilder ??= HeroBackdropBuilder());

  @override
  void initState() { super.initState(); _syncBackdrop(); }

  @override
  void didUpdateWidget(covariant _HeroArtwork oldWidget) { super.didUpdateWidget(oldWidget); _syncBackdrop(); }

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
    if (active.officialLandscapeBackdropFile != null || active.qualifiedVideoFrameFile != null || active.posterOrThumbFile == null) {
      _requestToken++;
      _activeImageKey = null;
      _stretchedBackdropImage?.dispose();
      _stretchedBackdropImage = null;
      return;
    }
    final file = active.posterOrThumbFile!, key = '${active.seriesCanonicalId}:${file.path}';
    if (key == _activeImageKey) return;
    _stretchedBackdropImage?.dispose();
    _stretchedBackdropImage = null;
    _activeImageKey = key;
    unawaited(_loadStretchedBackdrop(file, ++_requestToken));
  }

  Future<void> _loadStretchedBackdrop(File file, int token) async {
    final built = await _builder.buildFromFile(file);
    if (!mounted || token != _requestToken || built == null) return;
    ui.Image? image;
    try { image = await built.toUiImage(); } catch (_) { return; }
    if (!mounted || token != _requestToken) { image.dispose(); return; }
    final previous = _stretchedBackdropImage;
    setState(() => _stretchedBackdropImage = image);
    previous?.dispose();
  }

  Widget _scrim(Alignment begin, Alignment end, Color color, List<double> alphas, List<double> stops) => DecoratedBox(
    decoration: BoxDecoration(
      gradient: LinearGradient(begin: begin, end: end, colors: [for (final a in alphas) color.withValues(alpha: a)], stops: stops),
    ),
  );

  Widget _buildBackdropVisual(WorkspaceHeroItem active, VelaVisualTokens tokens) {
    final editorial = _isLightEditorial(active, tokens);
    final fallbackGradient = _heroGradient(active.gradientPlaceholder, tokens, lightEditorial: editorial);
    final official = active.officialLandscapeBackdropFile, frame = active.qualifiedVideoFrameFile;
    final poster = active.highResPosterFile, remoteUrl = active.remoteCoverUrl?.trim();
    final hasRemoteCover = remoteUrl != null && remoteUrl.isNotEmpty;
    final cacheWidth = canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(context));
    Widget posterMedia({required BoxFit fit, required Alignment alignment}) => poster != null
        ? Image(
            image: canonicalPosterFileProvider(FileImage(poster), cacheWidth),
            key: const ValueKey('workspace-hero-poster'),
            fit: fit,
            filterQuality: FilterQuality.medium,
            alignment: alignment,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => fallbackGradient,
          )
        : StreamCoverImage(
            key: const ValueKey('workspace-hero-remote-cover'),
            url: remoteUrl,
            workKey: _heroWorkKey(active),
            cacheWidth: cacheWidth,
            showRim: false,
            onResolved: (_) => widget.onResolved(),
            fit: fit,
            alignment: alignment,
            placeholder: fallbackGradient,
          );
    final baseGradient = (poster == null && !hasRemoteCover)
        ? KeyedSubtree(key: const ValueKey('workspace-hero-gradient'), child: fallbackGradient)
        : fallbackGradient;
    final stretched = _stretchedBackdropImage == null
        ? null
        : Opacity(
            opacity: editorial ? 0.08 : 0.28,
            child: RawImage(
              key: const ValueKey('workspace-hero-32px-backdrop'),
              image: _stretchedBackdropImage,
              fit: BoxFit.cover,
              filterQuality: FilterQuality.medium,
            ),
          );
    if (editorial) {
      return Stack(
        fit: StackFit.expand,
        children: [
          baseGradient,
          ?stretched,
          _scrim(Alignment.centerLeft, Alignment.centerRight, tokens.surfaceColor, const [1, .90, .35, 0], const [0, .36, .68, 1]),
          if (poster != null || hasRemoteCover)
            Align(
              alignment: Alignment.topRight,
              child: Padding(
                padding: EdgeInsets.fromLTRB(0, 20, 28, widget.hasSwitcher ? 90 : 20),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    borderRadius: VelaVisualTokensFlutterX.posterRadius,
                    border: Border.all(color: tokens.hairlineBorderColor),
                    boxShadow: tokens.elevatedDropShadows,
                  ),
                  child: ClipRRect(
                    borderRadius: VelaVisualTokensFlutterX.posterRadius,
                    child: AspectRatio(
                      aspectRatio: 2 / 3,
                      child: posterMedia(fit: BoxFit.cover, alignment: Alignment.topCenter),
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    }
    final Widget base = (official != null || frame != null)
        ? Image.file(
            official ?? frame!,
            key: ValueKey(official != null ? 'workspace-hero-official' : 'workspace-hero-frame'),
            fit: BoxFit.cover,
            alignment: const Alignment(0, -0.24),
            filterQuality: FilterQuality.high,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => fallbackGradient,
          )
        : Stack(
            fit: StackFit.expand,
            children: [
              baseGradient,
              ?stretched,
              if (poster != null || hasRemoteCover)
                FractionallySizedBox(
                  alignment: Alignment.centerRight,
                  widthFactor: 0.54,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: posterMedia(fit: BoxFit.contain, alignment: const Alignment(0, -0.25)),
                  ),
                ),
            ],
          );
    return Stack(
      fit: StackFit.expand,
      children: [
        base,
        _scrim(Alignment.centerLeft, Alignment.centerRight, tokens.curtainColor, const [.90, .70, .22, 0], const [0, .30, .62, 1]),
        _scrim(Alignment.bottomCenter, Alignment.topCenter, tokens.curtainColor, const [.92, .45, 0], const [0, .30, .78]),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => _buildBackdropVisual(widget.item, VelaAppearanceScope.of(context));
}

class _HeroSwitcherChip extends StatefulWidget {
  const _HeroSwitcherChip({super.key, required this.item, required this.selected, required this.lightEditorial, required this.onTap});
  final WorkspaceHeroItem item;
  final bool selected;
  final bool lightEditorial;
  final VoidCallback onTap;

  @override
  State<_HeroSwitcherChip> createState() => _HeroSwitcherChipState();
}

class _HeroSwitcherChipState extends State<_HeroSwitcherChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final thumb = widget.item.switcherThumbFile ?? widget.item.landscapeBackdropFile ?? widget.item.posterOrThumbFile;
    final cacheWidth = canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(context));
    final isPoster = thumb != null && widget.item.highResPosterFile?.path == thumb.path;
    final tokens = VelaAppearanceScope.of(context);
    final fallback = _heroGradient(widget.item.gradientPlaceholder, tokens, lightEditorial: widget.lightEditorial);
    final reduced = workspaceMotionDisabled(context);
    final hoverTime = Duration(milliseconds: reduced ? 0 : 140);
    return VelaFocusableButton(
      onActivate: widget.onTap,
      label: widget.item.title,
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
              width: 96,
              height: 54,
              duration: Duration(milliseconds: reduced ? 0 : 220),
              decoration: BoxDecoration(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                border: Border.all(
                  color: widget.selected
                      ? tokens.actionAccentColor
                      : widget.lightEditorial
                      ? (_hovered ? tokens.textMutedColor.withValues(alpha: .5) : tokens.hairlineBorderColor)
                      : tokens.playbackForeground.withValues(alpha: _hovered ? .54 : .21),
                  width: widget.selected ? 2 : 1,
                ),
              ),
              child: ClipRRect(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (thumb != null)
                      Image(
                        image: isPoster ? canonicalPosterFileProvider(FileImage(thumb), cacheWidth) : FileImage(thumb),
                        fit: isPoster ? BoxFit.contain : BoxFit.cover,
                        filterQuality: FilterQuality.medium,
                        gaplessPlayback: true,
                        errorBuilder: (_, _, _) => fallback,
                      )
                    else if (widget.item.remoteCoverUrl != null && widget.item.remoteCoverUrl!.trim().isNotEmpty)
                      StreamCoverImage(
                        url: widget.item.remoteCoverUrl,
                        workKey: _heroWorkKey(widget.item),
                        cacheWidth: cacheWidth,
                        fit: BoxFit.cover,
                        alignment: Alignment.topCenter,
                        borderRadius: VelaVisualTokensFlutterX.controlRadius,
                        placeholder: fallback,
                      )
                    else
                      fallback,
                    if (!widget.lightEditorial)
                      AnimatedOpacity(
                        duration: hoverTime,
                        opacity: widget.selected || _hovered ? 0 : 1,
                        child: ColoredBox(color: tokens.curtainColor.withValues(alpha: .27)),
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
}

String _heroWorkKey(WorkspaceHeroItem item) =>
    item.discoverySubject == null ? item.seriesCanonicalId : StreamCoverImage.workKeyFor(item.discoverySubject!);

bool _isLightEditorial(WorkspaceHeroItem item, VelaVisualTokens tokens) =>
    tokens.isLight && item.officialLandscapeBackdropFile == null && item.qualifiedVideoFrameFile == null;

Widget _heroGradient(CoverGradientSpec? spec, VelaVisualTokens tokens, {bool lightEditorial = false}) => DecoratedBox(
  decoration: BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: lightEditorial
          ? [
              tokens.surfaceColor,
              tokens.canvasColor,
              spec != null ? Color.lerp(tokens.surfaceColor, Color(spec.accentColorArgb), .09)! : tokens.accentHoverBgColor,
            ]
          : spec != null
          ? [Color(spec.startColorArgb), Color(spec.endColorArgb)]
          : [tokens.accentColor.withValues(alpha: .18), tokens.curtainColor],
    ),
  ),
);
