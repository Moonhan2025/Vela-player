import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import 'workspace_models.dart';

typedef _Card = WorkspaceSeriesCardModel;

/// Read the current shell, library and match revision again at activation.
/// A producer can replace its immutable snapshot before the next widget build.
typedef LibrarySnapshotReader =
    ((Object, Object, int), List<WorkspaceSeriesCardModel>) Function();
typedef _View = (
  WorkspaceLibrarySort,
  MediaSourceProtocol?,
  WorkspaceLibraryFilter,
  String,
);

/// Pass the existing WorkspaceLibraryIndex.project tear-off. Search tokens,
/// sorting and filter invalidation remain owned by that index.
typedef LibraryFullProjection = List<WorkspaceSeriesCardModel> Function(
  List<WorkspaceSeriesCardModel>,
  WorkspaceLibrarySort,
  MediaSourceProtocol?,
  WorkspaceLibraryFilter,
  String,
);

/// One consumer of already admitted, immutable library snapshots. The owner
/// must retire the binding before replacing a profile, catalog, match revision,
/// season or source. This never publishes an image or a playback action.
final class LibraryProjectionDelta extends ChangeNotifier {
  LibraryProjectionDelta(LibraryFullProjection project) : _project = project;

  LibraryFullProjection? _project;
  Object _binding = Object();
  Object _layout = Object();
  int? _revision;
  _View? _view;
  var _source = <_Card>[];
  List<_Card> _rows = const [];
  final _positions = <String, int>{};
  final _sourceSlots = <String, int>{};
  final _types = <String>{};
  var _unique = false;
  var _disposed = false;

  /// Capture at scheduling time, not when an async completion arrives.
  Object get binding => _binding;

  /// Rebuild the wall when layout changes. Within the same layout only
  /// materialized cells with a new row object need to rebuild.
  Object get layout => _layout;
  List<WorkspaceSeriesCardModel> get rows => _rows;

  int? positionOf(String id) => _positions[id];

  bool offers(WorkspaceLibraryFilter filter) => _types.contains(filter.name);

  bool stillPublished(
    WorkspaceSeriesCardModel item,
    List<WorkspaceSeriesCardModel> source,
  ) {
    // Producers can replace unchanged ids in place between wall builds. Check
    // the exact previously admitted object, not its canonical id alone.
    final slot = _sourceSlots[item.canonicalId];
    return slot != null &&
        _positions.containsKey(item.canonicalId) &&
        slot < source.length &&
        identical(source[slot], item);
  }

  /// Synchronous consumption only. Read all source slots, never infer changes
  /// from the latest artwork batch or synthesize a publisher revision.
  /// The wall owns its cells and rebuilds them in this same build pass.
  List<WorkspaceSeriesCardModel> projectSnapshot(
    List<WorkspaceSeriesCardModel> items,
    WorkspaceLibrarySort sort,
    MediaSourceProtocol? protocol,
    WorkspaceLibraryFilter filter,
    String query, {
    required bool sameCatalog,
  }) {
    final view = (sort, protocol, filter, query.trim().toLowerCase());
    final changes = sameCatalog && _unique && _view == view
        ? _checkedChanges(items, null, filter)
        : null;
    if (changes == null || changes.length == items.length) {
      _replace(items, view);
    } else {
      _patch(changes);
    }
    _view = view;
    return rows;
  }

  bool isCurrent(Object layout, int slot, WorkspaceSeriesCardModel expected) =>
      !_disposed &&
      _positions[expected.canonicalId] == slot &&
      identical(_layout, layout) &&
      slot >= 0 &&
      slot < _rows.length &&
      identical(_rows[slot], expected);

  /// Supply a fresh index on replacement so aliases never cross profiles.
  void rebind(LibraryFullProjection project) {
    if (_disposed) return;
    _clear();
    _project = project;
    notifyListeners();
  }

  /// Revision is the owner's strictly increasing publication sequence,
  /// including view changes. [items] is the complete current snapshot.
  /// [artworkIds] is only a hint. A missed publication, mixed or anonymous
  /// change always takes the full path. Stale publications are never applied.
  bool publish({
    required Object binding,
    required int revision,
    required List<WorkspaceSeriesCardModel> items,
    required WorkspaceLibrarySort sort,
    required MediaSourceProtocol? protocol,
    required WorkspaceLibraryFilter filter,
    required String query,
    Set<String>? artworkIds,
  }) {
    if (_disposed || !identical(binding, _binding)) return false;
    final previous = _revision;
    if (previous != null && revision <= previous) return false;
    final view = (sort, protocol, filter, query.trim().toLowerCase());
    final changes =
        previous != null &&
            revision == previous + 1 &&
            view == _view &&
            _unique &&
            artworkIds != null
        ? _checkedChanges(items, artworkIds, filter)
        : null;
    if (changes == null) {
      _replace(items, view);
    } else {
      _patch(changes);
    }
    _revision = revision;
    _view = view;
    if (changes == null ||
        changes.any((edit) => _positions.containsKey(edit.$2.canonicalId))) {
      notifyListeners();
    }
    return true;
  }

