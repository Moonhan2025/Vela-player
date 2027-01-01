import 'dart:async';
import 'dart:io' show File;
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart';
import '../appearance_tokens_ext.dart';
import '../home_matrix_background.dart';
import '../motion/vela_smooth_wheel_scroll.dart';
import '../motion/vela_spring_motion.dart';
import '../vela_poster_card.dart';
import 'immersive_scrollbar.dart';
import 'offline_metadata_notice.dart';
import 'stream_cover_image.dart';
import 'workspace_cinema_hero.dart';
import 'workspace_continue_card.dart';
import 'workspace_library_view.dart';
import 'workspace_models.dart';
import 'workspace_sidebar.dart' show WorkspaceWindowChromeStrip;
import 'workspace_star_orbit_empty_state.dart';

/// Both home shelves share the same grid even when a row is incomplete.
int workspaceHomeContinueColumns(double viewportWidth) =>
    workspaceHomeLibraryColumns(viewportWidth);

/// Responsive column count for the Home "Library / Recent Updates" row:
/// - `1280x720` (`width >= 960`): 5 columns
/// - `1920x1080` (`width >= 1560`): 6 columns
int workspaceHomeLibraryColumns(double viewportWidth) {
  if (viewportWidth >= 1560) return 6;
  if (viewportWidth >= 960) return 5;
  if (viewportWidth >= 680) return 4;
  return 3;
}

/// Dual-mode workspace home view supporting [HomeLayoutMode.efficiencyGrid]
/// and [HomeLayoutMode.cinemaFocus].
class WorkspaceHomeView extends StatefulWidget {
  final bool immersive;
  final double leadingInset;
  const WorkspaceHomeView({
    super.key,
    this.immersive = true,
    this.leadingInset = 0.0,
    required this.layoutMode,
    this.backgroundTexture = HomeBackgroundTexture.precisionGrid,
    this.ambientTintEnabled = true,
    this.sampleAmbientTint,
    required this.continueItems,
    required this.libraryItems,
    required this.onPlayContinue,
    required this.onOpenContinueDrawer,
    required this.onPlaySeries,
    required this.onOpenSeriesDrawer,
    this.heroItems = const <WorkspaceHeroItem>[],
    this.selectedHeroIndex = 0,
    this.onSelectHeroIndex,
    this.onPlayHero,
    this.onOpenHeroDrawer,
    this.onRetryUnavailable,
    this.onHistory,
    this.onViewAllLibrary,
    this.onImportTap,
    this.onOpenSourcesTap,
    this.brandMarkKey,
    this.hideBrandMark = false,
    this.onOpenLocalVideo,
    this.onAddLocalDirectory,
    this.onConnectMediaLibrary,
    this.onOpenCommandPalette,
    this.heroBackdropBuilder,
  });

  final HomeLayoutMode layoutMode;
  final HomeBackgroundTexture backgroundTexture;
  final bool ambientTintEnabled;
  final Future<int?> Function(File)? sampleAmbientTint;
  final List<WorkspaceContinueCardModel> continueItems;
  final List<WorkspaceSeriesCardModel> libraryItems;
  final ValueChanged<WorkspaceContinueCardModel> onPlayContinue;
  final ValueChanged<WorkspaceContinueCardModel> onOpenContinueDrawer;
  final ValueChanged<WorkspaceSeriesCardModel> onPlaySeries;
  final ValueChanged<WorkspaceSeriesCardModel> onOpenSeriesDrawer;
  final List<WorkspaceHeroItem> heroItems;
  final int selectedHeroIndex;
  final ValueChanged<int>? onSelectHeroIndex;
  final ValueChanged<WorkspaceHeroItem>? onPlayHero;
  final ValueChanged<WorkspaceHeroItem>? onOpenHeroDrawer;
  final ValueChanged<WorkspaceSeriesCardModel>? onRetryUnavailable;
  final VoidCallback? onHistory;
  final VoidCallback? onViewAllLibrary;
  final VoidCallback? onImportTap;
  final VoidCallback? onOpenSourcesTap;
  final GlobalKey? brandMarkKey;
  final bool hideBrandMark;
  final VoidCallback? onOpenLocalVideo;
  final VoidCallback? onAddLocalDirectory;
  final VoidCallback? onConnectMediaLibrary;
  final VoidCallback? onOpenCommandPalette;
  final HeroBackdropBuilder? heroBackdropBuilder;

