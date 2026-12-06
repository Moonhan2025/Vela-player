import 'package:meta/meta.dart';

enum CommandPaletteEntryKind { recentWatch, qualitySlot, controlCenterSection }

@immutable
final class CommandPaletteEntry {
  const CommandPaletteEntry({
    required this.id,
    required this.kind,
    required this.title,
    this.subtitle = '',
    this.keywords = const <String>[],
    this.badge,
    this.isActive = false,
  });

  final String id;
  final CommandPaletteEntryKind kind;
  final String title;
  final String subtitle;
  final List<String> keywords;
  final String? badge;
  final bool isActive;
}

abstract final class CommandPaletteMatcher {
  static List<CommandPaletteEntry> filter(
    List<CommandPaletteEntry> entries,
    String query,
  ) {
    final needle = query.trim().toLowerCase();
    if (needle.isEmpty) return List<CommandPaletteEntry>.unmodifiable(entries);
    final queryRunes = needle.runes.toList(growable: false);
    final ranked = <({int index, int score})>[];

    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      var best = 0;
      for (final field in [entry.title, entry.subtitle, ...entry.keywords]) {
        final score = _score(field.toLowerCase(), needle, queryRunes);
        if (score > best) best = score;
        if (best == 3) break;
      }
      if (best > 0) ranked.add((index: i, score: best));
    }
    ranked.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      return byScore == 0 ? a.index.compareTo(b.index) : byScore;
    });
    return List<CommandPaletteEntry>.unmodifiable(
      ranked.map((match) => entries[match.index]),
    );
  }

  static int _score(String field, String query, List<int> queryRunes) {
    if (field.startsWith(query)) return 3;
    if (field.contains(query)) return 2;
    var next = 0;
    for (final rune in field.runes) {
      if (rune == queryRunes[next] && ++next == queryRunes.length) return 1;
    }
    return 0;
  }
}
