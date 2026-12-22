import 'dart:async';
import 'dart:collection';

import 'package:vela_core/vela_core.dart';

enum BangumiSeriesRelation {
  prequel, sequel, sideStory, spinOff, sharedWorld, mainStory, alternative, summary;

  bool get main => this == prequel || this == sequel || this == mainStory;

  static BangumiSeriesRelation? parse(Object? value) =>
      switch (value?.toString().trim().toLowerCase()) {
        '前传' || '前傳' || 'prequel' => prequel,
        '续集' || '續集' || 'sequel' => sequel,
        '主线故事' || '主線故事' || 'main story' || 'mainstory' => mainStory,
        '番外篇' || 'side story' || 'sidestory' => sideStory,
        '衍生' || 'spin-off' || 'spin off' || 'spinoff' => spinOff,
        '相同世界观' || '相同世界觀' || 'shared world' || 'sharedworld' => sharedWorld,
        '不同演绎' || '不同演繹' || 'alternative' || 'alternative version' => alternative,
        '总集篇' || '總集篇' || 'summary' => summary,
        _ => null,
      };
}

typedef BangumiSeriesNode = ({
  BangumiSubjectCandidate subject,
  int depth,
  int? parentId,
  BangumiSeriesRelation? relation,
  DateTime? airDate,
  int? season,
  int? part,
});

/// Preserve bounded rejection evidence through the existing Set-based loader.
final class SeriesRejections extends UnmodifiableSetView<int> {
  SeriesRejections(super.ids, this.rejectOverflow);

  final bool rejectOverflow;
}

extension SeriesRejectionEvidence on Set<int> {
  bool get rejectOverflow => switch (this) {
    SeriesRejections ids => ids.rejectOverflow,
    _ => false,
  };
}

typedef BangumiSeriesGraph = ({
  int rootId,
  List<BangumiSeriesNode> nodes,
  Set<int> rejectedIds,
  Map<int, Set<int>> prequels,
  bool complete,
  bool truncated,
  DateTime fetchedAt,
});

class SeriesFlight {
  final stop = Completer<void>();
  late final Future<BangumiSeriesGraph?> result;
  int observers = 0;

  Future<BangumiSeriesGraph?> observe(Future<void>? abort) async {
    observers++;
    try {
      return await Future.any([
        result,
        stop.future.then((_) => null),
        if (abort != null) abort.then((_) => null),
      ]);
    } finally {
      if (--observers == 0 && !stop.isCompleted) stop.complete();
    }
  }
}

int? seriesSeason(String title) {
  final text = MediaTitleSanitizer.normalizeTitleSymbols(title)
      .replaceAll('Ⅱ', 'II').replaceAll('Ⅲ', 'III');
  return MediaTitleSanitizer.extractSeasonHint(text) ??
      AnimeAliasCatalog.seasonNumberFor(text);
}

String? _family(BangumiSubjectCandidate item) =>
    AnimeAliasCatalog.franchiseLabelFor(item.name) ??
    AnimeAliasCatalog.franchiseLabelFor(item.nameCn);

bool _belongs(BangumiSubjectCandidate root, BangumiSubjectCandidate item) {
  final family = _family(root);
  if (family != null && family == _family(item)) return true;
  for (final a in [root.name, root.nameCn]) {
    for (final b in [item.name, item.nameCn]) {
      if (a.isEmpty || b.isEmpty || seriesSeason(b) == null) continue;
      String stem(String s) => s.replaceFirst(RegExp(
        r'\s*(?:第[一二三四五六七八九十\d]+[季期]|season\s*\d+|\bs\d+)$',
        caseSensitive: false,
      ), '').trim().toLowerCase();
      if (stem(a).isNotEmpty && stem(a) == stem(b) && a != b) return true;
    }
  }
  return false;
}

int _compare(int? a, int? b) =>
    a == null ? (b == null ? 0 : 1) : (b == null ? -1 : a.compareTo(b));

int _timeline(BangumiSeriesNode a, BangumiSeriesNode b) {
  for (final order in [
    _compare(a.airDate?.millisecondsSinceEpoch, b.airDate?.millisecondsSinceEpoch),
    _compare(a.season, b.season),
    _compare(a.part, b.part),
    a.depth.compareTo(b.depth),
    a.subject.id.compareTo(b.subject.id),
  ]) {
    if (order != 0) return order;
  }
  return 0;
}

