import 'package:vela_core/vela_core.dart';

/// Pure title expansion and comparison for sidecar searches.
abstract final class DanmuSearchTerms {
  static const int _maxSearchKeywords = 4;

  static ({
    List<String> tier1,
    List<String> tier2,
    String scoringQueryTitle,
    List<String> queryAliases,
    List<String> matchTitles,
  }) buildSearchPlan(
    String primary,
    String fileName, [
    List<String> extraTitles = const <String>[],
  ]) {
    final trimmedPrimary = primary.trim();
    final fileClaims = MediaTitleSanitizer.parseFilename(fileName);
    final parsedFileTitle = fileClaims.cleanSeriesTitle.trim();

    final primaryCandidates = trimmedPrimary.isNotEmpty
        ? MediaTitleSanitizer.buildSearchCandidates(trimmedPrimary)
        : const <String>[];
    final fileCandidates = parsedFileTitle.isNotEmpty &&
            parsedFileTitle.toLowerCase() != trimmedPrimary.toLowerCase()
        ? MediaTitleSanitizer.buildSearchCandidates(parsedFileTitle)
        : const <String>[];

    final tier1 = <String>[];
    final tier2 = <String>[];
    final seenKeywords = <String>{};

    bool addKeyword(List<String> target, String? raw) {
      if (seenKeywords.length >= _maxSearchKeywords) return false;
      final trimmed = (raw ?? '').trim();
      if (trimmed.isEmpty) return false;
      if (!seenKeywords.add(trimmed.toLowerCase())) return false;
      target.add(trimmed);
      return true;
    }

    final cleanExtraTitles = <String>[];
    final seenExtra = <String>{};
    for (final raw in extraTitles) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      if (seenExtra.add(trimmed.toLowerCase())) {
        cleanExtraTitles.add(trimmed);
      }
    }

    if (cleanExtraTitles.isNotEmpty) {
      addKeyword(tier1, cleanExtraTitles.first);
    }
    if (primaryCandidates.isNotEmpty) {
      addKeyword(tier1, primaryCandidates.first);
    }
    if (fileCandidates.isNotEmpty) {
      addKeyword(tier1, fileCandidates.first);
    }
    for (final extra in cleanExtraTitles.skip(1)) {
      addKeyword(tier1, extra);
    }

    for (final candidate in primaryCandidates.skip(1)) {
      addKeyword(tier2, candidate);
    }
    for (final candidate in fileCandidates.skip(1)) {
      addKeyword(tier2, candidate);
    }

    if (tier1.isEmpty && tier2.isEmpty) {
      addKeyword(tier1, _titleFromFileName(fileName));
    }

    final rawScoringBase = trimmedPrimary.isNotEmpty
        ? trimmedPrimary
        : (parsedFileTitle.isNotEmpty
              ? parsedFileTitle
              : (cleanExtraTitles.isNotEmpty
                    ? cleanExtraTitles.first
                    : _titleFromFileName(fileName)));
    final fileSeason = fileClaims.seasonNumber;
    final scoringQueryTitle = rawScoringBase.isNotEmpty &&
            fileSeason != null &&
            fileSeason >= 2 &&
            MediaTitleSanitizer.extractSeasonHint(rawScoringBase) == null
        ? '$rawScoringBase S$fileSeason'
        : rawScoringBase;

    final queryAliases = <String>[];
    final seenAliases = <String>{};
    void addAlias(String? raw) {
      final trimmed = (raw ?? '').trim();
      if (trimmed.isEmpty) return;
      if (!seenAliases.add(trimmed.toLowerCase())) return;
      queryAliases.add(trimmed);
    }

    for (final extra in cleanExtraTitles) {
      addAlias(extra);
    }
    for (final candidate in primaryCandidates) {
      addAlias(candidate);
    }
    for (final candidate in fileCandidates) {
      addAlias(candidate);
    }
    addAlias(parsedFileTitle);

    final matchTitles = <String>[
      if (trimmedPrimary.isNotEmpty) trimmedPrimary,
      ...queryAliases,
    ];

