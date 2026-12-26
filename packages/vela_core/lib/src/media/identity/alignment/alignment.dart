import '../model.dart';

bool _current(Subject s) => s.trusted && s.complete && !s.stale;

bool _positiveInt(num n) => n.isFinite && n > 0 && n == n.truncate();

bool _contains(Subject s, num n) {
  if (!n.isFinite || n < 0) return false;
  if (s.chapters.isNotEmpty) return s.chapters.any((c) => c.number == n);
  return _positiveInt(n) && n <= (s.count ?? 0);
}

// Only a dense 1..N local sequence can participate in prefix arithmetic.
// Exceptional rows may still be selected directly by their declared number.
int? _span(Subject s) {
  if (!_current(s) || s.kind != Kind.regular || s.cour != null) return null;
  if (s.chapters.isEmpty) return (s.count ?? 0) > 0 ? s.count : null;
  final n = s.chapters.length;
  return s.chapters.every((c) => _positiveInt(c.number) && c.number <= n)
      ? n
      : null;
}

String? _catalogProblem(Subject s) {
  final rows = s.chapters;
  final anchored = <num, int>{};
  num? previous;
  for (final absolute in s.anchors.keys.toList()..sort()) {
    final local = s.anchors[absolute]!;
    if (absolute <= 0 ||
        !_contains(s, local) ||
        (previous != null && previous >= local)) {
      return 'invalid or unordered manual chapter anchors';
    }
    anchored[local] = absolute;
    previous = local;
  }
  if (rows.isEmpty) return null;
  if (s.count != null && s.complete && rows.length != s.count) {
    return 'declared count disagrees with chapter list';
  }
  final ids = <String>{};
  final numbers = <num>{};
  final externalIds = <(String, String)>{};
  final externalNumbers = <(String, num)>{};
  int? order, absolute;
  for (final row
      in rows.toList()..sort((a, b) => a.number.compareTo(b.number))) {
    if (row.id.trim().isEmpty || !ids.add(row.id)) {
      return 'invalid or duplicate chapter ID';
    }
    if (!row.number.isFinite || row.number < 0 || !numbers.add(row.number)) {
      return 'invalid or duplicate local number';
    }
    for (final entry in row.ids.entries) {
      if (entry.key.trim().isEmpty || entry.value.trim().isEmpty) {
        return 'empty platform or chapter ID';
      }
      if (!externalIds.add((entry.key, entry.value))) {
        return 'duplicate ${entry.key} chapter ID';
      }
    }
    for (final entry in row.numbers.entries) {
      if (entry.key.trim().isEmpty ||
          !entry.value.isFinite ||
          entry.value < 0) {
        return 'invalid platform chapter number';
      }
      if (!externalNumbers.add((entry.key, entry.value))) {
        return 'duplicate ${entry.key} chapter number';
      }
    }
    if (row.order case final value?) {
      if (order != null && value <= order) return 'conflicting chapter order';
      order = value;
    }
    // A manual pair can fill a missing absolute number, but may never
    // reverse the order established by neighbouring catalogue rows.
    if ((row.absolute ?? anchored[row.number]) case final value?) {
      if (value <= 0 || (absolute != null && value <= absolute)) {
        return 'invalid or conflicting absolute numbers';
      }
      if ((anchored[row.number] ?? value) != value ||
          (s.anchors[value] ?? row.number) != row.number) {
        return 'manual anchor contradicts absolute chapter number';
      }
      absolute = value;
    }
  }
  return null;
}