Future<BangumiSeriesGraph?> buildSeriesGraph({
  required BangumiSubjectCandidate root,
  required Future<List<Object?>?> Function(int) adjacent,
  required Future<List<BangumiSubjectCandidate>?> Function() heat,
  required BangumiSubjectCandidate? Function(Object?) parse,
  required BangumiSubjectCandidate Function(BangumiSubjectCandidate, BangumiSubjectCandidate?) merge,
  required DateTime? Function(BangumiSubjectCandidate) date,
  required bool Function() cancelled,
  required DateTime Function() clock,
}) async {
  const maxNodes = 40, maxDepth = 4, workers = 3;
  final nodes = <int, BangumiSeriesNode>{};
  // Bound rejection evidence too. Overflow disables new heat-only admissions.
  final rejected = <int>{};
  // Keep directed evidence independently of the shortest display path.
  final prequels = <int, Set<int>>{};
  var rejectOverflow = false;
  var complete = true;
  var truncated = false;

  void admit(BangumiSubjectCandidate item, int depth, int? parent, BangumiSeriesRelation? via) {
    if (item.id <= 0 || item.type != 2 ||
        (item.name.trim().isEmpty && item.nameCn.trim().isEmpty)) {
      return;
    }
    final old = nodes[item.id];
    if (old == null && nodes.length >= maxNodes) {
      truncated = true;
      return;
    }
    final replace = old == null || (depth == old.depth &&
        via?.main == true && old.relation?.main == false);
    final subject = merge(old?.subject ?? item, item);
    final part = RegExp(r'\bpart[\s.]*([1-9]\d*)', caseSensitive: false)
        .firstMatch([subject.name, subject.nameCn].join(' '));
    nodes[item.id] = (
      subject: subject,
      depth: old?.depth ?? depth,
      parentId: replace ? parent : old.parentId,
      relation: replace ? via : old.relation,
      airDate: old?.airDate ?? date(item),
      season: seriesSeason(subject.name) ?? seriesSeason(subject.nameCn),
      part: int.tryParse(part?[1] ?? ''),
    );
  }

  admit(root, 0, null, null);
  if (nodes.isEmpty) return null;
  for (var depth = 0; depth < maxDepth && !truncated; depth++) {
    final layer = nodes.values.where((n) => n.depth == depth &&
        (n.relation == null || n.relation!.main || _belongs(root, n.subject))).toList();
    if (layer.isEmpty) break;
    for (var i = 0; i < layer.length && !truncated; i += workers) {
      if (cancelled()) return null;
      if (nodes.length == maxNodes) {
        truncated = true;
        break;
      }
      final batch = layer.skip(i).take(workers);
      final lists = await Future.wait(batch.map((n) => adjacent(n.subject.id)));
      if (cancelled()) return null;
      for (var j = 0; j < lists.length && !truncated; j++) {
        final rows = lists[j];
        if (rows == null) {
          complete = false;
          continue;
        }
        for (final row in rows.whereType<Map<Object?, Object?>>()) {
          final id = row['id'];
          if (id is! int || id <= 0 || id == layer[i + j].subject.id) continue;
          final via = BangumiSeriesRelation.parse(row['relation']);
          if (via == null || row['type'] != 2) {
            if (rejected.contains(id)) continue;
            if (rejected.length < maxNodes) {
              rejected.add(id);
            } else {
              rejectOverflow = true;
            }
            continue;
          }
          if (via == BangumiSeriesRelation.prequel || via == BangumiSeriesRelation.sequel) {
            final from = layer[i + j].subject.id;
            final (later, earlier) = via == BangumiSeriesRelation.prequel ? (from, id) : (id, from);
            if (prequels.length >= maxNodes && !prequels.containsKey(later)) {
              truncated = true;
              break;
            }
            final ids = prequels.putIfAbsent(later, () => <int>{});
            if (ids.length >= maxNodes && !ids.contains(earlier)) {
              truncated = true;
              break;
            }
            ids.add(earlier);
          }
          final item = parse(row);
          if (item != null) admit(item, depth + 1, layer[i + j].subject.id, via);
          if (truncated) break;
        }
      }
    }
  }
  if (!cancelled() && nodes.length < maxNodes &&
      (nodes.length < 10 || nodes.values.any((n) => n.season == null))) {
    final extra = await heat();
    if (extra == null) complete = false;
    for (final item in extra?.take(20) ?? const <BangumiSubjectCandidate>[]) {
      if (nodes.containsKey(item.id) ||
          (!rejectOverflow && !rejected.contains(item.id) && _belongs(root, item))) {
        admit(item, 1, root.id, null);
        if (truncated) break;
      }
    }
  }
  if (cancelled()) return null;
  return (
    rootId: root.id,
    rejectedIds: SeriesRejections(rejected, rejectOverflow),
    prequels: Map<int, Set<int>>.unmodifiable(prequels.map((id, ids) =>
        MapEntry(id, Set<int>.unmodifiable(ids)))),
    nodes: List<BangumiSeriesNode>.unmodifiable(nodes.values.toList()..sort(_timeline)),
    complete: complete && !truncated,
    truncated: truncated,
    fetchedAt: clock(),
  );
}