  File? _ambientCover(List<WorkspaceSeriesCardModel> preview, {required bool recentOnly}) {
    // Browsing the carousel must not change the last watched show's palette.
    WorkspaceSeriesCardModel? recent;
    for (final item in libraryItems) {
      if (item.lastWatchedAt != null &&
          (recent == null || item.lastWatchedAt!.isAfter(recent.lastWatchedAt!))) {
        recent = item;
      }
    }
    if (recent != null) {
      final id = recent.canonicalId;
      return heroItems
              .where((hero) => hero.seriesCanonicalId == id)
              .firstOrNull
              ?.highResPosterFile ??
          recent.posterFile;
    }
    if (recentOnly) return null;
    if (heroItems.isEmpty) {
      return preview.map((item) => item.posterFile).whereType<File>().firstOrNull;
    }
    final hero = heroItems[selectedHeroIndex.clamp(0, heroItems.length - 1)];
    final series = preview.where((item) => item.canonicalId == hero.seriesCanonicalId).firstOrNull;
    return hero.highResPosterFile ?? series?.posterFile;
  }

  Widget _historyButton(VelaVisualTokens tokens) => TextButton.icon(
    onPressed: onHistory,
    icon: const Icon(Icons.history_rounded, size: 17),
    label: const Text('观看历史', style: TextStyle(fontSize: VelaTypographyTokens.body)),
    style: TextButton.styleFrom(foregroundColor: tokens.textSecondaryColor),
  );

  @override
  State<WorkspaceHomeView> createState() => _WorkspaceHomeViewState();

