import 'dart:io';

import 'package:flutter/foundation.dart' show immutable;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'local_library_path_utils.dart';

/// Deterministic local media metadata extracted strictly from path & filename
/// without reading file content or computing 16 MiB hashes.
@immutable
final class LocalClassifiedMedia {
  const LocalClassifiedMedia({
    required this.providerItemId,
    required this.locator,
    required this.seriesCanonicalId,
    required this.seriesDisplayTitle,
    required this.episodeKey,
    required this.episodeTitle,
    required this.isSpecial,
    this.seasonNumber,
    this.episodeNumber,
    this.resolutionHint,
    this.container,
  });

  final String providerItemId;
  final String locator;
  final String seriesCanonicalId;
  final String seriesDisplayTitle;
  final String episodeKey;
  final String episodeTitle;
  final bool isSpecial;
  final int? seasonNumber;
  final int? episodeNumber;
  final String? resolutionHint;
  final String? container;
}

typedef _FolderHints = ({
  String? seriesTitle,
  String? seriesFolderAnchor,
  int? seasonNumber,
  bool isSpecial,
});

final class LocalMediaClassifier {
  LocalMediaClassifier.forRoot(this._rootPath);

  final String _rootPath;
  // The worker enumerates one directory at a time. Reuse only that directory's
  // classification; never retain a path index across roots or scan sessions.
  String? _parent;
  late _FolderHints _hints;

  static final RegExp _pureDigits = RegExp(r'^[+-]?\p{Nd}+$', unicode: true);
  static final RegExp _bareEpisodeStem = RegExp(
    r'^0*(\d{1,4})(?:v\d+)?$',
    caseSensitive: false,
  );
  static final RegExp _seasonFolder = RegExp(
    r'^(?:season[\s._-]*(\d{1,2})|s(\d{1,2})|'
    r'第\s*([1-9]|[一二三四五六七八九十])\s*[季期部]|'
    r'cour[\s._-]*(\d{1,2}))$',
    caseSensitive: false,
  );
  static final RegExp _specialFolder = RegExp(
    r'^(?:sp|sps|special|specials|ova|oad|extra|extras|bonus|'
    r'ncop|nced|pv|cm|menu|tokuten|特典|特典映像|映像特典|番外|特别篇|特別篇)$',
    caseSensitive: false,
  );
  static final _extraSeparator = RegExp(r'\s*[&＆+_]\s*');
  static final _partFolder = RegExp(
    r'^(?:part[\s._-]*\d+|[上下]半(?:段|部)?|[前后後终終]篇|final[\s._-]+season)$',
    caseSensitive: false,
  );
  static final _numberedFolder = RegExp(
    r'^(.*?)(第\s*[一二三四五六七八九十\d]+\s*[季期部]|[\s._-]+(?:season\s*|s)?\d{1,3})$',
    caseSensitive: false,
  );
  static final _releaseRange = RegExp(r'\[\d{1,3}-\d{1,3}\]');
  static final _subtitleSuffix = RegExp(r'\[(?:CHS|CHT|GB|BIG5)\]$', caseSensitive: false);
  static final RegExp _whitespace = RegExp(r'\s+', unicode: true);
  static final RegExp _unsafeAssign = RegExp(
    r'(?:password|token|cookies?|secret|api[-_]?key|authorization)\s*[:=/]'
    r'|\b(?:sig(?:nature)?|credentials?|auth|passwd)\s*='
    r'|\b(?:basic|bearer)\s+\S+|[\x00-\x1f]|://',
    caseSensitive: false,
  );

  static LocalClassifiedMedia classify({
    required String filePath,
    required String rootPath,
  }) => LocalMediaClassifier.forRoot(rootPath).classifyFile(filePath);

