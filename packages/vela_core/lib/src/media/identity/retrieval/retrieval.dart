import '../../anime_alias_catalog.dart';

import '../model.dart';
import 'filename_parser.dart';

// Some marks distinguish titles or installments even after width folding.
final _punctuation = RegExp(r'[^\p{L}\p{N}+#%!?]+', unicode: true);
final _separator = RegExp(r'[\s/|・·]+');
String titleKey(String raw) => _key(fold(raw));
String _key(String folded) {
  final letters = folded.replaceAll(_punctuation, '');
  return letters.isEmpty ? literal(folded) : letters;
}

/// Title postings are independent of season, edition, year and episode proof.
/// Only the approximate path limits work. It never upgrades a fuzzy match.
final class Retrieval {
  Retrieval(Iterable<Subject> subjects) {
    final seen = <String>{};
    for (final subject in subjects) {
      if (!seen.add(subject.id)) {
        throw ArgumentError.value(subject.id, 'Duplicate subject id');
      }
      final names = {
        subject.title,
        ...subject.aliases,
        ...AnimeAliasCatalog.aliasesFor(subject.title),
      };
      final indexed = <String>{};
      for (final name in names) {
        final folded = fold(name);
        final key = _key(folded);
        if (key.isEmpty) continue;
        final label = literal(folded);
        _literals.add(label);
        if (label.length > _longest) _longest = label.length;
        if (!indexed.add(key)) continue;
        final hits = _byName.putIfAbsent(key, () {
          for (final gram in _grams(key)) {
            (_postings[gram] ??= []).add(key);
          }
          // One extra posting per long name, not a full index of 4-grams.
          if (key.length >= 6) (_postings[_tail(key)] ??= []).add(key);
          return [];
        });
        hits.add(Hit(subject, exact: true, alias: name != subject.title));
      }
    }
  }

  final _byName = <String, List<Hit>>{};
  final _literals = <String>{};
  int _longest = 0;
  final _postings = <String, List<String>>{};

  Parsed parse(String input) =>
      parseFilename(input, _literals, _longest, _shareId);

  bool _shareId(String left, String right) {
    final a = _byName[titleKey(left)], b = _byName[titleKey(right)];
    if (a == null || b == null) return false;
    final ids = a.map((h) => h.subject.id).toSet();
    return b.any((h) => ids.contains(h.subject.id));
  }

  // Dual-language releases sometimes repeat the title after a separator.
  // Require independent matches for both names on the very same subject.
  List<Hit> _paired(String title) {
    final hits = <String, Hit>{};
    for (final m in _separator.allMatches(title)) {
      final left = _byName[titleKey(title.substring(0, m.start))];
      if (left == null) continue;
      final right = _byName[titleKey(title.substring(m.end))];
      if (right == null) continue;
      final ids = right.map((h) => h.subject.id).toSet();
      for (final h in left) {
        if (ids.contains(h.subject.id)) {
          hits[h.subject.id] = Hit(h.subject, exact: true, alias: true);
        }
      }
    }
    return hits.values.toList(growable: false);
  }

  List<Hit> lookup(Parsed parsed) {
    final key = titleKey(parsed.title);
    final exact = _byName[key];
    if (exact != null) return List.unmodifiable(exact);
    final paired = _paired(parsed.title);
    if (paired.isNotEmpty) return paired;
    if (key.length < 3) return const [];
    // A shared prefix can saturate even the rarest bigram lists. Try the
    // ordered suffix first, verifying the entire key before early return.
    final tail = key.length >= 6 ? _postings[_tail(key)] : null;
    final keys = <String>{...?tail?.take(64)};
    final close = keys.where((k) => _singleEdit(key, k)).toList();
    if (close.isNotEmpty) {
      return _suggestions(close, (k) => 1 - 1 / key.length);
    }
    final grams = _grams(key);
    final lists =
        grams.map((g) => _postings[g]).whereType<List<String>>().toList()
          ..sort((a, b) => a.length.compareTo(b.length));
    for (final list in lists.take(tail == null ? 6 : 5)) {
      keys.addAll(list.take(64));
    }
    return _suggestions(keys, (candidate) {
      final other = _grams(candidate);
      return 2 *
          grams.intersection(other).length /
          (grams.length + other.length);
    });
  }

  List<Hit> _suggestions(Iterable<String> keys, double Function(String) score) {
    final best = <String, Hit>{};
    for (final candidate in keys) {
      final similarity = score(candidate);
      if (similarity < 0.5) continue;
      for (final h in _byName[candidate]!.take(10)) {
        if ((best[h.subject.id]?.similarity ?? 0) < similarity) {
          best[h.subject.id] = Hit(
            h.subject,
            exact: false,
            alias: h.alias,
            similarity: similarity.clamp(0.0, 0.99),
          );
        }
      }
    }
    final ranked = best.values.toList()
      ..sort((a, b) {
        final score = b.similarity.compareTo(a.similarity);
        return score == 0 ? a.subject.id.compareTo(b.subject.id) : score;
      });
    return ranked.take(10).toList(growable: false);
  }
}

String _tail(String key) => key.substring(key.length - 4);

// Exactly one insertion, deletion or substitution. Equality was already
// handled by the exact index. No edit-distance matrix is needed.
bool _singleEdit(String a, String b) {
  if ((a.length - b.length).abs() > 1) return false;
  final size = a.length < b.length ? a.length : b.length;
  var prefix = 0;
  while (prefix < size && a.codeUnitAt(prefix) == b.codeUnitAt(prefix)) {
    prefix++;
  }
  final required = size - prefix - (a.length == b.length ? 1 : 0);
  for (var i = 1; i <= required; i++) {
    if (a.codeUnitAt(a.length - i) != b.codeUnitAt(b.length - i)) return false;
  }
  return true;
}

Set<String> _grams(String key) => {
  for (var i = 1; i < key.length; i++) key.substring(i - 1, i + 1),
};
