/// One subject is one season/cour/type/edition node, never a title key.
enum Kind { regular, movie, ova, oad, sp, recap, ex, ncop, nced, pv, cm, extra }

enum Numbering { local, absolute, either }

enum Verdict { confirmed, suggested, ambiguous, rejected, insufficientEvidence }

final class Chapter {
  Chapter(
    this.id,
    this.number, {
    this.absolute,
    this.order,
    this.durationSeconds,
    Map<String, String> ids = const {},
    Map<String, num> numbers = const {},
  }) : ids = Map.unmodifiable(ids),
       numbers = Map.unmodifiable(numbers);
  final String id;
  final num number;
  final int? absolute, order, durationSeconds;
  final Map<String, String> ids;
  final Map<String, num> numbers;
}

final class Subject {
  Subject({
    required this.id,
    required this.series,
    required this.title,
    String? franchise,
    this.season = 1,
    this.cour,
    this.kind = Kind.regular,
    this.year,
    this.endYear,
    this.edition,
    this.finalSeason = false,
    this.sequel = false,
    this.count,
    this.trusted = false,
    this.complete = false,
    this.stale = false,
    this.version = 1,
    Iterable<String> aliases = const [],
    Map<String, String> ids = const {},
    Iterable<Chapter> chapters = const [],
    Map<int, num> anchors = const {},
  }) : franchise = franchise ?? series,
       aliases = List.unmodifiable(aliases),
       ids = Map.unmodifiable(ids),
       chapters = List.unmodifiable(chapters),
       anchors = Map.unmodifiable(anchors);
  final String id, franchise, series, title;
  final String? edition; // remake, new, original, ...
  final int season, version;
  final int? cour, year, endYear, count;
  final Kind kind;
  final bool trusted, complete, stale, finalSeason, sequel;
  final List<String> aliases;
  final Map<String, String> ids;
  final List<Chapter> chapters;
  final Map<int, num> anchors; // verified manual absolute -> local
}

/// Evidence from outside the filename, including scoped, version-checked choice.
final class Query {
  Query(
    this.input, {
    this.manualId,
    this.inheritedManual = false,
    this.subjectId,
    this.chapterId,
    this.sourceSeason,
    this.absolute,
    this.order,
    this.durationSeconds,
    this.folder,
    Map<String, String> subjectIds = const {},
    Map<String, String> chapterIds = const {},
    Map<String, num> numbers = const {},
  }) : subjectIds = Map.unmodifiable(subjectIds),
       chapterIds = Map.unmodifiable(chapterIds),
       numbers = Map.unmodifiable(numbers);
  final String input;
  final bool inheritedManual;
  final String? manualId, subjectId, chapterId, folder;
  final int? sourceSeason, absolute, order, durationSeconds;
  final Map<String, String> subjectIds, chapterIds;
  final Map<String, num> numbers;
}

typedef Change = ({String before, String after, String reason});

final class Parsed {
  Parsed({
    required this.raw,
    required this.title,
    this.season,
    this.cour,
    this.year,
    this.edition,
    this.finalSeason = false,
    this.sequel = false,
    this.kind = Kind.regular,
    this.numbering = Numbering.local,
    Iterable<num> episodes = const [],
    Iterable<Change> changes = const [],
    Iterable<String> conflicts = const [],
  }) : episodes = List.unmodifiable(episodes),
       changes = List.unmodifiable(changes),
       conflicts = List.unmodifiable(conflicts);
  final String raw, title;
  final int? season, cour, year;
  final String? edition;
  final bool finalSeason, sequel;
  final Kind kind;
  final Numbering numbering;
  final List<num> episodes;
  final List<Change> changes;
  final List<String> conflicts;
}

final class Hit {
  const Hit(
    this.subject, {
    required this.exact,
    this.alias = false,
    this.similarity = 1.0,
  });
  final Subject subject;
  final bool exact, alias;
  final double similarity;
}

final class Alignment {
  Alignment({
    Iterable<num> local = const [],
    Iterable<String> reasons = const [],
    Iterable<String> conflicts = const [],
    this.uncertain = false,
    this.absoluteMapped = false,
  }) : local = List.unmodifiable(local),
       reasons = List.unmodifiable(reasons),
       conflicts = List.unmodifiable(conflicts);
  final List<num> local;
  final List<String> reasons, conflicts;
  final bool uncertain, absoluteMapped;
}

typedef Candidate = ({Hit hit, Alignment alignment});

final class Ranked {
  Ranked(
    this.candidate,
    this.score, {
    Iterable<String> reasons = const [],
    Iterable<String> conflicts = const [],
  }) : reasons = List.unmodifiable(reasons),
       conflicts = List.unmodifiable(conflicts);
  final Candidate candidate;
  final int score;
  final List<String> reasons, conflicts;
  Subject get subject => candidate.hit.subject;
  List<num> get local => candidate.alignment.local;
}

final class Decision {
  Decision(
    this.verdict,
    Iterable<Ranked> ranked, {
    Iterable<String> reasons = const [],
    Iterable<String> corrections = const [],
  }) : ranked = List.unmodifiable(ranked),
       reasons = List.unmodifiable(reasons),
       corrections = List.unmodifiable(corrections);
  final Verdict verdict;
  final List<Ranked> ranked;
  final List<String> reasons, corrections;
  Ranked? get binding => verdict == Verdict.confirmed ? ranked.first : null;
}
