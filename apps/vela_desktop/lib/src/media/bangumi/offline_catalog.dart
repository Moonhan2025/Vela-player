import 'package:vela_core/vela_core.dart';

import '../bangumi_series_graph.dart';
import 'catalog_models.dart';

/// Both projections belong to one decode. Consumers replace them together.
typedef OfflineCatalog = ({
  OfflineIndex index,
  IdentityEngine engine,
  Map<int, EpisodeAlignment> alignments,
  List<Subject> subjects,
  int identityVersion,
});

OfflineCatalog emptyCatalog(int version) => (
  index: OfflineIndex(const []),
  engine: IdentityEngine(const []),
  alignments: const {},
  subjects: const [],
  identityVersion: version,
);

typedef _Season = ({
  int id,
  int? year,
  int? season,
  Set<String> names,
  List<Chapter> chapters,
  EpisodeAlignment alignment,
});

/// Snapshot only the directed, complete mainline. Heat-search additions,
/// shared worlds and title similarity cannot establish a season edge.
final class OfflineEvidence {
  OfflineEvidence(
    this.version, {
    BangumiSeriesGraph? graph,
    Iterable<BangumiEpisodeCatalog> catalogs = const [],
  }) : _seasons = _mainline(graph, catalogs);

  final int version;
  final List<_Season> _seasons;

  static List<_Season> _mainline(
    BangumiSeriesGraph? graph,
    Iterable<BangumiEpisodeCatalog> catalogs,
  ) {
    if (graph == null ||
        !graph.complete ||
        graph.truncated ||
        graph.rejectedIds.rejectOverflow) {
      return const [];
    }
    final nodes = {for (final n in graph.nodes) n.subject.id: n};
    if (nodes.length != graph.nodes.length) return const [];
    final successors = <int, List<int>>{};
    for (final link in graph.prequels.entries) {
      for (final earlier in link.value) {
        (successors[earlier] ??= []).add(link.key);
      }
    }
    final seen = <int>{};
    var id = graph.rootId;
    while (graph.prequels[id]?.isNotEmpty == true) {
      if (!seen.add(id) || graph.prequels[id]!.length != 1) return const [];
      id = graph.prequels[id]!.single;
    }

    final byId = <int, BangumiEpisodeCatalog>{};
    final chapterIds = <int>{};
    for (final catalog in catalogs) {
      if (byId.containsKey(catalog.subjectId)) return const [];
      byId[catalog.subjectId] = catalog;
      for (final e in catalog.episodes) {
        if (!chapterIds.add(e.externalId)) return const [];
      }
    }
    final seasons = <_Season>[];
    var offset = 0;
    seen.clear();
    while (seen.add(id)) {
      final node = nodes[id];
      final catalog = byId[id];
      if (node == null ||
          node.subject.type != 2 ||
          node.part != null ||
          graph.rejectedIds.contains(id) ||
          (node.season != null && node.season != seasons.length + 1) ||
          (id != graph.rootId &&
              node.relation != BangumiSeriesRelation.prequel &&
              node.relation != BangumiSeriesRelation.sequel) ||
          catalog == null ||
          !catalog.isComplete ||
          catalog.issue != null ||
          (catalog.expectedTotal != null &&
              catalog.expectedTotal != catalog.episodes.length)) {
        break;
      }
      final regular = [
        for (final entry in catalog.episodes)
          if (entry.type == 0)
            (
              externalEpisodeId: entry.externalId,
              rawSort: entry.rawSort,
              kind: 0,
            ),
      ];
      if (regular.isEmpty ||
          ((node.subject.episodeCount ?? 0) > 0 &&
              node.subject.episodeCount != regular.length)) {
        break;
      }
      final absolute = !regular.any((e) => e.rawSort == 1);
      try {
        final chapters = projectRegularChapters(
          regular,
          platform: 'bangumi',
          complete: true,
          absolute: absolute,
        );
        if (absolute && chapters.first.absolute != offset + 1) break;
        seasons.add((
          id: id,
          year: node.airDate?.year,
          season: node.season,
          names: {
            node.subject.name,
            node.subject.nameCn,
            ...node.subject.aliases,
          }..removeWhere((name) => name.trim().isEmpty),
          chapters: chapters,
          alignment: EpisodeAlignment(
            catalog: regular,
            isCatalogComplete: true,
            targetSeasonNumber: seasons.length + 1,
          ),
        ));
        offset += chapters.length;
      } on FormatException {
        // A fractional, gapped or duplicate sort cannot prove a season.
        break;
      }
      final next = successors[id]?.singleOrNull;
      if (next == null || graph.prequels[next]?.length != 1) break;
      id = next;
    }
    return seasons.any((s) => s.id == graph.rootId) ? seasons : const [];
  }

  OfflineCatalog project(Map<int, OfflineSubject> rows) {
    final chapters = <int, List<Chapter>>{};
    for (final (i, proof) in _seasons.indexed) {
      final row = rows[proof.id];
      if (row == null ||
          row.feature != Feature.regular ||
          row.part != null ||
          (proof.year != null && row.year != null && proof.year != row.year)) {
        break;
      }
      final season = i + 1;
      // A delayed graph can arrive after the data file has been replaced.
      // Require corroboration for an existing ID, never create edges by name.
      final source = proof.names.map(TitleEvidence.parse).toList();
      final titles = row.aliases.map(TitleEvidence.parse).toList();
      final bases = titles
          .map((t) => t.base)
          .where((s) => s.isNotEmpty)
          .toSet();
      if (!source.any((t) => bases.contains(t.base))) break;
      final evidence = [...titles, ...source];
      final year = row.year ?? proof.year;
      if (evidence.any(
        (label) =>
            label.conflict ||
            (year != null && label.year != null && label.year != year) ||
            label.part != null ||
            label.feature != Feature.regular,
      )) {
        break;
      }
      final labels = {
        if (proof.season != null) proof.season,
        for (final label in evidence)
          if (label.season case final int s) s,
      };
      if (labels.any((s) => s != season) || (season > 1 && labels.isEmpty)) {
        break;
      }
      rows[row.id] = OfflineSubject(
        id: row.id,
        series: 'series:${_seasons.first.id}',
        title: row.title,
        aliases: row.aliases,
        year: year,
        season: season,
        count: proof.chapters.length,
      );
      chapters[row.id] = proof.chapters;
    }
    final subjects = List<Subject>.unmodifiable([
      for (final row in rows.values)
        Subject(
          id: 'subject:${row.id}',
          ids: {'bangumi': row.id.toString()},
          series: row.series,
          title: row.title,
          aliases: row.aliases,
          year: row.year,
          season: row.season,
          cour: row.part,
          kind: Kind.values.byName(row.feature.name),
          count: row.count,
          version: version,
          trusted: chapters.containsKey(row.id),
          complete: chapters.containsKey(row.id),
          chapters: chapters[row.id] ?? const [],
        ),
    ]);
    return (
      index: OfflineIndex(rows.values),
      engine: IdentityEngine(subjects),
      alignments: Map.unmodifiable({
        for (final proof in _seasons)
          if (chapters.containsKey(proof.id)) proof.id: proof.alignment,
      }),
      subjects: subjects,
      identityVersion: version,
    );
  }
}