  Widget _build(BuildContext context, List<WorkspaceContinueCardModel> admittedContinue,
      List<WorkspaceSeriesCardModel> preview) {
    final tokens = VelaAppearanceScope.of(context);
    final scope = OfflineMetadataScope.of(context);
    final notice = DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.isLight ? tokens.elevatedSurfaceColor.withValues(alpha: .94) : null,
        border: tokens.isLight ? Border.all(color: tokens.hairlineBorderColor) : null,
        boxShadow: tokens.isLight ? tokens.cardDropShadows : null,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
      ),
      child: OfflineMetadataNotice(
        home: true,
        unmatched:
            libraryItems.isNotEmpty &&
            libraryItems.every(
              (item) =>
                  item.matchStatus == WorkspaceMatchStatus.unmatched &&
                  item.discoverySubject == null,
            ),
        onSearch: onOpenSourcesTap,
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewportWidth = constraints.maxWidth - leadingInset;
        Widget foreground(Widget child) => leadingInset == 0 ? child : Padding(
          padding: EdgeInsets.only(left: leadingInset),
          child: KeyedSubtree(key: const ValueKey('workspace-sidebar-inset-stage'), child: child),
        );
        final horizontalPad = viewportWidth >= 1600 ? 36.0 : 28.0;
        final heroHeight = viewportWidth >= 1560 ? 300.0 : 284.0;
        final columns = workspaceHomeLibraryColumns(viewportWidth);
        final gap = viewportWidth >= 960 ? 20.0 : 14.0;

        final isEmpty = admittedContinue.isEmpty && libraryItems.isEmpty && heroItems.isEmpty;

        if (isEmpty) {
          final empty = WorkspaceStarOrbitEmptyState(
            brandMarkKey: brandMarkKey,
            hideBrandMark: hideBrandMark,
            onOpenLocalVideo: onOpenLocalVideo,
            onAddLocalDirectory: onAddLocalDirectory,
            onConnectMediaLibrary: onConnectMediaLibrary,
            onOpenCommandPalette: onOpenCommandPalette,
            onImportTap: onImportTap,
            onOpenSourcesTap: onOpenSourcesTap,
          );
          if (scope == null) return foreground(empty);
          return foreground(Column(
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(
                  horizontalPad,
                  immersive ? WorkspaceWindowChromeStrip.barHeight : 0,
                  horizontalPad,
                  0,
                ),
                child: notice,
              ),
              Expanded(child: empty),
            ],
          ));
        }

        final feed = HomeFeed(
          immersive: immersive,
          builder: (controller) => SingleChildScrollView(
            primary: false,
            controller: controller,
            padding: EdgeInsets.fromLTRB(
              horizontalPad,
              immersive ? WorkspaceWindowChromeStrip.barHeight : 0,
              horizontalPad,
              32,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (layoutMode == HomeLayoutMode.cinemaFocus && heroItems.isNotEmpty) ...<Widget>[
                  GestureDetector(
                    // The artwork is never part of the blank stage.
                    excludeFromSemantics: true,
                    behavior: HitTestBehavior.opaque,
                    onTap: () {},
                    child: WorkspaceCinemaHero(
                      items: scope == null ? heroItems : heroItems.map(scope.hero).toList(),
                      selectedIndex: selectedHeroIndex,
                      onSelectIndex: onSelectHeroIndex ?? (_) {},
                      onPlay: onPlayHero ?? (_) {},
                      onOpenDrawer: onOpenHeroDrawer ?? (_) {},
                      backdropBuilder: heroBackdropBuilder,
                      height: heroHeight,
                      ambientTintEnabled: ambientTintEnabled,
                    ),
                  ),
                  const SizedBox(height: 24),
                ],
                notice,
                if (admittedContinue.isEmpty && onHistory != null)
                  Align(alignment: Alignment.centerRight, child: _historyButton(tokens)),
                if (admittedContinue.isNotEmpty) ...<Widget>[
                  _SectionHeader(
                    title: '继续观看',
                    trailing: onHistory == null ? null : _historyButton(tokens),
                    accentColor: tokens.accentColor,
                  ),
                  const SizedBox(height: 12),
                  _FixedColumnWrap(
                    columns: columns,
                    gap: gap,
                    children: <Widget>[
                      for (final item in admittedContinue.take(columns))
                        WorkspaceContinueCard(
                          key: ValueKey<String>(
                            'workspace-continue-card-${item.seriesCanonicalId}',
                          ),
                          model: scope?.continuing(item) ?? item,
                          onTap: () => onOpenContinueDrawer(item),
                          onQuickPlay: () => onPlayContinue(item),
                          onOpenDrawer: () => onOpenContinueDrawer(item),
                        ),
                    ],
                  ),
                  const SizedBox(height: 24),
                ],
                if (preview.isNotEmpty) ...<Widget>[
                  _SectionHeader(
                    title: '最近添加',
                    accentColor: tokens.accentColor,
                    trailing: onViewAllLibrary == null
                        ? null
                        : TextButton(
                            onPressed: onViewAllLibrary,
                            style: TextButton.styleFrom(
                              foregroundColor: tokens.textSecondaryColor,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            ),
                            child: const Text('查看全部 ›'),
                          ),
                  ),
                  const SizedBox(height: 12),
                  _FixedColumnWrap(
                    columns: columns,
                    gap: gap,
                    firstIndex: math.min(admittedContinue.length, columns),
                    children: <Widget>[
                      ...preview.take(columns * 2).map((series) {
                        final art =
                            scope?.cover(
                              series.canonicalId,
                              series.posterFile,
                              series.remoteCoverUrl,
                            ) ??
                            (file: series.posterFile, url: series.remoteCoverUrl);
                        return VelaPosterCard(
                          homeShelf: true,
                          workKey: series.discoverySubject == null
                              ? series.canonicalId
                              : StreamCoverImage.workKeyFor(series.discoverySubject!),
                          key: ValueKey<String>('workspace-home-poster-${series.canonicalId}'),
                          title: scope?.title(series.canonicalId, series.title) ?? series.title,
                          // Library rule: NO progress bar, NO current episode number.
                          subtitle: series.librarySubtitle,
                          posterFile: art.file,
                          remoteCoverUrl: art.url,
                          persistentBadgeText: series.isOnlineOnly ? '在线' : null,
                          fallbackThumbnailFile: series.fallbackThumbnailFile,
                          gradientPlaceholder: series.gradientPlaceholder,
                          progress: null,
                          onTap: () => handleWorkspaceSeriesTap(
                            context,
                            item: series,
                            onPlaySeries: onOpenSeriesDrawer,
                            onOpenDrawer: onOpenSeriesDrawer,
                            onRetryUnavailable: onRetryUnavailable,
                          ),
                          onSecondaryTapUp: (_) => onOpenSeriesDrawer(series),
                        );
                      }),
                    ],
                  ),
                ],
              ],
            ),
          ),
        );
        final cinema =
            layoutMode == HomeLayoutMode.cinemaFocus &&
            backgroundTexture == HomeBackgroundTexture.precisionGrid;
        final sample = ambientTintEnabled && !tokens.oledPureBlack;
        final hero = cinema && sample && heroItems.isNotEmpty
            ? heroItems[selectedHeroIndex.clamp(0, heroItems.length - 1)]
            : null;
        return _WorkspaceBackdrop(
          cover: sample ? _ambientCover(preview, recentOnly: cinema) : null,
          heroCover:
              hero?.officialLandscapeBackdropFile ??
              hero?.qualifiedVideoFrameFile ??
              hero?.highResPosterFile,
          cinemaHeroEdge: cinema
              ? heroHeight +
                    (immersive ? WorkspaceWindowChromeStrip.barHeight : 0)
              : null,
          sampleAmbientTint: sampleAmbientTint,
          intensity: backgroundTexture == HomeBackgroundTexture.pure ? 0 : 0.68,
          child: foreground(feed),
        );
      },
    );
  }
}

