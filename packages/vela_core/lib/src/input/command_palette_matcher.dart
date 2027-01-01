import 'dart:collection';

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

    final needleIsAscii = _isPureAscii(needle);
    final needleHasSurrogates = !needleIsAscii && _hasSurrogates(needle);
    final List<int>? needleRunes =
        needleHasSurrogates ? needle.runes.toList(growable: false) : null;

    final tier3 = <CommandPaletteEntry>[];
    final tier2 = <CommandPaletteEntry>[];
    final tier1 = <CommandPaletteEntry>[];

    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      var best = _scoreField(
        entry.title,
        needle,
        needleIsAscii,
        needleRunes,
        1,
      );
      if (best < 3 && entry.subtitle.isNotEmpty) {
        final s = _scoreField(
          entry.subtitle,
          needle,
          needleIsAscii,
          needleRunes,
          best + 1,
        );
        if (s > best) best = s;
      }
      if (best < 3) {
        final keywords = entry.keywords;
        for (var k = 0; k < keywords.length; k++) {
          final s = _scoreField(
            keywords[k],
            needle,
            needleIsAscii,
            needleRunes,
            best + 1,
          );
          if (s > best) best = s;
          if (best == 3) break;
        }
      }
      switch (best) {
        case 3:
          tier3.add(entry);
        case 2:
          tier2.add(entry);
        case 1:
          tier1.add(entry);
      }
    }

    final total = tier3.length + tier2.length + tier1.length;
    if (total == 0) return const <CommandPaletteEntry>[];
    final combined = List<CommandPaletteEntry>.filled(
      total,
      tier3.isNotEmpty
          ? tier3[0]
          : (tier2.isNotEmpty ? tier2[0] : tier1[0]),
    );
    var offset = 0;
    for (var i = 0; i < tier3.length; i++) {
      combined[offset++] = tier3[i];
    }
    for (var i = 0; i < tier2.length; i++) {
      combined[offset++] = tier2[i];
    }
    for (var i = 0; i < tier1.length; i++) {
      combined[offset++] = tier1[i];
    }
    return UnmodifiableListView<CommandPaletteEntry>(combined);
  }

  static int _scoreField(
    String field,
    String needle,
    bool needleIsAscii,
    List<int>? needleRunes,
    int minWanted,
  ) {
    final fLen = field.length;
    if (fLen == 0) return 0;

    // Classify field once: 0 = already lowercase (no A-Z, no exotic non-ASCII),
    // 1 = ASCII A-Z only (safe to fold inline), 2 = exotic non-ASCII (use toLowerCase).
    var mode = 0;
    for (var i = 0; i < fLen; i++) {
      final c = field.codeUnitAt(i);
      if (c >= 0x41 && c <= 0x5A) {
        mode = 1;
      } else if (c >= 0x80 && !_isKnownCaselessNonAscii(c)) {
        mode = 2;
        break;
      }
    }

    if (mode == 2) {
      final lower = field.toLowerCase();
      if (lower.startsWith(needle)) return 3;
      if (minWanted <= 2 && lower.contains(needle)) return 2;
      if (minWanted <= 1 && _matchSubsequenceSlow(lower, needle, needleRunes)) {
        return 1;
      }
      return 0;
    }

    if (mode == 0) {
      if (field.startsWith(needle)) return 3;
      if (minWanted <= 2 && field.contains(needle)) return 2;
      if (minWanted <= 1) {
        if (needleRunes == null && !_hasSurrogates(field)) {
          return _matchSubsequenceCodeUnits(field, needle) ? 1 : 0;
        }
        return _matchSubsequenceSlow(field, needle, needleRunes) ? 1 : 0;
      }
      return 0;
    }

    // mode == 1: only ASCII A-Z needs folding to a-z.
    final nLen = needle.length;
    if (fLen >= nLen && _startsWithFoldAscii(field, needle)) return 3;
    if (minWanted <= 2 && fLen >= nLen && _containsFoldAscii(field, needle)) {
      return 2;
    }
    if (minWanted <= 1) {
      if (needleRunes == null && !_hasSurrogates(field)) {
        return _matchSubsequenceFoldAscii(field, needle) ? 1 : 0;
      }
      return _matchSubsequenceSlow(field.toLowerCase(), needle, needleRunes)
          ? 1
          : 0;
    }
    return 0;
  }

  static bool _startsWithFoldAscii(String field, String needle) {
    final nLen = needle.length;
    for (var i = 0; i < nLen; i++) {
      var fc = field.codeUnitAt(i);
      if (fc >= 0x41 && fc <= 0x5A) fc += 32;
      if (fc != needle.codeUnitAt(i)) return false;
    }
    return true;
  }

  static bool _containsFoldAscii(String field, String needle) {
    final fLen = field.length;
    final nLen = needle.length;
    final first = needle.codeUnitAt(0);
    final limit = fLen - nLen;
    for (var start = 0; start <= limit; start++) {
      var fc = field.codeUnitAt(start);
      if (fc >= 0x41 && fc <= 0x5A) fc += 32;
      if (fc != first) continue;
      var matched = true;
      for (var j = 1; j < nLen; j++) {
        var c = field.codeUnitAt(start + j);
        if (c >= 0x41 && c <= 0x5A) c += 32;
        if (c != needle.codeUnitAt(j)) {
          matched = false;
          break;
        }
      }
      if (matched) return true;
    }
    return false;
  }

  static bool _matchSubsequenceCodeUnits(String field, String needle) {
    final fLen = field.length;
    final nLen = needle.length;
    if (fLen < nLen) return false;
    var next = 0;
    var target = needle.codeUnitAt(0);
    for (var i = 0; i < fLen; i++) {
      if (field.codeUnitAt(i) == target) {
        next++;
        if (next == nLen) return true;
        target = needle.codeUnitAt(next);
      }
    }
    return false;
  }

  static bool _matchSubsequenceFoldAscii(String field, String needle) {
    final fLen = field.length;
    final nLen = needle.length;
    if (fLen < nLen) return false;
    var next = 0;
    var target = needle.codeUnitAt(0);
    for (var i = 0; i < fLen; i++) {
      var fc = field.codeUnitAt(i);
      if (fc >= 0x41 && fc <= 0x5A) fc += 32;
      if (fc == target) {
        next++;
        if (next == nLen) return true;
        target = needle.codeUnitAt(next);
      }
    }
    return false;
  }

  static bool _matchSubsequenceSlow(
    String lowerField,
    String needle,
    List<int>? needleRunes,
  ) {
    if (needleRunes == null) {
      var next = 0;
      final nLen = needle.length;
      for (final rune in lowerField.runes) {
        if (rune == needle.codeUnitAt(next) && ++next == nLen) return true;
      }
      return false;
    }
    var next = 0;
    final nLen = needleRunes.length;
    for (final rune in lowerField.runes) {
      if (rune == needleRunes[next] && ++next == nLen) return true;
    }
    return false;
  }

  static bool _isPureAscii(String s) {
    for (var i = 0; i < s.length; i++) {
      if (s.codeUnitAt(i) >= 0x80) return false;
    }
    return true;
  }

  static bool _hasSurrogates(String s) {
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c >= 0xD800 && c <= 0xDFFF) return true;
    }
    return false;
  }

  static bool _isKnownCaselessNonAscii(int c) {
    return (c >= 0x4E00 && c <= 0x9FFF) ||
        (c >= 0x3000 && c <= 0x30FF) ||
        (c >= 0x3400 && c <= 0x4DBF) ||
        (c >= 0xAC00 && c <= 0xD7AF) ||
        (c >= 0xF900 && c <= 0xFAFF) ||
        (c >= 0xD800 && c <= 0xDFFF) ||
        c == 0x00B7;
  }
}