/// Same title or franchise alone never creates a season edge.
final class SeasonGraph {
  SeasonGraph(Iterable<Subject> subjects) {
    final groups = <(String, String?), Map<int, List<Subject>>>{};
    for (final s in subjects) {
      if (_catalogProblem(s) case final problem?) _problems[s] = problem;
      if (s.kind != Kind.regular || s.series.isEmpty) continue;
      final seasons = groups[(s.series, s.edition)] ??= {};
      (seasons[s.season] ??= []).add(s);
    }
    for (final seasons in groups.values) {
      int? prefix = 0;
      var next = 1;
      for (final season in seasons.keys.toList()..sort()) {
        final row = seasons[season]!.singleOrNull;
        if (season != next++) prefix = null;
        final size = row == null || _problems.containsKey(row)
            ? null
            : _span(row);
        if (row == null || size == null) {
          prefix = null;
          continue;
        }
        // An independently complete pair of numbering schemes can identify
        // this node even if earlier seasons are unavailable.
        final absoluteRows = row.chapters.where((c) => c.absolute != null);
        final offsets = {
          for (final c in absoluteRows) c.absolute! - c.number.toInt(),
        };
        final explicit = absoluteRows.length == size
            ? offsets.singleOrNull
            : null;
        final offset = prefix ?? explicit;
        if (offsets.length > 1 ||
            offsets.any((n) => n < 0 || (offset != null && offset != n)) ||
            row.anchors.entries.any(
              (e) => offset != null && e.key - offset != e.value,
            )) {
          _problems[row] = 'absolute and local catalogues disagree';
          prefix = null;
          continue;
        }
        if (offset != null) _offsets[row] = offset;
        if (prefix != null) prefix += size;
      }
    }
  }

  final _offsets = <Subject, int>{};
  final _problems = <Subject, String>{};

  /// The reverse projection is evidence only for the exact verified row.
  int? absoluteFor(Subject subject, num local) {
    if (!_current(subject) ||
        _problems.containsKey(subject) ||
        !_contains(subject, local)) {
      return null;
    }
    if (_offsets[subject] case final offset?) return offset + local.toInt();
    for (final anchor in subject.anchors.entries) {
      if (anchor.value == local) return anchor.key;
    }
    return subject.chapters
        .where((c) => c.number == local)
        .firstOrNull
        ?.absolute;
  }

