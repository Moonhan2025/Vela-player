import 'dart:async';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import '../vela_poster_card.dart';
import 'workspace_models.dart';

Future<void> confirmWorkspaceReset(BuildContext context, Future<void> Function() reset) async {
  final proceed = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
    backgroundColor: VelaAppearanceScope.of(context).surfaceColor,
    title: const Text('重置自动匹配？', style: controlCenterSettingLabel),
    content: const Text('将清除自动匹配结果并重新获取番剧信息与封面。手动绑定和观看进度会保留。',
        style: controlCenterSecondaryText),
    actions: [
      TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
      TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('重新匹配')),
    ],
  ));
  if (proceed == true && context.mounted) await reset();
}

/// Shared 6-state left-click handler for series poster cards across Home & Library:
/// - `completed` -> opens the right-side drawer (never auto-replays)
/// - `unavailable` -> shows a clear reason & retry dialog (never enters a black screen)
/// - `unwatched` / `watching` / `upNext` / `movie` -> immediately triggers playback
void handleWorkspaceSeriesTap(
  BuildContext context, {
  required WorkspaceSeriesCardModel item,
  required ValueChanged<WorkspaceSeriesCardModel> onPlaySeries,
  required ValueChanged<WorkspaceSeriesCardModel> onOpenDrawer,
  ValueChanged<WorkspaceSeriesCardModel>? onRetryUnavailable,
}) {
  switch (item.action.kind) {
    case SeriesPlaybackActionKind.openDrawer:
      onOpenDrawer(item);
    case SeriesPlaybackActionKind.play:
      onPlaySeries(item);
    case SeriesPlaybackActionKind.unavailable:
      unawaited(
        showWorkspaceUnavailableDialog(
          context,
          item: item,
          onOpenDrawer: onOpenDrawer,
          onRetry: onRetryUnavailable,
        ),
      );
  }
}

String describePlaybackUnavailableReason(PlaybackUnavailableReason? reason) =>
    switch (reason) {
      PlaybackUnavailableReason.missingEpisode => '缺少可播放的剧集文件或剧集序号不连续。',
      PlaybackUnavailableReason.noPlayableSource => '当前剧集的所有片源均已离线、被禁用或不可用。',
      PlaybackUnavailableReason.ambiguousEpisode => '检测到重复或存在歧义的剧集编号，请先确认剧集归属。',
      null => '当前暂时没有可用的播放来源。',
    };

Future<void> showWorkspaceUnavailableDialog(
  BuildContext context, {
  required WorkspaceSeriesCardModel item,
  required ValueChanged<WorkspaceSeriesCardModel> onOpenDrawer,
  ValueChanged<WorkspaceSeriesCardModel>? onRetry,
}) {
  final tokens = VelaAppearanceScope.of(context);
  final reasonText = describePlaybackUnavailableReason(item.action.reason);
  return showControlCenterDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      backgroundColor: tokens.surfaceColor,
      shape: RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.dialogRadius,
        side: BorderSide(color: tokens.hairlineBorderColor),
      ),
      title: Text(
        '无法开始播放 · ${item.title}',
        style: const TextStyle(
          color: Colors.white,
          fontSize: VelaTypographyTokens.display,
          fontWeight: FontWeight.w700,
        ),
      ),
      content: Text(
        reasonText,
        style: const TextStyle(
          color: Colors.white70,
          fontSize: VelaTypographyTokens.body,
          height: 1.45,
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('关闭'),
        ),
        OutlinedButton(
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.white,
            side: BorderSide(color: tokens.hairlineBorderColor),
            shape: const RoundedRectangleBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
            ),
          ),
          onPressed: () {
            Navigator.of(dialogContext).pop();
            onOpenDrawer(item);
          },
          child: const Text('打开详情'),
        ),
        if (onRetry != null)
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: tokens.accentColor,
              foregroundColor: tokens.onAccentColor,
              shape: const RoundedRectangleBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
            ),
            onPressed: () {
              Navigator.of(dialogContext).pop();
              onRetry(item);
            },
            child: const Text('重试'),
          ),
      ],
    ),
  );
}

/// Anime library poster wall:
/// - Reuses [VelaPosterCard] with ZERO progress bar and ZERO current episode number.
/// - Automatically hides network protocol tabs (WebDAV / Emby / Jellyfin) when
///   [hasNetworkSources] is false.
/// - Left-click obeys the 6-state playback table; hover `⋯` or right-click opens
///   the right-side drawer.
class WorkspaceLibraryView extends StatefulWidget {
  const WorkspaceLibraryView({
    super.key,
    required this.items,
    required this.hasNetworkSources,
    required this.activeFilter,
    required this.onFilterChanged,
    required this.sort,
    required this.onSortChanged,
    required this.viewMode,
    required this.onViewModeChanged,
    required this.onPlaySeries,
    required this.onOpenDrawer,
    this.onRetryUnavailable,
    this.onImportTap,
    this.onPackageReview,
  });

