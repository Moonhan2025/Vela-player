// Match the Material scroll behavior installed by the desktop app.
// ignore: deprecated_member_use
import 'package:flutter/material.dart' show ScrollbarTheme;
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/widgets.dart';

import '../motion/vela_smooth_wheel_scroll.dart';
import 'library_projection_delta.dart';
import 'workspace_models.dart';

/// Store the work and its measured vertical offset, never its old slot.
/// Use layout measurements from the active list/grid after a resize.
final class LibraryViewportAnchor {
  const LibraryViewportAnchor._(this._binding, this._id, this._offset);

  final Object _binding;
  final String _id;
  final double _offset;

  static LibraryViewportAnchor? capture(
    LibraryProjectionDelta projection, {
    required int slot,
    required double itemTopInViewport,
  }) {
    if (slot < 0 || slot >= projection.rows.length) return null;
    final id = projection.rows[slot].canonicalId;
    if (projection.positionOf(id) != slot) return null;
    return LibraryViewportAnchor._(projection.binding, id, itemTopInViewport);
  }

  /// A null result means use the normal PageStorage fallback, not a jump
  /// to the item now occupying the old index. Resolve at layout time.
  double? restore(
    LibraryProjectionDelta projection, {
    required double Function(int slot) itemTopInContent,
    required double maxScrollExtent,
  }) {
    if (!identical(_binding, projection.binding)) return null;
    final slot = projection.positionOf(_id);
    if (slot == null) return null;
    final offset = itemTopInContent(slot) - _offset;
    return offset.clamp(0.0, maxScrollExtent).toDouble();
  }
}

/// Use inside the existing lazy builder. A projected poster change on another
/// slot must not rebuild this cell. Resolve the action at activation time so
/// a delayed gesture cannot open a different title after a sort or rebind.
class LibraryViewportCell extends StatefulWidget {
  const LibraryViewportCell({
    super.key,
    required this.projection,
    required this.slot,
    required this.builder,
    this.renderKey,
  });

  final LibraryProjectionDelta projection;
  final int slot;

  /// Opt in only when all external rendering inputs are part of this key and
  /// callbacks consult the current state rather than captured widget fields.
  final Object? renderKey;
  final Widget Function(
    BuildContext context,
    WorkspaceSeriesCardModel item,
    bool Function() isCurrent,
  )
  builder;

  @override
  State<LibraryViewportCell> createState() => _LibraryViewportCellState();
}

class _LibraryViewportCellState extends State<LibraryViewportCell> {
  WorkspaceSeriesCardModel? _last;
  Object? _layout;
  Object? _renderKey;
  int? _slot;
  Widget? _cached;

  WorkspaceSeriesCardModel? get _item {
    final rows = widget.projection.rows;
    final slot = widget.slot;
    return slot < 0 || slot >= rows.length ? null : rows[slot];
  }

  @override
  void initState() {
    super.initState();
    widget.projection.addListener(_refresh);
  }

  @override
  void didUpdateWidget(LibraryViewportCell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.projection, widget.projection)) {
      oldWidget.projection.removeListener(_refresh);
      widget.projection.addListener(_refresh);
    }
  }

  @override
  void dispose() {
    widget.projection.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (!identical(_layout, widget.projection.layout) ||
        !identical(_last, _item)) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final projection = widget.projection;
    final slot = widget.slot;
    final layout = projection.layout;
    final item = _item;
    if (widget.renderKey != null &&
        _renderKey == widget.renderKey &&
        slot == _slot &&
        identical(layout, _layout) &&
        identical(item, _last) &&
        _cached != null) {
      return _cached!;
    }
    _renderKey = widget.renderKey;
    _layout = layout;
    _slot = slot;
    _last = item;
    if (item == null) return _cached = const SizedBox.shrink();
    return _cached = widget.builder(
      context,
      item,
      () =>
          mounted &&
          identical(projection, widget.projection) &&
          widget.slot == slot &&
          projection.isCurrent(layout, slot, item),
    );
  }
}

/// Owned by one mounted wall. PageStorage keeps its two existing pixel offsets.
/// A detail activation additionally pins the work to its former viewport offset
/// while that wall is retained. Scrolling or changing mode relinquishes the pin.
final class LibraryViewport {
  LibraryViewport() {
    _scroll.addListener(_release);
  }

  final _scroll = ScrollController();
  LibraryViewportAnchor? _anchor;
  WorkspaceLibraryViewMode? _mode;
  int _columns = 1;
  double _stride = 0;

