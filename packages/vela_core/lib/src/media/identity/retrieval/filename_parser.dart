import '../../../danmaku/danmaku_text_converter.dart';
import '../../media_display_info.dart';

import '../model.dart';
import 'patterns.dart';

final _space = RegExp(r'[\s_]+');
final _trim = RegExp(r'^[\s._-]+|[\s._-]+$');
final _decimal = RegExp(r'\d+(?:\.\d+)?');
final _range = RegExp(r'[-~～–—至]');
final _word = RegExp('[a-z0-9]');
final _digits = RegExp(r'^\d');
const _maxOrdinal = 2147483647;
const _hanDigits = '零一二三四五六七八九';
const _nonzero = '[一二三四五六七八九]';
final _placeValue = RegExp(
  '^(?:$_nonzero?百(?:零$_nonzero|$_nonzero十$_nonzero?)?|'
  '$_nonzero?十$_nonzero?)\$',
);
final _emptyTag = RegExp(r'^[\s.+&/|,-]*$');
final _releaseTail = RegExp(r'[\s.]+$');
String literal(String text) => text.replaceAll(_space, '');
String _simplify(String text) =>
    DanmakuTextConverter.convert(text, DanmakuScriptMode.toSimplified);
String fold(String text) =>
    _simplify(MediaTitleSanitizer.normalizeTitleSymbols(text).toLowerCase());

String _token(Match m) => m
    .groups([for (var i = 1; i <= m.groupCount; i++) i])
    .whereType<String>()
    .first;

int? _ordinal(String value) {
  if (_digits.hasMatch(value)) return int.tryParse(value);
  if (romans.contains(value)) return romans.indexOf(value) + 1;
  if (['前篇', '上篇', '前编', '前半'].contains(value)) return 1;
  if (['后篇', '下篇', '后编', '后半'].contains(value)) return 2;
  final token = value.replaceAll('〇', '零').replaceAll('两', '二');
  if (!token.contains('十') && !token.contains('百')) {
    var number = 0;
    for (final c in token.split('')) {
      final digit = _hanDigits.indexOf(c);
      if (digit < 0) return null;
      number = number * 10 + digit;
      if (number > _maxOrdinal) return null;
    }
    return number;
  }
  if (!_placeValue.hasMatch(token)) return null;
  var total = 0, digit = 0;
  for (final c in token.split('')) {
    if (c == '百' || c == '十') {
      total += (digit == 0 ? 1 : digit) * (c == '百' ? 100 : 10);
      digit = 0;
    } else {
      digit = _hanDigits.indexOf(c);
    }
  }
  return total + digit;
}

/// Find the longest literal title before interpreting any of its digits,
/// brackets, episode-like words or technical abbreviations as metadata.
(int, int)? _titleSpan(String text, Set<String> names, int longest) {
  var start = 0;
  while (start < text.length) {
    var label = '', end = start;
    for (var i = start; i < text.length && label.length < longest; i++) {
      if (text[i] == ' ') continue;
      label += text[i];
      if (i + 1 < text.length &&
          _word.hasMatch(text[i]) &&
          _word.hasMatch(text[i + 1])) {
        continue;
      }
      if (names.contains(label)) end = i + 1;
    }
    if (end > start) return (start, end);
    final tag = bracket.matchAsPrefix(text, start);
    if (tag != null) {
      final inner = _token(tag);
      if (names.contains(literal(inner))) return (start + 1, tag.end - 1);
      start = tag.end;
    } else {
      final prefix = [
        ...kindRules.values,
        ...editionRules.values,
        year,
      ].map((p) => p.matchAsPrefix(text, start)).whereType<Match>().firstOrNull;
      if (prefix == null) break;
      start = prefix.end;
    }
    while (start < text.length && text[start] == ' ') {
      start++;
    }
  }
  return null;
}

