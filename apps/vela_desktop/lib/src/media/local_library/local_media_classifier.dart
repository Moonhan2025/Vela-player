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

abstract final class LocalMediaClassifier {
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
    r'ncop|nced|pv|cm|menu|特典|映像特典|番外|特别篇|特別篇)$',
    caseSensitive: false,
  );
  static final RegExp _trailingSeasonSuffix = RegExp(
    r'(?:[\s\-]+(?:S(?:eason\s*)?\d{1,2}|\d{1,2}(?:st|nd|rd|th)\s+Season)|'
    r'\s*第\s*[\d零〇一二三四五六七八九十百兩两]+\s*[季期部])$',
    caseSensitive: false,
  );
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
  }) {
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
    final folderHints = _inspectParentFolders(
      filePath: normalizedPath,
      rootPath: rootPath.replaceAll('\\', '/'),
    );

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

    var rawSeriesTitle = claims.cleanSeriesTitle.trim();
    final isSpecialTokenOnlyTitle =
        isSpecial &&
        _isSpecialTokenOnlyTitle(
          rawSeriesTitle,
          matchedToken: feature.matchedToken,
        );
    final shouldFallbackToFolder =
        folderHints.seriesFolderName != null &&
        (rawSeriesTitle.isEmpty ||
            _pureDigits.hasMatch(rawSeriesTitle) ||
            isSpecialTokenOnlyTitle);
    if (shouldFallbackToFolder) {
      final folderClaims = MediaTitleSanitizer.parseFilename(
        '${folderHints.seriesFolderName}.mkv',
      );
      final cleanedFolder = folderClaims.cleanSeriesTitle.trim();
      rawSeriesTitle = cleanedFolder.isNotEmpty
          ? cleanedFolder
          : MediaTitleSanitizer.sanitizeForNetworkQuery(
              folderHints.seriesFolderName!,
            );
    }
    if (rawSeriesTitle.isEmpty) {
      rawSeriesTitle = MediaTitleSanitizer.sanitizeForNetworkQuery(stem);
    }

    final seriesDisplayTitle = sanitizeMetadataText(
      rawSeriesTitle,
      fallback: '未命名番剧',
    );
    final groupBaseTitle = (seasonNumber != null && seasonNumber >= 2)
        ? seriesDisplayTitle.replaceFirst(_trailingSeasonSuffix, '').trim()
        : seriesDisplayTitle;
    final seriesGroupKey = _normalizeSeriesGroupKey(
      groupBaseTitle.isEmpty ? seriesDisplayTitle : groupBaseTitle,
    );
    final seriesCanonicalId =
        'local_series_${deriveThumbnailCacheKey(seriesGroupKey)}';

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

    final rawEpisodeTitle = stem.trim().isNotEmpty ? stem.trim() : fileName;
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

  static bool _isSpecialTokenOnlyTitle(
    String rawTitle, {
    required String? matchedToken,
  }) {
    if (rawTitle.isEmpty) return true;
    if (_specialFolder.hasMatch(rawTitle)) return true;
    var work = rawTitle;
    if (matchedToken != null && matchedToken.isNotEmpty) {
      work = work.replaceAll(
        RegExp(RegExp.escape(matchedToken), caseSensitive: false),
        ' ',
      );
    }
    work = work
        .replaceAll(RegExp(r'[\d\s._\-–—·vV]+'), '')
        .trim();
    return work.isEmpty;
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

  static ({String? seriesFolderName, int? seasonNumber, bool isSpecial})
  _inspectParentFolders({
    required String filePath,
    required String rootPath,
  }) {
    final normalizedRoot = normalizeLocalDirectoryPath(rootPath).replaceAll('\\', '/');
    final normalizedFile = normalizeLocalDirectoryPath(filePath).replaceAll('\\', '/');
    final rootKey = localPathKey(normalizedRoot);
    final fileKey = localPathKey(normalizedFile);
    if (!isSameOrSubPathKey(fileKey, rootKey)) {
      return (seriesFolderName: null, seasonNumber: null, isSpecial: false);
    }
    final prefixLen =
        normalizedRoot.endsWith('/') ? normalizedRoot.length : normalizedRoot.length + 1;
    if (normalizedFile.length <= prefixLen) {
      return (seriesFolderName: null, seasonNumber: null, isSpecial: false);
    }
    final rel = normalizedFile.substring(prefixLen);
    final parts = rel.split('/');
    // Last segment is filename; walk directories from innermost to outermost.
    int? seasonNumber;
    var isSpecial = false;
    for (var i = parts.length - 2; i >= 0; i--) {
      final name = parts[i].trim();
      if (name.isEmpty) continue;
      if (_specialFolder.hasMatch(name)) {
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
      return (
        seriesFolderName: name,
        seasonNumber: seasonNumber,
        isSpecial: isSpecial,
      );
    }

    return (
      seriesFolderName: null,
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

  static String _normalizeSeriesGroupKey(String title) {
    final halfWidth = String.fromCharCodes(
      title.runes.map(
        (rune) => rune >= 0xff01 && rune <= 0xff5e ? rune - 0xfee0 : rune,
      ),
    ).replaceAll('\u3000', ' ');
    final collapsed =
        halfWidth.trim().toLowerCase().replaceAll(_whitespace, ' ');
    return collapsed.isEmpty ? 'unnamed' : collapsed;
  }
}
