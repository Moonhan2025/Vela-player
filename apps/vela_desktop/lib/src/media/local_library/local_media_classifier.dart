import 'dart:io';

import 'package:flutter/foundation.dart' show immutable;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'local_library_path_utils.dart';

/// Fine-grained special kind preserved alongside [LocalClassifiedMedia.isSpecial].
enum LocalSpecialType {
  none,
  extra,
  episodeZero,
  fractionalEpisode,
  numberedSpecial,
  prologue,
}

typedef _EpisodeRange = ({int start, int end, String raw});

/// Deterministic local media metadata extracted strictly from path & filename
/// without reading file content or computing 16 MiB hashes.
@immutable
final class LocalClassifiedMedia {
  static const String seasonLabelConflict = 'season_label_conflict';
  static const String numberedSpecialCollision = 'numbered_special_collision';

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
    this.releaseEpisodeNumber,
    this.specialType = LocalSpecialType.none,
    this.episodeStart,
    this.episodeEnd,
    this.fractionalEpisodeNumber,
    this.segmentIndex,
    this.segmentCount,
    this.discNumber,
    this.packageOrder,
    this.conflictReasons = const <String>[],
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
  final String? releaseEpisodeNumber;
  final LocalSpecialType specialType;
  final int? episodeStart;
  final int? episodeEnd;
  final double? fractionalEpisodeNumber;
  final int? segmentIndex;
  final int? segmentCount;
  final int? discNumber;
  final int? packageOrder;
  final List<String> conflictReasons;

  bool get isMultiEpisodeRange =>
      episodeStart != null && episodeEnd != null && episodeEnd! > episodeStart!;
  bool get isMultiSegment => segmentIndex != null;
  bool get hasConflict => conflictReasons.isNotEmpty;
  String? get conflictReason =>
      conflictReasons.isEmpty ? null : conflictReasons.first;
  String? get originalEpisodeNumber => releaseEpisodeNumber;
  int? get rangeStart => episodeStart;
  int? get rangeEnd => episodeEnd;
  int? get inPackageOrder => packageOrder;
}

typedef _FolderHints = ({
  String? seriesTitle,
  String? seriesFolderAnchor,
  int? seasonNumber,
  int? discNumber,
  bool isSpecial,
  bool bundledExtras,
});

final class LocalMediaClassifier {
  LocalMediaClassifier.forRoot(this._rootPath);

  final String _rootPath;

  /// A shared dotted prefix is only a proposal. Require a repeated anchor,
  /// matching release signatures and independent numbering before querying.
  static Iterable<({String title, Map<String, List<SourceItemRef>> arcs})>
      chapterGroups(Iterable<SourceItemRef> sources) sync* {
    final groups = <String, Map<String, List<SourceItemRef>>>{};
    for (final s in sources) {
      if (s.kind != MediaSourceKind.localFile || s.locator == null ||
          s.seriesCanonicalId == null || s.episodeKey == null ||
          s.seriesCanonicalId!.startsWith('local_series_arc_')) { continue; }
      final folder = p.dirname(s.locator!);
      final parts = p.basename(folder).split('.');
      if (parts.length != 2 || parts.any((part) => part.trim().length < 2)) continue;
      final key = '${s.endpointId}\n${p.dirname(folder)}\n${parts.first}';
      ((groups[key] ??= {})[parts.last] ??= []).add(s);
    }
    for (final entry in groups.entries) {
      final arcs = entry.value;
      if (arcs.length < 2 || !arcs.containsKey(entry.key.split('\n').last)) continue;
      final refs = arcs.values.expand((list) => list);
      if (refs.map((s) => s.seriesCanonicalId).toSet().length != arcs.length ||
          arcs.values.any((items) => !items.any((s) => s.episodeKey == 's01e01'))) { continue; }
      final releases = refs.map((s) {
        final name = p.basename(s.locator!);
        return (RegExp(r'^\[[^\]]+\]').firstMatch(name)?[0], p.extension(name));
      }).toSet();
      if (releases.length != 1) continue;
      final title = MediaTitleSanitizer.sanitizeForNetworkQuery(
          p.basename(p.dirname(p.dirname(refs.first.locator!))));
      if (BangumiTitleMatcher.canAutoMatch(title)) yield (title: title, arcs: arcs);
    }
  }

  static final RegExp _recapTitle = RegExp(
    r'总集篇|總集編|総集編|recap',
    caseSensitive: false,
  );