  LocalClassifiedMedia classifyFile(String filePath) {
    final normalizedPath = filePath.trim().replaceAll('\\', '/');
    final pathKey = localPathKey(normalizedPath);
    final providerItemId = 'lf_${deriveThumbnailCacheKey(pathKey)}';

    final fileName = p.basename(normalizedPath);
    final stem = MediaTitleSanitizer.stripVideoExtension(fileName);
    final ext = p.extension(fileName).toLowerCase();
    final container = ext.startsWith('.') && ext.length > 1
        ? ext.substring(1)
        : null;

    final claims = MediaTitleSanitizer.parseFilename(fileName);
    final feature = EpisodeFeatureFilter.classify(fileName);
    final parent = p.dirname(normalizedPath);
    if (_parent != parent) {
      _hints = _inspectParentFolders(
        filePath: normalizedPath,
        rootPath: _rootPath.replaceAll('\\', '/'),
      );
      _parent = parent;
    }
    var folderHints = _hints;
    if (folderHints.isSpecial && !claims.isSpecialOrExtra &&
        !feature.isNonMainFeature && claims.episodeNumber != null &&
        claims.claimedResolution != null && stem.startsWith('[') &&
        stem == p.basename(parent) && _subtitleSuffix.hasMatch(stem)) {
      folderHints = _matchingOvaRelease(parent, stem, p.extension(fileName),
          claims.episodeNumber!) ?? folderHints;
    }

    final isSpecial =
        claims.isSpecialOrExtra ||
        feature.isNonMainFeature ||
        folderHints.isSpecial;

    int? episodeNumber;
    if (!isSpecial) {
      if (claims.episodeNumber != null && claims.episodeNumber! > 0) {
        episodeNumber = claims.episodeNumber;
      } else {
        final bareMatch = _bareEpisodeStem.firstMatch(stem.trim());
        if (bareMatch != null) {
          final parsed = int.tryParse(bareMatch.group(1)!);
          if (parsed != null && parsed > 0 && parsed < 10000) {
            episodeNumber = parsed;
          }
        }
      }
    }

    final rawSeason = claims.seasonNumber ?? folderHints.seasonNumber;
    final seasonNumber = (rawSeason != null && rawSeason > 0)
        ? rawSeason
        : (episodeNumber != null ? 1 : null);

    final cleaned = claims.cleanSeriesTitle.trim();
    final folderTitle = folderHints.seriesTitle;
    final unnumbered = !isSpecial && episodeNumber == null;
    final movie = unnumbered && (claims.isMovieHint ||
        MediaTitleSanitizer.hasMovieHint(folderTitle ?? ''));
    final useFolder = folderTitle != null &&
        (!movie || cleaned.isEmpty || _pureDigits.hasMatch(cleaned));
    final seriesDisplayTitle = sanitizeMetadataText(
      useFolder ? folderTitle : (cleaned.isEmpty
          ? MediaTitleSanitizer.sanitizeForNetworkQuery(stem) : cleaned),
      fallback: '未命名番剧',
    );
    final seriesCanonicalId = folderHints.seriesFolderAnchor ??
        _flatSeriesId(seriesDisplayTitle);

    final String episodeKey;
    if (!isSpecial && episodeNumber != null && episodeNumber > 0) {
      final s = (seasonNumber ?? 1).clamp(1, 99);
      final e = episodeNumber.toString().padLeft(2, '0');
      episodeKey = 's${s.toString().padLeft(2, '0')}e$e';
    } else if (isSpecial) {
      episodeKey = 'sp_${deriveThumbnailCacheKey(pathKey)}';
    } else {
      episodeKey = 'ep_${deriveThumbnailCacheKey(pathKey)}';
    }

    final rawEpisodeTitle = unnumbered && cleaned.isNotEmpty
        ? cleaned
        : (stem.trim().isNotEmpty ? stem.trim() : fileName);
    final episodeTitle = sanitizeMetadataText(
      rawEpisodeTitle,
      fallback: episodeNumber != null ? '第 $episodeNumber 集' : '正片',
    );

    final resolutionHint = claims.claimedResolution != null
        ? sanitizeMetadataText(claims.claimedResolution!, fallback: '')
        : null;

    return LocalClassifiedMedia(
      providerItemId: providerItemId,
      locator: normalizedPath,
      seriesCanonicalId: seriesCanonicalId,
      seriesDisplayTitle: seriesDisplayTitle,
      episodeKey: episodeKey,
      episodeTitle: episodeTitle,
      isSpecial: isSpecial,
      seasonNumber: seasonNumber,
      episodeNumber: episodeNumber,
      resolutionHint:
          resolutionHint != null && resolutionHint.isNotEmpty
              ? resolutionHint
              : null,
      container: container,
    );
  }

  /// Ensures metadata strings never violate `validateSourceMetadata` in
  /// `vela_core` (e.g. malformed `%` sequences, `://`, or secret-like tokens).
  static String sanitizeMetadataText(String raw, {required String fallback}) {
    var text = raw.trim();
    if (text.isEmpty) return fallback;
    text = text.replaceAll(_unsafeAssign, ' ').replaceAll('%', ' ').trim();
    text = text.replaceAll(_whitespace, ' ').trim();
    if (text.isEmpty) return fallback;
    // Double-check against MediaSourceEndpoint's decoder-style constraints via
    // EpisodeMetadataPatch/Uri.decodeComponent safety check.
    if (RegExp(r'%[a-f0-9]{2}', caseSensitive: false).hasMatch(text)) {
      text = text.replaceAll('%', ' ').trim();
    }
    return text.isEmpty ? fallback : text;
  }

  static String _flatSeriesId(String title) {
    final key = MediaTitleSanitizer.normalizeSeriesGroupKey(title);
    return 'local_series_${deriveThumbnailCacheKey(key.isEmpty ? title : key)}';
  }