  final List<WorkspaceSeriesCardModel> items;
  final bool hasNetworkSources;
  final WorkspaceSourceFilter activeFilter;
  final ValueChanged<WorkspaceSourceFilter> onFilterChanged;
  final WorkspaceLibrarySort sort;
  final ValueChanged<WorkspaceLibrarySort> onSortChanged;
  final WorkspaceLibraryViewMode viewMode;
  final ValueChanged<WorkspaceLibraryViewMode> onViewModeChanged;
  final ValueChanged<WorkspaceSeriesCardModel> onPlaySeries;
  final ValueChanged<WorkspaceSeriesCardModel> onOpenDrawer;
  final ValueChanged<WorkspaceSeriesCardModel>? onRetryUnavailable;
  final VoidCallback? onImportTap;
  final ValueChanged<WorkspaceSeriesCardModel>? onPackageReview;

  @override
  State<WorkspaceLibraryView> createState() => _WorkspaceLibraryViewState();
}

class _WorkspaceLibraryViewState extends State<WorkspaceLibraryView> {
  late final TextEditingController _search;
  String get _query => _search.text;

  @override
  void initState() {
    super.initState();
    final saved = PageStorage.maybeOf(context)?.readState(context,
        identifier: 'workspace-library-search');
    _search = TextEditingController(text: saved is String ? saved : '');
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }
  WorkspaceLibraryFilter _localFilter = WorkspaceLibraryFilter.all;
  WorkspaceLibraryItems? get _catalog {
    final items = widget.items;
    return items is WorkspaceLibraryItems ? items : null;
  }

  WorkspaceLibraryFilter get _filter => _catalog?.filter ?? _localFilter;

  List<WorkspaceSourceFilter> get _visibleFilters => widget.hasNetworkSources
      ? WorkspaceSourceFilter.values
      : const <WorkspaceSourceFilter>[
          WorkspaceSourceFilter.all,
          WorkspaceSourceFilter.local,
        ];

  List<WorkspaceSeriesCardModel> _filteredAndSorted() {
    final protocol = !widget.hasNetworkSources && widget.activeFilter.isNetwork
        ? null : widget.activeFilter.protocol;
    final filtered = widget.items.where((item) =>
        (protocol == null || item.protocols.contains(protocol)) &&
        _filter.accepts(item) && item.matchesQuery(_query)).toList();

    filtered.sort((a, b) {
      final order = switch (widget.sort) {
        WorkspaceLibrarySort.lastWatched => WorkspaceSeriesCardModel.compareActivity(a, b),
        WorkspaceLibrarySort.recentlyAdded => (b.addedAt ??
                DateTime.fromMillisecondsSinceEpoch(0))
            .compareTo(a.addedAt ?? DateTime.fromMillisecondsSinceEpoch(0)),
        WorkspaceLibrarySort.title => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
      };
      if (order != 0) return order;
      final byTitle = a.title.compareTo(b.title);
      return byTitle != 0 ? byTitle : a.canonicalId.compareTo(b.canonicalId);
    });
    return filtered;
  }

