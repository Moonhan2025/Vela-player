import 'dart:convert';

import '../../library/library_records.dart' show LogicalEpisodeKey;
import '../offline/offline_identity.dart';
import 'alignment/alignment.dart';
import 'model.dart';
import 'resolution/resolution.dart';
import 'retrieval/retrieval.dart';

typedef _Key = (String, String, String);

/// Index IDs separately, so missing title evidence cannot manufacture a title
/// hit. Keep all owners of a shared platform ID, never last-write-wins.
final class IdentityEngine {
  factory IdentityEngine(Iterable<Subject> rows) {
    final catalog = List<Subject>.unmodifiable(rows);
    return IdentityEngine._(catalog);
  }

  IdentityEngine._(this._catalog)
    : _retrieval = Retrieval(_catalog),
      _graph = SeasonGraph(_catalog) {
    for (final s in _catalog) {
      void add(String domain, String platform, String id) {
        (_owners[(domain, platform, id)] ??= <Subject>{}).add(s);
      }

      add('subject', '', s.id);
      s.ids.forEach((p, id) => add('subject', p, id));
      for (final c in s.chapters) {
        add('chapter', '', c.id);
        c.ids.forEach((p, id) => add('chapter', p, id));
      }
    }
  }
  final List<Subject> _catalog;
  final Retrieval _retrieval;
  final SeasonGraph _graph;
  final _owners = <_Key, Set<Subject>>{};
  final _resolver = Resolver();

  String scope(Query query) =>
      sessionScope(query, _retrieval.parse(query.input));

  Resolution resolve(
    Query query, {
    SessionBindings? memory,
    Subject? once,
    OfflineIdentityResolution? offline,
  }) {
    final parsed = _retrieval.parse(query.input);
    var q = query;
    if (memory != null) {
      refreshSnapshot(memory, _catalog);
      final choice = memory.lookup(sessionScope(query, parsed), once: once);
      if (choice != null && query.manualId == null) {
        q = Query(
          query.input,
          manualId: choice,
          inheritedManual: once == null,
          subjectId: query.subjectId,
          chapterId: query.chapterId,
          sourceSeason: query.sourceSeason,
          absolute: query.absolute,
          order: query.order,
          durationSeconds: query.durationSeconds,
          folder: query.folder,
          subjectIds: query.subjectIds,
          chapterIds: query.chapterIds,
          numbers: query.numbers,
        );
      }
    } else if (once != null) {
      throw ArgumentError('A single-use override requires a session');
    }
    final hits = {
      for (final hit in _retrieval.lookup(parsed)) hit.subject.id: hit,
    };
    final titleRecall = hits.keys.toList();
    for (final key in <_Key>[
      if (q.subjectId != null) ('subject', '', q.subjectId!),
      if (q.manualId != null) ('subject', '', q.manualId!),
      if (q.chapterId != null) ('chapter', '', q.chapterId!),
      for (final e in q.subjectIds.entries) ('subject', e.key, e.value),
      for (final e in q.chapterIds.entries) ('chapter', e.key, e.value),
    ]) {
      for (final s in _owners[key] ?? const <Subject>{}) {
        hits.putIfAbsent(s.id, () => Hit(s, exact: false, similarity: 0));
      }
    }
    final candidates = [
      for (final hit in hits.values)
        (hit: hit, alignment: _graph.align(hit.subject, parsed, q)),
    ];
    final decision = _resolver.decide(q, parsed, candidates);

    // Offline observations can veto a binding, never create a candidate or
    // supply an ID to the resolver. A miss leaves the independent result intact.
    final target = decision.binding;
    if (target != null && offline != null) {
      final conflict = _conflict(target, offline);
      if (conflict != null) {
        return Resolution._(conflict.$1, titleRecall, [conflict.$2]);
      }
    }
    return Resolution._(
      decision.verdict,
      titleRecall,
      decision.reasons,
      target,
    );
  }

  (Verdict, String)? _conflict(
    Ranked target,
    OfflineIdentityResolution offline,
  ) {
    switch (offline.status) {
      case ResolutionStatus.unmatched:
        return null;
      case ResolutionStatus.ambiguous:
        return (Verdict.ambiguous, 'ambiguous offline evidence');
      case ResolutionStatus.wrongSeason:
      case ResolutionStatus.wrongEpisode:
        return (Verdict.rejected, 'offline: ${offline.status.name}');
      case ResolutionStatus.matched:
        break;
    }
    final row = offline.subject!;
    final subject = target.subject;
    final id = subject.ids['bangumi'];
    if (id == null) {
      return (Verdict.insufficientEvidence, 'missing Bangumi ID');
    }
    if (id != row.id.toString()) {
      return (Verdict.rejected, 'different Bangumi IDs');
    }
    if (_owners[('subject', 'bangumi', id)]!.length != 1) {
      return (Verdict.ambiguous, 'multiple owners of Bangumi ID');
    }
    if (subject.series != row.series ||
        subject.season != row.season ||
        subject.cour != row.part ||
        subject.year != row.year ||
        subject.kind.name != row.feature.name) {
      return (Verdict.rejected, 'offline subject labels disagree');
    }
    if (offline.episode case final number?) {
      if (target.local.singleOrNull != number) {
        return (Verdict.rejected, 'offline episode disagrees');
      }
      // A shared early ordinal is not proof that two complete seasons agree.
      // Special lists may include bonus fractions outside the regular count.
      if (subject.kind == Kind.regular &&
          row.count != null &&
          row.count != (subject.count ?? subject.chapters.length)) {
        return (Verdict.rejected, 'different regular season lengths');
      }
      final absolute = _graph.absoluteFor(subject, number);
      if (absolute != null &&
          offline.absoluteEpisode != null &&
          absolute != offline.absoluteEpisode) {
        return (Verdict.rejected, 'offline absolute episode disagrees');
      }
    }
    return null;
  }
}

/// The keys are shadow observations only. Playback still checks the actual
/// source chapter and the existing admission policy.
final class Resolution {
  Resolution._(
    this.verdict,
    Iterable<String> recalled,
    Iterable<String> reasons, [
    Ranked? target,
  ]) : titleRecall = List.unmodifiable(recalled),
       reasons = List.unmodifiable(reasons),
       subject = target?.subject,
       local = target?.local ?? const [],
       episodeKeys = _keys(target);

  final Verdict verdict;
  final Subject? subject;
  final List<num> local;
  final List<String> titleRecall, reasons;
  final List<LogicalEpisodeKey> episodeKeys;

  static List<LogicalEpisodeKey> _keys(Ranked? target) {
    if (target == null) return const [];
    final subject = target.subject;
    final chapterIds = {for (final c in subject.chapters) c.number: c.id};
    return List.unmodifiable([
      for (final number in target.local)
        LogicalEpisodeKey(
          subject.series,
          jsonEncode([
            subject.id,
            if (chapterIds[number] case final id?) ...[
              'chapter',
              id,
            ] else ...[
              'ordinal',
              number == number.truncate() ? number.toInt() : number,
            ],
          ]),
        ),
    ]);
  }
}
