import 'package:vela_core/vela_core.dart';

enum StreamEpisodeKind { episode, movie, special, ova, recap, segment }

enum StreamSegmentPart { none, first, middle, last }

final RegExp _sxeSeason = RegExp(r'(?<![a-z0-9])s(\d{1,2})\s*e(\d{1,4})(?![0-9])', caseSensitive: false);
final RegExp _seasonPrefix = RegExp(r'(?<![a-z0-9])s(?:eason)?\s*[._-]?\s*(\d{1,2})(?![0-9a-z])', caseSensitive: false);
final RegExp _ordinalSeason = RegExp(r'(?<![0-9])(\d{1,2})\s*(?:st|nd|rd|th)\s+season(?![a-z])', caseSensitive: false);
final RegExp _chineseSeason = RegExp(r'第\s*([0-9]{1,2}|[零〇一二两兩三四五六七八九十百]+)\s*(?:季|期|部(?!分))');
final RegExp _arabicPeriodSeason = RegExp(r'(?<![0-9])([0-9]{1,2})\s*期');
final _romanSeason = RegExp(r'(?<![a-z0-9])(?:iii|ii|iv|v)(?![a-z0-9])');
final _bareSeason = RegExp(r'\s+([1-9]\d?)$');
final _cour = RegExp(r'第\s*([0-9]{1,2}|[零〇一二两三四五六七八九十]+)\s*(?:部分|クール)');
final _arc = RegExp(r'最终季|完结篇|前篇|后篇|\[\s*re\s*\]');
final _edition = RegExp(r'国配|粤配|中配|台配|国语|粤语|解说|预告|(?<![a-z])pv(?![a-z])|花絮|剪辑|真人');

Set<String> editions(String title) => {for (final m in _edition.allMatches(canonicalTitle(title))) m[0]!};

// Explicit release markers differ from a presentation preference such as a dub.
// Descriptions can occupy the subtitle field, so only accept labels there.
const _remakeMarker = r'(?:重[制製]版|重[制製][动動][画畫]|リメイク版|(?<![a-z])remake(?![a-z]))';
const _releaseTags = r'(?:[\s·:：/-]*(?:[国國粤粵日][语語]|[国國粤粵中台]配|中字|'
    r'[0-9]{3,4}[pi]|[48]k|[线線]路\s*[0-9]{1,3}))*';
const _releaseEnd = r'(?=$|[\s\]】)）:：·/-])';
final _remake = RegExp('$_remakeMarker$_releaseTags$_releaseEnd', caseSensitive: false);
final _original = RegExp('原版$_releaseTags$_releaseEnd', caseSensitive: false);
final _remakeLabel = RegExp(
  r'^\s*[【(（\[]?\s*' '$_remakeMarker$_releaseTags' r'\s*[】)）\]]?\s*$',
  caseSensitive: false,
);

bool candidateRemake(String title, String? subtitle) =>
    _remake.hasMatch(title) || (subtitle != null && _remakeLabel.hasMatch(subtitle));

// Generated season bases and translated names have no authority over one
// another. Mixed evidence without a primary title requires explicit selection.
bool? expectedRemake(String? primary, List<String> aliases) {
  if (primary != null && primary.trim().isNotEmpty) return _remake.hasMatch(primary);
  final versions = {for (final name in aliases) if (name.trim().isNotEmpty) _remake.hasMatch(name)};
  return versions.length == 1 ? versions.single : null;
}

bool remakeConflict(bool? expected, List<String> titles, String? subtitle) {
  if (expected == null) return false;
  final marked = candidateRemake(titles.first, subtitle);
  // An alternate can signal a conflict, never authorize a different release.
  if (expected) return !marked || _original.hasMatch(titles.first);
  return marked || titles.skip(1).any(_remake.hasMatch);
}

bool conflictingRelease(bool? expected, String label) =>
    expected == true ? _original.hasMatch(label) : _remake.hasMatch(label);