  Future<void> _triggerPackageReview(
    BuildContext context,
    List<WorkspaceSeriesCardModel> items,
    ValueChanged<WorkspaceSeriesCardModel> onPackageReview,
    VelaVisualTokens tokens,
  ) async {
    if (items.length == 1) {
      onPackageReview(items.first);
      return;
    }
    final picked = await showDialog<WorkspaceSeriesCardModel>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: tokens.surfaceColor,
        title: const Text(
          '选择要整理资源包的番剧',
          style: TextStyle(color: Colors.white, fontSize: VelaTypographyTokens.title),
        ),
        content: SizedBox(
          width: 360,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: items.length,
            itemBuilder: (_, index) {
              final item = items[index];
              return ListTile(
                key: ValueKey<String>(
                  'workspace-library-package-pick-${item.canonicalId}',
                ),
                title: Text(item.title, style: const TextStyle(color: Colors.white)),
                onTap: () => Navigator.of(dialogContext).pop(item),
              );
            },
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (picked != null) onPackageReview(picked);
  }

  int _columnsForWidth(double width) {
    if (width >= 1860) return 7;
    if (width >= 1560) return 6;
    if (width >= 960) return 5;
    if (width >= 680) return 4;
    return 3;
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final activeFilter = widget.activeFilter;
    final onFilterChanged = widget.onFilterChanged;
    final sort = widget.sort;
    final onSortChanged = widget.onSortChanged;
    final viewMode = widget.viewMode;
    final onViewModeChanged = widget.onViewModeChanged;
    final onPlaySeries = widget.onPlaySeries;
    final onOpenDrawer = widget.onOpenDrawer;
    final onRetryUnavailable = widget.onRetryUnavailable;
    final onImportTap = widget.onImportTap;
    final onPackageReview = widget.onPackageReview;
    final catalog = _catalog;
    final visibleFilters = _visibleFilters;
    final effectiveFilter = visibleFilters.contains(activeFilter)
        ? activeFilter
        : WorkspaceSourceFilter.all;
    final filteredItems = _filteredAndSorted();

    return ColoredBox(
      color: tokens.stageMaskColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(28, 20, 28, 14),
            child: LayoutBuilder(
              builder: (context, constraints) => Wrap(
                spacing: 16,
                runSpacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.spaceBetween,
                children: <Widget>[
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(Icons.video_library_outlined, size: 20, color: tokens.accentColor),
                      const SizedBox(width: 8),
                      const Text(
                        '番剧库',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: VelaTypographyTokens.display,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        filteredItems.length == widget.items.length
                            ? '${widget.items.length} 部'
                            : '${filteredItems.length} / ${widget.items.length}',
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: VelaTypographyTokens.title,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                  SizedBox(
                    width: math.min(constraints.maxWidth, constraints.maxWidth >= 1150 ? 450 : 350),
                    child: Row(children: [
                      Expanded(child: TextField(
                        controller: _search,
                        onChanged: (query) {
                          PageStorage.maybeOf(context)?.writeState(context, query,
                              identifier: 'workspace-library-search');
                          setState(() {});
                        },
                        style: const TextStyle(color: Colors.white, fontSize: VelaTypographyTokens.body),
                        decoration: InputDecoration(
                          hintText: '搜索番剧、原名或别名',
                          hintStyle: const TextStyle(color: Colors.white54),
                          isDense: true, filled: true, fillColor: tokens.insetSurfaceColor,
                          prefixIcon: const Icon(Icons.search, size: 18, color: Colors.white60),
                          border: const OutlineInputBorder(
                            borderRadius: VelaVisualTokensFlutterX.controlRadius,
                            borderSide: BorderSide.none,
                          ),
                        ),
                      )),
                      const SizedBox(width: 12),
                      SizedBox(width: 132, child: ControlCenterDropdown<WorkspaceLibraryFilter>(
                        label: '筛选番剧', value: _filter,
                        items: [
                          for (final f in WorkspaceLibraryFilter.values)
                            if (f == _filter || f == WorkspaceLibraryFilter.all ||
                                f == WorkspaceLibraryFilter.hideSpecialOnly ||
                                f == WorkspaceLibraryFilter.unmatchedOnly ||
                                f == WorkspaceLibraryFilter.noCoverOnly || widget.items.any(f.accepts))
                              ControlCenterOption(f, f.label),
                        ],
                        onChanged: (filter) {
                          if (catalog != null) {
                            catalog.onFilter(filter);
                          } else {
                            setState(() => _localFilter = filter);
                          }
                        },
                      )),
                    ]),
                  ),
                  if (widget.hasNetworkSources) Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      for (final filter in visibleFilters)
                        _FilterTabChip(
                          key: ValueKey<String>(
                            'workspace-library-filter-${filter.name}',
                          ),
                          label: filter.label,
                          selected: filter == effectiveFilter,
                          accentColor: tokens.accentColor,
                          onTap: () => onFilterChanged(filter),
                        ),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      SizedBox(
                        width: 126,
                        child: ControlCenterDropdown<WorkspaceLibrarySort>(
                          value: sort,
                          items: <ControlCenterOption<WorkspaceLibrarySort>>[
                            for (final s in WorkspaceLibrarySort.values)
                              ControlCenterOption(s, s.label),
                          ],
                          onChanged: onSortChanged,
                          label: '排序方式',
                        ),
                      ),
                      if (onPackageReview != null) ...<Widget>[
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          key: const ValueKey<String>(
                            'workspace-library-package-review',
                          ),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.white,
                            side: BorderSide(color: tokens.hairlineBorderColor),
                            minimumSize: const Size(0, 36),
                            shape: const RoundedRectangleBorder(
                              borderRadius:
                                  VelaVisualTokensFlutterX.controlRadius,
                            ),
                          ),
                          onPressed: filteredItems.isEmpty
                              ? null
                              : () => _triggerPackageReview(
                                  context,
                                  filteredItems,
                                  onPackageReview,
                                  tokens,
                                ),
                          icon: const Icon(
                            Icons.inventory_2_outlined,
                            size: 16,
                          ),
                          label: const Text('整理资源包'),
                        ),
                      ],
                      const SizedBox(width: 8),
                      _ViewModeToggle(
                        viewMode: viewMode,
                        onChanged: onViewModeChanged,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

          if (catalog != null && catalog.showWarning)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 28),
              child: Row(children: [
                const Expanded(child: Text('多部番剧匹配到了同一作品，封面或标题可能有误。',
                  style: TextStyle(color: Colors.white70, fontSize: VelaTypographyTokens.body))),
                TextButton(onPressed: () => confirmWorkspaceReset(context, catalog.reset), child: const Text('重置自动匹配')),
                IconButton(tooltip: '关闭提示', onPressed: catalog.dismiss,
                    icon: const Icon(Icons.close, size: 16, color: Colors.white60)),
              ]),
            ),
          Expanded(
            child: filteredItems.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        const Icon(
                          Icons.movie_filter_outlined,
                          size: 36,
                          color: Colors.white24,
                        ),
                        const SizedBox(height: 10),
                        const Text(
                          '当前筛选下暂无番剧',
                          style: TextStyle(
                            color: Colors.white60,
                            fontSize: VelaTypographyTokens.body,
                          ),
                        ),
                        if (onImportTap != null) ...<Widget>[
                          const SizedBox(height: 12),
                          OutlinedButton(
                            onPressed: onImportTap,
                            child: const Text('导入媒体或扫描片源'),
                          ),
                        ],
                      ],
                    ),
                  )
                : viewMode == WorkspaceLibraryViewMode.grid
                ? LayoutBuilder(
                    builder: (context, constraints) {
                      final cols = _columnsForWidth(constraints.maxWidth);
                      final width = (constraints.maxWidth - 56 - 14 * (cols - 1)) / cols;
                      final text = MediaQuery.textScalerOf(context);
                      final footer = 24 + (text.scale(13) + text.scale(11.5)) * 1.5;
                      return GridView.builder(
                        key: const PageStorageKey("library-grid"),
                        padding: const EdgeInsets.fromLTRB(28, 4, 28, 32),
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: cols,
                          crossAxisSpacing: 14,
                          mainAxisSpacing: 16,
                          // The footer doesn't shrink in proportion to the poster.
                          mainAxisExtent: width / .72 + footer,
                        ),
                        itemCount: filteredItems.length,
                        itemBuilder: (context, index) {
                          final item = filteredItems[index];
                          catalog?.markVisible([item.canonicalId]);
                          return VelaPosterCard(
                            key: ValueKey<String>(
                              'workspace-library-poster-${item.canonicalId}',
                            ),
                            title: item.title,
                            // Library strict rule: ONLY title + `共 X 集` (or movie year/duration).
                            // NEVER progress bar, NEVER current episode number!
                            subtitle: item.librarySubtitle,
                            posterFile: item.posterFile,
                            remoteCoverUrl: item.remoteCoverUrl,
                            persistentBadgeText: item.isOnlineOnly ? '在线' : null,
                            fallbackThumbnailFile: item.fallbackThumbnailFile,
                            gradientPlaceholder: item.gradientPlaceholder,
                            progress: null,
                            onTap: () => handleWorkspaceSeriesTap(
                              context,
                              item: item,
                              onPlaySeries: onPlaySeries,
                              onOpenDrawer: onOpenDrawer,
                              onRetryUnavailable: onRetryUnavailable,
                            ),
                            onMorePressed: () => onOpenDrawer(item),
                            onSecondaryTapUp: (_) => onOpenDrawer(item),
                          );
                        },
                      );
                    },
                  )
                : ListView.separated(
                    key: const PageStorageKey("library-list"),
                    padding: const EdgeInsets.fromLTRB(28, 4, 28, 32),
                    itemCount: filteredItems.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, index) {
                      final item = filteredItems[index];
                      catalog?.markVisible([item.canonicalId]);
                      return _LibraryListRow(
                        key: ValueKey<String>(
                          'workspace-library-row-${item.canonicalId}',
                        ),
                        item: item,
                        onTap: () => handleWorkspaceSeriesTap(
                          context,
                          item: item,
                          onPlaySeries: onPlaySeries,
                          onOpenDrawer: onOpenDrawer,
                          onRetryUnavailable: onRetryUnavailable,
                        ),
                        onOpenDrawer: () => onOpenDrawer(item),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _FilterTabChip extends StatelessWidget {
  const _FilterTabChip({
    super.key,
    required this.label,
    required this.selected,
    required this.accentColor,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Color accentColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: selected ? accentColor : Colors.transparent,
                width: 2,
              ),
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? Colors.white : Colors.white60,
              fontSize: VelaTypographyTokens.body,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

class _ViewModeToggle extends StatelessWidget {
  const _ViewModeToggle({
    required this.viewMode,
    required this.onChanged,
  });

  final WorkspaceLibraryViewMode viewMode;
  final ValueChanged<WorkspaceLibraryViewMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _ModeButton(
            tooltip: '海报墙',
            icon: Icons.grid_view_rounded,
            active: viewMode == WorkspaceLibraryViewMode.grid,
            tokens: tokens,
            onTap: () => onChanged(WorkspaceLibraryViewMode.grid),
          ),
          _ModeButton(
            tooltip: '列表',
            icon: Icons.view_list_rounded,
            active: viewMode == WorkspaceLibraryViewMode.list,
            tokens: tokens,
            onTap: () => onChanged(WorkspaceLibraryViewMode.list),
          ),
        ],
      ),
    );
  }
}

class _ModeButton extends StatelessWidget {
  const _ModeButton({
    required this.tooltip,
    required this.icon,
    required this.active,
    required this.tokens,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final bool active;
  final VelaVisualTokens tokens;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          width: 34,
          height: 36,
          decoration: BoxDecoration(
            color: active
                ? tokens.accentColor.withValues(alpha: 0.22)
                : Colors.transparent,
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
          ),
          alignment: Alignment.center,
          child: Icon(
            icon,
            size: 16,
            color: active ? tokens.accentColor : Colors.white60,
          ),
        ),
      ),
    );
  }
}

