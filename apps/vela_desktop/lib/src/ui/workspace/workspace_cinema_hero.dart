import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart';
import '../appearance_tokens_ext.dart';
import '../chromatic_mist_background.dart';
import 'cinema_hero_switcher.dart';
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
    final landscape = heroHasLandscape(active);
    final editorial = tokens.isLight && !landscape;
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
                child: _HeroArtwork(art, widget.backdropBuilder),
              ),
              if (landscape)
                _buildLandscapeOverlay(active, items, tokens, index)
              else
                _buildPortraitLayout(active, art, items, tokens, index, editorial),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildLandscapeOverlay(
    WorkspaceHeroItem active,
    List<WorkspaceHeroItem> items,
    VelaVisualTokens tokens,
    int index,
  ) => Padding(
    padding: const EdgeInsets.fromLTRB(32, 28, 28, 24),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(child: _caption(active, tokens, index, editorial: false, portraitMode: false)),
        if (items.length > 1) ...[
          const SizedBox(width: 24),
          Flexible(
            child: Align(
              alignment: Alignment.bottomRight,
              child: CinemaHeroSwitcherStrip(
                items: items,
                selectedIndex: index,
                lightEditorial: false,
                onSelectIndex: widget.onSelectIndex,
              ),
            ),
          ),
        ],
      ],
    ),
  );

  Widget _buildPortraitLayout(
    WorkspaceHeroItem active,
    WorkspaceHeroItem art,
    List<WorkspaceHeroItem> items,
    VelaVisualTokens tokens,
    int index,
    bool editorial,
  ) {
    final hasSwitcher = items.length > 1;
    final hasPoster = heroHasPortraitArt(active);
    final posterItem = heroHasPortraitArt(art) ? art : active;
    final switcher = hasSwitcher
        ? CinemaHeroSwitcherStrip(
            items: items,
            selectedIndex: index,
            lightEditorial: editorial,
            onSelectIndex: widget.onSelectIndex,
          )
        : null;
    Widget contentCol({bool compact = false}) => Expanded(
      child: Align(
        alignment: Alignment.centerLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 540),
          child: _caption(active, tokens, index, editorial: editorial, portraitMode: true, compact: compact),
        ),
      ),
    );

    return LayoutBuilder(
      builder: (context, bounds) {
        if (hasSwitcher && bounds.maxWidth < 1040) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      if (hasPoster) ...[_buildPosterCard(posterItem, tokens, editorial), const SizedBox(width: 32)],
                      contentCol(compact: true),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Align(alignment: Alignment.centerRight, child: switcher!),
              ],
            ),
          );
        }
        final estPosterW = hasPoster ? (widget.height - 40) * (2 / 3) : 0.0;
        final maxSwitcherW = math.max(180.0, math.min(440.0, bounds.maxWidth - 56 - (hasPoster ? estPosterW + 32 : 0) - 324));
        return Padding(
          padding: const EdgeInsets.fromLTRB(28, 20, 28, 20),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (hasPoster) ...[_buildPosterCard(posterItem, tokens, editorial), const SizedBox(width: 32)],
              contentCol(),
              if (hasSwitcher) ...[
                const SizedBox(width: 24),
                Align(
                  alignment: Alignment.bottomRight,
                  child: ConstrainedBox(constraints: BoxConstraints(maxWidth: maxSwitcherW), child: switcher!),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildPosterCard(WorkspaceHeroItem item, VelaVisualTokens tokens, bool editorial) {
    final poster = item.highResPosterFile ?? item.posterOrThumbFile;
    final remoteUrl = item.remoteCoverUrl?.trim();
    final cacheWidth = canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(context));
    final fallback = buildHeroGradient(item.gradientPlaceholder, tokens, lightEditorial: editorial);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: VelaVisualTokensFlutterX.posterRadius,
        border: Border.all(color: editorial ? tokens.hairlineBorderColor : tokens.cardInnerBorderColor),
        boxShadow: tokens.elevatedDropShadows,
      ),
      child: ClipRRect(
        borderRadius: VelaVisualTokensFlutterX.posterRadius,
        child: AspectRatio(
          aspectRatio: 2 / 3,
          child: poster != null
              ? Image(
                  image: canonicalPosterFileProvider(FileImage(poster), cacheWidth),
                  key: const ValueKey('workspace-hero-poster'),
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.medium,
                  alignment: Alignment.topCenter,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => fallback,
                )
              : StreamCoverImage(
                  key: const ValueKey('workspace-hero-remote-cover'),
                  url: remoteUrl,
                  workKey: heroWorkKey(item),
                  cacheWidth: cacheWidth,
                  showRim: false,
                  onResolved: (_) => _syncAmbient(),
                  fit: BoxFit.cover,
                  alignment: Alignment.topCenter,
                  placeholder: fallback,
                ),
        ),
      ),
    );
  }

  Widget _caption(
    WorkspaceHeroItem item,
    VelaVisualTokens tokens,
    int index, {
    required bool editorial,
    required bool portraitMode,
    bool compact = false,
  }) {
    const shape = RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius);
    final label = Theme.of(context).textTheme.labelLarge
        ?.copyWith(fontSize: VelaTypographyTokens.body, fontWeight: FontWeight.w700);
    final ink = editorial ? tokens.textPrimaryColor : tokens.playbackForeground;
    final titleFontSize = portraitMode ? (item.title.length <= 14 ? 30.0 : 26.0) : VelaTypographyTokens.heroDisplay;
    void open({bool play = false}) {
      final file = item.posterOrThumbFile ?? item.landscapeBackdropFile;
      final cacheWidth = canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(context));
      StreamCoverImage.captureSource(
        context,
        workKey: heroWorkKey(item),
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
                style: TextStyle(color: ink, fontSize: titleFontSize, fontWeight: FontWeight.w700, height: portraitMode ? 1.15 : 1.2),
              ),
            ),
          ),
        ),
        if (item.statusText.trim().isNotEmpty) ...[
          SizedBox(height: compact ? 6 : 8),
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
              style: TextStyle(color: editorial ? tokens.textSecondaryColor : ink.withValues(alpha: .86), fontSize: VelaTypographyTokens.body),
            ),
          ),
        ],
        SizedBox(height: compact ? 12 : 18),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            FilledButton.icon(
              key: const ValueKey('workspace-hero-primary-cta'),
              style: FilledButton.styleFrom(
                backgroundColor: tokens.actionAccentColor,
                foregroundColor: tokens.onActionAccentColor,
                padding: EdgeInsets.symmetric(horizontal: 18, vertical: compact ? 10 : 12),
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
                padding: EdgeInsets.symmetric(horizontal: 16, vertical: compact ? 10 : 12),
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
    if (heroHasLandscape(active) || active.posterOrThumbFile == null) {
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

  @override
  Widget build(BuildContext context) {
    final active = widget.item;
    final tokens = VelaAppearanceScope.of(context);
    final official = active.officialLandscapeBackdropFile, frame = active.qualifiedVideoFrameFile;
    final landscape = official != null || frame != null;
    final editorial = tokens.isLight && !landscape;
    final fallback = buildHeroGradient(active.gradientPlaceholder, tokens, lightEditorial: editorial);
    final hasAnyArt = heroHasAnyArt(active);
    if (landscape) {
      return Stack(
        fit: StackFit.expand,
        children: [
          Image.file(
            official ?? frame!,
            key: ValueKey(official != null ? 'workspace-hero-official' : 'workspace-hero-frame'),
            fit: BoxFit.cover,
            alignment: const Alignment(0, -0.24),
            filterQuality: FilterQuality.high,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => fallback,
          ),
          _scrim(Alignment.centerLeft, Alignment.centerRight, tokens.curtainColor, const [.90, .70, .22, 0], const [0, .30, .62, 1]),
          _scrim(Alignment.bottomCenter, Alignment.topCenter, tokens.curtainColor, const [.92, .45, 0], const [0, .30, .78]),
        ],
      );
    }
    final stretched = (_stretchedBackdropImage == null || tokens.oledPureBlack)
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
    return Stack(
      fit: StackFit.expand,
      children: [
        if (!hasAnyArt) KeyedSubtree(key: const ValueKey('workspace-hero-gradient'), child: fallback) else fallback,
        ?stretched,
        if (!hasAnyArt)
          RepaintBoundary(
            child: CustomPaint(
              key: const ValueKey('workspace-hero-brand-arc'),
              painter: _HeroBrandArcPainter(tokens: tokens),
            ),
          ),
        if (editorial)
          _scrim(Alignment.centerLeft, Alignment.centerRight, tokens.surfaceColor, const [.92, .72, .25, 0], const [0, .36, .70, 1])
        else ...[
          _scrim(Alignment.centerLeft, Alignment.centerRight, tokens.curtainColor, const [.72, .42, .12, 0], const [0, .35, .68, 1]),
          _scrim(Alignment.bottomCenter, Alignment.topCenter, tokens.curtainColor, const [.55, .18, 0], const [0, .32, .75]),
        ],
      ],
    );
  }
}

/// Static star-orbit brand arc shown ONLY when a hero item has zero artwork.
class _HeroBrandArcPainter extends CustomPainter {
  const _HeroBrandArcPainter({required this.tokens});
  final VelaVisualTokens tokens;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final light = tokens.isLight, accent = tokens.accentColor, ink = tokens.textPrimaryColor;
    final primary = Path()
      ..moveTo(w * 0.46, h * 0.16)
      ..cubicTo(w * 0.62, -h * 0.10, w * 0.88, h * 0.04, w * 0.98, h * 0.52);
    final secondary = Path()
      ..moveTo(w * 0.58, h * 0.30)
      ..cubicTo(w * 0.72, h * 0.02, w * 0.92, h * 0.12, w * 1.03, h * 0.62);
    canvas.drawPath(
      primary,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = light ? 1.1 : 1.3
        ..shader = LinearGradient(
          colors: [accent.withValues(alpha: 0), accent.withValues(alpha: light ? .20 : .26), ink.withValues(alpha: light ? .08 : .10), accent.withValues(alpha: 0)],
          stops: const [0.05, 0.45, 0.78, 1.0],
        ).createShader(Offset.zero & size),
    );
    canvas.drawPath(
      secondary,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = 0.9
        ..shader = LinearGradient(
          colors: [ink.withValues(alpha: 0), ink.withValues(alpha: light ? .10 : .12), accent.withValues(alpha: light ? .08 : .12), ink.withValues(alpha: 0)],
          stops: const [0.1, 0.5, 0.8, 1.0],
        ).createShader(Offset.zero & size),
    );
  }

  @override
  bool shouldRepaint(_HeroBrandArcPainter oldDelegate) =>
      oldDelegate.tokens.accentArgb != tokens.accentArgb ||
      oldDelegate.tokens.textPrimaryArgb != tokens.textPrimaryArgb ||
      oldDelegate.tokens.isLight != tokens.isLight ||
      oldDelegate.tokens.oledPureBlack != tokens.oledPureBlack;
}