  static List<ChapterMove>? mapChapters(Map<String, List<SourceItemRef>> arcs,
      Map<int, String> episodes) {
    String norm(String name) => name.toLowerCase()
        .replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');
    final result = <ChapterMove>[];
    final used = <int>{};
    var allowUnmatchedRegular = false;
    final partialArcPrefixes = <String>[];
    final hasGlobalRecapEvidence =
        episodes.values.any((title) => _recapTitle.hasMatch(title));
    for (final entry in arcs.entries) {
      final arcNorm = norm(entry.key);
      if (arcNorm.isEmpty) return null;
      final matched = episodes.entries
          .where((e) => norm(e.value).startsWith(arcNorm))
          .toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      if (matched.isEmpty) return null;
      final regularOfficial =
          matched.where((e) => !_recapTitle.hasMatch(e.value)).toList();
      if (regularOfficial.isEmpty) return null;
      final regularFiles = <SourceItemRef>[];
      final specialFiles = <SourceItemRef>[];
      for (final item in entry.value) {
        final key = item.episodeKey;
        if (key == null) return null;
        final locator = item.locator;
        if (locator != null) {
          final stem = MediaTitleSanitizer.stripVideoExtension(
            p.basename(locator),
          );
          if (_extractRange(stem) != null) return null;
        }
        if (key.startsWith('sp_')) {
          specialFiles.add(item);
        } else {
          regularFiles.add(item);
        }
      }
      if (regularFiles.isEmpty) return null;
      final numbered = <(SourceItemRef, int)>[];
      final numbers = <int>{};
      for (final item in regularFiles) {
        final match = RegExp(r'^s\d+e(\d+)$').firstMatch(item.episodeKey!);
        final n = int.tryParse(match?[1] ?? '');
        if (n == null || n < 1 || n > regularOfficial.length) return null;
        if (!numbers.add(n)) return null;
        numbered.add((item, n));
      }
      final full = numbered.length == regularOfficial.length;
      final explicitGap =
          numbers.isNotEmpty && numbers.reduce((a, b) => a > b ? a : b) > numbered.length;
      if (!full && !hasGlobalRecapEvidence && !explicitGap) return null;
      if (!full) {
        allowUnmatchedRegular = true;
        partialArcPrefixes.add(arcNorm);
      }
      for (final (item, n) in numbered) {
        final sort = regularOfficial[n - 1].key;
        if (!used.add(sort)) return null;
        result.add((source: item, sort: sort, chapter: entry.key));
      }
      for (final item in specialFiles) {
        result.add((source: item, sort: null, chapter: entry.key));
      }
    }
    for (final entry in episodes.entries) {
      if (_recapTitle.hasMatch(entry.value)) continue;
      if (used.contains(entry.key)) continue;
      if (!allowUnmatchedRegular) return null;
      final normalized = norm(entry.value);
      if (!partialArcPrefixes.any(normalized.startsWith)) return null;
    }
    return result;
  }
  // The worker enumerates one directory at a time. Reuse only that directory's
  // classification; never retain a path index across roots or scan sessions.
  String? _parent;
  late _FolderHints _hints;
  String? _movieParent;
  bool _movieParentValue = false;

