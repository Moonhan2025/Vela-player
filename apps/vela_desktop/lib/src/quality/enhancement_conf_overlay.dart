import 'dart:io';

import 'package:vela_core/vela_core.dart';

/// Result of building the native-first `animejanai.conf` overlay.
class EnhancementConfOverlayResult {
  const EnhancementConfOverlayResult({
    required this.content,
    required this.overlayPath,
    required this.written,
  });

  final String content;
  final String overlayPath;

  /// Whether [overlayPath] was actually written (false for
  /// `persistToDisk: false` test setups).
  final bool written;
}

/// Field-level `[global]` overlay that enforces the M5a native-first runtime
/// properties without touching the user's BYOR directory.
///
/// Only three keys are rewritten inside `[global]`:
/// `backend=TensorRT`, `native=on`, `backend_auto_fallback=no`
/// ([EnhancementNativeFirst]). Every other line — comments, ordering, other
/// global keys, all `[slot_*]` sections — is preserved verbatim, so slot
/// parsing keeps working on the overlay exactly as it does on the source.
abstract final class EnhancementConfOverlay {
  static const Map<String, String> nativeFirstValues = <String, String>{
    'backend': EnhancementNativeFirst.backend,
    'native': EnhancementNativeFirst.native,
    'backend_auto_fallback': EnhancementNativeFirst.backendAutoFallback,
  };

  /// Applies the native-first fields to [source] and returns the overlay text.
  static String applyNativeFirst(String source) {
    final lines = source.split(RegExp(r'\r?\n'));
    final output = <String>[];
    final seen = <String>{};
    var inGlobal = false;
    var globalSeen = false;

    void insertMissing() {
      for (final entry in nativeFirstValues.entries) {
        if (!seen.contains(entry.key)) {
          output.add('${entry.key}=${entry.value}');
        }
      }
    }

    for (final rawLine in lines) {
      final trimmed = rawLine.trim();
      if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
        if (inGlobal) {
          insertMissing();
        }
        final section = trimmed.substring(1, trimmed.length - 1).trim();
        inGlobal = section.toLowerCase() == 'global';
        if (inGlobal) {
          globalSeen = true;
        }
        output.add(rawLine);
        continue;
      }

      if (!inGlobal) {
        output.add(rawLine);
        continue;
      }

      final isComment =
          trimmed.startsWith('#') || trimmed.startsWith(';');
      final equals = isComment ? -1 : trimmed.indexOf('=');
      if (equals > 0) {
        final key = trimmed.substring(0, equals).trim();
        final normalizedKey = key.toLowerCase();
        final canonicalValue = nativeFirstValues[normalizedKey];
        if (canonicalValue != null) {
          // Rewrite every occurrence inside [global] to the canonical value:
          // a duplicated key must not silently re-enable auto fallback.
          output.add('$normalizedKey=$canonicalValue');
          seen.add(normalizedKey);
          continue;
        }
      }
      output.add(rawLine);
    }

    if (inGlobal) {
      insertMissing();
    }

    if (!globalSeen) {
      output.insertAll(0, <String>[
        '[global]',
        for (final entry in nativeFirstValues.entries)
          '${entry.key}=${entry.value}',
        '',
      ]);
    }

    return output.join('\n');
  }

  /// Reads [sourceConfPath], builds the overlay and (when [persistToDisk])
  /// atomically writes it to [overlayPath] through a `.tmp` sibling.
  ///
  /// The source file is only read, never written.
  static Future<EnhancementConfOverlayResult> build({
    required String sourceConfPath,
    required String overlayPath,
    bool persistToDisk = true,
  }) async {
    final source = await File(sourceConfPath).readAsString();
    final content = applyNativeFirst(source);
    if (persistToDisk) {
      final overlay = File(overlayPath);
      await overlay.parent.create(recursive: true);
      final temp = File('$overlayPath.tmp');
      await temp.writeAsString(content);
      await temp.rename(overlayPath);
    }
    return EnhancementConfOverlayResult(
      content: content,
      overlayPath: overlayPath,
      written: persistToDisk,
    );
  }
}