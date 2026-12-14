import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/local_library/hero_backdrop_builder.dart';
import '../appearance_tokens_ext.dart';
import '../vela_poster_card.dart';
import 'workspace_cinema_hero.dart';
import 'workspace_continue_card.dart';
import 'workspace_library_view.dart';
import 'workspace_models.dart';

/// Responsive column count for the Home "Continue Watching" row:
/// - `1280x720` (`width >= 960`): 3 columns
/// - `1920x1080` (`width >= 1560`): 4 columns
int workspaceHomeContinueColumns(double viewportWidth) {
  if (viewportWidth >= 1560) return 4;
  if (viewportWidth >= 960) return 3;
  if (viewportWidth >= 600) return 2;
  return 1;
}

/// Responsive column count for the Home "Library / Recent Updates" row:
/// - `1280x720` (`width >= 960`): 5 columns
/// - `1920x1080` (`width >= 1560`): 6–7 columns
int workspaceHomeLibraryColumns(double viewportWidth) {
  if (viewportWidth >= 1860) return 7;
  if (viewportWidth >= 1560) return 6;
  if (viewportWidth >= 960) return 5;
  if (viewportWidth >= 680) return 4;
  return 3;
}

/// Dual-mode workspace home view supporting [HomeLayoutMode.efficiencyGrid]
/// and [HomeLayoutMode.cinemaFocus].
class WorkspaceHomeView extends StatelessWidget {
  const WorkspaceHomeView({
    super.key,
    required this.layoutMode,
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
    this.onViewAllLibrary,
    this.onImportTap,
    this.onOpenSourcesTap,
    this.heroBackdropBuilder,
  });

  final HomeLayoutMode layoutMode;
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
  final VoidCallback? onViewAllLibrary;
  final VoidCallback? onImportTap;
  final VoidCallback? onOpenSourcesTap;
  final HeroBackdropBuilder? heroBackdropBuilder;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final admittedContinue = continueItems
        .where((item) => item.action.showInContinueWatching)
        .toList(growable: false);