  List<(int, _Card)>? _checkedChanges(
    List<_Card> items,
    Set<String>? ids,
    WorkspaceLibraryFilter filter,
  ) {
    if (items.length != _source.length) return null;
    final changes = <(int, _Card)>[];
    for (var i = 0; i < items.length; i++) {
      final old = _source[i], next = items[i];
      if (identical(old, next)) continue;
      // A local cover can be published anonymously in the same frame as
      // a named poster. Never assume the event's ids enumerate the diff.
      // A first poster can affect "missing covers" even if no other field
      // changed. Compare using the real active filter, including future rules.
      if ((ids != null && !ids.contains(next.canonicalId)) ||
          !_artworkOnly(old, next) ||
          filter.accepts(old) != filter.accepts(next)) {
        return null;
      }
      changes.add((i, next));
    }
    // Unknown roots or a reported in-place file revision also invalidate
    // the local path. The owner still decides image-cache revisioning.
    return ids == null || changes.length == ids.length ? changes : null;
  }

  static bool _artworkOnly(_Card a, _Card b) =>
      a.canonicalId == b.canonicalId &&
      identical(a.action, b.action) &&
      identical(a.discoverySubject, b.discoverySubject) &&
      a.seasonCount == b.seasonCount &&
      a.episodeCount == b.episodeCount &&
      a.title == b.title &&
      a.originalTitle == b.originalTitle &&
      listEquals(a.alternateTitles, b.alternateTitles) &&
      setEquals(a.protocols, b.protocols) &&
      a.lastWatchedAt == b.lastWatchedAt &&
      a.addedAt == b.addedAt &&
      a.matchStatus == b.matchStatus &&
      a.isPureSpecialOnly == b.isPureSpecialOnly &&
      a.isOnlineOnly == b.isOnlineOnly &&
      a.isMovie == b.isMovie &&
      a.mediaType == b.mediaType &&
      a.movieYearOrDuration == b.movieYearOrDuration &&
      a.originalResolutionLabel == b.originalResolutionLabel &&
      a.enhancementStatusLabel == b.enhancementStatusLabel;

  void _replace(List<_Card> items, _View view) {
    // Duplicated ids may hide a deletion at constant length. Preserve the
    // full index's last-row rule but never offer an ambiguous click/anchor.
    final snapshot = items.toList(growable: false);
    _sourceSlots.clear();
    _types.clear();
    final ambiguous = <String>{};
    for (var i = 0; i < snapshot.length; i++) {
      final item = snapshot[i], id = item.canonicalId;
      if (_sourceSlots.containsKey(id)) ambiguous.add(id);
      _sourceSlots[id] = i;
      _types.add(item.type.name);
    }
    final source = ambiguous.isEmpty
        ? snapshot
        : {for (final item in snapshot) item.canonicalId: item}.values
              .toList(growable: false);
    final visible = _project!(source, view.$1, view.$2, view.$3, view.$4);
    _unique = ambiguous.isEmpty;
    _positions.clear();
    for (var i = 0; i < visible.length; i++) {
      final id = visible[i].canonicalId;
      if (!ambiguous.contains(id)) _positions[id] = i;
    }
    _layout = Object();
    _source = source;
    _rows = UnmodifiableListView(visible);
  }

  void _patch(List<(int, _Card)> changes) {
    List<_Card>? copy;
    for (final (sourceIndex, next) in changes) {
      _source[sourceIndex] = next;
      final slot = _positions[next.canonicalId];
      if (slot == null) continue;
      copy ??= _rows.toList(growable: false);
      copy[slot] = next;
    }
    if (copy != null) _rows = UnmodifiableListView(copy);
  }

  void _clear() {
    _binding = Object();
    _layout = Object();
    _revision = null;
    _view = null;
    _source = [];
    _rows = const [];
    _positions.clear();
    _sourceSlots.clear();
    _types.clear();
    _unique = false;
  }

  @override
  void dispose() {
    _disposed = true;
    _clear();
    _project = null;
    super.dispose();
  }
}