class _LibraryListRow extends StatelessWidget {
  const _LibraryListRow({
    super.key,
    required this.item,
    required this.onTap,
    required this.onOpenDrawer,
  });

  final WorkspaceSeriesCardModel item;
  final VoidCallback onTap;
  final VoidCallback onOpenDrawer;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        onSecondaryTapUp: (_) => onOpenDrawer(),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: tokens.surfaceColor,
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: Row(
            children: <Widget>[
              ClipRRect(
                borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                child: SizedBox(
                  width: 42,
                  height: 58,
                  child: item.posterFile != null
                      ? Image.file(
                          item.posterFile!,
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                        )
                      : (item.remoteCoverUrl?.trim().isNotEmpty == true
                            ? Image.network(
                                item.remoteCoverUrl!.trim(),
                                fit: BoxFit.cover,
                                gaplessPlayback: true,
                                filterQuality: FilterQuality.medium,
                                errorBuilder: (_, _, _) => DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: tokens.insetSurfaceColor,
                                  ),
                                  child: const Icon(
                                    Icons.movie_outlined,
                                    size: 18,
                                    color: Colors.white24,
                                  ),
                                ),
                              )
                            : DecoratedBox(
                                decoration: BoxDecoration(
                                  color: tokens.insetSurfaceColor,
                                ),
                                child: const Icon(
                                  Icons.movie_outlined,
                                  size: 18,
                                  color: Colors.white24,
                                ),
                              )),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            item.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: VelaTypographyTokens.title,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (item.isOnlineOnly) ...<Widget>[
                          const SizedBox(width: 6),
                          DecoratedBox(
                            decoration: BoxDecoration(
                              color: const Color(0x20FFFFFF),
                              borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                            ),
                            child: const Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 1.5,
                              ),
                              child: Text(
                                '在线',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      item.librarySubtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white60,
                        fontSize: VelaTypographyTokens.label,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              for (final proto in item.protocols.take(math.min(3, item.protocols.length)))
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: const Color(0x14FFFFFF),
                      borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                      border: Border.all(color: const Color(0x24FFFFFF)),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 3,
                      ),
                      child: Text(
                        proto.shortLabel,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: VelaTypographyTokens.caption,
                        ),
                      ),
                    ),
                  ),
                ),
              IconButton(
                tooltip: '打开详情',
                icon: const Icon(
                  Icons.more_horiz_rounded,
                  color: Colors.white70,
                  size: 18,
                ),
                onPressed: onOpenDrawer,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
