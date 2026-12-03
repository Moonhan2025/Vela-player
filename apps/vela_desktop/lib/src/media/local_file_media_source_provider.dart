import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';

/// Recent watch entry stored locally for resume playback and empty-home cards.
class RecentWatchEntry {
  const RecentWatchEntry({
    required this.locator,
    required this.displayTitle,
    required this.episodeKey,
    required this.lastPosition,
    required this.duration,
    required this.lastOpenedAt,
    this.lastSlot = 0,
    this.partialHash16Mb,
    this.bangumiSubjectId,
    this.bangumiChineseTitle,
    this.bangumiCoverUrl,
    this.thumbnailKey,
  });

  final String locator;
  final String displayTitle;
  final String episodeKey;
  final Duration lastPosition;
  final Duration duration;
  final DateTime lastOpenedAt;
  final int lastSlot;
  final String? partialHash16Mb;
  final int? bangumiSubjectId;
  final String? bangumiChineseTitle;
  final String? bangumiCoverUrl;
  final String? thumbnailKey;

  String? get bangumiCoverKey {
    final url = bangumiCoverUrl;
    return url == null ? null : deriveThumbnailCacheKey(url);
  }

  FilenameMediaClaims get titleClaims =>
      MediaTitleSanitizer.parseFilename(displayTitle);

  String get homeTitle {
    final chinese = bangumiChineseTitle?.trim();
    if (chinese != null && chinese.isNotEmpty) return chinese;
    final claims = titleClaims;
    return claims.cleanSeriesTitle.isEmpty ? claims.rawFileName : claims.cleanSeriesTitle;
  }

  String get thumbnailSourceKey => deriveThumbnailCacheKey(
    '${partialHash16Mb ?? ''}\n${LocalWatchHistoryStore._normalizeLocator(locator)}',
  );

  RecentWatchEntry _withMetadata({
    int? subjectId,
    String? chineseTitle,
    String? bangumiCoverUrl,
    String? coverKey,
    String? partialHash,
  }) => RecentWatchEntry(
    locator: locator,
    displayTitle: displayTitle,
    episodeKey: episodeKey,
    lastPosition: lastPosition,
    duration: duration,
    lastOpenedAt: lastOpenedAt,
    lastSlot: lastSlot,
    partialHash16Mb: partialHash16Mb ?? partialHash,
    bangumiSubjectId: subjectId ?? bangumiSubjectId,
    bangumiChineseTitle: chineseTitle ?? bangumiChineseTitle,
    bangumiCoverUrl: bangumiCoverUrl ??
        (subjectId == null || subjectId == bangumiSubjectId
            ? this.bangumiCoverUrl
            : null),
    thumbnailKey: coverKey ?? thumbnailKey,
  );

  double get progress {
    if (duration <= Duration.zero) return 0.0;
    return (lastPosition.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'locator': locator,
        'displayTitle': displayTitle,
        'episodeKey': episodeKey,
        'lastPositionMs': lastPosition.inMilliseconds,
        'durationMs': duration.inMilliseconds,
        'lastOpenedAt': lastOpenedAt.toIso8601String(),
        'lastSlot': lastSlot,
        if (partialHash16Mb != null) 'partialHash16Mb': partialHash16Mb,
        if (bangumiSubjectId != null) 'bangumiSubjectId': bangumiSubjectId,
        if (bangumiChineseTitle != null) 'bangumiChineseTitle': bangumiChineseTitle,
        if (bangumiCoverUrl != null) 'bangumiCoverUrl': bangumiCoverUrl,
        if (thumbnailKey != null) 'thumbnailKey': thumbnailKey,
      };

  static RecentWatchEntry? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final locator = raw['locator'] as String?;
    final displayTitle = raw['displayTitle'] as String?;
    if (locator == null || locator.isEmpty || displayTitle == null) {
      return null;
    }
    final posMs = (raw['lastPositionMs'] as num?)?.toInt() ?? 0;
    final durMs = (raw['durationMs'] as num?)?.toInt() ?? 0;
    final openedRaw = raw['lastOpenedAt'] as String?;
    final openedAt =
        openedRaw != null ? DateTime.tryParse(openedRaw) ?? DateTime.now() : DateTime.now();
    final subjectId = raw['bangumiSubjectId'];
    final chineseTitle = raw['bangumiChineseTitle'];
    final coverKey = raw['thumbnailKey'];
    return RecentWatchEntry(
      locator: locator,
      displayTitle: displayTitle,
      episodeKey: (raw['episodeKey'] as String?) ?? locator,
      lastPosition: Duration(milliseconds: posMs),
      duration: Duration(milliseconds: durMs),
      lastOpenedAt: openedAt,
      lastSlot: (raw['lastSlot'] as num?)?.toInt() ?? 0,
      partialHash16Mb: raw['partialHash16Mb'] as String?,
      bangumiSubjectId: subjectId is int && subjectId > 0 ? subjectId : null,
      bangumiChineseTitle: chineseTitle is String ? chineseTitle : null,
      bangumiCoverUrl: MediaDisplayInfo.normalizeCoverUrl(raw['bangumiCoverUrl']),
      thumbnailKey: coverKey is String ? coverKey : null,
    );
  }
}