  void _release() => _anchor = null;

  void reset() {
    _release();
    _mode = null;
  }

  void dispose() {
    _release();
    _scroll.dispose();
  }

  double _top(int index) => 4 + (index ~/ _columns) * _stride;

  void remember(
    LibraryProjectionDelta projection,
    int slot,
    BuildContext context,
  ) {
    _release();
    if (_scroll.positions.length != 1 ||
        _scroll.position.isScrollingNotifier.value) {
      return;
    }
    if (_mode == WorkspaceLibraryViewMode.list) {
      final box = context.findRenderObject();
      if (box is! RenderBox || !box.hasSize) return;
      final viewport = RenderAbstractViewport.maybeOf(box);
      if (viewport == null) return;
      _columns = 1;
      _stride = box.size.height + 8;
      // Large text or mixed fonts can yield variable-height rows.
      // In that case keep the original pixel offset instead of extrapolating.
      final measured = viewport.getOffsetToReveal(box, 0).offset;
      if ((measured - _top(slot)).abs() > .5) return;
    }
    _anchor = LibraryViewportAnchor.capture(
      projection,
      slot: slot,
      itemTopInViewport: _top(slot) - _scroll.offset,
    );
  }

  void _restore(LibraryProjectionDelta projection) {
    final anchor = _anchor;
    if (anchor == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!identical(anchor, _anchor) || _scroll.positions.length != 1) return;
      final position = _scroll.position;
      if (!position.hasContentDimensions ||
          position.isScrollingNotifier.value) {
        _release();
        return;
      }
      final target = anchor.restore(
        projection,
        itemTopInContent: _top,
        maxScrollExtent: position.maxScrollExtent,
      );
      if (target == null) {
        _release();
      } else if ((_scroll.offset - target).abs() > .1) {
        _release();
        _scroll.jumpTo(target);
      }
    });
  }

  int _columnsForWidth(double width) => switch (width) {
    >= 1560 => 6,
    >= 960 => 5,
    >= 680 => 4,
    _ => 3,
  };

  Widget wall(
    WorkspaceLibraryViewMode viewMode,
    LibraryProjectionDelta projection,
    IndexedWidgetBuilder buildItem,
  ) {
    if (_mode != viewMode) _release();
    _mode = viewMode;
    if (viewMode == WorkspaceLibraryViewMode.list) _restore(projection);
    const posterRatio = 2 / 3;
    final count = projection.rows.length;
    return VelaSmoothWheelScroll(
      controller: _scroll,
      child: viewMode == WorkspaceLibraryViewMode.grid
          ? LayoutBuilder(
              builder: (context, constraints) {
                final cols = _columnsForWidth(constraints.maxWidth);
                final width =
                    (constraints.maxWidth - 56 - 14 * (cols - 1)) / cols;
                final text = MediaQuery.textScalerOf(context);
                final footer = 24 + (text.scale(13) + text.scale(11.5)) * 1.5;
                _columns = cols;
                _stride = width / posterRatio + footer + 16;
                _restore(projection);
                final grid = GridView.builder(
                  controller: _scroll,
                  key: const PageStorageKey("library-grid"),
                  padding: const EdgeInsets.fromLTRB(28, 4, 28, 32),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    crossAxisSpacing: 14,
                    mainAxisSpacing: 16,
                    // The footer doesn't shrink in proportion to the poster.
                    mainAxisExtent: width / posterRatio + footer,
                  ),
                  itemCount: count,
                  itemBuilder: buildItem,
                );
                // Keep the existing desktop thumb stable across drawer trips.
                // Its painter already skips grids without scroll extent.
                final platform = ScrollConfiguration.of(context).getPlatform(context);
                return switch (platform) {
                  TargetPlatform.windows || TargetPlatform.linux || TargetPlatform.macOS =>
                    ScrollbarTheme(
                      data: ScrollbarTheme.of(context).copyWith(
                        thumbVisibility: const WidgetStatePropertyAll(true),
                      ),
                      child: grid,
                    ),
                  _ => grid,
                };
              },
            )
          : ListView.separated(
              controller: _scroll,
              key: const PageStorageKey("library-list"),
              padding: const EdgeInsets.fromLTRB(28, 4, 28, 32),
              itemCount: count,
              separatorBuilder: (_, _) => const SizedBox(height: 8),
              itemBuilder: buildItem,
            ),
    );
  }
}