// A slash can be a directory separator, a title character, a bilingual
// separator or an episode list. Only the basename may assert metadata.
String _basename(
  String text,
  Set<String> names,
  int longest,
  bool Function(String, String) shareId,
) {
  text = text.substring(text.lastIndexOf('\\') + 1);
  if (!text.contains('/')) return text;
  final tags = bracket.allMatches(text).toList();
  var start = 0;
  for (final m in '/'.allMatches(text)) {
    final i = m.start;
    if (tags.any((tag) => tag.start < i && tag.end > i)) continue;
    if (i > 0 && text[i - 1] == ' ' && text.startsWith(' ', i + 1)) continue;
    final before = text.substring(start, i);
    final after = text.substring(i + 1);
    final left = _titleSpan(text.substring(start), names, longest);
    final right = _titleSpan(after, names, longest);
    if (RegExp(r'\d$').hasMatch(before) &&
        RegExp(r'^(?:ep?|#)?\d').hasMatch(after) &&
        !season.allMatches(before).any((m) => m.end == before.length) &&
        (right == null || (left != null && left.$2 < before.length))) {
      continue;
    }
    if (left != null) {
      if (left.$2 > before.length) continue;
      if (left.$2 == before.length &&
          right != null &&
          right.$1 == 0 &&
          shareId(before.substring(left.$1), after.substring(0, right.$2))) {
        continue;
      }
    }
    start = i + 1;
  }
  return text.substring(start);
}