Set<String> arcs(String title, {String? fallback}) {
  final value = canonicalTitle(title);
  final markers = {for (final m in _arc.allMatches(value)) m[0]!.replaceAll(' ', '')};
  return markers.isEmpty && fallback != null ? arcs(fallback) : markers;
}

Set<int> workParts(String title) {
  final value = canonicalTitle(title);
  return {
    for (final pattern in [_partSeason, _cour])
      for (final m in pattern.allMatches(value)) ?(int.tryParse(m[1]!) ?? _parseChineseNumeral(m[1]!)),
  };
}

bool isExtra(String name) => RegExp(r'预告|真人|剪辑|花絮|解说|(?<![a-z])(?:pv|trailer)(?![a-z])').hasMatch(canonicalTitle(name));

// Volume numbers are packaging metadata, never part/season evidence.
final _volume = RegExp(r'(?<![a-z0-9])vol\s*[._-]?\s*\d{1,3}(?![a-z0-9])', caseSensitive: false);
String _withoutParts(String title) =>
    title.replaceAll(_partSeason, ' ').replaceAll(_cour, ' ').replaceAll(_volume, ' ').trim();

bool isCollection(String title) => canonicalTitle(title).contains('合集');

String _workName(String title) =>
    _applyRemovals(title.replaceAll(_edition, ' ').replaceAll(_arc, ' '), _releaseTagRemoval).trim();

Set<int> workSeasons(String canonical) {
  final cleaned = _withoutParts(_workName(canonical));
  final seasons = parseSeasons(cleaned);
  final bare = _bareSeason.firstMatch(cleaned);
  if (bare != null && RegExp(r'\p{L}', unicode: true).hasMatch(cleaned.substring(0, bare.start))) {
    seasons.add(int.parse(bare[1]!));
  }
  return seasons;
}

final RegExp _partSeason = RegExp(r'(?<![a-z0-9])(?:part|cour)\s*[._-]?\s*([0-9]{1,2})(?![0-9])', caseSensitive: false);
final RegExp _specialMarker = RegExp(
  r'(?<![a-z])(?:sp|specials?)(?=$|[^a-z])|特别篇|特別篇|特别编|番外篇|番外|小剧场|小劇場|特典',
  caseSensitive: false,
);
final RegExp _ovaMarker = RegExp(r'(?<![a-z])(?:ova|oad)(?=$|[^a-z])', caseSensitive: false);
final RegExp _recapMarker = RegExp(r'总集篇?|總集篇?|recap', caseSensitive: false);
final RegExp movieLabel = RegExp(r'正片|全片');

final List<RegExp> _seasonRemoval = <RegExp>[
  _sxeSeason,
  _seasonPrefix,
  _ordinalSeason,
  _chineseSeason,
  _arabicPeriodSeason,
  _romanSeason,
  _cour,
  _partSeason,
  _volume,
];
final List<RegExp> _releaseTagRemoval = <RegExp>[
  RegExp(r'无修版|无修|未删减|未刪減|国语|國語|粤语|粵語|日配|中配|完结|完結|tv版|全集|高清|超清|蓝光|藍光', caseSensitive: false),
  RegExp(r'更新至第?[0-9]+[集话話]?|全[0-9]+[集话話]?|连载中|連載中|日语中字|日語中字|中字|简中|簡中|繁中|抢先版|先导|先導', caseSensitive: false),
  RegExp(r'(?<![0-9])(?:19|20)[0-9]{2}(?![0-9])'),
];
final RegExp _singleFeatureToken = RegExp(
  r'正片|全片|全集|高清|超清|蓝光|藍光|2160p|1440p|1080p|720p|480p|4k|uhd|fhd|bdrip|web[\s-]*dl|webrip|bd|hd|tc|ts',
  caseSensitive: false,
);

bool isSingleFeatureChapterLabel(String canonical) {
  if (!_singleFeatureToken.hasMatch(canonical)) return false;
  final stripped = chapterBaseCompact(canonical).replaceAll(_singleFeatureToken, '');
  return stripped.isEmpty;
}

