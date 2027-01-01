import '../model.dart';
import '../retrieval/retrieval.dart' show titleKey;

export 'session_bindings.dart';

typedef _Assessment = ({
  Ranked rank,
  bool identity,
  bool ready,
  bool sameLabels,
});

/// Ordinal scores order explanations within evidence tiers. They are never
/// probabilities or permission to bind. Confirm only a single verified identity.
final class Resolver {
  const Resolver();

  // A review threshold only. Calibrate on held-out title families, tracking
  // false bindings and abstentions separately from review queue recall.
  static const reviewSimilarity = 0.80;

  Decision decide(Query query, Parsed parsed, List<Candidate> candidates) {
    final exact = candidates.any((c) => c.hit.exact);
    final rows =
        [
          for (final candidate in candidates)
            _assess(query, parsed, candidate, exact),
        ]..sort((a, b) {
          final order = b.rank.score.compareTo(a.rank.score);
          return order != 0
              ? order
              : a.rank.subject.id.compareTo(b.rank.subject.id);
        });
    Decision stop(Verdict verdict, String reason, String correction) =>
        Decision(
          verdict,
          rows.map((a) => a.rank),
          reasons: {
            reason,
            ...parsed.conflicts,
            if (verdict == Verdict.rejected)
              for (final row in rows) ...row.rank.conflicts,
          },
          corrections: [correction],
        );

    if (parsed.conflicts.isNotEmpty) {
      return stop(
        Verdict.rejected,
        'conflicting input labels',
        'Reconcile filename labels before retrying.',
      );
    }
    if (rows.isEmpty) {
      return stop(
        Verdict.insufficientEvidence,
        'no candidates',
        'Supply a verified title or a subject ID.',
      );
    }
    final possible = rows.where((a) => a.rank.conflicts.isEmpty).toList();
    final strong = possible.where((a) => a.identity).toList();
    if (possible.isEmpty || (exact && strong.isEmpty)) {
      return stop(
        Verdict.rejected,
        'no compatible identity',
        'Compare subject and chapter IDs, season, edition and episode labels.',
      );
    }
    if (strong.isEmpty) {
      final similar = possible.where(
        (a) => a.rank.candidate.hit.similarity >= reviewSimilarity,
      );
      if (similar.length > 1) {
        return stop(
          Verdict.ambiguous,
          'multiple approximate titles',
          'Select the correct subject ID.',
        );
      }
      return stop(
        similar.isEmpty ? Verdict.insufficientEvidence : Verdict.suggested,
        'title similarity alone cannot bind',
        'Verify the title or select a subject ID.',
      );
    }

    final ready = strong.where((a) => a.ready).toList();
    if (ready.length == 1) {
      final winner = ready.single.rank;
      final mapped = winner.candidate.alignment.absoluteMapped;
      // Do not use local episode capacity as negative evidence against a
      // different season, cour or namesake. Absolute positions distinguish
      // nodes only within the same verified series and edition.
      final rival = rows.any(
        (a) =>
            a.rank != winner &&
            a.sameLabels &&
            (!mapped ||
                a.rank.subject.series != winner.subject.series ||
                a.rank.subject.edition != winner.subject.edition ||
                a.rank.conflicts.isEmpty),
      );
      if (!rival) {
        return Decision(
          Verdict.confirmed,
          rows.map((a) => a.rank),
          reasons: [
            'unique verified subject=${winner.subject.id}',
            ...winner.reasons,
          ],
        );
      }
    }
    if (strong.length > 1 ||
        ready.isNotEmpty ||
        rows.where((a) => a.sameLabels).length > 1) {
      return stop(
        Verdict.ambiguous,
        'multiple plausible identities',
        'Specify season, cour, release year, edition or a verified ID.',
      );
    }
    return stop(
      Verdict.insufficientEvidence,
      'identity or chapter evidence incomplete',
      'Verify season and cour, then refresh the chapter catalogue or correct the mapping.',
    );
  }

  bool _hasId(Query q) =>
      q.manualId != null ||
      q.subjectId != null ||
      q.subjectIds.isNotEmpty ||
      q.chapterId != null ||
      q.chapterIds.isNotEmpty;

  // A platform ID can index several seasons. Check ownership independently
  // of episode capacity, leaving chapter consistency to the graph.
  bool _ownsIds(Query q, Subject s) =>
      q.subjectIds.entries.every((e) => s.ids[e.key] == e.value) &&
      (q.chapterId == null || s.chapters.any((c) => c.id == q.chapterId)) &&
      q.chapterIds.entries.every(
        (e) => s.chapters.any((c) => c.ids[e.key] == e.value),
      );

