import 'dart:async';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import '../motion/vela_spring_motion.dart';
import '../control_center/control_center_widgets.dart';
import '../vela_poster_card.dart';
import '../vela_micro_widgets.dart' show VelaFocusableButton;
import 'workspace_models.dart';
import 'library_projection_delta.dart';
import 'library_viewport_anchor.dart';
import 'workspace_sources/source_status.dart' show ProtocolTag;
import 'stream_cover_image.dart';

Future<void> confirmWorkspaceReset(BuildContext context, Future<void> Function() reset) async {
  final tokens = VelaAppearanceScope.of(context);
  final proceed = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
    backgroundColor: tokens.surfaceColor,
    title: Text('重置自动匹配？', style: controlCenterSettingLabel.copyWith(color: tokens.textPrimaryColor)),
    content: Text('将清除自动匹配结果并重新获取番剧信息与封面。手动绑定和观看进度会保留。',
        style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor)),
    actions: [
      TextButton(style: tokens.workspaceActionStyle, onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
      TextButton(style: tokens.workspaceActionStyle, onPressed: () => Navigator.pop(ctx, true), child: const Text('重新匹配')),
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
        style: TextStyle(
          color: tokens.textPrimaryColor,
          fontSize: VelaTypographyTokens.display,
          fontWeight: FontWeight.w700,
        ),
      ),
      content: Text(
        reasonText,
        style: TextStyle(
          color: tokens.textSecondaryColor,
          fontSize: VelaTypographyTokens.body,
          height: 1.45,
        ),
      ),
      actions: <Widget>[
        TextButton(
          style: tokens.workspaceActionStyle,
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('关闭'),
        ),
        OutlinedButton(
          style: OutlinedButton.styleFrom(
            foregroundColor: tokens.textPrimaryColor,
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
              backgroundColor: tokens.actionAccentColor,
              foregroundColor: tokens.onActionAccentColor,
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
    super.key, required this.items, required this.hasNetworkSources,
    required this.activeFilter, required this.onFilterChanged,
    required this.sort, required this.onSortChanged,
    required this.viewMode, required this.onViewModeChanged,
    required this.onPlaySeries, required this.onOpenDrawer,
    this.onRetryUnavailable, this.onImportTap, this.onPackageReview,
    this.catalogBinding,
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
  final LibrarySnapshotReader? catalogBinding;

  @override
  State<WorkspaceLibraryView> createState() => _WorkspaceLibraryViewState();
}

/// Keeps order and search tokens separate from the current artwork snapshots.
final class WorkspaceLibraryIndex {
  final _tokens = <String, List<String>>{};
  var _previous = <String, WorkspaceSeriesCardModel>{};
  var _order = <String>[], _visible = <String>[];
  (WorkspaceLibrarySort, MediaSourceProtocol?, WorkspaceLibraryFilter, String)? _key;
  @visibleForTesting
  int sorts = 0;

  List<WorkspaceSeriesCardModel> project(List<WorkspaceSeriesCardModel> items, WorkspaceLibrarySort sort,
      MediaSourceProtocol? protocol, WorkspaceLibraryFilter filter, String query) {
    final needle = query.trim().toLowerCase();
    final key = (sort, protocol, filter, needle);
    var reorder = _key?.$1 != sort || _previous.length != items.length;
    var refilter = _key != key;
    final current = <String, WorkspaceSeriesCardModel>{};
    for (final item in items) {
      final id = item.canonicalId, old = _previous[id];
      current[id] = item;
      if (identical(old, item)) continue;
      if (old == null || old.title != item.title || old.lastWatchedAt != item.lastWatchedAt ||
          old.addedAt != item.addedAt) { reorder = true; }
      if (old == null || old.title != item.title || old.originalTitle != item.originalTitle ||
          !listEquals(old.alternateTitles, item.alternateTitles)) {
        _tokens[id] = [for (final title in item.searchTitles) title.toLowerCase()];
        refilter = true;
      }
      if (old == null || filter.accepts(old) != filter.accepts(item) ||
          !setEquals(old.protocols, item.protocols)) { refilter = true; }
    }
    if (reorder) {
      _tokens.removeWhere((id, _) => !current.containsKey(id));
      sorts++;
      _order = current.keys.toList()..sort((x, y) =>
          current[x]!.compareLibrary(current[y]!, sort, _tokens[x]!.first, _tokens[y]!.first));
    }
    if (refilter || reorder) {
      _visible = _order.where((id) {
        final item = current[id]!;
        return (protocol == null || item.protocols.contains(protocol)) && filter.accepts(item) &&
            (needle.isEmpty || _tokens[id]!.any((title) => title.contains(needle)));
      }).toList();
    }
    _key = key;
    _previous = current;
    return [for (final id in _visible) current[id]!];
  }
}

// A secondary gesture opens local details on up. Keep the editor as the
// drawer's opener only for the exact down that hit a current local card.
class _DrawerPress extends Action<EditableTextTapOutsideIntent> {
  _DrawerPress() {
    editor.addListener(() {
      if (!editor.hasPrimaryFocus) _pointer = null;
      if (editor.hasPrimaryFocus) returning = false;
    });
  }
  final editor = FocusNode();
  bool returning = false;
  PointerEvent? _hit;
  int? _pointer;

  @override
  Object? invoke(EditableTextTapOutsideIntent intent) {
    final event = intent.pointerDownEvent;
    if (!identical(_hit, event.original ?? event)) return callingAction?.invoke(intent);
    _hit = null;
    _pointer = event.pointer;
    return null;
  }

  void opened() {
    returning = _pointer != null && editor.hasPrimaryFocus;
    _pointer = null;
  }

  // Up reaches the listener before the recognizer. Cancelled, dragged or
  // retired cards never call opened(), so finish the outside tap instead.
  void _end(PointerEvent event) {
    if (_pointer != event.pointer) return;
    scheduleMicrotask(() {
      if (_pointer != event.pointer) return;
      _pointer = null;
      if (editor.hasPrimaryFocus) editor.unfocus();
    });
  }

  Widget listen(Widget child, bool Function() valid) => Listener(
    onPointerDown: (event) {
      if (!editor.hasPrimaryFocus || event.kind != PointerDeviceKind.mouse) return;
      if (event.buttons != kSecondaryMouseButton || !valid()) return;
      _hit = event.original ?? event;
      scheduleMicrotask(() => _hit = null);
    },
    onPointerCancel: _end, onPointerUp: _end, child: child,
  );
}

class _WorkspaceLibraryViewState extends State<WorkspaceLibraryView> {
  final _drawerPress = _DrawerPress();
  final _viewport = LibraryViewport();
  late final TextEditingController _search;
  final _projection = LibraryProjectionDelta(WorkspaceLibraryIndex().project);
  (Object, Object, int)? _binding;
  bool _current(WorkspaceSeriesCardModel item) {
    if (!mounted) return false;
    final live = widget.catalogBinding?.call();
    return _binding == live?.$1 && _projection.stillPublished(item, live?.$2 ?? widget.items);
  }

  @override
  void initState() {
    super.initState();
    final saved = PageStorage.maybeOf(context)?.readState(context,
        identifier: 'workspace-library-search');
    _search = TextEditingController(text: saved is String ? saved : '');
  }

  @override
  void dispose() {
    _drawerPress.editor.dispose();
    _viewport.dispose();
    _projection.dispose();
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
      : const [WorkspaceSourceFilter.all, WorkspaceSourceFilter.local];

  Future<void> _triggerPackageReview(BuildContext context, List<WorkspaceSeriesCardModel> items,
      ValueChanged<WorkspaceSeriesCardModel> onPackageReview, VelaVisualTokens tokens) async {
    if (!identical(items, _projection.rows)) return;
    if (items.length == 1) {
      if (_current(items.first)) onPackageReview(items.first);
      return;
    }
    final layout = _projection.layout;
    final picked = await showDialog<WorkspaceSeriesCardModel>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: tokens.surfaceColor,
        title: Text('选择要整理资源包的番剧',
            style: TextStyle(color: tokens.textPrimaryColor, fontSize: VelaTypographyTokens.title)),
        content: SizedBox(
          width: 360,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: items.length,
            itemBuilder: (_, index) {
              final item = items[index];
              return ListTile(
                key: ValueKey('workspace-library-package-pick-${item.canonicalId}'),
                title: Text(item.title, style: TextStyle(color: tokens.textPrimaryColor)),
                onTap: () => Navigator.of(dialogContext).pop(item),
              );
            },
          ),
        ),
        actions: <Widget>[
          TextButton(style: tokens.workspaceActionStyle,
              onPressed: () => Navigator.of(dialogContext).pop(), child: const Text('取消')),
        ],
      ),
    );
    if (picked == null || !_current(picked)) return;
    final slot = _projection.positionOf(picked.canonicalId);
    if (slot != null && _projection.isCurrent(layout, slot, picked)) widget.onPackageReview?.call(picked);
  }

  Widget _buildCard(BuildContext context, int index, WorkspaceSeriesCardModel item, bool Function() current) {
    final tokens = VelaAppearanceScope.of(context);
    const posterRatio = 2 / 3;
    bool valid() => current() && _current(item);
    final list = widget.viewMode == WorkspaceLibraryViewMode.list;
    final subject = item.discoverySubject;
    final workKey = subject == null ? item.canonicalId : StreamCoverImage.workKeyFor(subject);
    final thumbnail = GlobalKey();
    void capture() {
      final source = thumbnail.currentContext;
      if (source == null || !source.mounted) return;
      final cacheWidth = canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(source));
      final file = item.posterFile, fallback = item.fallbackThumbnailFile;
      StreamCoverImage.captureSource(
        source,
        workKey: workKey,
        url: item.remoteCoverUrl,
        cacheWidth: cacheWidth,
        borderRadius: list ? VelaVisualTokensFlutterX.badgeRadius : VelaVisualTokensFlutterX.cardRadius,
        imageProvider: file == null ? null : canonicalPosterFileProvider(FileImage(file), cacheWidth),
        fallback: fallback == null ? null : canonicalPosterFileProvider(FileImage(fallback), cacheWidth),
      );
    }

    void openDrawer(WorkspaceSeriesCardModel item, {bool captured = false}) {
      if (!valid()) return;
      _drawerPress.opened();
      _viewport.remember(_projection, index, context);
      if (!captured) capture();
      widget.onOpenDrawer(item);
    }
    void tap() {
      if (!valid()) return;
      _viewport.remember(_projection, index, context);
      handleWorkspaceSeriesTap(
        context,
        item: item,
        onPlaySeries: (item) {
          if (list) capture();
          widget.onPlaySeries(item);
        },
        onOpenDrawer: list ? openDrawer : (item) { if (valid()) widget.onOpenDrawer(item); },
        onRetryUnavailable: widget.onRetryUnavailable == null ? null : (item) {
          if (valid()) widget.onRetryUnavailable?.call(item);
        },
      );
    }
    final card = list
        ? _LibraryListRow(
            key: ValueKey('workspace-library-row-${item.canonicalId}'),
            thumbnail: thumbnail,
            item: item,
            onTap: tap,
            onOpenDrawer: () => openDrawer(item),
          )
        : Stack(fit: StackFit.expand, clipBehavior: Clip.none, children: [
          // The shadow follows just the artwork. Its box excludes the caption
          // from the flight without depending on the shared card's internals.
          Positioned(top: 0, left: 0, right: 0, child: AspectRatio(
            key: thumbnail,
            aspectRatio: posterRatio,
            child: DecoratedBox(decoration: BoxDecoration(
              borderRadius: VelaVisualTokensFlutterX.cardRadius,
              boxShadow: tokens.cardDropShadows,
            )),
          )),
          VelaPosterCard(
            key: ValueKey('workspace-library-poster-${item.canonicalId}'),
            workKey: workKey,
            posterAspectRatio: posterRatio,
            title: item.title,
            subtitle: item.librarySubtitle,
            posterFile: item.posterFile,
            remoteCoverUrl: item.remoteCoverUrl,
            persistentBadgeText: item.isOnlineOnly ? '在线' : null,
            fallbackThumbnailFile: item.fallbackThumbnailFile,
            gradientPlaceholder: item.gradientPlaceholder,
            onTap: tap,
            onMorePressed: () => openDrawer(item),
            onSecondaryTapUp: (_) => openDrawer(item, captured: true),
          ),
        ]);
    final target = subject == null ? _drawerPress.listen(card, valid) : card;
    if (index >= VelaFirstScreenStagger.maxAnimatedIndex) return target;
    return VelaFirstScreenStagger(index: index, itemKey: item.canonicalId, child: target);
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final viewMode = widget.viewMode;
    final onImportTap = widget.onImportTap;
    final onPackageReview = widget.onPackageReview;
    final catalog = _catalog;
    final visibleFilters = _visibleFilters;
    final effectiveFilter = visibleFilters.contains(widget.activeFilter)
        ? widget.activeFilter
        : WorkspaceSourceFilter.all;
    final binding = widget.catalogBinding?.call().$1;
    final same = binding != null && _binding == binding;
    if (_binding != binding) _projection.rebind(WorkspaceLibraryIndex().project);
    _binding = binding;
    final filteredItems = _projection.projectSnapshot(widget.items, widget.sort,
        effectiveFilter.protocol, _filter, _search.text, sameCatalog: same && catalog != null);
    if (filteredItems.isEmpty || !same) _viewport.reset();

    Widget buildItem(BuildContext context, int index) {
      _catalog?.markVisible([_projection.rows[index].canonicalId]);
      return LibraryViewportCell(projection: _projection, slot: index, renderKey: (tokens, viewMode),
          builder: (context, item, current) => _buildCard(context, index, item, current));
    }

    return ColoredBox(
      color: tokens.canvasColor.withValues(alpha: 0),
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
                      Text('番剧库', style: TextStyle(color: tokens.textPrimaryColor,
                          fontSize: VelaTypographyTokens.display, fontWeight: FontWeight.w700)),
                      const SizedBox(width: 10),
                      Text(
                        filteredItems.length == widget.items.length
                            ? '${widget.items.length} 部'
                            : '${filteredItems.length} / ${widget.items.length}',
                        style: TextStyle(color: tokens.textMutedColor,
                            fontSize: VelaTypographyTokens.title, fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                  SizedBox(
                    height: 36,
                    width: math.min(constraints.maxWidth, constraints.maxWidth >= 1150 ? 450 : 350),
                    child: Row(children: [
                      Expanded(child: Actions(
                        actions: {EditableTextTapOutsideIntent: _drawerPress},
                        child: ListenableBuilder(listenable: _drawerPress.editor, builder: (_, _) => TextField(
                          focusNode: _drawerPress.editor,
                          selectAllOnFocus: _drawerPress.returning ? false : null,
                          controller: _search,
                          textAlignVertical: TextAlignVertical.center,
                          onChanged: (query) {
                            PageStorage.maybeOf(context)?.writeState(context, query,
                                identifier: 'workspace-library-search');
                            setState(() {});
                          },
                          style: TextStyle(color: tokens.textPrimaryColor, fontSize: VelaTypographyTokens.body),
                          decoration: InputDecoration(
                            hintText: '搜索番剧、原名或别名',
                            hintStyle: TextStyle(color: tokens.textMutedColor),
                            isDense: true, filled: true, fillColor: tokens.insetSurfaceColor,
                            contentPadding: EdgeInsets.zero,
                            prefixIcon: Icon(Icons.search, size: 18, color: tokens.textSecondaryColor),
                            border: const OutlineInputBorder(
                              borderRadius: VelaVisualTokensFlutterX.controlRadius,
                              borderSide: BorderSide.none,
                            ),
                          ),
                      )))),
                      const SizedBox(width: 12),
                      SizedBox(width: 132, child: WorkspaceOptionMenu<WorkspaceLibraryFilter>(
                        label: '筛选番剧', value: _filter,
                        items: [
                          for (final f in WorkspaceLibraryFilter.values)
                            if (f == _filter || f == WorkspaceLibraryFilter.all ||
                                f == WorkspaceLibraryFilter.hideSpecialOnly ||
                                f == WorkspaceLibraryFilter.unmatchedOnly ||
                                f == WorkspaceLibraryFilter.noCoverOnly || _projection.offers(f))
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
                        Semantics(selected: filter == effectiveFilter, child: TextButton(
                          key: ValueKey('workspace-library-filter-${filter.name}'),
                          onPressed: () => widget.onFilterChanged(filter),
                          style: TextButton.styleFrom(
                            foregroundColor: filter == effectiveFilter
                                ? tokens.accentTextColor : tokens.textSecondaryColor,
                            backgroundColor: filter == effectiveFilter
                                ? tokens.controlActiveFillColor : tokens.controlFillColor,
                            shape: const RoundedRectangleBorder(
                              borderRadius: VelaVisualTokensFlutterX.controlRadius,
                            ),
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            minimumSize: const Size(0, 36),
                            fixedSize: const Size.fromHeight(36),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          child: Text(filter.label),
                        )),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      SizedBox(
                        width: 126,
                        child: WorkspaceOptionMenu<WorkspaceLibrarySort>(
                          value: widget.sort,
                          items: <ControlCenterOption<WorkspaceLibrarySort>>[
                            for (final s in WorkspaceLibrarySort.values)
                              ControlCenterOption(s, s.label),
                          ],
                          onChanged: widget.onSortChanged,
                          label: '排序方式',
                        ),
                      ),
                      if (onPackageReview != null) ...<Widget>[
                        const SizedBox(width: 8),
                        OutlinedButton.icon(
                          key: const ValueKey<String>('workspace-library-package-review'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: tokens.textPrimaryColor,
                            side: BorderSide(color: tokens.hairlineBorderColor),
                            minimumSize: const Size(0, 36),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            fixedSize: const Size.fromHeight(36),
                            shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
                          ),
                          onPressed: filteredItems.isEmpty
                              ? null
                              : () => _triggerPackageReview(context, filteredItems, onPackageReview, tokens),
                          icon: const Icon(Icons.inventory_2_outlined, size: 16),
                          label: const Text('整理资源包'),
                        ),
                      ],
                      const SizedBox(width: 8),
                      _ViewModeToggle(viewMode: viewMode, onChanged: widget.onViewModeChanged),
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
                Expanded(child: Text('多部番剧匹配到了同一作品，封面或标题可能有误。',
                  style: TextStyle(color: tokens.textSecondaryColor, fontSize: VelaTypographyTokens.body))),
                TextButton(
                  style: tokens.workspaceActionStyle,
                  onPressed: () => confirmWorkspaceReset(context, catalog.reset),
                  child: const Text('重置自动匹配'),
                ),
                IconButton(tooltip: '关闭提示', onPressed: catalog.dismiss,
                    icon: Icon(Icons.close, size: 16, color: tokens.textSecondaryColor)),
              ]),
            ),
          Expanded(
            child: filteredItems.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(Icons.movie_filter_outlined, size: 36, color: tokens.iconMutedColor),
                        const SizedBox(height: 10),
                        Text('当前筛选下暂无番剧',
                            style: TextStyle(color: tokens.textSecondaryColor, fontSize: VelaTypographyTokens.body)),
                        if (onImportTap != null) ...<Widget>[
                          const SizedBox(height: 12),
                          OutlinedButton(
                            style: tokens.workspaceActionStyle,
                            onPressed: onImportTap,
                            child: const Text('导入媒体或扫描片源', maxLines: 1, overflow: TextOverflow.ellipsis),
                          ),
                        ],
                      ],
                    ),
                  )
                : _viewport.wall(viewMode, _projection, buildItem),
          ),
        ],
      ),
    );
  }
}

class WorkspaceOptionMenu<T> extends StatelessWidget {
  const WorkspaceOptionMenu({
    super.key, this.value, required this.label, required this.items, required this.onChanged,
  });

  final String label;
  final T? value;
  final List<ControlCenterOption<T>> items;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final selected = items.where((item) => item.value == value).firstOrNull;
    return MenuAnchor(
      clipBehavior: Clip.none,
      consumeOutsideTap: true,
      alignmentOffset: const Offset(0, 4),
      style: MenuStyle(
        elevation: const WidgetStatePropertyAll(0),
        backgroundColor: WidgetStatePropertyAll(tokens.canvasColor.withValues(alpha: 0)),
        padding: const WidgetStatePropertyAll(EdgeInsets.zero),
      ),
      menuChildren: [
        VelaAnchoredSpringPopover(
          alignment: Alignment.topLeft,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          child: Focus(autofocus: selected?.enabled != true, skipTraversal: true,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final item in items)
                  MenuItemButton(
                    autofocus: item.enabled && value != null && item.value == value,
                    style: MenuItemButton.styleFrom(
                      foregroundColor: item.value == value ? tokens.focusRingColor : tokens.textPrimaryColor,
                      minimumSize: const Size(126, 36),
                    ),
                    onPressed: item.enabled ? () => onChanged(item.value) : null,
                    child: Text(item.label),
                  ),
              ],
            ),
          ),
        ),
      ],
      builder: (_, controller, _) {
        void toggle() => controller.isOpen ? controller.close() : controller.open();
        if (selected == null) {
          return IconButton(
            tooltip: label, onPressed: toggle,
            icon: Icon(Icons.more_horiz_rounded, size: 16, color: tokens.iconSecondaryColor),
          );
        }
        return Semantics(
          label: label,
          child: OutlinedButton(
            onPressed: toggle,
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.textPrimaryColor,
              backgroundColor: tokens.cardSurfaceColor,
              side: BorderSide(color: tokens.hairlineBorderColor),
              shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              minimumSize: const Size(0, 36),
              fixedSize: const Size.fromHeight(36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Row(children: [
              Expanded(child: Text(selected.label, maxLines: 1, overflow: TextOverflow.ellipsis)),
              const Icon(Icons.arrow_drop_down_rounded, size: 18),
            ]),
          ),
        );
      },
    );
  }
}