/// Extracts explicit season numbers declared in a work/search item title.
Set<int> extractExplicitStreamSeasonNumbers(String title) {
  final trimmed = title.trim();
  if (trimmed.isEmpty) return const <int>{};
  return Set<int>.unmodifiable(workSeasons(canonicalTitle(trimmed)));
}

final List<RegExp> _kindRemoval = <RegExp>[
  RegExp(r'(?<![a-z])(?:the\s+movie|movies?|gekijou?ban|specials?|sp|ova|oad|recap)(?![a-z0-9])', caseSensitive: false),
  RegExp(r'剧场版|劇場版|电影版|電影版|正片|全片|特别篇|特別篇|特别编|番外篇|番外|小剧场|小劇場|特典|总集篇|總集篇|总集|總集'),
];
final List<RegExp> _episodePatterns = <RegExp>[
  RegExp(r'第\s*([0-9]{1,4}|[零〇一二两兩三四五六七八九十百]+)\s*[话話集回]'),
  RegExp(r'(?<![a-z0-9])(?:episode|ep)\s*[._-]?\s*(\d{1,4})(?![0-9])', caseSensitive: false),
  RegExp(r'(?<![a-z0-9])e(\d{1,4})(?![0-9])', caseSensitive: false),
  RegExp(r'(?<![a-z0-9])(?:sp|ova|oad)\s*[._-]?\s*(\d{1,4})(?![0-9])', caseSensitive: false),
  RegExp(r'([0-9]{1,4})\s*[话話集回]'),
  RegExp(r'(?<![0-9])([零〇一二两兩三四五六七八九十百]+)\s*[话話集回]'),
  RegExp(r'#\s*(\d{1,4})(?![0-9])'),
  RegExp(r'[\[【]\s*0*(\d{1,3})(?:\s*v\d+)?\s*[\]】]'),
];
final RegExp _chapterRangeUnit = RegExp(r'第\s*\d{1,3}\s*[-~～–—]\s*(?:第\s*)?\d{1,3}\s*[话話集回]');
final RegExp _bareRange = RegExp(r'^0*\d{1,3}\s*[-~～–—]\s*0*\d{1,3}$');
final List<RegExp> _episodeRemoval = <RegExp>[
  _chapterRangeUnit,
  RegExp(r'第\s*(?:[0-9]{1,4}|[零〇一二两兩三四五六七八九十百]+)\s*[话話集回]'),
  RegExp(r'(?<![a-z0-9])(?:episode|ep)\s*[._-]?\s*\d{1,4}(?![0-9])', caseSensitive: false),
  RegExp(r'(?<![a-z0-9])e\d{1,4}(?![0-9])', caseSensitive: false),
  RegExp(r'(?<![a-z0-9])(?:sp|ova|oad)\s*[._-]?\s*\d{1,4}(?![0-9])', caseSensitive: false),
  RegExp(r'\d{1,4}\s*[话話集回]'),
  RegExp(r'#\s*\d{1,4}(?![0-9])'),
  RegExp(r'[\[【]\s*0*\d{1,3}(?:\s*v\d+)?\s*[\]】]'),
];
final RegExp _segmentFirst = RegExp(
  r'(?:前|上)(?:篇|編|编|部|段|半|集|话|話|回)|(?<![a-z])first\s+part(?![a-z])|(?:^|[\s\[\]()（）【】._-])(?:前|上)(?=$|[\s\[\]()（）【】._-])',
  caseSensitive: false,
);
final RegExp _segmentMiddle = RegExp(r'中(?:篇|編|编|部|段|半|集|话|話|回)|(?<![a-z])middle\s+part(?![a-z])', caseSensitive: false);
final RegExp _segmentLast = RegExp(
  r'(?:后|後|下)(?:篇|編|编|部|段|半|集|话|話|回)|(?<![a-z])(?:last|second)\s+part(?![a-z])|(?:^|[\s\[\]()（）【】._-])(?:后|後|下)(?=$|[\s\[\]()（）【】._-])',
  caseSensitive: false,
);
final List<RegExp> _segmentNumberPatterns = <RegExp>[
  RegExp(r'(?<![a-z])part\s*[._-]?\s*(\d{1,2})(?![0-9])', caseSensitive: false),
  RegExp(r'第\s*([0-9]{1,2}|[零〇一二两兩三四五六七八九十百]+)\s*段'),
];
final List<RegExp> _segmentRemoval = <RegExp>[
  RegExp(r'(?:前|上|后|後|下|中)(?:篇|編|编|部|段|半|集|话|話|回)'),
  RegExp(r'(?<![a-z])(?:first|last|second|middle)\s+part(?![a-z])', caseSensitive: false),
  RegExp(r'(?<![a-z])part\s*[._-]?\s*\d{1,2}(?![0-9])', caseSensitive: false),
  RegExp(r'第\s*(?:[0-9]{1,2}|[零〇一二两兩三四五六七八九十百]+)\s*段'),
  RegExp(r'(?:^|[\s\[\]()（）【】._-])(?:前|上|后|後|下|中)(?=$|[\s\[\]()（）【】._-])'),
];
final RegExp _techToken = RegExp(
  r'(?<![a-z0-9])(?:2160p|1440p|1080p|720p|480p|4k|uhd|fhd|hd|hevc|avc|av1|h\.?26[45]|x26[45]|web[\s-]*dl|webrip|bdrip|blu[\s-]*ray|bd|dvd|tv|mp4|mkv|10bit|8bit|aac|flac|v\d+)(?![a-z0-9])',
  caseSensitive: false,
);