  _Assessment _assess(Query q, Parsed p, Candidate c, bool exactTitleExists) {
    final s = c.hit.subject;
    final a = c.alignment;
    final conflicts = <String>[...p.conflicts];
    final reasons = <String>[...a.reasons];
    var missing = a.uncertain;
    void need(String label) {
      missing = true;
      reasons.add('missing: $label');
    }

    void match(String key, Object? expected, Object? actual) {
      if (expected == null) return;
      if (actual == null) {
        need(key);
      } else if (actual != expected) {
        conflicts.add('$key: expected $expected, found $actual');
      } else {
        reasons.add('$key=$actual');
      }
    }

    match(q.inheritedManual ? 'inherited manual' : 'manual', q.manualId, s.id);
    match('subject', q.subjectId, s.id);
    for (final e in q.subjectIds.entries) {
      match('subject[${e.key}]', e.value, s.ids[e.key]);
    }
    match('edition', p.edition, s.edition);
    if (p.finalSeason) match('finalSeason', true, s.finalSeason);
    if (p.sequel) match('sequel', true, s.sequel);
    if (p.year case final year?) {
      final start = s.year;
      if (start == null) {
        need('release year');
      } else if (year >= start && year <= (s.endYear ?? start)) {
        reasons.add('broadcast year=$year');
      } else {
        conflicts.add('year: $year outside $start–${s.endYear ?? start}');
      }
    }
    if (c.hit.exact) {
      reasons.add(c.hit.alias ? 'verified alias' : 'exact title');
    } else {
      reasons.add('approximate title=${c.hit.similarity.toStringAsFixed(3)}');
      if (exactTitleExists &&
          (q.manualId == null || q.inheritedManual) &&
          _hasId(q)) {
        conflicts.add('ID points outside the exact title set');
      }
    }
    final sameLabels =
        (_hasId(q) ? _ownsIds(q, s) : c.hit.exact) &&
        conflicts.isEmpty &&
        p.kind == s.kind &&
        (p.season == null || p.season == s.season) &&
        (p.cour == null || p.cour == s.cour) &&
        (q.sourceSeason == null || q.sourceSeason == s.season);
    conflicts.addAll(a.conflicts);
    if (s.stale) need('current subject version');
    if (p.episodes.isNotEmpty && a.local.length != p.episodes.length) {
      need('verified mapping for every episode');
    }
    if ((q.chapterId != null ||
            q.chapterIds.isNotEmpty ||
            q.absolute != null ||
            q.order != null ||
            q.numbers.isNotEmpty) &&
        a.local.isEmpty) {
      need('verified chapter');
    }
    if (!_hasId(q) && !a.absoluteMapped && p.year == null && p.cour == null) {
      if (s.cour != null) need('cour');
      if (s.season > 1 &&
          p.season == null &&
          q.sourceSeason == null &&
          !p.finalSeason &&
          !p.sequel) {
        need('season');
      }
    }
    final identity = c.hit.exact || _hasId(q);
    final ready = !missing && identity && conflicts.isEmpty;
    final bonus = _context(q, s, a, reasons);
    final strength =
        (q.manualId != null ? 8 : 0) +
        (_hasId(q) ? 6 : 0) +
        (c.hit.exact ? 4 : 0) +
        (a.local.isNotEmpty ? 3 : 0) +
        (a.absoluteMapped ? 2 : 0) +
        (p.year != null ? 2 : 0) +
        (p.season != null ? 1 : 0) +
        bonus;
    final score = conflicts.isNotEmpty
        ? 0
        : !identity
        ? 20 + (c.hit.similarity * 25).round() + bonus
        : ready
        ? 70 + strength
        : 50 + (strength ~/ 2);
    return (
      rank: Ranked(c, score, reasons: reasons, conflicts: conflicts),
      identity: identity,
      ready: ready,
      sameLabels: sameLabels,
    );
  }

  // Filename and context come from the same source. Never treat their
  // agreement as an independent identity or a way to break a binding tie.
  int _context(Query q, Subject s, Alignment a, List<String> reasons) {
    var bonus = 0;
    if (q.folder case final folder?) {
      final leaf = folder
          .replaceAll('\\', '/')
          .split('/')
          .where((s) => s.isNotEmpty)
          .lastOrNull;
      final name = titleKey(leaf ?? '');
      if (name.isNotEmpty &&
          [s.title, ...s.aliases].any((t) => titleKey(t) == name)) {
        reasons.add('folder title agrees (weak)');
        bonus++;
      }
    }
    if (q.durationSeconds case final seconds?) {
      final durations = s.chapters
          .where((chapter) => a.local.contains(chapter.number))
          .map((chapter) => chapter.durationSeconds)
          .whereType<int>()
          .toList();
      if (durations.isNotEmpty && durations.length == a.local.length) {
        final total = durations.reduce((a, b) => a + b);
        final close = (seconds - total).abs() <= total * 0.05;
        reasons.add('duration $seconds vs $total seconds (weak)');
        if (close) bonus++;
      }
    }
    return bonus;
  }
}
