import 'dart:convert';

final _titleSeparators = RegExp(r'[\p{P}\p{Z}\s]+', unicode: true);

String deriveSeriesDedupKey({
  int? bangumiSubjectId,
  String? bangumiChineseTitle,
  required String fallbackNormalizedTitle,
}) {
  if (bangumiSubjectId != null && bangumiSubjectId > 0) {
    return 'bangumi:$bangumiSubjectId';
  }
  final chinese = _normalizeTitle(bangumiChineseTitle ?? '');
  final title = chinese.isNotEmpty
      ? chinese
      : _normalizeTitle(fallbackNormalizedTitle);
  return title.isEmpty ? '' : 'title:$title';
}

String _normalizeTitle(String title) {
  final halfWidth = String.fromCharCodes(title.runes.map(
    (rune) => rune >= 0xff01 && rune <= 0xff5e ? rune - 0xfee0 : rune,
  ));
  return halfWidth.toLowerCase().replaceAll(_titleSeparators, '');
}

/// Stable, fixed-length FNV-1a key. The input never becomes part of the name.
String deriveThumbnailCacheKey(String mediaIdentityOrPathKey) {
  var hash = BigInt.parse('cbf29ce484222325', radix: 16);
  final prime = BigInt.parse('100000001b3', radix: 16);
  for (final byte in utf8.encode(mediaIdentityOrPathKey)) {
    hash = ((hash ^ BigInt.from(byte)) * prime).toUnsigned(64);
  }
  return hash.toRadixString(16).padLeft(16, '0');
}

/// Returns the newest entry per series in descending watch order.
///
/// Relates legacy title-only entries to a known series when the alias is
/// unambiguous. Different Bangumi subjects always remain distinct.
List<T> deduplicateRecentWatch<T>(
  Iterable<T> entries, {
  required ({int? subjectId, String? chineseTitle, String fallbackTitle})
      Function(T) series,
  required DateTime Function(T) lastOpenedAt,
}) {
  final sorted = entries.map((entry) {
    final info = series(entry);
    final fallback = deriveSeriesDedupKey(
      fallbackNormalizedTitle: info.fallbackTitle,
    );
    final chinese = deriveSeriesDedupKey(
      fallbackNormalizedTitle: info.chineseTitle ?? '',
    );
    final key = deriveSeriesDedupKey(
      bangumiSubjectId: info.subjectId,
      bangumiChineseTitle: info.chineseTitle,
      fallbackNormalizedTitle: info.fallbackTitle,
    );
    return (entry: entry, key: key, fallback: fallback, chinese: chinese);
  }).toList()
    ..sort((a, b) => lastOpenedAt(b.entry).compareTo(lastOpenedAt(a.entry)));
  final subjectsByTitle = <String, Set<String>>{};
  for (final entry in sorted) {
    if (!entry.key.startsWith('bangumi:')) continue;
    for (final alias in [entry.fallback, entry.chinese]) {
      if (alias.isNotEmpty) (subjectsByTitle[alias] ??= {}).add(entry.key);
    }
  }

  final seen = <String>{};
  return [
    for (final entry in sorted)
      if (_keepEntry(entry.key, entry.fallback, subjectsByTitle, seen))
        entry.entry,
  ];
}

bool _keepEntry(
  String key,
  String fallback,
  Map<String, Set<String>> subjectsByTitle,
  Set<String> seen,
) {
  if (key.isEmpty) return true;
  if (key.startsWith('bangumi:')) return seen.add(key);
  final subjects = <String>{
    ...?subjectsByTitle[key],
    ...?subjectsByTitle[fallback],
  };
  return seen.add(subjects.length == 1 ? subjects.single : key);
}
