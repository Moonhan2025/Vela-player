import 'dart:io';

/// Counts non-comment, non-blank effective Dart source lines (SLOC) for
/// `packages/vela_core` and `apps/vela_desktop`.
///
/// Usage (from repo root):
///   dart run tool/v0103_count_sloc.dart
void main(List<String> args) {
  final root = Directory.current;
  final scopes = <({String label, String path})>[
    (label: 'packages/vela_core/lib', path: 'packages/vela_core/lib'),
    (label: 'apps/vela_desktop/lib', path: 'apps/vela_desktop/lib'),
    (label: 'packages/vela_core/test', path: 'packages/vela_core/test'),
    (label: 'apps/vela_desktop/test', path: 'apps/vela_desktop/test'),
  ];

  final keyPaths = <String>{
    'packages/vela_core/lib/src/update/update_progress.dart',
    'packages/vela_core/lib/src/config/app_runtime_preferences.dart',
    'packages/vela_core/lib/src/appearance/visual_tokens.dart',
    'packages/vela_core/lib/src/media/bangumi_title_matcher.dart',
    'packages/vela_core/lib/src/input/command_palette_matcher.dart',
    'packages/vela_core/lib/src/danmaku/danmaku_deduplicator.dart',
    'apps/vela_desktop/lib/src/app/app_settings_store.dart',
    'apps/vela_desktop/lib/src/app/vela_player_controller.dart',
    'apps/vela_desktop/lib/src/ui/control_center/control_center_widgets.dart',
    'apps/vela_desktop/lib/src/ui/vela_shell_page.dart',
    'apps/vela_desktop/lib/src/danmaku/danmaku_layout_engine.dart',
    'apps/vela_desktop/lib/src/media/recent_thumb_cache.dart',
    'apps/vela_desktop/lib/src/media/cover_tint_sampler.dart',
  };

  final fileStats = <String, ({int rawLines, int sloc})>{};
  final scopeStats = <String, ({int files, int rawLines, int sloc})>{};

  for (final scope in scopes) {
    final dir = Directory('${root.path}${Platform.pathSeparator}${scope.path}');
    if (!dir.existsSync()) {
      scopeStats[scope.label] = (files: 0, rawLines: 0, sloc: 0);
      continue;
    }
    var files = 0;
    var rawLines = 0;
    var sloc = 0;
    final entities = dir
        .listSync(recursive: true, followLinks: false)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    for (final file in entities) {
      final rel = _normalizeRel(root.path, file.path);
      final counts = countDartSloc(file.readAsStringSync());
      files++;
      rawLines += counts.rawLines;
      sloc += counts.sloc;
      fileStats[rel] = counts;
    }
    scopeStats[scope.label] = (files: files, rawLines: rawLines, sloc: sloc);
  }

  final coreLib = scopeStats['packages/vela_core/lib']!;
  final desktopLib = scopeStats['apps/vela_desktop/lib']!;
  final totalLibFiles = coreLib.files + desktopLib.files;
  final totalLibRaw = coreLib.rawLines + desktopLib.rawLines;
  final totalLibSloc = coreLib.sloc + desktopLib.sloc;

  stdout.writeln('=== Vela v0.10.3 SLOC Report ===');
  stdout.writeln('Scope                          | Files | RawLines |   SLOC');
  stdout.writeln('-------------------------------+-------+----------+-------');
  for (final scope in scopes) {
    final s = scopeStats[scope.label]!;
    stdout.writeln(
      '${scope.label.padRight(30)} | '
      '${s.files.toString().padLeft(5)} | '
      '${s.rawLines.toString().padLeft(8)} | '
      '${s.sloc.toString().padLeft(6)}',
    );
  }
  stdout.writeln('-------------------------------+-------+----------+-------');
  stdout.writeln(
    '${'TOTAL lib (core + desktop)'.padRight(30)} | '
    '${totalLibFiles.toString().padLeft(5)} | '
    '${totalLibRaw.toString().padLeft(8)} | '
    '${totalLibSloc.toString().padLeft(6)}',
  );
  stdout.writeln();
  stdout.writeln('Key & Shell Files:');
  final selected = <String>[
    ...keyPaths.where(fileStats.containsKey),
    ...fileStats.keys
        .where((k) => k.startsWith('apps/vela_desktop/lib/src/ui/shell/'))
        .where((k) => !keyPaths.contains(k)),
  ]..sort();
  for (final rel in selected) {
    final c = fileStats[rel]!;
    stdout.writeln(
      '  ${rel.padRight(72)} raw=${c.rawLines.toString().padLeft(5)} sloc=${c.sloc.toString().padLeft(5)}',
    );
  }
}