  Alignment align(Subject subject, Parsed parsed, Query query) {
    final s = subject;
    final reasons = <String>[];
    final conflicts = <String>[
      if (parsed.season != null && parsed.season != s.season)
        'season ${parsed.season} != ${s.season}',
      if (query.sourceSeason != null && query.sourceSeason != s.season)
        'source season ${query.sourceSeason} != ${s.season}',
      if (parsed.cour != null && parsed.cour != s.cour)
        'cour ${parsed.cour} != ${s.cour}',
      if (parsed.kind != s.kind) 'kind ${parsed.kind.name} != ${s.kind.name}',
    ];
    var uncertain = false;
    void unknown(String reason) {
      uncertain = true;
      reasons.add(reason);
    }

    final episodes = parsed.episodes;
    final numbered =
        episodes.isNotEmpty ||
        query.absolute != null ||
        query.chapterId != null ||
        query.chapterIds.isNotEmpty ||
        query.numbers.isNotEmpty ||
        query.order != null;
    if (s.stale) unknown('stale chapter catalogue');
    if (!numbered || conflicts.isNotEmpty) {
      return Alignment(
        reasons: reasons,
        conflicts: conflicts,
        uncertain: uncertain,
      );
    }
    if (!s.trusted) unknown('untrusted chapter catalogue');
    if (!s.complete) unknown('incomplete chapter catalogue');
    if (_problems[s] case final problem?) conflicts.add(problem);
    if (s.chapters.isEmpty && (s.count ?? 0) <= 0) {
      unknown('unknown chapter extent');
    }

    // Project all external identifiers onto the same chapter before checking
    // the filename. Unavailable metadata is not evidence of disagreement.
    final claims = <num>{};
    void check(String field, Object value, Object? Function(Chapter) read) {
      final known = s.chapters.where((c) => read(c) != null).toList();
      final hits = known.where((c) => read(c) == value).toList();
      final label = '$field=$value';
      if (hits.length == 1) {
        claims.add(hits.single.number);
        reasons.add('$label -> local=${hits.single.number}');
      } else if (hits.isEmpty &&
          (known.isEmpty || known.length < s.chapters.length || !_current(s))) {
        unknown('unverified $label');
      } else {
        conflicts.add('no unique chapter for $label');
      }
    }

    if (query.chapterId case final id?) check('chapter ID', id, (c) => c.id);
    for (final e in query.chapterIds.entries) {
      check('${e.key} chapter ID', e.value, (c) => c.ids[e.key]);
    }
    for (final e in query.numbers.entries) {
      check('${e.key} number', e.value, (c) => c.numbers[e.key]);
    }
    if (query.order case final order?) check('order', order, (c) => c.order);

    final offset = _offsets[s];
    num? fromAbsolute(num n) {
      if (!_positiveInt(n)) return null;
      final mapped = s.anchors[n] ?? (offset == null ? null : n - offset);
      return mapped != null && _contains(s, mapped) ? mapped : null;
    }

    void noAbsolute(num n) {
      if (!_positiveInt(n) || offset != null || s.anchors.containsKey(n)) {
        conflicts.add('absolute=$n outside chapter catalogue');
      } else {
        unknown('absolute=$n lacks a trusted continuous catalogue or anchor');
      }
    }

    if (query.absolute case final absolute?) {
      final mapped = fromAbsolute(absolute);
      if (mapped == null) {
        noAbsolute(absolute);
      } else {
        claims.add(mapped);
        reasons.add('absolute=$absolute -> local=$mapped');
      }
    }
    if (claims.length > 1) conflicts.add('chapter evidence disagrees: $claims');
    if (episodes.length > 1 && claims.isNotEmpty) {
      conflicts.add('single chapter evidence cannot identify an episode list');
    }
    if (episodes.any((n) => !n.isFinite || n < 0) ||
        episodes.indexed.any((e) => e.$1 > 0 && e.$2 <= episodes[e.$1 - 1])) {
      conflicts.add('invalid or non-increasing episode list');
    }
    Alignment result([List<num> local = const [], bool absolute = false]) =>
        Alignment(
          local: uncertain || conflicts.isNotEmpty ? const [] : local,
          reasons: reasons,
          conflicts: conflicts,
          uncertain: uncertain,
          absoluteMapped: absolute && !uncertain && conflicts.isEmpty,
        );
    if (!_current(s) ||
        conflicts.isNotEmpty ||
        (s.chapters.isEmpty && s.count == null)) {
      return result();
    }
    if (episodes.isEmpty) {
      return result(claims.toList(), query.absolute != null);
    }

    // A list must be valid under one numbering scheme, without combining
    // local and absolute hits from different members.
    final local =
        parsed.numbering != Numbering.absolute &&
        episodes.every((n) => _contains(s, n));
    final absolute = parsed.numbering == Numbering.local
        ? <num>[]
        : episodes.map(fromAbsolute).whereType<num>().toList();
    final mapped = absolute.length == episodes.length;
    if (!local && !mapped) {
      if (parsed.numbering == Numbering.local ||
          s.kind != Kind.regular ||
          s.cour != null ||
          episodes.any((n) => !_positiveInt(n))) {
        conflicts.add('local episodes $episodes outside chapter catalogue');
      } else {
        noAbsolute(episodes.firstWhere((n) => fromAbsolute(n) == null));
      }
      return result();
    }
    bool allowed(List<num> values) =>
        claims.isEmpty || claims.single == values.single;
    final useLocal = local && allowed(episodes);
    final useAbsolute = mapped && allowed(absolute);
    if (!useLocal && !useAbsolute) {
      conflicts.add(
        'filename episodes $episodes contradict chapter evidence $claims',
      );
    } else if (useLocal &&
        useAbsolute &&
        episodes.indexed.any((e) => e.$2 != absolute[e.$1])) {
      unknown('overlapping local $episodes and absolute mapping $absolute');
    } else if (useAbsolute && !useLocal) {
      reasons.add(
        'absolute=$episodes -> local=$absolute (${offset == null ? "anchor" : "continuous catalogue"})',
      );
      return result(absolute, true);
    } else {
      reasons.add('verified local=$episodes');
      return result(episodes, query.absolute != null);
    }
    return result();
  }
}