  // A subtitle variant in Series/OVA/<single release> can duplicate an
  // episode in Series/<arc>/<bundle>. Require the exact group, title, specs
  // and episode on disk so discovery order cannot create a second identity.
  _FolderHints? _matchingOvaRelease(
    String parent, String stem, String extension, int episode,
  ) {
    final ova = p.dirname(parent);
    if (p.basename(ova).toLowerCase() != 'ova') return null;
    final series = p.dirname(ova);
    final root = localPathKey(_rootPath);
    final key = localPathKey(series);
    if (key == root || !isSameOrSubPathKey(key, root)) return null;
    final original = stem.replaceFirst(_subtitleSuffix, '');
    final number = RegExp('\\[0*$episode\\]');
    if (number.allMatches(original).length != 1) return null;
    final bundle = original.replaceFirst(number, '');
    _FolderHints? match;
    try {
      for (final arc in Directory(series).listSync(followLinks: false)) {
        if (arc is! Directory || _specialFolder.hasMatch(p.basename(arc.path))) {
          continue;
        }
        final dir = p.join(arc.path, bundle);
        if (FileSystemEntity.typeSync(dir, followLinks: false) !=
            FileSystemEntityType.directory) {
          continue;
        }
        final file = p.join(dir, '$original$extension');
        if (FileSystemEntity.typeSync(file, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        if (match != null) return null;
        match = _inspectParentFolders(filePath: file, rootPath: _rootPath);
        if (match.isSpecial) return null;
      }
    } on FileSystemException {
      return null;
    }
    return match;
  }

  static _FolderHints _inspectParentFolders({
    required String filePath,
    required String rootPath,
  }) {
    final normalizedRoot = normalizeLocalDirectoryPath(rootPath).replaceAll('\\', '/');
    final normalizedFile = normalizeLocalDirectoryPath(filePath).replaceAll('\\', '/');
    final rootKey = localPathKey(normalizedRoot);
    final fileKey = localPathKey(normalizedFile);
    const flat = (
      seriesTitle: null, seriesFolderAnchor: null, seasonNumber: null, isSpecial: false,
    );
    if (!isSameOrSubPathKey(fileKey, rootKey)) return flat;
    final prefixLen = normalizedRoot.length + (normalizedRoot.endsWith('/') ? 0 : 1);
    if (normalizedFile.length <= prefixLen) return flat;
    final rel = normalizedFile.substring(prefixLen);
    final parts = rel.split('/');
    // Last segment is filename; walk directories from innermost to outermost.
    int? seasonNumber;
    var isSpecial = false;
    for (var i = parts.length - 2; i >= 0; i--) {
      final name = parts[i].trim();
      if (name.isEmpty) continue;
      if (name.split(_extraSeparator).every(_specialFolder.hasMatch)) {
        isSpecial = true;
        continue;
      }
      final seasonMatch = _seasonFolder.firstMatch(name);
      if (seasonMatch != null) {
        final raw =
            seasonMatch.group(1) ??
            seasonMatch.group(2) ??
            seasonMatch.group(3) ??
            seasonMatch.group(4);
        if (raw != null) {
          seasonNumber ??= _parseSeasonNumber(raw);
        }
        continue;
      }
      // Only cross a named boundary for a repeated parent title or
      // identifiable packaging. Ordinary nested series (FATE/FSF) stay distinct.
      if (i > 0) {
        if (_partFolder.hasMatch(name)) continue;
        final parent = parts[i - 1].trim();
        final repeated = _numberedFolder.firstMatch(name);
        if (repeated != null &&
            MediaTitleSanitizer.normalizeSeriesGroupKey(repeated[1]!) ==
            MediaTitleSanitizer.normalizeSeriesGroupKey(parent)) {
          seasonNumber ??= MediaTitleSanitizer.extractSeasonHint(repeated[2]!);
          continue;
        }
        if (name.startsWith('[')) {
          final release = MediaTitleSanitizer.parseFilename('$name.mkv');
          if (_seasonFolder.hasMatch(parent) || _partFolder.hasMatch(parent) ||
              (release.claimedSource != null && release.seasonNumber != null) ||
              (release.claimedResolution != null && release.episodeNumber != null &&
                  !_releaseRange.hasMatch(name))) {
            seasonNumber ??= release.seasonNumber;
            continue;
          }
        }
      }
      final relative = parts.take(i + 1).join('/');
      final path = localPathKey('$normalizedRoot/$relative');
      final key = MediaTitleSanitizer.normalizeSeriesGroupKey(name);
      final anchor = deriveThumbnailCacheKey('folder\u0000$path\u0000$key');
      final title = MediaTitleSanitizer.parseFilename('$name.mkv').cleanSeriesTitle.trim();
      return (
        seriesTitle: title.isEmpty ? name : title,
        seriesFolderAnchor: 'local_series_$anchor',
        seasonNumber: seasonNumber,
        isSpecial: isSpecial,
      );
    }

    return (
      seriesTitle: null,
      seriesFolderAnchor: null,
      seasonNumber: seasonNumber,
      isSpecial: isSpecial,
    );
  }

  static int? _parseSeasonNumber(String token) {
    final direct = int.tryParse(token);
    if (direct != null) return direct;
    return switch (token) {
      '一' => 1,
      '二' => 2,
      '三' => 3,
      '四' => 4,
      '五' => 5,
      '六' => 6,
      '七' => 7,
      '八' => 8,
      '九' => 9,
      '十' => 10,
      _ => null,
    };
  }
}
