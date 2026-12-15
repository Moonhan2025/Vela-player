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

  static List<ChapterMove>? mapChapters(Map<String, List<SourceItemRef>> arcs,
      Map<int, String> episodes) {
    String norm(String name) => name.toLowerCase()
        .replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '');
    final result = <ChapterMove>[];
    final used = <int>{};
    for (final entry in arcs.entries) {
      final matches = episodes.entries.where((e) =>
          norm(e.value).startsWith(norm(entry.key))).map((e) => e.key).toList()..sort();
      final regular = entry.value.where((s) => !s.episodeKey!.startsWith('sp_'));
      if (matches.length != regular.length || matches.isEmpty) return null;
      for (final item in entry.value) {
        final key = item.episodeKey!;
        int? sort;
        if (!key.startsWith('sp_')) {
          final n = int.tryParse(RegExp(r'^s01e(\d+)$').firstMatch(key)?[1] ?? '');
          if (n == null || n < 1 || n > matches.length) return null;
          sort = matches[n - 1];
          if (!used.add(sort)) return null;
        }
        result.add((source: item, sort: sort, chapter: entry.key));
      }
    }
    if (episodes.keys.any((n) => !used.contains(n) &&
        !RegExp(r'总集篇|総集編|recap', caseSensitive: false).hasMatch(episodes[n]!))) {
      return null;
    }
    return result;
  }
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
  static final _zeroEpisode = RegExp(r'\[00(?:v\d+)?\]', caseSensitive: false);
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

    // Numbered box sets can include unnumbered side stories and whole
    // subdirectories of clips. Their numbers are not TV episode numbers.
    final span = _episodeSpan.firstMatch(stem);
    final rangeStart = span != null && int.parse(span[1]!) < int.parse(span[2]!)
        ? int.parse(span[1]!) : null;
    final isSpecial =
        claims.isSpecialOrExtra ||
        (claims.episodeNumber == null && _zeroEpisode.hasMatch(stem)) ||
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
      } else if (rangeStart != null && rangeStart > 0) {
        episodeNumber = rangeStart;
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

    final bridge = claims.seasonNumber == null && episodeNumber != null &&
        claims.claimedYear != null && folderHints.seasonNumber != null &&
        _seasonFolder.hasMatch(p.basename(parent))
        ? _adjacentSeason(parent, claims.cleanSeriesTitle, episodeNumber) : null;
    final rawSeason = claims.seasonNumber ?? bridge ?? folderHints.seasonNumber;
    final seasonNumber = (rawSeason != null && rawSeason > 0)
        ? rawSeason
        : (episodeNumber != null ? 1 : null);

    final cleaned = claims.cleanSeriesTitle.trim();
    final folderTitle = folderHints.seriesTitle;
    final unnumbered = !isSpecial && episodeNumber == null;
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
    final seriesDisplayTitle = sanitizeMetadataText(
      displayTitle,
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
      seriesTitle: null, seriesFolderAnchor: null, seasonNumber: null, isSpecial: false, bundledExtras: false,
    );
    if (!isSameOrSubPathKey(fileKey, rootKey)) return flat;
    final prefixLen = normalizedRoot.length + (normalizedRoot.endsWith('/') ? 0 : 1);
    if (normalizedFile.length <= prefixLen) return flat;
    final rel = normalizedFile.substring(prefixLen);
    final parts = rel.split('/');
    // Last segment is filename; walk directories from innermost to outermost.
    int? seasonNumber;
    var isSpecial = false;
    var bundledExtras = false;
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
        isSpecial: isSpecial,
        bundledExtras: bundledExtras,
      );
    }

    return (
      seriesTitle: null,
      seriesFolderAnchor: null,
      seasonNumber: seasonNumber,
      isSpecial: isSpecial,
      bundledExtras: bundledExtras,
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