class _ViewModeToggle extends StatelessWidget {
  const _ViewModeToggle({required this.viewMode, required this.onChanged});
  final WorkspaceLibraryViewMode viewMode;
  final ValueChanged<WorkspaceLibraryViewMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: tokens.cardSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        for (final mode in WorkspaceLibraryViewMode.values)
          IconButton(
            isSelected: viewMode == mode,
            tooltip: mode == WorkspaceLibraryViewMode.grid ? '海报墙' : '列表',
            onPressed: () => onChanged(mode),
            style: IconButton.styleFrom(
              foregroundColor: viewMode == mode ? tokens.accentTextColor : tokens.iconSecondaryColor,
              backgroundColor: viewMode == mode ? tokens.controlActiveFillColor : null,
              shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
              minimumSize: const Size.square(36),
              fixedSize: const Size.square(36),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            icon: Icon(mode == WorkspaceLibraryViewMode.grid ? Icons.grid_view_rounded : Icons.view_list_rounded, size: 16),
          ),
      ]),
    );
  }
}

class _LibraryListRow extends StatelessWidget {
  const _LibraryListRow({
    super.key, required this.thumbnail, required this.item, required this.onTap, required this.onOpenDrawer,
  });

  final GlobalKey thumbnail;
  final WorkspaceSeriesCardModel item;
  final VoidCallback onTap;
  final VoidCallback onOpenDrawer;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final cacheWidth = canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(context));
    final placeholder = ColoredBox(
      color: tokens.insetSurfaceColor,
      child: Icon(Icons.movie_outlined, size: 18, color: tokens.iconMutedColor),
    );
    final row = MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        onSecondaryTapUp: (_) => onOpenDrawer(),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: tokens.cardSurfaceColor,
            boxShadow: tokens.cardDropShadows,
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: Row(
            children: <Widget>[
              ClipRRect(
                key: thumbnail,
                borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                child: SizedBox(
                  width: 42,
                  height: 58,
                  child: item.posterFile != null
                      ? Image(
                          image: canonicalPosterFileProvider(FileImage(item.posterFile!), cacheWidth),
                          fit: BoxFit.cover,
                          filterQuality: FilterQuality.medium,
                          errorBuilder: (_, _, _) => placeholder,
                        )
                      : (item.remoteCoverUrl?.trim().isNotEmpty == true
                            ? StreamCoverImage(
                                url: item.remoteCoverUrl,
                                workKey: item.discoverySubject == null
                                    ? item.canonicalId
                                    : StreamCoverImage.workKeyFor(item.discoverySubject!),
                                cacheWidth: cacheWidth,
                                borderRadius: BorderRadius.zero,
                                alignment: Alignment.center,
                                placeholder: placeholder,
                              )
                            : placeholder),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(child: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: tokens.textPrimaryColor,
                                fontSize: VelaTypographyTokens.title, fontWeight: FontWeight.w600))),
                        if (item.isOnlineOnly) ...<Widget>[
                          const SizedBox(width: 6),
                          const ProtocolTag(label: '在线'),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(item.librarySubtitle, maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: tokens.textSecondaryColor, fontSize: VelaTypographyTokens.label)),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              for (final proto in item.protocols.take(3))
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ProtocolTag(label: proto.shortLabel),
                ),
              IconButton(tooltip: '打开详情', onPressed: onOpenDrawer,
                  icon: Icon(Icons.more_horiz_rounded, color: tokens.textSecondaryColor, size: 18)),
            ],
          ),
        ),
      ),
    );
    return VelaFocusableButton(onActivate: onTap, child: row);
  }
}