String canonicalTitle(String input) {
  final symbols = MediaTitleSanitizer.normalizeTitleSymbols(
    input
        .trim()
        .replaceAll(RegExp(r'(?<![a-z])(?:the +)?final +season(?![a-z])', caseSensitive: false), '最终季')
        .replaceAllMapped(RegExp('[ⅡⅢⅣⅤⅱⅲⅳⅴ]'), (m) => ' ${m[0]!.toUpperCase()} '),
  );
  return DanmakuTextConverter.convert(symbols, DanmakuScriptMode.toSimplified).toLowerCase();
}

String _spacedify(String input) => input.toLowerCase().replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ').trim();

String compact(String input) => _spacedify(canonicalTitle(input)).replaceAll(' ', '');

String _stripBrackets(String canonical) {
  final stripped = canonical.replaceAll(RegExp(r'\[[^\]]*\]'), ' ').replaceAll(RegExp(r'【[^】]*】'), ' ');
  if (!RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(stripped)) {
    return canonical;
  }
  return stripped;
}

String _applyRemovals(String input, Iterable<RegExp> patterns) {
  var result = input;
  for (final pattern in patterns) {
    result = result.replaceAll(pattern, ' ');
  }
  return result;
}

String _compactWithTech(String input) {
  var spaced = _spacedify(input);
  spaced = spaced.replaceAll(_techToken, ' ');
  return spaced.replaceAll(' ', '');
}

String searchBaseCompact(String canonical) => searchBaseWords(canonical).replaceAll(' ', '');

String searchBaseWords(String canonical) {
  if (RegExp(r'^\d+$').hasMatch(canonical)) return canonical;
  var working = _stripBrackets(_workName(canonical)).replaceAll('合集', ' ');
  working = _applyRemovals(working, _seasonRemoval).trim().replaceFirst(_bareSeason, '');
  working = _applyRemovals(working, _kindRemoval);
  working = _applyRemovals(working, _releaseTagRemoval);
  return _spacedify(working).replaceAll(_techToken, ' ').trim();
}

String chapterBaseCompact(String canonical) {
  var working = _stripBrackets(canonical);
  working = _applyRemovals(working, _seasonRemoval);
  working = _applyRemovals(working, _episodeRemoval);
  working = _applyRemovals(working, _kindRemoval);
  working = _applyRemovals(working, _segmentRemoval);
  working = _applyRemovals(working, _releaseTagRemoval);
  return _compactWithTech(working);
}

Set<int> chapterExplicitSeasons(String rawName) {
  final trimmed = rawName.trim();
  if (trimmed.isEmpty) return const <int>{};
  final baseName = MediaTitleSanitizer.stripVideoExtension(MediaTitleSanitizer.stripDirectory(trimmed));
  return parseSeasons(canonicalTitle(baseName));
}

