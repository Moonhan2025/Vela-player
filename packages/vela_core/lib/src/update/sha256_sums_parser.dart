import 'dart:convert';

import '../media/media_display_info.dart';

abstract final class Sha256SumsParser {
  static final _record = RegExp(r'^([0-9a-fA-F]{64}) [ *](.+)$');
  static final _digest = RegExp(r'^[0-9a-fA-F]{64}$');
  static final _drivePrefix = RegExp(r'^[a-zA-Z]:');
  static final _controlCharacters = RegExp(r'[\x00-\x1f\x7f]');

  /// Reads GNU text and binary checksum records. Conflicting hashes for the
  /// same basename are omitted because a basename lookup is ambiguous.
  static Map<String, String> parse(String content) {
    final sums = <String, String>{};
    final conflicts = <String>{};
    final text = content.startsWith('\uFEFF') ? content.substring(1) : content;
    for (final line in const LineSplitter().convert(text)) {
      final match = _record.firstMatch(line);
      if (match == null) continue;
      final name = _basename(match[2]!);
      if (name == null || conflicts.contains(name)) continue;
      final hash = match[1]!.toLowerCase();
      final previous = sums[name];
      if (previous == null || previous == hash) {
        sums[name] = hash;
      } else {
        sums.remove(name);
        conflicts.add(name);
      }
    }
    return Map<String, String>.unmodifiable(sums);
  }

  static String? lookup(Map<String, String> sums, String fileName) {
    final name = _basename(fileName);
    if (name == null) return null;
    final exact = sums[name];
    if (exact != null && _digest.hasMatch(exact)) return exact.toLowerCase();

    // Also accept maps from callers whose keys have not yet been normalized.
    String? found;
    for (final entry in sums.entries) {
      if (_basename(entry.key) != name || !_digest.hasMatch(entry.value)) continue;
      final hash = entry.value.toLowerCase();
      if (found != null && found != hash) return null;
      found = hash;
    }
    return found;
  }

  static String? _basename(String raw) {
    if (_controlCharacters.hasMatch(raw)) return null;
    final name = raw.trim().replaceFirst(_drivePrefix, '');
    if (name.isEmpty || name.endsWith('/') || name.endsWith('\\')) {
      return null;
    }
    final basename = MediaTitleSanitizer.stripDirectory(name).toLowerCase();
    return basename.isEmpty || basename == '.' || basename == '..' ? null : basename;
  }
}