/// Persistent store for recent watched items, preferred quality slot, and
/// user manual display-title overrides (`displayOverrides` top-level key in
/// `vela_state.json`). Presentation-only: overrides never touch identity keys.
class LocalWatchHistoryStore implements ManualTitleOverrideStore {
  LocalWatchHistoryStore({
    String? stateFilePath,
    this.persistToDisk = true,
  }) : _stateFilePath = stateFilePath ?? defaultStateFilePath();

  final String _stateFilePath;
  final bool persistToDisk;
  final List<RecentWatchEntry> _entries = <RecentWatchEntry>[];
  final Map<String, String> _displayOverrides = <String, String>{};
  Future<void> _saveTail = Future<void>.value();

  List<RecentWatchEntry> get entries => List<RecentWatchEntry>.unmodifiable(_entries);

  /// The home view groups series while locator lookups retain episode progress.
  List<RecentWatchEntry> get seriesEntries => deduplicateRecentWatch(
    _entries,
    series: (entry) {
      final claims = entry.titleClaims;
      final season = claims.seasonNumber;
      final title = claims.cleanSeriesTitle;
      return (
        subjectId: entry.bangumiSubjectId,
        chineseTitle: entry.bangumiChineseTitle,
        fallbackTitle: season != null &&
                MediaTitleSanitizer.extractSeasonHint(title) == null
            ? '$title S$season'
            : title,
      );
    },
    lastOpenedAt: (entry) => entry.lastOpenedAt,
  );

  /// Read-only snapshot of persisted manual display titles keyed by identityKey.
  Map<String, String> get displayOverrides =>
      Map<String, String>.unmodifiable(_displayOverrides);

  @override
  String? getManualTitle(String identityKey) => _displayOverrides[identityKey];