    return ColoredBox(
      color: tokens.stageMaskColor,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final viewportWidth = constraints.maxWidth;
          final horizontalPad = viewportWidth >= 1600 ? 36.0 : 28.0;
          final continueCols = workspaceHomeContinueColumns(viewportWidth);
          final libraryCols = workspaceHomeLibraryColumns(viewportWidth);

          final isEmpty =
              admittedContinue.isEmpty &&
              libraryItems.isEmpty &&
              heroItems.isEmpty;

          if (isEmpty) {
            return _HomeEmptyNotice(
              onImportTap: onImportTap,
              onOpenSourcesTap: onOpenSourcesTap,
            );
          }

          return SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(horizontalPad, 20, horizontalPad, 32),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (layoutMode == HomeLayoutMode.cinemaFocus &&
                    heroItems.isNotEmpty) ...<Widget>[
                  WorkspaceCinemaHero(
                    items: heroItems,
                    selectedIndex: selectedHeroIndex,
                    onSelectIndex: onSelectHeroIndex ?? (_) {},
                    onPlay: onPlayHero ?? (_) {},
                    onOpenDrawer: onOpenHeroDrawer ?? (_) {},
                    backdropBuilder: heroBackdropBuilder,
                    height: viewportWidth >= 1560 ? 400 : 340,
                  ),
                  const SizedBox(height: 24),
                ],
                if (admittedContinue.isNotEmpty) ...<Widget>[
                  _SectionHeader(
                    title: '继续观看',
                    accentColor: tokens.accentColor,
                  ),
                  const SizedBox(height: 12),
                  _FixedColumnWrap(
                    columns: continueCols,
                    gap: 16,
                    children: <Widget>[
                      for (final item in admittedContinue.take(continueCols))
                        WorkspaceContinueCard(
                          key: ValueKey<String>(
                            'workspace-continue-card-${item.seriesCanonicalId}',
                          ),
                          model: item,
                          onTap: () => onPlayContinue(item),
                          onOpenDrawer: () => onOpenContinueDrawer(item),
                        ),
                    ],
                  ),
                  const SizedBox(height: 24),
                ],
                if (libraryItems.isNotEmpty) ...<Widget>[
                  _SectionHeader(
                    title: '番剧库',
                    count: libraryItems.length,
                    accentColor: tokens.accentColor,
                    trailing: onViewAllLibrary == null
                        ? null
                        : TextButton(
                            onPressed: onViewAllLibrary,
                            style: TextButton.styleFrom(
                              foregroundColor: Colors.white70,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                            ),
                            child: const Text('查看全部 ›'),
                          ),
                  ),
                  const SizedBox(height: 12),
                  _FixedColumnWrap(
                    columns: libraryCols,
                    gap: 14,
                    children: <Widget>[
                      for (final series in libraryItems.take(libraryCols * 2))
                        VelaPosterCard(
                          key: ValueKey<String>(
                            'workspace-home-poster-${series.canonicalId}',
                          ),
                          title: series.title,
                          // Library rule: NO progress bar, NO current episode number.
                          subtitle: series.librarySubtitle,
                          posterFile: series.posterFile,
                          fallbackThumbnailFile: series.fallbackThumbnailFile,
                          gradientPlaceholder: series.gradientPlaceholder,
                          progress: null,
                          onTap: () => handleWorkspaceSeriesTap(
                            context,
                            item: series,
                            onPlaySeries: onPlaySeries,
                            onOpenDrawer: onOpenSeriesDrawer,
                            onRetryUnavailable: onRetryUnavailable,
                          ),
                          onMorePressed: () => onOpenSeriesDrawer(series),
                          onSecondaryTapUp: (_) => onOpenSeriesDrawer(series),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.title,
    required this.accentColor,
    this.count,
    this.trailing,
  });

  final String title;
  final Color accentColor;
  final int? count;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: <Widget>[
        Text(
          '//',
          style: TextStyle(
            color: accentColor,
            fontSize: VelaTypographyTokens.display,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(width: 8),
        Text(
          title,
          style: const TextStyle(
            color: Colors.white,
            fontSize: VelaTypographyTokens.display,
            fontWeight: FontWeight.w700,
          ),
        ),
        if (count != null) ...<Widget>[
          const SizedBox(width: 10),
          Text(
            '$count',
            style: const TextStyle(
              color: Colors.white54,
              fontSize: VelaTypographyTokens.title,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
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
    required this.children,
  });

  final int columns;
  final double gap;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final safeCols = math.max(1, columns);
    return LayoutBuilder(
      builder: (context, constraints) {
        final itemWidth = math.max(
          0.0,
          (constraints.maxWidth - gap * (safeCols - 1)) / safeCols,
        );
        final rows = <Widget>[];
        for (var i = 0; i < children.length; i += safeCols) {
          final slice = children.sublist(
            i,
            math.min(children.length, i + safeCols),
          );
          rows.add(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                for (var c = 0; c < safeCols; c++) ...<Widget>[
                  if (c > 0) SizedBox(width: gap),
                  SizedBox(
                    width: itemWidth,
                    child: c < slice.length ? slice[c] : const SizedBox.shrink(),
                  ),
                ],
              ],
            ),
          );
          if (i + safeCols < children.length) {
            rows.add(SizedBox(height: gap));
          }
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: rows,
        );
      },
    );
  }
}

class _HomeEmptyNotice extends StatelessWidget {
  const _HomeEmptyNotice({this.onImportTap, this.onOpenSourcesTap});

  final VoidCallback? onImportTap;
  final VoidCallback? onOpenSourcesTap;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Container(
          padding: const EdgeInsets.all(28),
          decoration: BoxDecoration(
            color: tokens.surfaceColor,
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.video_library_outlined,
                size: 36,
                color: tokens.accentColor,
              ),
              const SizedBox(height: 12),
              const Text(
                '暂无可播放的番剧',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: VelaTypographyTokens.display,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                '导入本地视频或添加本地目录与媒体库片源后，继续观看与番剧墙将自动呈现在这里。',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Colors.white60,
                  fontSize: VelaTypographyTokens.body,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 18),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: <Widget>[
                  if (onImportTap != null)
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: BorderSide(color: tokens.hairlineBorderColor),
                        shape: const RoundedRectangleBorder(
                          borderRadius:
                              VelaVisualTokensFlutterX.controlRadius,
                        ),
                      ),
                      onPressed: onImportTap,
                      icon: const Icon(Icons.add_rounded, size: 16),
                      label: const Text('导入文件'),
                    ),
                  if (onOpenSourcesTap != null)
                    FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: tokens.accentColor,
                        foregroundColor: tokens.onAccentColor,
                        shape: const RoundedRectangleBorder(
                          borderRadius:
                              VelaVisualTokensFlutterX.controlRadius,
                        ),
                      ),
                      onPressed: onOpenSourcesTap,
                      child: const Text('管理片源'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