    return (
      tier1: tier1,
      tier2: tier2,
      scoringQueryTitle: scoringQueryTitle,
      queryAliases: queryAliases,
      matchTitles: matchTitles,
    );
  }

  static String _titleFromFileName(String fileName) {
    var value = fileName;
    value = value.replaceAll(RegExp(r'\[[^\]]*\]'), ' ');
    value = value.replaceAll(RegExp(r'【[^】]*】'), ' ');
    value = value.replaceAll(RegExp(r'\([^)]*\)'), ' ');
    value = value.replaceAll(RegExp(r'（[^）]*）'), ' ');
    value = value.replaceAll(RegExp(r'\.[A-Za-z0-9]{1,5}$'), ' ');
    value = value.replaceAll(RegExp(r'\s+-\s+\d+.*$'), ' ');
    return value.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static List<String> titleBases(List<String> titles) {
    final bases = <String>[];
    final seenBases = <String>{};
    void addBase(String raw) {
      final base = baseTitleOf(raw);
      if (base.isEmpty || !seenBases.add(base)) return;
      bases.add(base);
    }

    for (final raw in titles) {
      addBase(raw);
      final split = MediaTitleSanitizer.splitMixedScriptTitle(raw);
      if (split != null) {
        addBase(split.cjkSegment);
        addBase(split.spacedFullTitle);
        final latinAlphaNum =
            split.latinSegment.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
        if (latinAlphaNum.length >= 4) {
          addBase(split.latinSegment);
        }
      }
    }
    return bases;
  }

  static String cleanProviderTitle(String raw) {
    var value = raw.trim();
    value = value.replaceAll(RegExp(r'【[^】]*】'), ' ');
    value = value.replaceAll(RegExp(r'（[^）]*）'), ' ');
    value = value.replaceAll(RegExp(r'\([^)]*\)'), ' ');
    value = value.replaceAll(
      RegExp(r'\bfrom\s+\S+', caseSensitive: false),
      ' ',
    );
    return value.trim();
  }

  static String baseTitleOf(String raw) {
    var value = cleanProviderTitle(raw);
    value = value.replaceAll(
      RegExp(r'第\s*[一二三四五六七八九十百\d]+\s*[季部]\s*$'),
      ' ',
    );
    value = value.replaceAll(
      RegExp(r'\d+(?:st|nd|rd|th)?\s*season\s*$', caseSensitive: false),
      ' ',
    );
    value = value.replaceAll(
      RegExp(r'\bS\d+\s*$', caseSensitive: false),
      ' ',
    );
    return value
        .replaceAll(RegExp(r'[？?！!]+$'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .toLowerCase();
  }

  static int seasonOf(String raw) {
    final chinese = RegExp(r'第\s*([一二三四五六七八九十百\d]+)\s*[季部]')
        .firstMatch(raw);
    if (chinese != null) {
      final parsed = _parseNumberToken(chinese.group(1)!);
      if (parsed > 0) return parsed;
    }
    final latin =
        RegExp(r'(?:Season|S)\s*(\d+)', caseSensitive: false).firstMatch(raw);
    if (latin != null) {
      final parsed = int.tryParse(latin.group(1)!);
      if (parsed != null && parsed > 0) return parsed;
    }
    return 1;
  }

  static int _parseNumberToken(String token) {
    final asInt = int.tryParse(token);
    if (asInt != null) return asInt;
    const digits = <String, int>{
      '一': 1,
      '二': 2,
      '三': 3,
      '四': 4,
      '五': 5,
      '六': 6,
      '七': 7,
      '八': 8,
      '九': 9,
    };
    if (token == '十') return 10;
    if (token.contains('十')) {
      final parts = token.split('十');
      final tens = parts.first.isEmpty ? 1 : (digits[parts.first] ?? 0);
      final ones = parts.length > 1 && parts[1].isNotEmpty
          ? (digits[parts[1]] ?? 0)
          : 0;
      return tens * 10 + ones;
    }
    return digits[token] ?? 0;
  }

  static bool similarTitle(
    String queryBase,
    String candidateBase,
    List<String> aliases,
  ) {
    if (queryBase.isEmpty || candidateBase.isEmpty) return false;
    bool matches(String a, String b) {
      if (a.isEmpty || b.isEmpty) return false;
      if (a == b) return true;
      return b.contains(a) || a.contains(b);
    }

    if (matches(queryBase, candidateBase)) return true;
    final candidateSplit =
        MediaTitleSanitizer.splitMixedScriptTitle(candidateBase);
    if (candidateSplit != null) {
      final cjk = baseTitleOf(candidateSplit.cjkSegment);
      final latin = baseTitleOf(candidateSplit.latinSegment);
      final latinAlphaNum =
          latin.replaceAll(RegExp(r'[^a-z0-9]'), '');
      if (matches(queryBase, cjk) ||
          (latinAlphaNum.length >= 4 && matches(queryBase, latin))) {
        return true;
      }
    }
    for (final alias in aliases) {
      final aliasBase = baseTitleOf(alias);
      if (matches(queryBase, aliasBase)) return true;
      final aliasSplit = MediaTitleSanitizer.splitMixedScriptTitle(aliasBase);
      if (aliasSplit != null) {
        final cjk = baseTitleOf(aliasSplit.cjkSegment);
        final latin = baseTitleOf(aliasSplit.latinSegment);
        final latinAlphaNum =
            latin.replaceAll(RegExp(r'[^a-z0-9]'), '');
        if (matches(queryBase, cjk) ||
            (latinAlphaNum.length >= 4 && matches(queryBase, latin))) {
          return true;
        }
      }
    }
    return false;
  }
}