class _WorkspaceHomeViewState extends State<WorkspaceHomeView> {
  List<(String, int?, DateTime?)>? _library;
  List<(String, int?)>? _resume;
  List<int> _recent = const [];

  @override
  Widget build(BuildContext context) {
    final items = widget.libraryItems;
    final admitted = widget.continueItems.where((item) => item.action.showInContinueWatching).toList();
    final library = [for (final item in items) (item.canonicalId, item.discoverySubject?.id, item.addedAt)];
    final resume = [for (final item in admitted) (item.seriesCanonicalId, item.discoverySubject?.id)];
    // Invalidate only the shelf order. Always bind the current artwork and playback actions.
    if (!listEquals(_library, library) || !listEquals(_resume, resume)) {
      _library = library;
      _resume = resume;
      final indices = {for (final (i, item) in items.indexed) item: i};
      _recent = [
        for (final item in WorkspaceSeriesCardModel.recentAdditionsExcluding(items, admitted)) indices[item]!,
      ];
    }
    return widget._build(context, admitted, [for (final i in _recent) items[i]]);
  }
}

class _WorkspaceBackdrop extends StatefulWidget {
  const _WorkspaceBackdrop({
    required this.cover,
    required this.heroCover,
    required this.cinemaHeroEdge,
    required this.sampleAmbientTint,
    required this.intensity,
    required this.child,
  });

  final File? cover;
  final File? heroCover;
  final double? cinemaHeroEdge;
  final Future<int?> Function(File)? sampleAmbientTint;
  final double intensity;
  final Widget child;

  @override
  State<_WorkspaceBackdrop> createState() => _WorkspaceBackdropState();
}

class _WorkspaceBackdropState extends State<_WorkspaceBackdrop> {
  late final _sampler = CoverTintSampler();
  final _tint = ValueNotifier<int?>(null);
  final _heroTint = ValueNotifier<int?>(null);
  final _heroLeftTint = ValueNotifier<int?>(null);
  int _generation = 0;
  int _heroGeneration = 0;

  @override
  void initState() {
    super.initState();
    _refresh(null);
  }

  @override
  void didUpdateWidget(_WorkspaceBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    _refresh(oldWidget);
  }