String? chapterTitlePrefixCompact(String canonical) {
  int? markerStart = _sxeSeason.firstMatch(canonical)?.start;
  final rangeMatch = _chapterRangeUnit.firstMatch(canonical) ?? _bareRange.firstMatch(canonical.trim());
  if (rangeMatch != null) markerStart = rangeMatch.start;
  for (final pattern in _episodePatterns) {
    final match = pattern.firstMatch(canonical);
    if (match != null && (markerStart == null || match.start < markerStart)) {
      markerStart = match.start;
    }
  }
  if (markerStart == null) {
    final trailing = RegExp(r'(?:^|[\s._\-–—])0*(\d{1,3})$').firstMatch(canonical);
    if (trailing != null) markerStart = trailing.start;
  }
  if (markerStart == null) return null;
  if (markerStart <= 0) return '';
  var working = _stripBrackets(canonical.substring(0, markerStart));
  working = _applyRemovals(working, _seasonRemoval);
  working = _applyRemovals(working, _kindRemoval);
  working = _applyRemovals(working, _segmentRemoval);
  working = _applyRemovals(working, _releaseTagRemoval);
  return _compactWithTech(working);
}

List<String> aliasRemovalForms(List<String> aliases) {
  final forms = <String>{};
  for (final alias in aliases) {
    final trimmed = alias.trim();
    if (trimmed.isEmpty) continue;
    final canonical = canonicalTitle(trimmed);
    if (canonical.isNotEmpty) forms.add(canonical);
    final base = _applyRemovals(
      _applyRemovals(
        _applyRemovals(_applyRemovals(_applyRemovals(canonical, _seasonRemoval), _episodeRemoval), _kindRemoval),
        _segmentRemoval,
      ),
      _releaseTagRemoval,
    ).trim();
    if (base.isNotEmpty) forms.add(base);
  }
  final sorted = forms.toList()..sort((a, b) => b.length.compareTo(a.length));
  return sorted;
}

String chapterRemainderCompact(String canonical, List<String> aliasForms) {
  var working = _stripBrackets(canonical);
  for (final form in aliasForms) {
    working = working.replaceAll(form, ' ');
  }
  working = _applyRemovals(working, _seasonRemoval);
  working = _applyRemovals(working, _episodeRemoval);
  working = _applyRemovals(working, _kindRemoval);
  working = _applyRemovals(working, _segmentRemoval);
  working = _applyRemovals(working, _releaseTagRemoval);
  return _compactWithTech(working);
}

Set<int> parseSeasons(String canonical) {
  final seasons = <int>{};
  for (final match in _sxeSeason.allMatches(canonical)) {
    final season = int.tryParse(match[1]!);
    if (season != null) seasons.add(season);
  }
  for (final match in _seasonPrefix.allMatches(canonical)) {
    final season = int.tryParse(match[1]!);
    if (season != null) seasons.add(season);
  }
  for (final match in _ordinalSeason.allMatches(canonical)) {
    final season = int.tryParse(match[1]!);
    if (season != null) seasons.add(season);
  }
  for (final match in _chineseSeason.allMatches(canonical)) {
    final token = match[1]!;
    final season = int.tryParse(token) ?? _parseChineseNumeral(token);
    if (season != null) seasons.add(season);
  }
  for (final match in _arabicPeriodSeason.allMatches(canonical)) {
    final season = int.tryParse(match[1]!);
    if (season != null) seasons.add(season);
  }
  for (final match in _romanSeason.allMatches(canonical)) {
    seasons.add(const {'ii': 2, 'iii': 3, 'iv': 4, 'v': 5}[match[0]]!);
  }
  if (seasons.isEmpty) {
    final fallback = MediaTitleSanitizer.extractSeasonHint(_withoutParts(canonical));
    if (fallback != null) seasons.add(fallback);
  }
  return seasons;
}

bool isBareEpisodeNumber(String canonical) => RegExp(r'^\d{1,3}$').hasMatch(_spacedify(canonical));