String _normalizeRel(String rootPath, String filePath) {
  final rootNorm = rootPath.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');
  final fileNorm = filePath.replaceAll('\\', '/');
  if (fileNorm.startsWith('$rootNorm/')) {
    return fileNorm.substring(rootNorm.length + 1);
  }
  return fileNorm;
}

({int rawLines, int sloc}) countDartSloc(String source) {
  if (source.isEmpty) return (rawLines: 0, sloc: 0);
  final rawLines = '\n'.allMatches(source).length + (source.endsWith('\n') ? 0 : 1);

  var sloc = 0;
  var hasCodeOnCurrentLine = false;
  var blockDepth = 0;
  var inLineComment = false;
  var stringQuote = 0; // 0 none, 39 ', 34 "
  var stringTriple = false;
  var stringRaw = false;

  final len = source.length;
  var i = 0;

  void finishLine() {
    if (hasCodeOnCurrentLine) {
      sloc++;
      hasCodeOnCurrentLine = false;
    }
    inLineComment = false;
  }

  while (i < len) {
    final c = source.codeUnitAt(i);
    if (c == 13) {
      // '\r'
      i++;
      continue;
    }
    if (c == 10) {
      // '\n'
      finishLine();
      i++;
      continue;
    }

    if (inLineComment) {
      i++;
      continue;
    }

    if (blockDepth > 0) {
      if (c == 47 && i + 1 < len && source.codeUnitAt(i + 1) == 42) {
        blockDepth++;
        i += 2;
      } else if (c == 42 && i + 1 < len && source.codeUnitAt(i + 1) == 47) {
        blockDepth--;
        i += 2;
      } else {
        i++;
      }
      continue;
    }

    if (stringQuote != 0) {
      if (!_isWhitespace(c)) hasCodeOnCurrentLine = true;
      if (!stringRaw && c == 92) {
        // '\' escape
        i += (i + 1 < len && source.codeUnitAt(i + 1) != 10) ? 2 : 1;
        continue;
      }
      if (stringTriple) {
        if (c == stringQuote &&
            i + 2 < len &&
            source.codeUnitAt(i + 1) == stringQuote &&
            source.codeUnitAt(i + 2) == stringQuote) {
          stringQuote = 0;
          stringTriple = false;
          stringRaw = false;
          i += 3;
          continue;
        }
      } else if (c == stringQuote) {
        stringQuote = 0;
        stringRaw = false;
        i++;
        continue;
      }
      i++;
      continue;
    }

    if (_isWhitespace(c)) {
      i++;
      continue;
    }

    // Check line comment //
    if (c == 47 && i + 1 < len && source.codeUnitAt(i + 1) == 47) {
      inLineComment = true;
      i += 2;
      continue;
    }

    // Check block comment /*
    if (c == 47 && i + 1 < len && source.codeUnitAt(i + 1) == 42) {
      blockDepth = 1;
      i += 2;
      continue;
    }

    // Raw string r'...' or r"..."
    if (c == 114 && i + 1 < len) {
      final next = source.codeUnitAt(i + 1);
      if (next == 39 || next == 34) {
        hasCodeOnCurrentLine = true;
        stringRaw = true;
        stringQuote = next;
        stringTriple = i + 3 < len &&
            source.codeUnitAt(i + 2) == next &&
            source.codeUnitAt(i + 3) == next;
        i += stringTriple ? 4 : 2;
        continue;
      }
    }

    // Regular string '...' or "..." or triple-quoted
    if (c == 39 || c == 34) {
      hasCodeOnCurrentLine = true;
      stringRaw = false;
      stringQuote = c;
      stringTriple = i + 2 < len &&
          source.codeUnitAt(i + 1) == c &&
          source.codeUnitAt(i + 2) == c;
      i += stringTriple ? 3 : 1;
      continue;
    }

    hasCodeOnCurrentLine = true;
    i++;
  }

  finishLine();
  return (rawLines: rawLines, sloc: sloc);
}

bool _isWhitespace(int c) => c == 32 || c == 9 || c == 11 || c == 12;