  void _refresh(_WorkspaceBackdrop? previous) {
    if (widget.cover?.path != previous?.cover?.path) {
      unawaited(_sample(widget.cover, ++_generation));
    }
    if (widget.heroCover?.path != previous?.heroCover?.path) {
      unawaited(_sampleHero(widget.heroCover, ++_heroGeneration));
    }
  }

  Future<void> _sample(File? file, int generation) async {
    // Keep each previous light until its replacement is ready.
    final color = file == null ? null : await (widget.sampleAmbientTint ?? _sampler.sample)(file);
    if (mounted && generation == _generation) _tint.value = color;
  }

  Future<void> _sampleHero(File? file, int generation) async {
    final sample = widget.sampleAmbientTint;
    int? left;
    int? right;
    if (file != null) {
      if (sample != null) {
        left = right = await sample(file);
      } else {
        final palette = await _sampler.samplePalette(file);
        left = palette?.left;
        right = palette?.right;
      }
    }
    if (!mounted || generation != _heroGeneration) return;
    _heroLeftTint.value = left;
    _heroTint.value = right;
  }

  @override
  void dispose() {
    _tint.dispose();
    _heroTint.dispose();
    _heroLeftTint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => HomeMatrixBackground(
    ambientTintArgb: _tint,
    cinemaHeroTint: _heroTint,
    cinemaHeroLeftTint: _heroLeftTint,
    cinemaHeroEdge: widget.cinemaHeroEdge,
    workspaceIntensity: widget.intensity,
    child: widget.child,
  );
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, required this.accentColor, this.trailing});

  final String title;
  final Color accentColor;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: <Widget>[
        Icon(
          title == '继续观看' ? Icons.play_circle_outline_rounded : Icons.library_add_outlined,
          size: 20,
          color: accentColor,
        ),
        const SizedBox(width: 8),
        Text(
          title,
          style: TextStyle(
            color: VelaAppearanceScope.of(context).textPrimaryColor,
            fontSize: VelaTypographyTokens.display,
            fontWeight: FontWeight.w700,
          ),
        ),
        const Spacer(),
        ?trailing,
      ],
    );
  }
}

class _FixedColumnWrap extends StatelessWidget {
  const _FixedColumnWrap({
    required this.columns,
    required this.gap,
    this.firstIndex = 0,
    required this.children,
  });

  final int columns;
  final int firstIndex;
  final double gap;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final safeCols = math.max(1, columns);
    return LayoutBuilder(
      builder: (context, constraints) {
        final itemWidth = math.max(0.0, (constraints.maxWidth - gap * (safeCols - 1)) / safeCols);
        Widget tile(int index) {
          final child = children[index];
          final slot = firstIndex + index;
          if (slot >= VelaFirstScreenStagger.maxAnimatedIndex) return child;
          return VelaFirstScreenStagger(index: slot, itemKey: child.key!, child: child);
        }

        final rows = <Widget>[];
        for (var i = 0; i < children.length; i += safeCols) {
          rows.add(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                for (var c = 0; c < safeCols; c++) ...<Widget>[
                  if (c > 0) SizedBox(width: gap),
                  SizedBox(
                    width: itemWidth,
                    child: i + c < children.length ? tile(i + c) : const SizedBox.shrink(),
                  ),
                ],
              ],
            ),
          );
          if (i + safeCols < children.length) {
            rows.add(SizedBox(height: gap));
          }
        }
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: rows);
      },
    );
  }
}

class HomeFeed extends StatefulWidget {
  const HomeFeed({super.key, required this.immersive, required this.builder});
  final bool immersive;
  final Widget Function(ScrollController) builder;
  @override
  State<HomeFeed> createState() => _HomeFeedState();
}

class _HomeFeedState extends State<HomeFeed> {
  final controller = ScrollController();
  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final feed = VelaSmoothWheelScroll(controller: controller, child: widget.builder(controller));
    return widget.immersive ? ImmersiveScrollbar(controller: controller, child: feed) : feed;
  }
}
