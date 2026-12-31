import 'dart:collection';

import 'package:vela_core/vela_core.dart';

import 'stream_episode_match.dart';

typedef StreamSearchQueryStep = ({String query, int tier});

/// Remains a read-only `List<String>` for the original discovery contract.
final class StreamSearchQueryPlan extends UnmodifiableListView<String> {
  StreamSearchQueryPlan._(this.steps)
    : super(steps.map((step) => step.query).toList(growable: false));

  final List<StreamSearchQueryStep> steps;
}

/// Keep the official name attached to expanded aliases through the existing
/// list-based directory discovery contract.
final class StreamWorkAliases extends UnmodifiableListView<String> {
  StreamWorkAliases(super.names, {required this.originalTitle});
  final String? originalTitle;
}

abstract final class StreamSearchQueryPlanner {
  static const keywordLimit = 16;
  static final _punctuation = RegExp(r'[^\p{L}\p{N}\s]', unicode: true);
  static final _letter = RegExp(r'\p{L}', unicode: true);

  static String sanitize(String title) =>
      MediaTitleSanitizer.stripSearchDecorations(title);

  static String? _compactSeason(List<String> catalog, List<String?>? supplied) {
    String? compact;
    for (final name in catalog) {
      if (!name.endsWith('季') || supplied != null && !supplied.contains(name)) continue;
      if (compact == null || name.length < compact.length) compact = name;
    }
    return compact;
  }

  // Reserve an existing short seasonal alias before punctuation removal and
  // the pool's input cap. Never manufacture keywords for explicit searches.
  static Iterable<String?> beforeLimit(Iterable<String?> input, int limit) {
    if (input is! List<String?> || input.length <= limit || limit < 2) return input;
    final first = input.first?.trim();
    if (first == null || first.isEmpty) return input;
    // The sheet can prepend the sanitized label before its raw spelling.
    final title = sanitize(first) != first ? first : input.nonNulls.firstWhere(
      (name) => name != first && sanitize(name) == first,
      orElse: () => first,
    );
    final catalog = AnimeAliasCatalog.aliasesFor(title);
    final compact = _compactSeason(catalog, input);
    return compact == null ? input : [input.first, compact].followedBy(input.skip(1));
  }

  static StreamSearchQueryPlan plan({
    required String title,
    List<String>? aliases,
    String? originalTitle,
    Iterable<String> rememberedQueries = const [],
    int? seasonNumber,
  }) {
    final seen = <String>{};
    final steps = <StreamSearchQueryStep>[];
    void add(String? raw, int tier) {
      if (raw == null) return;
      final query = sanitize(raw);
      if (query.isNotEmpty && seen.add(query.toLowerCase())) {
        steps.add((query: query, tier: tier));
      }
    }

    final primary = sanitize(title);
    // Reserve room for the primary and independent original in the
    // caller's bounded keyword window.
    for (final query in rememberedQueries) {
      add(query, 0);
      if (steps.length == 2) break;
    }
    add(primary, 0);
    if (aliases is StreamWorkAliases) originalTitle ??= aliases.originalTitle;
    if (rememberedQueries.isNotEmpty) add(originalTitle, 0);
    // An explicit list is a caller's keyword budget (including manual
    // searches). Always try marker-free movie titles before script variants.
    final movie = MediaTitleSanitizer.hasMovieHint(title);
    final catalogTitle = title.contains('【') ? primary : title;
    final catalog = AnimeAliasCatalog.aliasesFor(catalogTitle, seasonNumber: seasonNumber);
    final installment = movie || seasonNumber != null || AnimeAliasCatalog.seasonNumberFor(catalogTitle) != null;
    // Prefer the shortest known seasonal form that the caller already supplied.
    // A root-name hit may otherwise stop a paged probe before the precise title.
    if (!movie && aliases != null) add(_compactSeason(catalog, aliases), 1);
    if (installment) {
      for (final name in catalog) {
        if (aliases == null || aliases.contains(name) || seasonNumber != null || movie) add(name, 1);
      }
    }
    final part = RegExp(
      r'(?<![a-z0-9])(part|cour|vol) *[._-]? *([0-9]{1,2})$',
      caseSensitive: false,
    ).firstMatch(primary);
    if (part != null) {
      final parent = primary.substring(0, part.start).trim();
      add('$parent ${part[1]} ${part[2]}', 1);
      add('$parent ${part[1]}${part[2]}', 1);
      add(parent, 1);
    }
    final stripped =
        stripStreamSeasonBaseAlias(title) ??
        stripStreamSeasonBaseAlias(primary);
    final core = sanitize(stripped ?? primary);
    final letters = _letter.allMatches(core).length;
    final usable =
        letters >= 3 || (letters == 2 && _punctuation.hasMatch(core));
    if (usable) add(core, 1);
    final clean = (usable ? core : primary).replaceAll(_punctuation, '');
    add(clean, 2);
    for (final mode in [
      DanmakuScriptMode.toSimplified,
      DanmakuScriptMode.toTraditional,
    ]) {
      add(DanmakuTextConverter.convert(clean, mode), 2);
    }
    for (final alias in [?originalTitle, ...?aliases]) {
      add(alias, 3);
      if (MediaTitleSanitizer.hasMovieHint(alias)) {
        for (final name in AnimeAliasCatalog.aliasesFor(alias)) {
          add(name, 3);
        }
      }
    }
    // Ordinary synonyms belong to the alias tier. Keep the original
    // spelling and its season-base form ahead of new catalog translations.
    if (!installment && aliases == null) {
      for (final name in catalog) {
        add(name, 3);
      }
    }
    // Preserve the legacy tier order for short plans. A paged probe may
    // spend an extra attempt on page two of its primary keyword.
    if (originalTitle != null && steps.length >= keywordLimit) {
      final key = sanitize(originalTitle).toLowerCase();
      final index = steps.indexWhere((step) => step.query.toLowerCase() == key);
      if (index >= keywordLimit - 1) {
        final original = steps.removeAt(index);
        steps.insert(1, (query: original.query, tier: 0));
      }
    }
    return StreamSearchQueryPlan._(List.unmodifiable(steps));
  }

  static List<String> fromAliases(List<String> aliases, {Iterable<String> rememberedQueries = const []}) {
    final names = aliases.where((s) => sanitize(s).isNotEmpty).toList();
    if (names.isEmpty) return const [];
    // History expansion can put stripped aliases before the real title.
    // Preserve the caller's short primary for abbreviated history labels.
    final primary = _letter.allMatches(names.first).length < 3
        ? names.first
        : names.firstWhere(
            (s) => stripStreamSeasonBaseAlias(s) == names.first,
            orElse: () => names.first,
          );
    if (primary != names.first) {
      final compact = _compactSeason(AnimeAliasCatalog.aliasesFor(primary), null);
      if (compact != null && !names.contains(compact)) names.add(compact);
    }
    return plan(title: primary, aliases: names.length == 1 ? null : names,
        originalTitle: aliases is StreamWorkAliases ? aliases.originalTitle : null,
        rememberedQueries: rememberedQueries);
  }
}