  static final RegExp _pureDigits = RegExp(r'^[+-]?\p{Nd}+$', unicode: true);
  static final RegExp _bareEpisodeStem = RegExp(
    r'^0*(\d{1,4})(?:v\d+)?$',
    caseSensitive: false,
  );
  static final RegExp _seasonFolder = RegExp(
    r'^(?:season[\s._-]*(\d{1,2})|s(\d{1,2})|'
    r'第\s*([0-9零〇一二三四五六七八九十百兩两]+)\s*[季期部]|'
    r'cour[\s._-]*(\d{1,2})|'
    r'(\d{1,2})(?:st|nd|rd|th)[\s._-]+season)$',
    caseSensitive: false,
  );
  static final RegExp _specialFolder = RegExp(
    r'^(?:sp|sps|special|specials|ova|oad|extra|extras|bonus|'
    r'ncop|nced|pv|cm|menu|tokuten|特典|特典映像|映像特典|番外|特别篇|特別篇)$',
    caseSensitive: false,
  );
  static final _extraSeparator = RegExp(r'\s*[&＆+_]\s*');
  static final _partFolder = RegExp(
    r'^(?:part[\s._-]*\d+|第[一二三四五六七八九十\d]+部分|[上下]半(?:段|部分?)?|[前后後终終]篇|final[\s._-]+season)$',
    caseSensitive: false,
  );
  static final _numberedFolder = RegExp(
    r'^(.*?)(第\s*[一二三四五六七八九十\d]+\s*[季期部]|[\s._-]+(?:season\s*|s)?\d{1,3})$',
    caseSensitive: false,
  );
  static final _revisionFolder = RegExp(r'^-?R([1-9])$', caseSensitive: false);
  static final _bundle = RegExp(
    r'(?:^|[\s\[])\d{1,3}-\d{1,3}(?:\]|[\s+]|TV|END|Fin)', caseSensitive: false,
  );
  static final _withExtras = RegExp(r'\+(?:SP|特典)', caseSensitive: false);
  static final _episodeSpan = RegExp(r'\[(\d{1,3})-(\d{1,3})\]');
  static final _subtitleSuffix = RegExp(r'\[(?:CHS|CHT|GB|BIG5)\]$', caseSensitive: false);
  static final RegExp _whitespace = RegExp(r'\s+', unicode: true);
  static final RegExp _unsafeAssign = RegExp(
    r'(?:password|token|cookies?|secret|api[-_]?key|authorization)\s*[:=/]'
    r'|\b(?:sig(?:nature)?|credentials?|auth|passwd)\s*='
    r'|\b(?:basic|bearer)\s+\S+|[\x00-\x1f]|://',
    caseSensitive: false,
  );
  static final RegExp _zeroBracket = RegExp(
    r'\[0{2,}(?:v\d+)?\]',
    caseSensitive: false,
  );
  static final RegExp _zeroTrailing = RegExp(
    r'(?:^|[\s._\-–—#])0{2,}(?:v\d+)?(?=$|[\s._\-–—\[\]()（）])',
    caseSensitive: false,
  );
  static final RegExp _betaSpecial = RegExp(
    r'(?<![A-Za-z0-9])((?:SP|OVA|OAD|Special|特别篇|特別篇|番外)?[\s._-]?(\d{1,4})\s*[αβγδΩω])(?=$|[\s._\-\]）)])',
    caseSensitive: false,
    unicode: true,
  );
  static final RegExp _numberedSpecial = RegExp(
    r'(?<![A-Za-z0-9])((?:SP|OVA|OAD|Special|特别篇|特別篇|番外)[\s._-]?(\d{1,4}))(?=$|[\s._\-\]）)])',
    caseSensitive: false,
    unicode: true,
  );
  static final RegExp _fractionToken = RegExp(
    r'(?<![A-Za-z0-9])(\d{1,3}\.5)(?:v\d+)?(?=$|[\s._\-\]）)])',
    caseSensitive: false,
  );
  static final RegExp _segmentNamed = RegExp(
    r'(?:^|[\s._\-\[（(])(?:part|pt|segment|seg|片段|分段|部分)\s*[-_.]?\s*(\d{1,2})(?:\s*(?:of|/)\s*(\d{1,2}))?(?=$|[\s._\-\]）)])',
    caseSensitive: false,
  );
  static final RegExp _segmentRatio = RegExp(
    r'(?:^|[\s._\-\[（(])(\d{1,2})\s*/\s*(\d{1,2})(?=$|[\s._\-\]）)])',
  );
  static final RegExp _segmentDirectional = RegExp(
    r'(?:^|[\s._\-\[（(])([上中下前后後])(?=$|[\s._\-\]）)])',
  );
  static final RegExp _segmentLetter = RegExp(
    r'(?:^|[\s._\-\[（(])(\d{1,4})\s*([A-Ca-c])(?=$|[\s._\-\]）)])',
  );
  static final RegExp _discFolder = RegExp(
    r'^(?:disc|disk|cd|vol(?:ume)?|碟)\s*[-_.]?\s*(\d{1,2})$',
    caseSensitive: false,
  );
  static const Set<String> _videoExtensions = <String>{
    '.mkv', '.mp4', '.mov', '.avi', '.webm', '.m2ts', '.ts', '.flv', '.m4v',
  };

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

    // Numbered box sets can include unnumbered side stories and whole
    // subdirectories of clips. Their numbers are not TV episode numbers.
    final range = _extractRange(stem);
    final zeroRaw = _zeroEpisodeRaw(stem, claims);
    final betaMatch = _betaSpecial.firstMatch(stem);
    final numberedMatch =
        betaMatch == null ? _numberedSpecial.firstMatch(stem) : null;
    final specialTokenRaw =
        (betaMatch?.group(1) ?? numberedMatch?.group(1))?.trim();
    final specialBase =
        int.tryParse(betaMatch?.group(2) ?? numberedMatch?.group(2) ?? '');
    final fractionMatch = _fractionToken.firstMatch(stem);
    final fractionRaw = fractionMatch?.group(1);
    final hasFraction =
        claims.fractionalEpisodeNumber != null || fractionRaw != null;
    final fractional =
        claims.fractionalEpisodeNumber ?? double.tryParse(fractionRaw ?? '');
    final rangeStart = range?.start;
    final isSpecial =
        claims.isSpecialOrExtra ||
        zeroRaw != null ||
        specialTokenRaw != null ||
        hasFraction ||
        (folderHints.bundledExtras && claims.episodeNumber == null &&
            rangeStart == null && !_bareEpisodeStem.hasMatch(stem.trim()) &&
            !claims.isMovieHint) ||
        feature.isNonMainFeature ||
        (claims.episodeNumber == null &&
            RegExp(r'\sPROLOGUE$', caseSensitive: false).hasMatch(claims.cleanSeriesTitle)) ||
        folderHints.isSpecial;