  @override
  Future<void> setManualTitle(String identityKey, String? customTitle) async {
    if (identityKey.isEmpty) return;
    final trimmed = customTitle?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      if (_displayOverrides.remove(identityKey) == null) return;
    } else {
      if (_displayOverrides[identityKey] == trimmed) return;
      _displayOverrides[identityKey] = trimmed;
    }
    await _save();
  }

  static String defaultStateFilePath() {
    return VelaDataDir.current().child('vela_state.json');
  }

  Future<void> load() async {
    _entries.clear();
    _displayOverrides.clear();
    if (!persistToDisk) return;
    final file = File(_stateFilePath);
    if (!await file.exists()) return;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map<String, Object?> && decoded['recent'] is List<Object?>) {
        for (final item in decoded['recent']! as List<Object?>) {
          final parsed = RecentWatchEntry.fromJson(item);
          if (parsed != null) {
            _entries.add(parsed);
          }
        }
      }
      _entries.sort((a, b) => b.lastOpenedAt.compareTo(a.lastOpenedAt));
      if (decoded is Map<String, Object?>) {
        final overrides = decoded['displayOverrides'];
        if (overrides is Map<Object?, Object?>) {
          overrides.forEach((key, value) {
            if (key is String &&
                key.isNotEmpty &&
                value is String &&
                value.trim().isNotEmpty) {
              _displayOverrides[key] = value.trim();
            }
          });
        }
      }
    } catch (_) {
      // Ignore corrupted local history; never block player startup.
    }
  }

  RecentWatchEntry? findByLocator(String locator) {
    final normalized = _normalizeLocator(locator);
    for (final entry in _entries) {
      if (_normalizeLocator(entry.locator) == normalized) {
        return entry;
      }
    }
    return null;
  }

  Future<void> upsert(RecentWatchEntry entry) async {
    final previous = findByLocator(entry.locator);
    if (previous != null &&
        (previous.partialHash16Mb == null ||
            entry.partialHash16Mb == null ||
            previous.partialHash16Mb == entry.partialHash16Mb)) {
      entry = entry._withMetadata(
        subjectId: entry.bangumiSubjectId ?? previous.bangumiSubjectId,
        chineseTitle: entry.bangumiChineseTitle ?? previous.bangumiChineseTitle,
        bangumiCoverUrl: entry.bangumiCoverUrl ??
            (entry.bangumiSubjectId == null ||
                    entry.bangumiSubjectId == previous.bangumiSubjectId
                ? previous.bangumiCoverUrl
                : null),
        coverKey: entry.thumbnailKey ?? previous.thumbnailKey,
        partialHash: previous.partialHash16Mb,
      );
    }
    final normalized = _normalizeLocator(entry.locator);
    _entries.removeWhere((e) => _normalizeLocator(e.locator) == normalized);
    _entries.insert(0, entry);
    if (_entries.length > 24) {
      _entries.removeRange(24, _entries.length);
    }
    await _save();
  }

  /// Patches async match/capture results without changing progress or order.
  Future<void> updateRecentMetadata(
    String locator, {
    String? expectedThumbnailSourceKey,
    int? bangumiSubjectId,
    String? bangumiChineseTitle,
    String? bangumiCoverUrl,
    String? thumbnailKey,
  }) async {
    final normalized = _normalizeLocator(locator);
    final index = _entries.indexWhere((e) => _normalizeLocator(e.locator) == normalized);
    if (index < 0) return;
    final entry = _entries[index];
    if (expectedThumbnailSourceKey != null &&
        entry.thumbnailSourceKey != expectedThumbnailSourceKey) {
      return;
    }
    if ((bangumiSubjectId == null || bangumiSubjectId == entry.bangumiSubjectId) &&
        (bangumiChineseTitle == null || bangumiChineseTitle == entry.bangumiChineseTitle) &&
        (bangumiCoverUrl == null || bangumiCoverUrl == entry.bangumiCoverUrl) &&
        (thumbnailKey == null || thumbnailKey == entry.thumbnailKey)) {
      return;
    }
    _entries[index] = entry._withMetadata(
      subjectId: bangumiSubjectId,
      chineseTitle: bangumiChineseTitle,
      bangumiCoverUrl: bangumiCoverUrl,
      coverKey: thumbnailKey,
    );
    await _save();
  }

  Future<void> remove(String locator) async {
    final normalized = _normalizeLocator(locator);
    _entries.removeWhere((e) => _normalizeLocator(e.locator) == normalized);
    await _save();
  }

  Future<void> _save() {
    if (!persistToDisk) return Future<void>.value();
    return _saveTail = _saveTail.then((_) => _writeState());
  }

  Future<void> _writeState() async {
    try {
      final file = File(_stateFilePath);
      await file.parent.create(recursive: true);
      final payload = <String, Object?>{
        'version': 1,
        'recent': _entries.map((e) => e.toJson()).toList(growable: false),
        'displayOverrides': Map<String, String>.of(_displayOverrides),
      };
      await file.writeAsString(
        const JsonEncoder.withIndent('  ').convert(payload),
      );
    } catch (_) {
      // Non-fatal persistence failure.
    }
  }

  static String _normalizeLocator(String path) =>
      path.replaceAll('\\', '/').toLowerCase();
}