({Set<int> numbers, bool hasRange}) parseEpisodes(String canonical) {
  final trimmed = canonical.trim();
  if (_chapterRangeUnit.hasMatch(canonical) || _bareRange.hasMatch(trimmed)) {
    return (numbers: const <int>{}, hasRange: true);
  }
  final numbers = <int>{};
  void add(String token) {
    if (token.isEmpty) return;
    final value = int.tryParse(token) ?? _parseChineseNumeral(token);
    if (value != null) numbers.add(value);
  }

  for (final match in _sxeSeason.allMatches(canonical)) {
    add(match[2]!);
  }
  for (final pattern in _episodePatterns) {
    for (final match in pattern.allMatches(canonical)) {
      add(match[1] ?? '');
    }
  }
  if (numbers.isEmpty) {
    final spaced = _spacedify(_withoutParts(canonical));
    if (RegExp(r'^\d{1,3}$').hasMatch(spaced)) {
      add(spaced);
    } else {
      final trailing = RegExp(r'(?:^|[\s._\-–—])0*(\d{1,3})$').firstMatch(spaced);
      if (trailing != null) add(trailing[1] ?? '');
    }
  }
  return (numbers: numbers, hasRange: false);
}

({Set<StreamSegmentPart> parts, Set<int> numbers}) parseSegments(String canonical) {
  canonical = _withoutParts(canonical);
  final parts = <StreamSegmentPart>{};
  if (_segmentFirst.hasMatch(canonical)) parts.add(StreamSegmentPart.first);
  if (_segmentMiddle.hasMatch(canonical)) parts.add(StreamSegmentPart.middle);
  if (_segmentLast.hasMatch(canonical)) parts.add(StreamSegmentPart.last);
  final numbers = <int>{};
  for (final pattern in _segmentNumberPatterns) {
    for (final match in pattern.allMatches(canonical)) {
      final token = match[1] ?? '';
      final value = int.tryParse(token) ?? _parseChineseNumeral(token);
      if (value != null) numbers.add(value);
    }
  }
  return (parts: parts, numbers: numbers);
}

Set<StreamEpisodeKind> detectKinds(String canonical) {
  final kinds = <StreamEpisodeKind>{};
  if (MediaTitleSanitizer.hasMovieHint(canonical) || movieLabel.hasMatch(canonical)) {
    kinds.add(StreamEpisodeKind.movie);
  }
  if (_specialMarker.hasMatch(canonical)) {
    kinds.add(StreamEpisodeKind.special);
  }
  if (_ovaMarker.hasMatch(canonical)) {
    kinds.add(StreamEpisodeKind.ova);
  }
  if (_recapMarker.hasMatch(canonical)) {
    kinds.add(StreamEpisodeKind.recap);
  }
  return kinds;
}

int? _parseChineseNumeral(String raw) {
  final token = raw.trim();
  if (token.isEmpty) return null;
  const digits = <String, int>{
    '零': 0,
    '〇': 0,
    '一': 1,
    '二': 2,
    '兩': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };
  if (token.length == 1) {
    if (token == '十') return 10;
    if (token == '百') return 100;
    return digits[token];
  }
  var total = 0;
  var current = 0;
  var hasDigit = false;
  var seenTen = false;
  var seenHundred = false;
  for (final ch in token.split('')) {
    final digit = digits[ch];
    if (digit != null) {
      if (digit == 0) {
        if (hasDigit) return null;
        continue;
      }
      if (hasDigit) return null;
      current = digit;
      hasDigit = true;
    } else if (ch == '十') {
      if (seenTen) return null;
      final tens = hasDigit ? current : 1;
      total += tens * 10;
      current = 0;
      hasDigit = false;
      seenTen = true;
    } else if (ch == '百') {
      if (seenHundred) return null;
      final hundreds = hasDigit ? current : 1;
      total += hundreds * 100;
      current = 0;
      hasDigit = false;
      seenHundred = true;
    } else {
      return null;
    }
  }
  if (hasDigit) total += current;
  return total;
}