    int? episodeNumber;
    if (!isSpecial) {
      if (claims.episodeNumber != null && claims.episodeNumber! > 0) {
        episodeNumber = claims.episodeNumber;
      } else if (range != null) {
        episodeNumber = null;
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

    int? segIndex;
    int? segCount;
    final namedSeg = _segmentNamed.firstMatch(stem);
    if (namedSeg != null) {
      segIndex = int.tryParse(namedSeg.group(1)!);
      segCount = int.tryParse(namedSeg.group(2) ?? '');
      if (segIndex != null && segIndex < 1) segIndex = null;
      if (segCount != null && (segCount < 1 || segCount > 99)) segCount = null;
    }
    if (segIndex == null) {
      final ratio = _segmentRatio.firstMatch(stem);
      if (ratio != null) {
        final first = int.tryParse(ratio.group(1)!);
        final second = int.tryParse(ratio.group(2)!);
        if (first != null &&
            second != null &&
            first >= 1 &&
            first <= second &&
            second <= 99) {
          segIndex = first;
          segCount = second;
        }
      }
    }
    if (segIndex == null) {
      final directional = _segmentDirectional.firstMatch(stem);
      if (directional != null) {
        final token = directional.group(1)!;
        segIndex = switch (token) {
          '上' || '前' => 1,
          '下' || '后' || '後' => 2,
          _ => 2,
        };
      }
    }
    if (segIndex == null && episodeNumber != null) {
      final letter = _segmentLetter.firstMatch(stem);
      if (letter != null && int.tryParse(letter.group(1)!) == episodeNumber) {
        final code = letter.group(2)!.toUpperCase().codeUnitAt(0) - 64;
        if (code >= 1 && code <= 3) segIndex = code;
      }
    }
    if (segIndex != null && episodeNumber == null && !isSpecial) {
      episodeNumber = _episodeBeforeSegment(stem);
    }

    final bridge = claims.seasonNumber == null && episodeNumber != null &&
        claims.claimedYear != null && folderHints.seasonNumber != null &&
        _seasonFolder.hasMatch(p.basename(parent))
        ? _adjacentSeason(parent, claims.cleanSeriesTitle, episodeNumber) : null;
    final rawSeason = claims.seasonNumber ?? bridge ?? folderHints.seasonNumber;
    final seasonNumber = (rawSeason != null && rawSeason > 0)
        ? rawSeason
        : (episodeNumber != null ? 1 : null);

    final conflictReasons = <String>[];
    if (claims.seasonNumber != null &&
        folderHints.seasonNumber != null &&
        claims.seasonNumber! > 0 &&
        folderHints.seasonNumber! > 0 &&
        claims.seasonNumber != folderHints.seasonNumber) {
      conflictReasons.add(LocalClassifiedMedia.seasonLabelConflict);
    }
    if (specialTokenRaw != null && specialBase != null && specialBase > 0) {
      conflictReasons.add(LocalClassifiedMedia.numberedSpecialCollision);
    }

    var cleaned = claims.cleanSeriesTitle.trim();
    if (segIndex != null) {
      final segmentStem = _segmentCleanStem(stem);
      if (segmentStem.isNotEmpty) {
        final segmentTitle = MediaTitleSanitizer.parseFilename(
          '$segmentStem.mkv',
        ).cleanSeriesTitle.trim();
        if (segmentTitle.isNotEmpty) cleaned = segmentTitle;
      }
    }
    final folderTitle = folderHints.seriesTitle;
    final unnumbered = !isSpecial && episodeNumber == null && range == null;
    final movie = unnumbered && (claims.isMovieHint ||
        MediaTitleSanitizer.hasMovieHint(folderTitle ?? ''));
    final useFolder = folderTitle != null &&
        (BangumiTitleMatcher.canAutoMatch(folderTitle) ||
            !BangumiTitleMatcher.canAutoMatch(cleaned)) &&
        (!movie || cleaned.isEmpty || _pureDigits.hasMatch(cleaned));
    var displayTitle = useFolder ? folderTitle : (cleaned.isEmpty
        ? MediaTitleSanitizer.sanitizeForNetworkQuery(stem) : cleaned);
    if (unnumbered && !claims.isMovieHint && stem.startsWith('[') &&
        stem == p.basename(parent) && claims.claimedResolution != null) {
      final outer = p.dirname(parent);
      final releaseTitle = p.basename(outer);
      // A one-file package may be named in a different script. Never take
      // the scan root or a generic container as the title.
      if (localPathKey(outer) != localPathKey(_rootPath) &&
          isSameOrSubPathKey(localPathKey(outer), localPathKey(_rootPath)) &&
          !releaseTitle.startsWith('[') && !_specialFolder.hasMatch(releaseTitle) &&
          BangumiTitleMatcher.canAutoMatch(releaseTitle)) {
        displayTitle = releaseTitle;
      }
    }
    String? movieScopedTitle;
    if (unnumbered && _hasMultipleMovies(parent)) {
      final candidate = cleaned.isNotEmpty
          ? cleaned
          : MediaTitleSanitizer.sanitizeForNetworkQuery(stem);
      final candidateKey =
          MediaTitleSanitizer.normalizeSeriesGroupKey(candidate);
      if (candidate.isNotEmpty &&
          (folderTitle == null ||
              candidateKey !=
                  MediaTitleSanitizer.normalizeSeriesGroupKey(folderTitle))) {
        displayTitle = candidate;
        movieScopedTitle = candidate;
      }
    }
    final seriesDisplayTitle = sanitizeMetadataText(
      displayTitle,
      fallback: '未命名番剧',
    );
    final seriesCanonicalId = movieScopedTitle != null
        ? _flatSeriesId(seriesDisplayTitle)
        : (folderHints.seriesFolderAnchor ?? _flatSeriesId(seriesDisplayTitle));

    final String episodeKey;
    if (!isSpecial && episodeNumber != null && episodeNumber > 0) {
      final s = (seasonNumber ?? 1).clamp(1, 99);
      final e = episodeNumber.toString().padLeft(2, '0');
      episodeKey = 's${s.toString().padLeft(2, '0')}e$e';
    } else if (!isSpecial && range != null && range.start > 0) {
      final s = (seasonNumber ?? 1).clamp(1, 99);
      final e = range.start.toString().padLeft(2, '0');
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

    LocalSpecialType specialType;
    if (zeroRaw != null) {
      specialType = LocalSpecialType.episodeZero;
    } else if (specialTokenRaw != null) {
      specialType = LocalSpecialType.numberedSpecial;
    } else if (hasFraction) {
      specialType = LocalSpecialType.fractionalEpisode;
    } else if (isSpecial) {
      specialType =
          claims.episodeNumber == null &&
                  RegExp(r'\sPROLOGUE$', caseSensitive: false)
                      .hasMatch(claims.cleanSeriesTitle)
              ? LocalSpecialType.prologue
              : LocalSpecialType.extra;
    } else {
      specialType = LocalSpecialType.none;
    }

    String? releaseEpisodeNumber;
    if (range != null) {
      releaseEpisodeNumber = range.raw;
    } else if (zeroRaw != null) {
      releaseEpisodeNumber = zeroRaw;
    } else if (specialTokenRaw != null) {
      releaseEpisodeNumber = specialTokenRaw;
    } else if (fractionRaw != null) {
      releaseEpisodeNumber = fractionRaw;
    } else if (fractional != null) {
      releaseEpisodeNumber = fractional.toString();
    } else {
      releaseEpisodeNumber =
          _rawEpisodeToken(stem, claims.episodeNumber ?? episodeNumber) ??
          _bareEpisodeStem.firstMatch(stem.trim())?.group(1);
    }

    final disc = folderHints.discNumber;
    final orderBase = episodeNumber ??
        range?.start ??
        (fractional != null
            ? fractional.floor()
            : (zeroRaw != null ? 0 : null));
    final packageOrder = orderBase != null
        ? ((disc ?? 1) * 1000000) + (orderBase * 1000) + (segIndex ?? 0)
        : (disc != null ? disc * 1000000 + (segIndex ?? 0) : null);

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
      releaseEpisodeNumber: releaseEpisodeNumber,
      specialType: specialType,
      episodeStart: range?.start,
      episodeEnd: range?.end,
      fractionalEpisodeNumber: fractional,
      segmentIndex: segIndex,
      segmentCount: segCount,
      discNumber: disc,
      packageOrder: packageOrder,
      conflictReasons: List<String>.unmodifiable(conflictReasons),
    );
  }

  static _EpisodeRange? _extractRange(String stem) {
    final bracket =
        RegExp(r'\[(\d{1,3})\s*[-~–—]\s*(\d{1,3})\]').firstMatch(stem);
    if (bracket != null) {
      final start = int.tryParse(bracket.group(1)!);
      final end = int.tryParse(bracket.group(2)!);
      if (start != null && end != null && start > 0 && end > start) {
        return (
          start: start,
          end: end,
          raw: '${bracket.group(1)}-${bracket.group(2)}',
        );
      }
    }
    final explicit = RegExp(
      r'(?:^|[\s._\-\[（(])(?:EP?|第)\s*(\d{1,3})\s*[-~–—到至]\s*(\d{1,3})(?:[话集話回])?',
      caseSensitive: false,
    ).firstMatch(stem);
    if (explicit != null) {
      final start = int.tryParse(explicit.group(1)!);
      final end = int.tryParse(explicit.group(2)!);
      if (start != null && end != null && start > 0 && end > start) {
        return (
          start: start,
          end: end,
          raw: '${explicit.group(1)}-${explicit.group(2)}',
        );
      }
    }
    final bare = RegExp(r'(?<![A-Za-z0-9])(\d{1,3})\s*([-~–—])\s*(\d{1,3})(?!\d)');
    for (final match in bare.allMatches(stem)) {
      final startText = match.group(1)!;
      final endText = match.group(3)!;
      final start = int.tryParse(startText);
      final end = int.tryParse(endText);
      if (start == null || end == null || start <= 0 || end <= start) {
        continue;
      }
      final separator = match.group(2)!;
      if (separator == '-') {
        if (!startText.startsWith('0')) {
          final before = stem.substring(0, match.start);
          if (RegExp(r'(?:season|cour|第|s)\s*$', caseSensitive: false)
              .hasMatch(before)) {
            continue;
          }
          if (startText.length < 2 || endText.length < 2) continue;
        }
      }
      return (start: start, end: end, raw: '$startText-$endText');
    }
    return null;
  }

  static String? _zeroEpisodeRaw(String stem, FilenameMediaClaims claims) {
    if (claims.episodeNumber == 0) {
      final bracket = _zeroBracket.firstMatch(stem);
      if (bracket != null) return '00';
      final trailing = RegExp(
        r'(?:^|[\s._\-#–—])(?:EP?\s*|第\s*)?(0{2,})(?:v\d+)?(?=$|[\s._\-#–—\[\]()（）：:])',
        caseSensitive: false,
      ).firstMatch(stem);
      return trailing?.group(1) ?? '00';
    }
    final bracket = _zeroBracket.firstMatch(stem);
    if (bracket != null) return '00';
    final bare = _bareEpisodeStem.firstMatch(stem.trim());
    if (bare != null && int.tryParse(bare.group(1)!) == 0) return '00';
    final trailing = _zeroTrailing.firstMatch(stem);
    if (trailing != null) {
      final match = trailing.group(0)!;
      final zeroStart = match.indexOf('00');
      if (zeroStart >= 0) {
        return match
            .substring(zeroStart)
            .replaceAll(RegExp(r'[^0-9v]', caseSensitive: false), '');
      }
    }
    return null;
  }

  static String? _rawEpisodeToken(String stem, int? number) {
    if (number == null) return null;
    final sxe = RegExp(r'[Ss]\d{1,2}\s*[Ee](\d{1,4})').firstMatch(stem);
    if (sxe != null) return sxe.group(1);
    final nxee = RegExp(r'\d{1,2}\s*[xX×]\s*(\d{1,4})').firstMatch(stem);
    if (nxee != null) return nxee.group(1);
    final bracket = RegExp(r'\[(\d{1,4})(?:v\d+)?\]').firstMatch(stem);
    if (bracket != null && int.tryParse(bracket.group(1)!) == number) {
      return bracket.group(1);
    }
    final explicit =
        RegExp(r'(?:EP?|第)\s*(\d{1,4})', caseSensitive: false).firstMatch(stem);
    if (explicit != null && int.tryParse(explicit.group(1)!) == number) {
      return explicit.group(1);
    }
    final trailing = RegExp(r'[ -#](\d{1,4})(?:v\d+)?(?=$|[\s._\-\]（）(])')
        .allMatches(stem)
        .toList()
        .reversed;
    for (final match in trailing) {
      if (int.tryParse(match.group(1)!) == number) return match.group(1);
    }
    final bare = _bareEpisodeStem.firstMatch(stem.trim());
    if (bare != null && int.tryParse(bare.group(1)!) == number) {
      return bare.group(1);
    }
    final digits = RegExp(r'(?<!\d)(\d{1,4})(?!\d)')
        .allMatches(stem)
        .toList()
        .reversed;
    for (final match in digits) {
      if (int.tryParse(match.group(1)!) == number) return match.group(1);
    }
    return number.toString();
  }

  static int? _episodeBeforeSegment(String stem) {
    final bracket = RegExp(r'\[(\d{1,4})(?:v\d+)?\]').firstMatch(stem);
    if (bracket != null) {
      final parsed = int.tryParse(bracket.group(1)!);
      if (parsed != null && parsed > 0) return parsed;
    }
    final sxe = RegExp(r'[Ss]\d{1,2}\s*[Ee](\d{1,4})').firstMatch(stem);
    if (sxe != null) {
      final parsed = int.tryParse(sxe.group(1)!);
      if (parsed != null && parsed > 0) return parsed;
    }
    final adjacent = RegExp(
      r'(?:^|[\s._\-])(\d{1,4})(?=\s*[-_.]?\s*(?:part|pt|segment|seg|片段|分段|部分))',
      caseSensitive: false,
    ).firstMatch(stem);
    if (adjacent != null) {
      final parsed = int.tryParse(adjacent.group(1)!);
      if (parsed != null && parsed > 0) return parsed;
    }
    return null;
  }

  static String _segmentCleanStem(String stem) {
    var value = stem;
    value = value.replaceAll(_segmentNamed, ' ');
    value = value.replaceAll(_segmentRatio, ' ');
    value = value.replaceAll(_segmentDirectional, ' ');
    value = value.replaceAll(_segmentLetter, ' ');
    value = value.replaceAll(RegExp(r'\[(\d{1,4})(?:v\d+)?\]'), ' ');
    value = value.replaceAll(
      RegExp(
        r'(?:^|[\s._\-])(?:[Ss]\d{1,2}\s*[Ee]\d{1,4}|EP?\s*\d{1,4}|第\s*\d{1,4}\s*[话集話回]|[-#]\s*\d{1,4})(?=$|[\s._\-])',
        caseSensitive: false,
      ),
      ' ',
    );
    return value.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  bool _hasMultipleMovies(String parent) {
    if (_movieParent == parent) return _movieParentValue;
    var multiple = false;
    try {
      final titles = <String>{};
      for (final entity in Directory(parent).listSync(followLinks: false)) {
        if (FileSystemEntity.typeSync(entity.path, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        final name = p.basename(entity.path);
        if (!_videoExtensions.contains(p.extension(name).toLowerCase())) {
          continue;
        }
        final claims = MediaTitleSanitizer.parseFilename(name);
        if (claims.isSpecialOrExtra ||
            claims.fractionalEpisodeNumber != null ||
            claims.episodeNumber != null ||
            EpisodeFeatureFilter.classify(name).isNonMainFeature) {
          continue;
        }
        final title = claims.cleanSeriesTitle.trim().isEmpty
            ? MediaTitleSanitizer.stripVideoExtension(name)
            : claims.cleanSeriesTitle.trim();
        final key = MediaTitleSanitizer.normalizeSeriesGroupKey(title);
        if (key.isNotEmpty) titles.add(key);
        if (titles.length >= 2) {
          multiple = true;
          break;
        }
      }
    } on FileSystemException {
      multiple = false;
    }
    _movieParent = parent;
    _movieParentValue = multiple;
    return multiple;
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

  // An isolated year-labelled release can fill a gap in a numbered batch.
  // Require both neighbours, the same stem and a single explicit season.
  static int? _adjacentSeason(String parent, String title, int number) {
    final key = MediaTitleSanitizer.normalizeSeriesGroupKey(title);
    if (key.isEmpty) return null;
    final before = <int>{};
    final after = <int>{};
    try {
      for (final entry in Directory(parent).listSync(followLinks: false)) {
        final name = p.basename(entry.path);
        final span = entry is Directory ? _episodeSpan.firstMatch(name) : null;
        if (entry is! File && span == null) continue;
        final claims = MediaTitleSanitizer.parseFilename(
            span == null ? name : name.substring(0, span.start));
        final season = claims.seasonNumber;
        if (season == null || claims.isSpecialOrExtra ||
            MediaTitleSanitizer.normalizeSeriesGroupKey(claims.cleanSeriesTitle) != key) {
          continue;
        }
        final start = span == null ? claims.episodeNumber : int.parse(span[1]!);
        final end = span == null ? start : int.parse(span[2]!);
        if (end == number - 1) before.add(season);
        if (start == number + 1) after.add(season);
      }
    } on FileSystemException {
      return null;
    }
    return before.length == 1 && after.singleOrNull == before.single ? before.single : null;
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
      seriesTitle: null, seriesFolderAnchor: null, seasonNumber: null,
      discNumber: null, isSpecial: false, bundledExtras: false,
    );
    if (!isSameOrSubPathKey(fileKey, rootKey)) return flat;
    final prefixLen = normalizedRoot.length + (normalizedRoot.endsWith('/') ? 0 : 1);
    if (normalizedFile.length <= prefixLen) return flat;
    final rel = normalizedFile.substring(prefixLen);
    final parts = rel.split('/');
    // Last segment is filename; walk directories from innermost to outermost.
    int? seasonNumber;
    int? discNumber;
    var isSpecial = false;
    var bundledExtras = false;
    for (var i = parts.length - 2; i >= 0; i--) {
      final name = parts[i].trim();
      if (name.isEmpty) continue;
      if (name.split(_extraSeparator).every(_specialFolder.hasMatch)) {
        isSpecial = true;
        continue;
      }
      final discMatch = _discFolder.firstMatch(name);
      if (discMatch != null) {
        discNumber ??= int.parse(discMatch.group(1)!);
        continue;
      }
      final seasonMatch = _seasonFolder.firstMatch(name);
      if (seasonMatch != null) {
        final raw =
            seasonMatch.group(1) ??
            seasonMatch.group(2) ??
            seasonMatch.group(3) ??
            seasonMatch.group(4) ??
            seasonMatch.group(5);
        if (raw != null) {
          seasonNumber ??= _parseSeasonNumber(raw);
        }
        continue;
      }
      // Only cross a named boundary for a repeated parent title or
      // identifiable packaging. Ordinary nested series (FATE/FSF) stay distinct.
      if (i > 0) {
        if (_partFolder.hasMatch(name)) continue;
        final revision = _revisionFolder.firstMatch(name);
        if (revision != null) {
          seasonNumber ??= int.parse(revision[1]!);
          if (i > 1 && const {'动画', '動畫', 'TV'}.contains(parts[i - 1])) i--;
          continue;
        }
        final parent = parts[i - 1].trim();
        if (parent.startsWith('[') && _bundle.hasMatch(parent) &&
            _withExtras.hasMatch(parent) && !_seasonFolder.hasMatch(name)) {
          isSpecial = true;
          continue;
        }
        // Some releases end a bilingual directory with the parent title.
        if (name.contains('_') && name.endsWith('_$parent')) continue;
        final repeated = _numberedFolder.firstMatch(name);
        if (repeated != null &&
            MediaTitleSanitizer.normalizeSeriesGroupKey(repeated[1]!) ==
            MediaTitleSanitizer.normalizeSeriesGroupKey(parent)) {
          seasonNumber ??= MediaTitleSanitizer.extractSeasonHint(repeated[2]!);
          continue;
        }
        if (name.startsWith('[') || name.contains(' [BD')) {
          final release = MediaTitleSanitizer.parseFilename('$name.mkv');
          final bundle = _bundle.hasMatch(name) &&
              (release.claimedResolution != null || release.claimedSource != null ||
                  name.contains('[BD '));
          if (bundle) bundledExtras = _withExtras.hasMatch(name);
          if (_seasonFolder.hasMatch(parent) || _partFolder.hasMatch(parent) ||
              (bundle && !_specialFolder.hasMatch(parent)) ||
              (release.claimedSource != null && release.seasonNumber != null) ||
              (release.claimedResolution != null && release.episodeNumber != null &&
                  !_episodeSpan.hasMatch(name))) {
            seasonNumber ??= release.seasonNumber;
            continue;
          }
        }
      }
      final relative = parts.take(i + 1).join('/');
      final path = localPathKey('$normalizedRoot/$relative');
      final key = MediaTitleSanitizer.normalizeSeriesGroupKey(name);
      final anchor = deriveThumbnailCacheKey('folder\u0000$path\u0000$key');
      final partsOfTitle = name.split('.');
      final label = partsOfTitle.length == 2 && partsOfTitle.first == partsOfTitle.last
          ? partsOfTitle.first : name;
      final title = MediaTitleSanitizer.parseFilename('$label.mkv').cleanSeriesTitle.trim();
      return (
        seriesTitle: i > 0 && const {'剧场版', '劇場版', 'Movies'}.contains(name)
            ? '${parts[i - 1]} $name' : (title.isEmpty ? name : title),
        seriesFolderAnchor: 'local_series_$anchor',
        seasonNumber: seasonNumber,
        discNumber: discNumber,
        isSpecial: isSpecial,
        bundledExtras: bundledExtras,
      );
    }

    return (
      seriesTitle: null,
      seriesFolderAnchor: null,
      seasonNumber: seasonNumber,
      discNumber: discNumber,
      isSpecial: isSpecial,
      bundledExtras: bundledExtras,
    );
  }

  static int? _parseSeasonNumber(String token) {
    final trimmed = token.trim();
    final direct = int.tryParse(trimmed);
    if (direct != null) return direct;
    if (trimmed.isEmpty) return null;
    const digits = <String, int>{
      '零': 0, '〇': 0, '一': 1, '二': 2, '兩': 2, '两': 2,
      '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9,
    };
    if (trimmed == '十') return 10;
    if (trimmed == '百') return 100;
    var total = 0;
    var current = 0;
    var seenDigit = false;
    for (final char in trimmed.split('')) {
      if (char == '百') {
        final value = seenDigit ? current : 1;
        total += value * 100;
        current = 0;
        seenDigit = false;
      } else if (char == '十') {
        final value = seenDigit ? current : 1;
        total += value * 10;
        current = 0;
        seenDigit = false;
      } else {
        final digit = digits[char];
        if (digit == null) return null;
        current = digit;
        seenDigit = true;
      }
    }
    if (seenDigit) total += current;
    return total > 0 ? total : null;
  }
}