Parsed parseFilename(
  String raw,
  Set<String> names,
  int longest,
  bool Function(String, String) shareId,
) {
  final changes = <Change>[], conflicts = <String>[];
  var text = raw;
  var marker = '\uE000';
  while (raw.contains(marker)) {
    marker += '\uE000';
  }
  var protected = '';
  String visible(String value) => value.replaceFirst(marker, protected);
  void change(String next, String reason) {
    if (next == text) return;
    changes.add((before: visible(text), after: visible(next), reason: reason));
    text = next;
  }

  void extract(RegExp rule, String reason, void Function(Match m) read) {
    change(
      text.replaceAllMapped(rule, (m) {
        read(m);
        return ' ';
      }),
      reason,
    );
  }

  change(
    MediaTitleSanitizer.normalizeTitleSymbols(text),
    'width and Roman glyphs',
  );
  change(MediaTitleSanitizer.stripVideoExtension(text), 'video extension');
  change(_simplify(text), 'simplified script');
  change(text.toLowerCase(), 'case fold');
  change(text.replaceAll(_space, ' ').trim(), 'separators');
  change(_basename(text, names, longest, shareId), 'basename');
  final span = _titleSpan(text, names, longest);
  if (span != null) {
    protected = text.substring(span.$1, span.$2);
    text = text.replaceRange(span.$1, span.$2, marker);
  }

  final years = <int>{}, seasons = <int>{}, cours = <int>{};
  final kinds = <Kind>{}, editions = <String>{};
  var finalSeason = false, isSequel = false;
  final episodes = <num>[];
  Numbering? mode;
  void claim(String? value, Numbering numbering) {
    if (value == null) {
      conflicts.add('unrecognized episode label');
      return;
    }
    final numbers = <num>[];
    var last = 0;
    final Iterable<Match> decimal = chineseNumeral.hasMatch(value)
        ? const <Match>[]
        : _decimal.allMatches(value);
    for (final m in decimal) {
      final n = num.tryParse(m[0]!);
      if (n == null || !n.isFinite || n > _maxOrdinal) {
        conflicts.add('invalid episode $value');
        return;
      }
      if (last > 0 && _range.hasMatch(value.substring(last, m.start))) {
        final from = numbers.last;
        if (n is! int || from is! int || n <= from || n - from > 1000) {
          conflicts.add('invalid episode range $value');
          return;
        }
        for (var j = from + 1; j < n; j++) {
          numbers.add(j);
        }
      }
      numbers.add(n);
      last = m.end;
    }
    if (numbers.isEmpty) {
      final n = _ordinal(value);
      if (n == null) {
        conflicts.add('invalid episode $value');
        return;
      }
      numbers.add(n);
    }
    if (mode != null &&
        mode != numbering &&
        numbering != Numbering.either &&
        mode != Numbering.either) {
      conflicts.add('conflicting numbering modes $mode and $numbering');
    }
    if (mode == null || mode == Numbering.either) mode = numbering;
    if (episodes.isNotEmpty && episodes.join(',') != numbers.join(',')) {
      conflicts.add('conflicting episode labels $episodes and $numbers');
    }
    if (numbers.toSet().length != numbers.length) {
      conflicts.add('duplicate episodes $numbers');
    }
    if (episodes.isEmpty) episodes.addAll(numbers);
  }

  void ordinal(Match m, Set<int> target) {
    final value = _ordinal(_token(m));
    if (value == null || value < 1 || value > _maxOrdinal) {
      conflicts.add('invalid ordinal ${m[0]!}');
    } else {
      target.add(value);
    }
  }

  change(
    text.replaceAllMapped(bracket, (m) {
      final tag = _token(m);
      if (tag.contains(marker)) return ' $tag ';
      return m[0]!;
    }),
    'title wrapper',
  );
  change(
    text.replaceAll(technical, ' '),
    'video, audio, source and language tags',
  );
  extract(year, 'release year', (m) => years.add(int.parse(m[1]!)));
  extract(finale, 'final season', (_) => finalSeason = true);
  extract(sequel, 'sequel', (_) => isSequel = true);
  for (final entry in editionRules.entries) {
    extract(
      entry.value,
      'edition ${entry.key}',
      (_) => editions.add(entry.key),
    );
  }
  for (final entry in kindRules.entries) {
    extract(entry.value, 'kind ${entry.key.name}', (_) => kinds.add(entry.key));
  }
  extract(cour, 'part or cour', (m) => ordinal(m, cours));
  extract(season, 'season', (m) => ordinal(m, seasons));
  extract(
    chineseEpisode,
    'numbered episode',
    (m) => claim(
      m[2],
      m[1]!.isNotEmpty
          ? Numbering.absolute
          : m[3] == '集'
          ? Numbering.either
          : Numbering.local,
    ),
  );
  extract(
    explicitEpisode,
    'local episode',
    (m) => claim(m[1], Numbering.local),
  );
  change(
    text.replaceAllMapped(bracket, (m) {
      final tag = _token(m).trim();
      if (_emptyTag.hasMatch(tag) || release.hasMatch(tag)) return ' ';
      final numbered = suffixEpisode.matchAsPrefix(tag);
      if (numbered != null) {
        claim(numbered[1]!, Numbering.local);
        return ' ';
      }
      if (span != null && m.end <= text.indexOf(marker)) return ' ';
      return ' $tag ';
    }),
    'bracketed episode or metadata',
  );
  change(text.replaceFirst(_releaseTail, ''), 'trim release separators');
  extract(
    suffixEpisode,
    'trailing episode',
    (m) => claim(m[1]!, Numbering.local),
  );
  change(text.replaceAll(_trim, '').replaceAll(_space, ' '), 'trim delimiters');

  if (kinds.isEmpty && episodes.any((n) => n % 1 != 0)) kinds.add(Kind.sp);
  T? unique<T>(Set<T> values, String label) {
    if (values.length > 1) conflicts.add('conflicting $label $values');
    return values.firstOrNull;
  }

  return Parsed(
    raw: raw,
    title: visible(text),
    changes: changes,
    conflicts: conflicts,
    season: unique(seasons, 'season'),
    cour: unique(cours, 'cour'),
    year: unique(years, 'year'),
    edition: unique(editions, 'edition'),
    kind: unique(kinds, 'kind') ?? Kind.regular,
    finalSeason: finalSeason,
    sequel: isSequel,
    numbering: mode ?? Numbering.local,
    episodes: episodes,
  );
}