/// Contract 4 implementation for local files, drag-and-drop paths, recent watch
/// history, and 16MB partial MD5 identity resolution.
class LocalFileMediaSourceProvider
    implements MediaSourceProvider, MediaIdentityResolver {
  LocalFileMediaSourceProvider({
    required this._historyStore,
    this.defaultDirectory = '',
  });

  static const Set<String> videoExtensions = <String>{
    '.mkv',
    '.mp4',
    '.mov',
    '.avi',
    '.webm',
    '.m2ts',
    '.ts',
    '.flv',
    '.m4v',
  };

  static const Set<String> subtitleExtensions = <String>{
    '.ass',
    '.ssa',
    '.srt',
    '.vtt',
  };

  static const int partialHashByteLimit = 16 * 1024 * 1024; // 16 MiB

  final LocalWatchHistoryStore _historyStore;
  final String defaultDirectory;

  @override
  String get providerId => 'local_file';

  @override
  String get displayName => '本地文件';

  @override
  MediaSourceKind get kind => MediaSourceKind.localFile;

  @override
  bool get supportsSearch => true;

  static bool isSupportedVideoPath(String filePath) {
    final ext = p.extension(filePath).toLowerCase();
    return videoExtensions.contains(ext);
  }

  static bool isSupportedDanmakuPath(String filePath) {
    final ext = p.extension(filePath).toLowerCase();
    return ext == '.xml' || ext == '.json';
  }

  /// Natural filename ordering: `EP2` sorts before `EP10`.
  static int naturalCompare(String a, String b) {
    final ta = _naturalTokens(a.toLowerCase());
    final tb = _naturalTokens(b.toLowerCase());
    final shared = math.min(ta.length, tb.length);
    for (var i = 0; i < shared; i++) {
      final x = int.tryParse(ta[i]);
      final y = int.tryParse(tb[i]);
      final cmp = (x != null && y != null) ? x.compareTo(y) : ta[i].compareTo(tb[i]);
      if (cmp != 0) return cmp;
    }
    return ta.length.compareTo(tb.length);
  }

  static List<String> _naturalTokens(String value) => RegExp(r'\d+|\D+')
      .allMatches(value)
      .map((match) => match[0]!)
      .toList(growable: false);

  /// Lists playable videos in the same folder as [filePath], naturally sorted.
  Future<List<String>> listSiblingVideoPaths(String filePath) async {
    final normalized = filePath.trim().replaceAll('\\', '/');
    final dir = Directory(p.dirname(normalized));
    if (!await dir.exists()) return const <String>[];
    try {
      final files = <String>[];
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && isSupportedVideoPath(entity.path)) {
          files.add(entity.path.replaceAll('\\', '/'));
        }
      }
      files.sort((a, b) => naturalCompare(p.basename(a), p.basename(b)));
      return files;
    } catch (_) {
      return const <String>[];
    }
  }

  /// Opens the native OS file picker and wraps the chosen video as a [MediaItem].
  Future<MediaItem?> pickLocalVideo({String? initialDirectory}) async {
    final path = await pickLocalVideoPath(initialDirectory: initialDirectory);
    return path == null ? null : createMediaItemFromPath(path);
  }

  /// Returns the selected path as soon as the picker closes.
  Future<String?> pickLocalVideoPath({String? initialDirectory}) async {
    final dirCandidate = initialDirectory ?? defaultDirectory;
    final validDir =
        dirCandidate.isNotEmpty && await Directory(dirCandidate).exists()
            ? dirCandidate
            : null;

    final picked = await openFile(
      acceptedTypeGroups: <XTypeGroup>[
        XTypeGroup(
          label: '视频文件',
          extensions: videoExtensions
              .map((e) => e.substring(1))
              .toList(growable: false),
        ),
      ],
      initialDirectory: validDir,
    );
    return picked?.path;
  }

  /// Builds a [MediaItem] for a local file path or dropped path.
  Future<MediaItem> createMediaItemFromPath(String filePath) async {
    final normalized = filePath.trim().replaceAll('\\', '/');
    final identity = await resolveFromLocalFile(normalized);
    return createLocalPlaybackItem(normalized, identity: identity);
  }

  /// Builds the filename-based item without waiting for media identification.
  MediaItem createLocalPlaybackItem(
    String filePath, {
    MediaEpisodeIdentity? identity,
  }) {
    final normalized = filePath.trim().replaceAll('\\', '/');
    final recent = _historyStore.findByLocator(normalized);

    return MediaItem(
      id: identity?.episodeKey ?? normalized,
      providerId: providerId,
      kind: kind,
      displayTitle: p.basename(normalized),
      locator: normalized,
      duration: recent?.duration,
      episodeIdentity: identity,
      metadata: <String, String>{
        if (identity != null) 'seriesTitle': identity.series.title,
        if (identity != null) 'episodeIndex': '${identity.episodeIndex}',
        if (identity?.partialFileHash16Mb != null)
          'partialHash16Mb': identity!.partialFileHash16Mb!,
      },
    );
  }

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async {
    if (folderId == null || folderId.isEmpty) {
      final items = <MediaItem>[];
      for (final entry in _historyStore.entries.take(limit)) {
        items.add(
          MediaItem(
            id: entry.episodeKey,
            providerId: providerId,
            kind: kind,
            displayTitle: entry.displayTitle,
            locator: entry.locator,
            duration: entry.duration,
          ),
        );
      }
      return MediaCatalogPage(items: items);
    }

    final dir = Directory(folderId);
    if (!await dir.exists()) {
      return const MediaCatalogPage(items: <MediaItem>[]);
    }

    final files = <FileSystemEntity>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File && isSupportedVideoPath(entity.path)) {
        files.add(entity);
      }
    }
    files.sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));

    final items = <MediaItem>[];
    for (final file in files.take(limit)) {
      final normalized = file.path.replaceAll('\\', '/');
      items.add(
        MediaItem(
          id: normalized,
          providerId: providerId,
          kind: kind,
          displayTitle: p.basename(normalized),
          locator: normalized,
        ),
      );
    }
    return MediaCatalogPage(items: items);
  }

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async {
    final trimmed = query.trim().toLowerCase();
    final page = await browse(limit: 100);
    if (trimmed.isEmpty) return page;
    final filtered = page.items
        .where((item) =>
            item.displayTitle.toLowerCase().contains(trimmed) ||
            item.locator.toLowerCase().contains(trimmed))
        .take(limit)
        .toList(growable: false);
    return MediaCatalogPage(items: filtered);
  }

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async {
    final request = resolveLocalPlaybackStart(item);
    return MediaOpenRequest(
      uri: request.uri,
      startPosition: request.startPosition,
      autoPlay: request.autoPlay,
      externalSubtitles: await findSiblingSubtitles(item.locator),
    );
  }

  /// The player can open immediately and attach discovered subtitles later.
  MediaOpenRequest resolveLocalPlaybackStart(MediaItem item) {
    final recent = _historyStore.findByLocator(item.locator);
    var resumeAt = recent?.lastPosition ?? Duration.zero;
    if (recent != null &&
        recent.duration > const Duration(seconds: 30) &&
        resumeAt >= recent.duration - const Duration(seconds: 15)) {
      // Near EOF on previous play: start fresh from beginning.
      resumeAt = Duration.zero;
    }

    return MediaOpenRequest(
      uri: item.locator,
      startPosition: resumeAt,
    );
  }

  /// Discovers external subtitle tracks in the same folder matching the video basename.
  Future<List<String>> findSiblingSubtitles(String videoPath) async {
    final file = File(videoPath);
    final dir = file.parent;
    if (!await dir.exists()) return const <String>[];

    final stem = p.basenameWithoutExtension(videoPath).toLowerCase();
    final matches = <String>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final ext = p.extension(entity.path).toLowerCase();
      if (!subtitleExtensions.contains(ext)) continue;
      final candidateStem = p.basenameWithoutExtension(entity.path).toLowerCase();
      if (candidateStem == stem || candidateStem.startsWith('$stem.')) {
        matches.add(entity.path.replaceAll('\\', '/'));
      }
    }
    matches.sort();
    return matches;
  }

  /// Looks for a local `.xml` or `.json` danmaku sidecar alongside [videoPath].
  Future<String?> findSiblingDanmakuSidecar(String videoPath) async {
    final dir = File(videoPath).parent;
    if (!await dir.exists()) return null;
    final stem = p.basenameWithoutExtension(videoPath);
    for (final ext in const <String>['.xml', '.json']) {
      final candidate = File(p.join(dir.path, '$stem$ext'));
      if (await candidate.exists()) {
        return candidate.path.replaceAll('\\', '/');
      }
    }
    return null;
  }

  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) =>
      resolveLocalFileIdentity(filePath);

  /// Path-only worker entry point for the desktop playback isolate.
  static Future<MediaEpisodeIdentity?> resolveLocalFileIdentity(
    String filePath,
  ) async {
    final normalized = filePath.trim().replaceAll('\\', '/');
    if (normalized.isEmpty) return null;

    final fileName = p.basenameWithoutExtension(normalized);
    final parsed = parseTitleAndEpisode(fileName);
    final partialHash = await computePartial16MbMd5(normalized);
    final episodeKey = partialHash != null
        ? 'md5-$partialHash'
        : 'local-${md5.convert(utf8.encode(normalized.toLowerCase()))}';

    return MediaEpisodeIdentity(
      episodeKey: episodeKey,
      series: MediaIdentity(
        canonicalId: parsed.title.toLowerCase(),
        title: parsed.title,
      ),
      episodeIndex: parsed.episodeNumber ?? 1,
      episodeTitle: fileName,
      partialFileHash16Mb: partialHash,
    );
  }

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async {
    if (item.episodeIdentity != null) return item.episodeIdentity;
    if (item.kind == MediaSourceKind.localFile) {
      return resolveFromLocalFile(item.locator);
    }
    return null;
  }

  /// Computes the 16MB head MD5 hash used by DanDanPlay / `uosc_danmaku`.
  static Future<String?> computePartial16MbMd5(String filePath) async {
    final file = File(filePath);
    try {
      if (!await file.exists()) return null;
      final length = await file.length();
      if (length <= 0) return null;
      final limit = length < partialHashByteLimit ? length : partialHashByteLimit;
      final digest = await md5.bind(file.openRead(0, limit)).first;
      return digest.toString();
    } catch (_) {
      return null;
    }
  }

  /// Extracts clean series title and episode number from common anime filenames.
  static ({String title, int? seasonNumber, int? episodeNumber})
      parseTitleAndEpisode(String rawFileStem) {
    final normalized = rawFileStem.replaceAll('_', ' ').trim();
    int? season;
    int? episode;
    String work = normalized;

    // Preserve bracketed episode markers such as `[01]` or `[04v2]` before
    // stripping release-group/codec brackets.
    final sxePre = RegExp(r'[Ss](\d{1,2})\s*[Ee](\d{1,4})').firstMatch(work);
    if (sxePre != null) {
      season = int.tryParse(sxePre.group(1)!);
      episode = int.tryParse(sxePre.group(2)!);
      work = work.substring(0, sxePre.start);
    } else {
      final bracketEp = RegExp(
        r'\[(\d{1,3})(?:v\d+)?\](?=\s*(?:\[|\(|$))',
        caseSensitive: false,
      ).firstMatch(work);
      if (bracketEp != null) {
        final parsedNum = int.tryParse(bracketEp.group(1)!);
        if (parsedNum != null && parsedNum > 0 && parsedNum < 1000) {
          episode = parsedNum;
          work = work.substring(0, bracketEp.start);
        }
      }
    }

    var cleaned = work
        .replaceAll(RegExp(r'\[[^\]]*\]'), ' ')
        .replaceAll(RegExp(r'【[^】]*】'), ' ')
        .replaceAll(
          RegExp(
            r'\([^\)]*(1080p|2160p|720p|4K|HEVC|AVC|x264|x265|FLAC|AAC|WEB|BDRip|Baha|MP4|MKV)[^\)]*\)',
            caseSensitive: false,
          ),
          ' ',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

    if (episode == null) {
      final epPattern = RegExp(
        r'(?:^|\s|[-_])(?:EP?|第)\s*(\d{1,4})(?:[话集話回])?(?:\s|$|v\d)',
        caseSensitive: false,
      ).firstMatch(cleaned);
      if (epPattern != null) {
        episode = int.tryParse(epPattern.group(1)!);
        cleaned = cleaned.substring(0, epPattern.start).trim();
      } else {
        final trailingNum = RegExp(r'\s[-#]\s*(\d{1,4})(?:\s|v\d|$)').firstMatch(cleaned);
        if (trailingNum != null) {
          episode = int.tryParse(trailingNum.group(1)!);
          cleaned = cleaned.substring(0, trailingNum.start).trim();
        } else {
          // Bare space separated tail (`Nisemonogatari 02`) only after every
          // explicit separator rule above has missed.
          final spacedEp = _matchSpaceSeparatedEpisode(cleaned);
          if (spacedEp != null) {
            episode = spacedEp.episode;
            cleaned = cleaned.substring(0, spacedEp.titleEnd).trim();
          }
        }
      }
    }

    cleaned = cleaned.replaceAll(RegExp(r'[-.\s]+$'), '').trim();
    if (cleaned.isEmpty) {
      cleaned = rawFileStem;
    }
    return (title: cleaned, seasonNumber: season, episodeNumber: episode);
  }

  /// One Latin/CJK letter must survive in the title prefix of a bare space
  /// separated episode tail, so pure numbers (`86`, `2024 01`) stay titles.
  static final RegExp _titlePrefixLetterRegex = RegExp(
    r'[A-Za-z\u00C0-\u024F\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF]',
  );

  /// `Title 02`, `Title 23`, `Title 07 v2`: a trailing episode number separated
  /// by plain whitespace instead of `-`/`#`. Only whitespace, a `vN` revision
  /// suffix, the end of the stem, or an existing bracket/parenthesis container
  /// may follow the digits. Group 1 is the title prefix, so its length is the
  /// exclusive end offset of the cleaned title.
  static final RegExp _spaceSeparatedEpisodeRegex = RegExp(
    r'^(.*[^ \t])[ \t]+([0-9]{2,3})(?:[ \t]*[vV][0-9]+)?[ \t]*(?:$|[\[\(（【])',
  );

  /// Extracts a bare space separated trailing episode number, if unambiguous.
  ///
  /// Accepted values are `1..99` written either with a 2-3 digit leading zero
  /// (`01`, `07`, `099`) or as a plain two digit number (`10`-`99`). Single
  /// digits without a leading zero (`Steins;Gate 0`, `Persona 5`), `00`
  /// (`Gundam 00`), `100`/`n*100` (`Mob Psycho 100`) and 4-digit years
  /// (`LOST 2024`) are rejected, so the title keeps its number untouched.
  static ({int episode, int titleEnd})? _matchSpaceSeparatedEpisode(String s) {
    final match = _spaceSeparatedEpisodeRegex.firstMatch(s);
    if (match == null) return null;
    final prefix = match.group(1)!;
    if (!_titlePrefixLetterRegex.hasMatch(prefix)) return null;
    final value = int.tryParse(match.group(2)!);
    if (value == null || value < 1 || value > 99) return null;
    return (episode: value, titleEnd: prefix.length);
  }
}
