import 'package:meta/meta.dart';

import '../danmaku/danmaku_text_converter.dart';
import '../text/text_similarity.dart';

/// Origin of the display title shown in OSD / episode queue.
///
/// Strictly decoupled from [MediaIdentity.canonicalId] and
/// [MediaEpisodeIdentity.episodeKey]: changing display metadata must never
/// alter playback history keys, queue identity, or danmaku binding keys.
enum DisplayTitleSource {
  /// Original filename (basename) fallback when unmatched, low-confidence,
  /// or special/OVA content.
  filenameFallback,

  /// High-confidence Chinese title (`name_cn`) resolved from Bangumi.
  bangumiMatched,

  /// User-edited display title persisted locally (highest priority).
  manualOverride,
}

/// Structured claims extracted purely from a filename stem (never full path).
///
/// Reused by both Bangumi query sanitization and the `i/T` panel to contrast
/// "filename claimed" specs against live `mpv` measured properties.
@immutable
class FilenameMediaClaims {
  const FilenameMediaClaims({
    required this.rawFileName,
    required this.cleanSeriesTitle,
    this.seasonNumber,
    this.episodeNumber,
    this.isSpecialOrExtra = false,
    this.isMovieHint = false,
    this.fractionalEpisodeNumber,
    this.claimedYear,
    this.claimedResolution,
    this.claimedVideoCodec,
    this.claimedBitDepth,
    this.claimedHdr,
    this.claimedAudioCodec,
    this.claimedSource,
  });

  /// Basename without any directory component (e.g. `[ANi] Frieren - 01.mkv`).
  final String rawFileName;

  /// Path-free, tag-stripped title safe for network metadata queries.
  final String cleanSeriesTitle;

  final int? seasonNumber;
  final int? episodeNumber;
  final bool isSpecialOrExtra;

  final bool isMovieHint;
  final double? fractionalEpisodeNumber;
  final int? claimedYear;
  final String? claimedResolution;
  final String? claimedVideoCodec;
  final String? claimedBitDepth;
  final String? claimedHdr;
  final String? claimedAudioCodec;
  final String? claimedSource;

  /// Human-readable one-line summary for the `i/T` stats panel.
  String formatClaimSummary() {
    final parts = <String>[
      ?claimedSource,
      ?claimedResolution,
      ?claimedVideoCodec,
      ?claimedBitDepth,
      ?claimedHdr,
      ?claimedAudioCodec,
    ];
    return parts.isEmpty ? '文件名未声称规格' : parts.join(' · ');
  }
}

/// Presentation-only metadata bound to a media item by [identityKey].
@immutable
class MediaDisplayInfo {
  const MediaDisplayInfo({
    required this.identityKey,
    required this.primaryTitle,
    required this.originalFileName,
    required this.source,
    this.seriesFolderKey,
    this.bangumiSubjectId,
    this.coverUrl,
    this.originalTitle,
    this.alternateTitles = const <String>[],
    this.confidence = 0.0,
    this.episodeNumber,
    this.isSpecialOrExtra = false,
    this.claims,
    this.failureReason,
  });

  factory MediaDisplayInfo.filenameFallback({
    required String identityKey,
    required String rawPathOrFileName,
    String? seriesFolderKey,
    FilenameMediaClaims? claims,
    String? failureReason,
  }) {
    final parsed = claims ?? MediaTitleSanitizer.parseFilename(rawPathOrFileName);
    return MediaDisplayInfo(
      identityKey: identityKey,
      seriesFolderKey: seriesFolderKey,
      primaryTitle: failureReason != null && parsed.cleanSeriesTitle.isNotEmpty
          ? parsed.cleanSeriesTitle
          : parsed.rawFileName,
      originalFileName: parsed.rawFileName,
      source: DisplayTitleSource.filenameFallback,
      confidence: 0.0,
      episodeNumber: parsed.episodeNumber,
      isSpecialOrExtra: parsed.isSpecialOrExtra,
      claims: parsed,
      failureReason: failureReason,
    );
  }

  /// Stable reference key (typically `episodeIdentity.episodeKey` or normalized
  /// locator). Read-only link; never written back into `MediaIdentity`.
  final String identityKey;

  /// Opaque local folder identifier used only for same-folder caching.
  /// Never transmitted over the network.
  final String? seriesFolderKey;

  /// Main title displayed in OSD / queue (manual > Bangumi `name_cn` > file).
  final String primaryTitle;

  /// Original basename shown as secondary subtitle when [hasDistinctSubtitle].
  final String originalFileName;

  final DisplayTitleSource source;
  final int? bangumiSubjectId;
  final String? coverUrl;
  final String? originalTitle;
  final List<String> alternateTitles;
  final double confidence;
  final int? episodeNumber;
  final bool isSpecialOrExtra;
  final FilenameMediaClaims? claims;
  final String? failureReason;

  /// True when the UI should render [originalFileName] as a subtitle beneath
  /// [primaryTitle].
  bool get hasDistinctSubtitle {
    if (source == DisplayTitleSource.filenameFallback) return false;
    final p = primaryTitle.trim().toLowerCase();
    final o = originalFileName.trim().toLowerCase();
    return p.isNotEmpty && o.isNotEmpty && p != o;
  }

  MediaDisplayInfo copyWith({
    String? primaryTitle,
    DisplayTitleSource? source,
    int? bangumiSubjectId,
    bool clearBangumiSubjectId = false,
    String? coverUrl,
    bool clearCoverUrl = false,
    String? originalTitle,
    List<String>? alternateTitles,
    double? confidence,
  }) {
    return MediaDisplayInfo(
      identityKey: identityKey,
      seriesFolderKey: seriesFolderKey,
      primaryTitle: primaryTitle ?? this.primaryTitle,
      originalFileName: originalFileName,
      source: source ?? this.source,
      bangumiSubjectId: clearBangumiSubjectId
          ? null
          : (bangumiSubjectId ?? this.bangumiSubjectId),
      coverUrl: clearCoverUrl ? null : (coverUrl ?? this.coverUrl),
      originalTitle: originalTitle ?? this.originalTitle,
      alternateTitles: alternateTitles ?? this.alternateTitles,
      confidence: confidence ?? this.confidence,
      episodeNumber: episodeNumber,
      isSpecialOrExtra: isSpecialOrExtra,
      claims: claims,
      failureReason: failureReason,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'identityKey': identityKey,
        'primaryTitle': primaryTitle,
        'originalFileName': originalFileName,
        'source': source.name,
        if (bangumiSubjectId != null) 'bangumiSubjectId': bangumiSubjectId,
        if (coverUrl != null) 'coverUrl': coverUrl,
        if (originalTitle != null && originalTitle!.isNotEmpty)
          'originalTitle': originalTitle,
        if (alternateTitles.isNotEmpty) 'alternateTitles': alternateTitles,
        'confidence': confidence,
        if (episodeNumber != null) 'episodeNumber': episodeNumber,
        'isSpecialOrExtra': isSpecialOrExtra,
        if (failureReason != null) 'failureReason': failureReason,
      };

  static MediaDisplayInfo? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final identityKey = raw['identityKey'] as String?;
    final primaryTitle = raw['primaryTitle'] as String?;
    final originalFileName = raw['originalFileName'] as String?;
    if (identityKey == null ||
        identityKey.isEmpty ||
        primaryTitle == null ||
        primaryTitle.isEmpty ||
        originalFileName == null ||
        originalFileName.isEmpty) {
      return null;
    }
    final sourceName = raw['source'] as String?;
    final source = DisplayTitleSource.values.firstWhere(
      (e) => e.name == sourceName,
      orElse: () => DisplayTitleSource.filenameFallback,
    );
    final rawOriginalTitle = raw['originalTitle'];
    final originalTitle =
        rawOriginalTitle is String && rawOriginalTitle.trim().isNotEmpty
            ? rawOriginalTitle.trim()
            : null;
    final rawAlternateTitles = raw['alternateTitles'];
    final alternateTitles = rawAlternateTitles is List<Object?>
        ? List<String>.unmodifiable(
            rawAlternateTitles
                .whereType<String>()
                .map((s) => s.trim())
                .where((s) => s.isNotEmpty),
          )
        : const <String>[];
    return MediaDisplayInfo(
      identityKey: identityKey,
      primaryTitle: primaryTitle,
      originalFileName: originalFileName,
      source: source,
      bangumiSubjectId: (raw['bangumiSubjectId'] as num?)?.toInt(),
      coverUrl: normalizeCoverUrl(raw['coverUrl']),
      originalTitle: originalTitle,
      alternateTitles: alternateTitles,
      confidence: (raw['confidence'] as num?)?.toDouble() ?? 0.0,
      episodeNumber: (raw['episodeNumber'] as num?)?.toInt(),
      isSpecialOrExtra: raw['isSpecialOrExtra'] == true,
      failureReason: switch (raw['failureReason']) {
        final String reason => reason,
        _ => null,
      },
    );
  }

  static String? normalizeCoverUrl(Object? value) {
    if (value is! String) return null;
    final url = value.trim();
    if (!url.startsWith('https://') && !url.startsWith('http://')) return null;
    final uri = Uri.tryParse(url);
    return uri != null && uri.host.isNotEmpty ? url : null;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MediaDisplayInfo &&
          identityKey == other.identityKey &&
          seriesFolderKey == other.seriesFolderKey &&
          primaryTitle == other.primaryTitle &&
          originalFileName == other.originalFileName &&
          source == other.source &&
          bangumiSubjectId == other.bangumiSubjectId &&
          coverUrl == other.coverUrl &&
          originalTitle == other.originalTitle &&
          confidence == other.confidence &&
          episodeNumber == other.episodeNumber &&
          isSpecialOrExtra == other.isSpecialOrExtra &&
          failureReason == other.failureReason &&
          claims == other.claims &&
          alternateTitles.length == other.alternateTitles.length &&
          Iterable<int>.generate(alternateTitles.length).every(
            (index) => alternateTitles[index] == other.alternateTitles[index],
          );

  @override
  int get hashCode => Object.hash(
        identityKey,
        seriesFolderKey,
        primaryTitle,
        originalFileName,
        source,
        bangumiSubjectId,
        coverUrl,
        originalTitle,
        Object.hashAll(alternateTitles),
        confidence,
        episodeNumber,
        isSpecialOrExtra,
        claims,
        failureReason,
      );
}

/// Script-boundary split result for a mixed Latin + CJK title (pure Dart).
@immutable
final class MixedScriptTitleSegments {
  const MixedScriptTitleSegments({
    required this.cjkSegment,
    required this.latinSegment,
    required this.spacedFullTitle,
  });

  /// Extracted CJK main segment with trailing `？/?/！/!` and excess punctuation stripped.
  final String cjkSegment;

  /// Extracted Latin/alphanumeric main segment with trailing redundant symbols stripped.
  final String latinSegment;

  /// Full title with a single space inserted at Latin<->CJK boundaries and trailing `？/?/！/!` stripped.
  final String spacedFullTitle;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MixedScriptTitleSegments &&
          cjkSegment == other.cjkSegment &&
          latinSegment == other.latinSegment &&
          spacedFullTitle == other.spacedFullTitle;

  @override
  int get hashCode => Object.hash(cjkSegment, latinSegment, spacedFullTitle);
}

/// Pure-Dart filename sanitizer and claimed-spec extractor.
///
/// Guarantees that directory segments, drive letters, and release-group noise
/// are stripped before any title leaves the local machine.
abstract final class MediaTitleSanitizer {
  static const Set<String> _videoExtensions = <String>{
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

  static const _englishFeatureTokens =
      'NCOP|NCED|OP|ED|PV|CM|Menu|Preview|Special|SP|OVA|OAD|'
      'Bonus|Extra|EX(?=\\d{2})|Tokuten|Recap|Teaser|Trailer';
  static const _chineseFeatureTokens =
      '剧场版特典|劇場版特典|映像特典|特典|花絮|预告|預告|先导|先導|'
      '菜单|菜單|番外|特别篇|特別篇|总集篇|總集篇|无字OP|无字ED|無字OP|無字ED|'
      '小剧场|小劇場|访谈|訪談';
  static const _featureNumber = r'(?:(?:[\s._]*|-)\d{1,4}(?:v\d+)?)?';
  static final RegExp _specialTokenRegex = RegExp(
    r'(?:^|[\s._\-–—·])('
    '$_englishFeatureTokens)|($_chineseFeatureTokens)',
    caseSensitive: false,
  );
  static final RegExp _featureEnding = RegExp(
    '^$_featureNumber' r'[\s._\-–—·]*$',
    caseSensitive: false,
  );
  static final _featureDelimiter = RegExp(r'(?:[-–—·]\s*|[._]+)$');
  static final _featureDescription = RegExp(r'^\s*:\s*\S');

  static final RegExp _trailingTechNoiseRegex = RegExp(
    r'(?:^|[\s\._\-])(?:'
    r'2160p|1440p|1080p|1080i|720p|576p|480p|4K|UHD|FHD|'
    r'HEVC|AVC|AV1|VP9|H\.?265|H\.?264|x265|x264|'
    r'REMUX|Atmos|Dolby[\s.-]+Vision|MA10p|FLACx\d+|JPSC|JPTC|v\d+|简日双语内嵌|'
    r'10bit|8bit|Hi10P?|HDR10\+?|HDR|HLG|DoVi|'
    r'BDRip|Blu-?Ray|BDMV|BDRemux|WEB-?DL|WEBRip|TVRip|HDTV|DVDRip|'
    r'FLAC|AAC|AC3|EAC3|DDP|DTS(?:-HD)?|TrueHD|Opus|'
    r'Baha|B-Global|CR|AMZN|NF|CHS|CHT|BIG5|GB|JP|JPN|ASS|SRT|'
    r'简日双语|繁日双语|简繁日内封|简日内嵌|繁日内嵌|内封字幕|内嵌字幕'
    r')(?=$|[\s\._\-])',
    caseSensitive: false,
  );

  static final RegExp _bracketSegment = RegExp(
    r'\[([^\[\]]*)\]|【([^【】]*)】|\(([^()]*)\)|（([^（）]*)）|［([^［］]*)］',
  );
  static final RegExp _segmentSeparators = RegExp(r'^[\s._\-–—·]*$');
  static final RegExp _techTokenSeparators = RegExp(r'[+,|&/]');
  static final RegExp _releaseSeasonBanner = RegExp(
    r'^(?:\d{4}\s*年\s*)?(?:0?[1-9]|1[0-2])\s*月(?:\s*新番)?$|'
    r'^(?:\d{4}\s*年\s*)?(?:\d{1,2}\s*月\s*)?新番$',
  );
  static final RegExp _versionTagRegex = RegExp(
    r'^(?:.+\s+ver\.?|.*[\u3040-\u30ff\u4e00-\u9fff\-_]ver\.?|'
    r'(?:AT-X|TV|BD|DVD|WEB)\s*ver\.?|'
    r'无修版?|無修版?|无修正|無修正|完整版|未删减版?|未刪減版?|修正版|完全版|'
    r'导演剪辑版|導演剪輯版|加长版|加長版|删减版|刪減版|'
    r'AT-X版|TV版|BD版|DVD版|WEB版|uncensored|director\x27?s\s*cut)$',
    caseSensitive: false,
  );
  static final RegExp _parenTechNoiseRegex = RegExp(
    r'1080p|2160p|720p|4K|HEVC|AVC|AV1|x264|x265|FLAC|AAC|WEB|BDRip|Baha|MP4|MKV|10bit|CHS|CHT',
    caseSensitive: false,
  );
  static final RegExp _parenSegmentRegex = RegExp(r'\(([^()]*)\)|（([^（）]*)）');
  static final RegExp _bracketTechNoise = RegExp(
    r'(?:^|[\s._+\-])(?:\d{3,4}[x×]\d{3,4}|\d{3,4}[pi]|(?:8|10|12)\s*bit|'
    r'MP4|MKV|WEBM|M2TS|HDDVD|REMUX|JAP|ENG|CHI|CHN|SC|TC|简体|簡體|繁體|繁体|'
    r'中文字幕|双语字幕|雙語字幕|内封|內封|内嵌|內嵌|xvid|PCM|MP3|DDP?[\d.]*|'
    r'无修版?|無修版?|无修正|無修正|完整版|未删减版?|未刪減版?|修正版|uncensored)'
    r'(?=$|[\s._+\-])',
    caseSensitive: false,
  );
  static final RegExp _bracketEpisode = RegExp(
    r'^(?<prefix>S(?<season>\d{1,2})\s*E|(?<crossSeason>\d{1,2})\s*[x×]\s*|EP?\s*|第\s*)?'
    r'(?<number>\d{1,4})'
    r'(?:\s*[话話集回])?(?:v\d+)?$',
    caseSensitive: false,
  );
  static final RegExp _trailingSeason = RegExp(
    r'(?:[\s\-]+(?:S(?:eason\s*)?(\d{1,2})|'
    r'(\d{1,2})(?:st|nd|rd|th)\s+Season)|'
    r'\s*第\s*([\d零〇一二三四五六七八九十百兩两]+)\s*[季期部])$',
    caseSensitive: false,
  );

  static final _movie = RegExp(
    r'剧场版|劇場版|电影版|電影版|(?:^|[^a-z])(?:movie|gekijou?ban)(?![a-z])',
    caseSensitive: false,
  );
  static final _year = RegExp(r'(?:^|[\s.(\[-])((?:19|20)\d{2})(?=$|[\s.)\]-])');
  static final _releaseTail = RegExp(
    r'(?:^|[\s.-])(?:[a-f0-9]{8}|\([a-f0-9]{8}\)|\[[a-f0-9]{8}\])$',
    caseSensitive: false,
  );
  static final _releaseGroup = RegExp(
    r'^(?:[a-f0-9]{8}|YYDM-11FANS|LoliHouse|[\w-]+(?:Raws|Subs|Fans)|.*字幕[组組])$',
    caseSensitive: false,
  );
  static final _fraction = RegExp(
    r'(?:^|[\s\[-]|第\s*|[Ee][Pp]?)(\d{1,3}\.5)(?=$|[\s\[\]話话集回「])',
  );
  // Only an explicit ordinal can introduce arbitrary subtitle prose.
  static final _seasonEpisode = RegExp(
    r'(?<![A-Za-z0-9])S(\d{1,2})\s*E(\d{1,4})'
    r'(?=(?:v(?:er\.?)?\d+)?(?![A-Za-z0-9]))',
    caseSensitive: false,
  );
  static final _explicitEpisode = RegExp(
    r'(?:BD\s*)?第\s*(\d{1,4}|[零〇一二三四五六七八九十百兩两]+)\s*[集话話回]|'
    r'(?<![A-Za-z0-9])(?:episode|ep?\.?)\s*[-_:：#]?\s*(\d{1,4})'
    r'(?=(?:v(?:er\.?)?\d+)?(?![A-Za-z0-9]))',
    caseSensitive: false,
  );
  static final _seasonBareEpisode = RegExp(r'(?<=[季期】])\s*[-#]\s*(\d{1,3})(?![A-Za-z0-9])');
  static final _numberedBracket = RegExp(
    r'\[\s*(?!0+\s*\])(\d{2,3})\s*\]|【\s*(?!0+\s*】)(\d{2,3})\s*】',
  );
  static final _episodeSubtitle = RegExp(
    r'\[(\d{1,3})\s+[^\]]+\]|(?<!season)\s(\d{2})\s+(?=[\u3400-\u9fff])',
    caseSensitive: false,
  );
  static final _ordinalSeparator = RegExp(r'[\s\p{Ps}\-—_·・:：/]+$', unicode: true);

  static String _beforeOrdinal(String text, int start) =>
      text.substring(0, start).replaceFirst(_ordinalSeparator, '');

  static RegExpMatch? _earliestMatch(String text, List<RegExp> patterns) {
    RegExpMatch? first;
    for (final pattern in patterns) {
      final match = pattern.firstMatch(text);
      if (match != null && (first == null || match.start < first.start)) {
        first = match;
      }
    }
    return first;
  }

  static final _bracketSubtitle = RegExp(
    r'^\d{1,3}(?:\s+\S.*|\.5)$',
  );
  static final _end = RegExp(r'(\d)\s+END$', caseSensitive: false);
  static const _roman = ['I', 'II', 'III', 'IV', 'V', 'VI', 'VII', 'VIII', 'IX', 'X'];
  static final _romanGlyph = RegExp('[Ⅰ-Ⅹ]');
  static final _romanSuffix = RegExp(r'[\s.-]+(I{1,3}|IV|VI{0,3}|IX|X)$', caseSensitive: false);

  static final _wideToken = RegExp('[０-９Ａ-Ｚａ-ｚ．]');
  static String _expandRoman(Match m) => _roman[m[0]!.codeUnitAt(0) - 0x2160];

  static String normalizeTitleSymbols(String title) =>
      toHalfWidth(title).replaceAllMapped(_romanGlyph, _expandRoman);

  static final _decoration = RegExp(r'[\s〜～~☆★♪♥・：:—–「」『』]+');

  /// For discovery only. Keep the original title for edition checks.
  static String stripSearchDecorations(String title) {
    if (title.contains('【') && title.contains('】')) {
      final stem = stripVideoExtension(title);
      final release = _cornerRelease(_normalizeStem(stem));
      title = release?.title.replaceFirst(_trailingSeason, '') ??
          _unwrapTitle(stem, search: true);
    }
    return title.replaceAll(_decoration, ' ').trim();
  }

  static final _corner = RegExp(r'【([^【】\r\n]*)】');
  static final _numericTitle = RegExp(r'^[1-9]\d{1,2}$');
  static final _strongEpisode = RegExp(r'^(?:0\d{1,2}|EP\s*\d{1,4})$', caseSensitive: false);
  static final _innerEpisode = RegExp(r'\s+EP\s*(\d{1,4})$', caseSensitive: false);
  static final _dtsChannels = RegExp(r'^DTS[257]\.1$', caseSensitive: false);
  static final _nonSingle = RegExp(
    r'【[^【】]+?\s+EP\s*(\d{1,4}(?:\.\d+|\s*[-~–～]\s*(?:EP\s*)?\d+))(?:v\d+)?\s*】',
    caseSensitive: false,
  );

  static String _normalizeStem(String stem) =>
      stem.replaceAllMapped(_wideToken, (m) => toHalfWidth(m[0]!))
          .replaceAllMapped(_romanGlyph, _expandRoman)
          .replaceAll('_', ' ').trim();

  // Resolve only complete releases. Never relax the general bracket ordinals.
  static ({String title, int episode})? _cornerRelease(String text) {
    if (!text.contains('【')) return null;
    String? title;
    int? episode;
    var hasLeadingTag = false;
    var numeric = false;
    var end = 0;
    for (final m in _bracketSegment.allMatches(text)) {
      final gap = text.substring(end, m.start);
      end = m.end;
      final value = _bracketContent(m);
      if (RegExp(r'[\[\]【】()（）［］]').hasMatch(value)) return null;
      if (title != null && episode == null) {
        if (m[1] == null || !_strongEpisode.hasMatch(value)) return null;
        // A separate, explicit title takes precedence over a numeric tag.
        if (!_segmentSeparators.hasMatch(gap)) {
          if (!RegExp(r'^[\p{L} ]+$', unicode: true).hasMatch(gap) ||
              _isOnlyTechnicalNoise(gap) || extractSeasonHint(gap) != null) {
            return null;
          }
          title = gap.trim();
        }
        episode = int.parse(_bracketEpisode.firstMatch(value)!.namedGroup('number')!);
        continue;
      }
      if (!_segmentSeparators.hasMatch(gap)) return null;
      if (_releaseGroup.hasMatch(value) && !numeric) continue;
      if (_isOnlyTechnicalNoise(value) || _dtsChannels.hasMatch(value) ||
          (!numeric && _isReleaseOrVersionTag(value))) {
        if (title == null) hasLeadingTag = true;
        continue;
      }
      if (title != null || m[2] == null) return null;
      if (_numericTitle.hasMatch(value)) {
        if (hasLeadingTag) return null;
        numeric = true;
        title = value;
        continue;
      }
      final suffix = _innerEpisode.firstMatch(value);
      if (suffix == null) return null;
      title = value.substring(0, suffix.start).trim();
      final base = title.replaceFirst(_trailingSeason, '').trim();
      if (base.isEmpty || _releaseGroup.hasMatch(base) || _isOnlyTechnicalNoise(base) ||
          _fraction.hasMatch(base) || _movie.hasMatch(base) ||
          _featureTokenAtEnd(base) != null ||
          _explicitEpisode.hasMatch(base) || _seasonEpisode.hasMatch(base) ||
          RegExp(r'\d\s*[-~–×x]\s*\d').hasMatch(base)) {
        return null;
      }
      episode = int.parse(suffix[1]!);
    }
    if (title == null || episode == null || episode <= 0 ||
        !_segmentSeparators.hasMatch(text.substring(end))) {
      return null;
    }
    return (title: title, episode: episode);
  }
  static final _edition = RegExp(
    r'^(?:最终季|最終季|第[\d一二三四五六七八九十]+[季期部]|'
    r'(?:part|cour|s|season)[. ]*\d+|剧场版|劇場版|电影版|電影版|movie)$',
    caseSensitive: false,
  );
  static const _revision = r'(?:\s*v(?:er\.?)?\d+)?(?:[-_·\s]*(?:end|final|fin|完|全))?';
  // A release can specify both a season and a revised cour. Neither is
  // an episode. Keep the outer season for identity and unwrap the title.
  static final _seasonOrdinal = RegExp(
    r'第\s*([\d零〇一二三四五六七八九十百兩两]+)\s*(季|期|部(?!分))',
  );
  static final _seasonDigit = RegExp(
    r'(?<![A-Za-z0-9])(?:season\s*|s)(\d{1,2})(?![A-Za-z0-9]|\.\d)',
    caseSensitive: false,
  );
  static final _englishOrdinal = RegExp(
    r'(?<![A-Za-z0-9])(\d{1,2})(?:st|nd|rd|th)\s+season(?![A-Za-z0-9]|\.\d)',
    caseSensitive: false,
  );
  static final _seasonCour = RegExp(
    r'(第\s*[\d零〇一二三四五六七八九十百兩两]+\s*季)\s*第\s*[\d零〇一二三四五六七八九十百兩两]+\s*期'
    '$_revision' r'$',
    caseSensitive: false,
  );
  static final _titleTail = RegExp(
    r'^(?:(?:第\s*[\d零〇一二三四五六七八九十百兩两]+\s*[季期部]|'
    r'最终季|最終季|(?:part|cour|season|s)[. ]*\d+)\s*)?'
    r'(?:第\s*[\d零〇一二三四五六七八九十百兩两]+\s*期\s*)?'
    r'(?:第\s*(?:\d{1,4}|[零〇一二三四五六七八九十百兩两]+)\s*[话話集回]|'
    r'(?<=[季期])\s*[-#]\s*\d{1,3}\s+.+|(?:episode|ep?|[-#])?[. ]*\d{1,4})?'
    '$_revision'
    r'(?:\s*(?:part|cour|ep?|[-#])[. ]*\d{1,4})?$',
    caseSensitive: false,
  );

  // A corner segment can supply the title only without competing prose.
  // Keep episode and feature tags intact for the filename parser.
  static String _unwrapTitle(String text, {bool search = false, bool beforeEpisode = false}) {
    if (!text.contains('【')) return text;
    // Mask complete segments at their original offsets. An ordinal inside
    // a title belongs to that title; a standalone tag starts at its opener.
    var titleEnd = text.length;
    final outsideBrackets = text.replaceAllMapped(_bracketSegment, (m) {
      final value = _bracketContent(m);
      final ordinal = _bracketEpisode.firstMatch(value);
      if (titleEnd == text.length &&
          (_seasonOrdinal.matchAsPrefix(value)?.end == value.length ||
              (_edition.hasMatch(value) && extractSeasonHint(value) != null) ||
              (ordinal != null && ordinal.namedGroup('prefix') != null) ||
              _numberedBracket.hasMatch(m[0]!))) {
        titleEnd = m.start;
      }
      return ' ' * (m.end - m.start);
    });
    for (final pattern in [_seasonOrdinal, _seasonEpisode, _explicitEpisode, _seasonBareEpisode]) {
      final start = pattern.firstMatch(outsideBrackets)?.start;
      if (start != null && start < titleEnd) titleEnd = start;
    }
    final prefix = titleEnd == text.length ? text : _beforeOrdinal(text, titleEnd);
    final masked = outsideBrackets.substring(0, prefix.length);
    final outside = masked.replaceAll(_trailingTechNoiseRegex, ' ').trim();
    // Let _parseBracketedTitle consume bracket-only releases as a unit.
    if (!search && !beforeEpisode && titleEnd == text.length && outside.isEmpty &&
        !_corner.allMatches(text).any((m) => _edition.hasMatch(m[1]!.trim()))) {
      return text;
    }
    final standalone = outside.isEmpty || _titleTail.hasMatch(outside);
    final candidates = <Match>[];
    for (final m in _corner.allMatches(prefix)) {
      final value = m[1]!.trim();
      if (_releaseGroup.hasMatch(value) || _isOnlyTechnicalNoise(value) ||
          _isReleaseOrVersionTag(value) || _bracketEpisode.hasMatch(value) ||
          _bracketFeatureToken(value) != null || _edition.hasMatch(value)) {
        continue;
      }
      candidates.add(m);
    }
    final title = standalone && candidates.length == 1 ? candidates.single : null;
    return text.replaceAllMapped(_bracketSegment, (m) {
      final value = _bracketContent(m);
      if (m[2] != null && (_edition.hasMatch(value) || m.start == title?.start)) {
        return ' $value ';
      }
      if (search && (_releaseGroup.hasMatch(value) ||
          _isOnlyTechnicalNoise(value) || _bracketEpisode.hasMatch(value))) {
        return ' ';
      }
      return m[0]!;
    }).trim();
  }

  static bool hasMovieHint(String raw) => _movie.hasMatch(toHalfWidth(raw));

  /// For grouping within a caller-selected scope only, never an identity key.
  static String normalizeSeriesGroupKey(String rawTitle) {
    var title = normalizeTitleSymbols(rawTitle).replaceAll('_', ' ').trim();
    final withoutYear = title.replaceAll(_year, ' ').replaceAll(RegExp(r'[\[\]()]'), ' ').trim();
    if (withoutYear.isNotEmpty) title = withoutYear;
    title = title.replaceFirst(_trailingSeason, '').replaceFirst(_romanSuffix, '');
    return DanmakuTextConverter.convert(title, DanmakuScriptMode.toSimplified)
        .toLowerCase().replaceAll(RegExp(r'[\s._-]+'), '');
  }

  /// Strips any POSIX or Windows directory prefix and returns basename only.
  static String stripDirectory(String rawPathOrName) {
    final trimmed = rawPathOrName.trim();
    if (trimmed.isEmpty) return '';
    final parts = trimmed.split(RegExp(r'[/\\]+'));
    for (var i = parts.length - 1; i >= 0; i--) {
      if (parts[i].trim().isNotEmpty) {
        return parts[i].trim();
      }
    }
    return trimmed;
  }

  /// Strips a trailing known video extension from a basename.
  static String stripVideoExtension(String fileName) {
    final dot = fileName.lastIndexOf('.');
    if (dot <= 0) return fileName;
    final ext = fileName.substring(dot).toLowerCase();
    if (_videoExtensions.contains(ext)) {
      return fileName.substring(0, dot);
    }
    return fileName;
  }

  /// Parses a local file path or basename into clean query + claimed specs.
  static FilenameMediaClaims parseFilename(String rawPathOrName) =>
      _parseFilename(rawPathOrName).claims;

  static ({FilenameMediaClaims claims, String? featureToken}) _parseFilename(
    String rawPathOrName,
  ) {
    final input = rawPathOrName.trim();
    // Standalone bracketed release names can use slash as label punctuation.
    final hasBracketedSlash = input.contains('/') &&
        !input.contains(r'\') &&
        !input.replaceAll(_bracketSegment, '').contains('/');
    final baseName = hasBracketedSlash ? input : stripDirectory(input);
    final stem = stripVideoExtension(baseName);
    final original = _normalizeStem(stem);
    final release = _cornerRelease(original);
    final scan = release == null ? original : '${release.title} EP${release.episode}';
    int? season;
    final normalized = _unwrapTitle(original);

    final resolution = _matchResolution(normalized);
    final videoCodec = _matchVideoCodec(normalized);
    final bitDepth = _matchBitDepth(normalized);
    final hdr = _matchHdr(normalized);
    final audioCodec = _matchAudioCodec(normalized) ??
        (release != null && _bracketSegment.allMatches(original).any(
          (m) => _dtsChannels.hasMatch(_bracketContent(m)),
        ) ? 'DTS' : null);
    final source = _matchSource(normalized);

    int? episode;
    final year = _year.firstMatch(normalized);
    var work = scan.replaceFirst(_releaseTail, '').trim();
    final fraction = _fraction.firstMatch(work);
    // Do not accept the integer prefix of an enclosed fraction or range.
    final nonSingle = _nonSingle.firstMatch(original);
    final fractionalEpisode = double.tryParse(fraction?[1] ?? nonSingle?[1] ?? '');
    if (fraction != null) {
      work = work.substring(0, fraction.start);
    }
    // Compact season ordinals before the loose "02 subtitle" fallback.
    // Keep the ordinal in the title until the episode suffix is consumed.
    work = work.replaceAllMapped(_seasonOrdinal, (m) => '第${m[1]}${m[2]}');
    // A later SxxExx in subtitle prose must not replace an earlier episode.
    // Loose subtitle digits still rank below all marked episode forms.
    final marked = nonSingle != null ? null : _earliestMatch(work, [
      _seasonEpisode, _explicitEpisode, _seasonBareEpisode, _numberedBracket,
    ]);
    final sxe = marked?.pattern == _seasonEpisode ? marked : null;
    final subtitle = sxe == null
        ? marked ?? _episodeSubtitle.firstMatch(work)
        : null;
    if (subtitle != null) {
      final token = subtitle[1] ?? subtitle[2]!;
      episode = int.tryParse(token) ?? _parseChineseNumber(token);
      if (episode != null) {
        work = _beforeOrdinal(work, subtitle.start);
      }
    }

    if (sxe != null) {
      season = int.tryParse(sxe.group(1)!);
      episode = int.tryParse(sxe.group(2)!);
      work = _beforeOrdinal(work, sxe.start);
    } else {
      final nxee = RegExp(
        r'(?:^|[\s.\-_\[（(])(\d{1,2})[xX×](\d{2,3})(?=$|[\s.\-_\]）)vV])',
      ).firstMatch(work);
      if (nxee != null) {
        season = int.tryParse(nxee.group(1)!);
        episode = int.tryParse(nxee.group(2)!);
        work = work.substring(0, nxee.start);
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
    }

    var cleaned = _unwrapTitle(work, beforeEpisode: episode != null || fraction != null)
        .replaceAll(RegExp(r'\[[^\]]*\]'), ' ')
        .replaceAll(RegExp(r'［[^］]*］'), ' ')
        .replaceAll(_corner, ' ')
        .replaceAllMapped(_parenSegmentRegex, (match) {
          final inner = (match[1] ?? match[2]!).trim();
          if (_bracketFeatureToken(inner) != null ||
              _releaseGroup.hasMatch(inner) ||
              _parenTechNoiseRegex.hasMatch(inner) ||
              _isReleaseOrVersionTag(inner) ||
              _isOnlyTechnicalNoise(inner)) {
            return ' ';
          }
          return match[0]!;
        })
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

    cleaned = cleaned.replaceAll(_trailingTechNoiseRegex, ' ').trim()
        .replaceFirstMapped(_end, (m) => m[1]!);
    if (episode == null && fractionalEpisode == null) {
      final epPattern = RegExp(
        r'(?:^|\s|[-_])(?:(?:Episode|EP?\.?)\s*(\d{1,4})|第\s*(\d{1,4})(?!\s*[季期部]))(?:[话集話回])?'
        '$_revision' r'(?=\s|$)',
        caseSensitive: false,
      ).firstMatch(cleaned);
      if (epPattern != null) {
        episode = int.tryParse(epPattern[1] ?? epPattern[2]!);
        cleaned = cleaned.substring(0, epPattern.start).trim();
      } else {
        final zhEpPattern = RegExp(
          r'(?:^|\s|[-_])第\s*([零〇一二三四五六七八九十百兩两]+)\s*[话集話回]' '$_revision' r'(?=\s|$|[:：])',
          caseSensitive: false,
        ).firstMatch(cleaned);
        if (zhEpPattern != null) {
          final parsedZh = _parseChineseNumber(zhEpPattern.group(1)!);
          if (parsedZh != null && parsedZh > 0) {
            episode = parsedZh;
            cleaned = cleaned.substring(0, zhEpPattern.start).trim();
          }
        }
      }
      if (episode == null) {
        final trailingNum =
            RegExp(r'(?:\s|(?<=[季期]))[-#]\s*(\d{1,4})' '$_revision' r'(?=\s|$)', caseSensitive: false).firstMatch(cleaned);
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

    cleaned = sanitizeForNetworkQuery(cleaned);
    final bracketed = _parseBracketedTitle(
      release == null ? normalized : scan,
      allowUnbracketedTags: _segmentSeparators.hasMatch(cleaned),
    );
    if (bracketed != null) {
      cleaned = bracketed.title;
      season = bracketed.season ?? season;
      episode = bracketed.episode ?? episode;
    } else if (cleaned.isEmpty) {
      cleaned = sanitizeForNetworkQuery(stem);
    }

    if (sxe != null && year != null) {
      final base = cleaned.replaceFirst(RegExp(r'\s+(?:19|20)\d{2}$'), '').trim();
      if (base.isNotEmpty) cleaned = base;
    }
    final seasonCour = _seasonCour.firstMatch(cleaned);
    // Recover bracketed seasons from the title prefix only, before the
    // episode and its subtitle. Never scan the discarded release tail.
    season ??= extractSeasonHint(cleaned) ?? extractSeasonHint(work);
    if (seasonCour != null) cleaned = cleaned.substring(0, seasonCour.start).trim();
    final featureToken = fraction?[1] ?? _findFeatureToken(
      toHalfWidth(original).replaceFirst(_releaseTail, ''),
      hasNumberedEpisode: episode != null,
    );

    if (featureToken != null && fraction == null) {
      final suffix = RegExp(
        r'(?:^|[\s._-]+)' + RegExp.escape(featureToken) + _featureNumber + r'$',
        caseSensitive: false,
      );
      cleaned = sanitizeForNetworkQuery(cleaned.replaceFirst(suffix, ''));
    }
    if (subtitle != null || fraction != null ||
        (episode != null && RegExp(r'v(?:er\.?)?\d+$', caseSensitive: false).hasMatch(normalized))) {
      cleaned = cleaned.replaceFirst(_trailingSeason, '').trim();
    }

    // Preserve the original bracket title while retaining special evidence.
    final cornerFeatures = _corner.allMatches(original)
        .map((m) => _featureTokenAtEnd(m[1]!)).whereType<String>();
    final evidence = featureToken ??
        (fractionalEpisode != null ? (nonSingle?[1]) : null) ??
        cornerFeatures.firstOrNull;
    final claims = FilenameMediaClaims(
      rawFileName: baseName,
      cleanSeriesTitle: cleaned,
      seasonNumber: season,
      episodeNumber: episode,
      isMovieHint: hasMovieHint(normalized),
      claimedYear: int.tryParse(year?[1] ?? ''),
      fractionalEpisodeNumber: fractionalEpisode,
      isSpecialOrExtra: evidence != null,
      claimedResolution: resolution,
      claimedVideoCodec: videoCodec,
      claimedBitDepth: bitDepth,
      claimedHdr: hdr,
      claimedAudioCodec: audioCodec,
      claimedSource: source,
    );
    return (claims: claims, featureToken: evidence);
  }

  static String? _findFeatureToken(
    String stem, {
    required bool hasNumberedEpisode,
  }) {
    final unbracketed = stem
        .replaceAll(_bracketSegment, ' ')
        .replaceAll(_trailingTechNoiseRegex, ' ');
    for (final match in _bracketSegment.allMatches(stem)) {
      final token = _bracketFeatureToken(_bracketContent(match));
      if (token == null) continue;
      if (match[2] == null && match.start == 0 && hasNumberedEpisode &&
          _hasReleaseTitle(stem.substring(match.end), unbracketed)) {
        continue;
      }
      return token;
    }
    final hasBracketEpisode = hasNumberedEpisode &&
        _bracketSegment.allMatches(stem).any(
          (match) => _bracketEpisode.hasMatch(_bracketContent(match)),
        );
    return _featureTokenAtEnd(unbracketed, hasBracketEpisode: hasBracketEpisode);
  }

  static bool _hasReleaseTitle(String remainder, String unbracketed) {
    if (!_isOnlyTechnicalNoise(unbracketed)) return true;
    return _bracketSegment.allMatches(remainder).any((match) {
      final part = _bracketContent(match);
      return !_bracketEpisode.hasMatch(part) &&
          !_isReleaseOrVersionTag(part) &&
          !_isOnlyTechnicalNoise(part) &&
          _bracketFeatureToken(part) == null;
    });
  }

  static bool _isReleaseOrVersionTag(String segment) {
    final normalized = toHalfWidth(segment).trim();
    if (normalized.isEmpty) return false;
    return _releaseSeasonBanner.hasMatch(normalized) ||
        _versionTagRegex.hasMatch(normalized);
  }

  static String _bracketContent(Match match) =>
      (match[1] ?? match[2] ?? match[3] ?? match[4] ?? match[5]!).trim();

  static String? _bracketFeatureToken(String segment) {
    var label = toHalfWidth(segment);
    // Release tools sometimes wrap one tag in two different bracket styles.
    while (true) {
      final match = _bracketSegment.matchAsPrefix(label);
      if (match == null || match.end != label.length) break;
      label = _bracketContent(match);
    }
    final token = _featureTokenAtEnd(label);
    return token != null && label.startsWith(token) ? token : null;
  }

  static String? _featureTokenAtEnd(
    String text, {
    bool hasBracketEpisode = false,
  }) {
    for (final match in _specialTokenRegex.allMatches(text)) {
      final token = match[1] ?? match[2]!;
      final before = text.substring(0, match.end - token.length).trimRight();
      final after = text.substring(match.end);
      final marked = before.isEmpty || _featureDelimiter.hasMatch(before);
      if (marked && _featureDescription.hasMatch(after)) return token;
      if (_featureEnding.hasMatch(after) &&
          (marked || !hasBracketEpisode || after.trim().isNotEmpty)) {
        return token;
      }
    }
    return null;
  }

  static ({String title, int? season, int? episode})?
  _parseBracketedTitle(String normalized, {required bool allowUnbracketedTags}) {
    final matches = _bracketSegment.allMatches(normalized).toList();
    if (matches.isEmpty) return null;
    if (!allowUnbracketedTags &&
        !_isOnlyTechnicalNoise(normalized.replaceAll(_bracketSegment, ' '))) {
      return null;
    }

    final titles = <String>[];
    int? season;
    int? episode;
    for (final match in matches) {
      final segment = _bracketContent(match);
      if (_segmentSeparators.hasMatch(segment)) continue;
      if (_bracketSubtitle.hasMatch(segment)) continue;
      if (_bracketFeatureToken(segment) != null) {
        continue;
      }
      final episodeMatch = _bracketEpisode.firstMatch(segment);
      if (episodeMatch != null) {
        final number = int.parse(episodeMatch.namedGroup('number')!);
        final hasEpisodePrefix = episodeMatch.namedGroup('prefix') != null;
        if (number > 0 && (number < 1000 || hasEpisodePrefix)) {
          episode ??= number;
        }
        season ??= int.tryParse(
          episodeMatch.namedGroup('season') ??
              episodeMatch.namedGroup('crossSeason') ??
              '',
        );
        continue;
      }
      if (segment.startsWith('第')) {
        final number = parseEpisodeNumberFromLabel(segment);
        if (number != null) {
          episode ??= number;
          continue;
        }
      }
      if (_releaseGroup.hasMatch(segment) ||
          _isOnlyTechnicalNoise(segment) ||
          _isReleaseOrVersionTag(segment)) {
        continue;
      }
      titles.add(segment);
    }

    // Release-group names precede the title in bracket-only releases.
    final title = titles.skip(titles.length > 1 ? 1 : 0).join(' ');
    final seasonMatch = _trailingSeason.firstMatch(title);
    if (seasonMatch == null) {
      return (
        title: _sanitizeTitle(title, preserveForwardSlashes: true),
        season: season,
        episode: episode,
      );
    }
    final seasonText = seasonMatch[1] ?? seasonMatch[2] ?? seasonMatch[3]!;
    season ??= int.tryParse(seasonText) ?? _parseChineseNumber(seasonText);
    return (
      title: _sanitizeTitle(
        title.substring(0, seasonMatch.start),
        preserveForwardSlashes: true,
      ),
      season: season,
      episode: episode,
    );
  }

  static bool _isOnlyTechnicalNoise(String text) => _segmentSeparators.hasMatch(
    text
        .replaceAll(_techTokenSeparators, ' ')
        .replaceAll(_trailingTechNoiseRegex, ' ')
        .replaceAll(_bracketTechNoise, ' '),
  );

  /// Parses an episode number from a metadata label (e.g. `danmu_api`
  /// `episodeNumber` field) with optional fallback to [episodeTitle].
  ///
  /// Handles fullwidth digits (`０-９`), Chinese numerals (`第十二话`), and
  /// season+episode tokens (`S02E06`, `1x06`, `2-6`), while rejecting zeroes
  /// (`0`/`00`), half-episodes (`12.5`), specials (`SP1`), and merged/ambiguous
  /// episode ranges (`第1-2话`, `1~2`, `01-02`).
  static int? parseEpisodeNumberFromLabel(
    String rawNumber, {
    String? episodeTitle,
  }) {
    final normalizedNumber = toHalfWidth(rawNumber).trim();
    if (normalizedNumber.isNotEmpty) {
      final parsed = _parseLabelToken(normalizedNumber, allowBareNumber: true);
      if (parsed.isExplicitRejection) return null;
      if (parsed.episode != null) return parsed.episode;
    }

    final normalizedTitle = episodeTitle == null
        ? ''
        : toHalfWidth(episodeTitle).trim();
    if (normalizedTitle.isEmpty) return null;
    final fromTitle = _parseLabelToken(normalizedTitle, allowBareNumber: false);
    return fromTitle.episode;
  }

  static final RegExp _labelSpecialTokenRegex = RegExp(
    r'(?:^|[\s\[\(\-_【（\.])'
    '(?:$_englishFeatureTokens|$_chineseFeatureTokens)\\d*'
    r'(?:$|[\s\]\)\-_】）\.])',
    caseSensitive: false,
  );

  static ({int? episode, bool isExplicitRejection}) _parseLabelToken(
    String text, {
    required bool allowBareNumber,
  }) {
    // 1. Reject decimal half-episodes (e.g. `12.5`, `第12.5话`).
    final hasDecimal = allowBareNumber
        ? RegExp(r'\d+\.\d+').hasMatch(text)
        : RegExp(
            r'(?:^|[\s\-_第EP])\d+\.\d+(?:$|\s|[话集話回])',
            caseSensitive: false,
          ).hasMatch(text);
    if (hasDecimal) {
      return (episode: null, isExplicitRejection: true);
    }

    // 2. Reject merged/ambiguous episode ranges (`1~2`, `第1-2话`, `EP1-2`, etc.).
    if (RegExp(r'\d+\s*[~～]\s*\d+').hasMatch(text) ||
        RegExp(r'(?:第|EP?)\s*\d+\s*[-~～]\s*\d+', caseSensitive: false)
            .hasMatch(text) ||
        RegExp(r'\d+\s*[-~～]\s*\d+\s*[话集話回]').hasMatch(text) ||
        RegExp(r'[零〇一二三四五六七八九十百兩两]+\s*[-~～到至]\s*[零〇一二三四五六七八九十百兩两]+')
            .hasMatch(text)) {
      return (episode: null, isExplicitRejection: true);
    }

    // 3. Reject specials/extras (`SP1`, `OVA`, `NCOP`, `特典`, etc.).
    if (_labelSpecialTokenRegex.hasMatch(text)) {
      return (episode: null, isExplicitRejection: true);
    }

    // 4. Season+Episode tokens (`S02E06`, `1x06`, `2-6`).
    final sxe = RegExp(
      r'(?:^|[\s\[（(])S\d{1,2}\s*E(\d{1,4})(?=$|[\s\]）)vV])',
      caseSensitive: false,
    ).firstMatch(text);
    if (sxe != null) {
      final ep = int.tryParse(sxe.group(1)!);
      return (
        episode: (ep != null && ep > 0) ? ep : null,
        isExplicitRejection: ep == null || ep <= 0,
      );
    }

    final nxee = RegExp(
      r'(?:^|[\s\[（(])\d{1,2}\s*[xX×]\s*(\d{1,4})(?=$|[\s\]）)vV])',
    ).firstMatch(text);
    if (nxee != null) {
      final ep = int.tryParse(nxee.group(1)!);
      return (
        episode: (ep != null && ep > 0) ? ep : null,
        isExplicitRejection: ep == null || ep <= 0,
      );
    }

    if (allowBareNumber) {
      final seasonHyphen = RegExp(r'^(\d+)\s*-\s*(\d+)$').firstMatch(text);
      if (seasonHyphen != null) {
        final seasonRaw = seasonHyphen.group(1)!;
        final epRaw = seasonHyphen.group(2)!;
        final season = int.tryParse(seasonRaw);
        final ep = int.tryParse(epRaw);
        // Zero-padded first numbers (`01-02`), large left-hand numbers
        // (`10-12`), and consecutive pairs (`1-2`, `2-3`) indicate merged
        // episode ranges rather than `<season>-<episode>` (`2-6`).
        if (seasonRaw.startsWith('0') ||
            season == null ||
            ep == null ||
            season <= 0 ||
            season > 9 ||
            ep <= 0 ||
            ep == season + 1) {
          return (episode: null, isExplicitRejection: true);
        }
        return (episode: ep, isExplicitRejection: false);
      }
    }

    // 5. Explicit episode markers (`第12话`, `EP12`, `12话`, `第十二话`).
    final explicitDigit = RegExp(
      r'(?:^|[\s\[\(（【\-_])(?:EP?|第)\s*(\d{1,4})\s*(?:[话集話回])?(?=$|[\s\]\)）】\-_:：vV])',
      caseSensitive: false,
    ).firstMatch(text);
    if (explicitDigit != null) {
      final ep = int.tryParse(explicitDigit.group(1)!);
      return (
        episode: (ep != null && ep > 0) ? ep : null,
        isExplicitRejection: ep == null || ep <= 0,
      );
    }

    final unitDigit = RegExp(
      r'(?:^|[\s\[\(（【\-_])(\d{1,4})\s*[话集話回](?=$|[\s\]\)）】\-_:：vV])',
    ).firstMatch(text);
    if (unitDigit != null) {
      final ep = int.tryParse(unitDigit.group(1)!);
      return (
        episode: (ep != null && ep > 0) ? ep : null,
        isExplicitRejection: ep == null || ep <= 0,
      );
    }

    final explicitZh = RegExp(
      r'(?:^|[\s\[\(（【\-_])第\s*([零〇一二三四五六七八九十百兩两]+)\s*[话集話回](?=$|[\s\]\)）】\-_:：vV])',
    ).firstMatch(text);
    if (explicitZh != null) {
      final ep = _parseChineseNumber(explicitZh.group(1)!);
      return (
        episode: (ep != null && ep > 0) ? ep : null,
        isExplicitRejection: ep == null || ep <= 0,
      );
    }

    // 6. Bare tokens (`rawNumber` only, or leading number in `episodeTitle`).
    if (allowBareNumber) {
      final bareZh = RegExp(
        r'^([零〇一二三四五六七八九十百兩两]+)(?:\s*[话集話回])?$',
      ).firstMatch(text);
      if (bareZh != null) {
        final ep = _parseChineseNumber(bareZh.group(1)!);
        return (
          episode: (ep != null && ep > 0) ? ep : null,
          isExplicitRejection: ep == null || ep <= 0,
        );
      }

      final bareDigits =
          RegExp(r'^(\d{1,4})(?=$|[\s\.\-_\[（(vV])').firstMatch(text);
      if (bareDigits != null) {
        final ep = int.tryParse(bareDigits.group(1)!);
        return (
          episode: (ep != null && ep > 0) ? ep : null,
          isExplicitRejection: ep == null || ep <= 0,
        );
      }
    } else {
      final leadingDigits =
          RegExp(r'^(\d{1,4})(?=$|[\s\.\-_:：、])').firstMatch(text);
      if (leadingDigits != null) {
        final ep = int.tryParse(leadingDigits.group(1)!);
        return (
          episode: (ep != null && ep > 0) ? ep : null,
          isExplicitRejection: ep == null || ep <= 0,
        );
      }
    }

    return (episode: null, isExplicitRejection: false);
  }

  static int? _parseChineseNumber(String rawToken) {
    final token = rawToken.trim();
    if (token.isEmpty) return null;
    const digits = <String, int>{
      '零': 0,
      '〇': 0,
      '一': 1,
      '二': 2,
      '兩': 2,
      '两': 2,
      '三': 3,
      '四': 4,
      '五': 5,
      '六': 6,
      '七': 7,
      '八': 8,
      '九': 9,
    };
    if (token.length == 1) {
      if (token == '十') return 10;
      if (token == '百') return 100;
      return digits[token];
    }

    var total = 0;
    var currentDigit = 0;
    var hasDigit = false;
    var seenHundred = false;
    var seenTen = false;

    for (var i = 0; i < token.length; i++) {
      final ch = token[i];
      if (ch == '百') {
        if (seenHundred || seenTen) return null;
        final hundreds = hasDigit ? currentDigit : 1;
        if (hundreds <= 0) return null;
        total += hundreds * 100;
        currentDigit = 0;
        hasDigit = false;
        seenHundred = true;
      } else if (ch == '十') {
        if (seenTen) return null;
        final tens = hasDigit ? currentDigit : 1;
        total += tens * 10;
        currentDigit = 0;
        hasDigit = false;
        seenTen = true;
      } else {
        final d = digits[ch];
        if (d == null) return null;
        if (d == 0) {
          if (hasDigit) return null;
          continue;
        }
        if (hasDigit) return null;
        currentDigit = d;
        hasDigit = true;
      }
    }
    if (hasDigit) {
      total += currentDigit;
    }
    return total;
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

  /// Final privacy guard before any string can be dispatched to Bangumi.
  static String sanitizeForNetworkQuery(String raw) => _sanitizeTitle(raw);

  static final RegExp _trailingQueryPunctRegex = RegExp(r'[？?！!]+$');
  static final RegExp _seasonOnlyLatinRegex = RegExp(
    r'^(?:(?:season\s*(?:\d{1,2}|[ivx]{1,4})|\d{1,2}(?:st|nd|rd|th)\s+season|part\s*(?:\d{1,2}|[ivx]{1,4})|cour\s*\d{1,2}|s\d{1,2}|ver\.?)(?:\s+|$))+$',
    caseSensitive: false,
  );
  static final RegExp _neutralSeparatorOnlyRegex = RegExp(
    r'^[\-\–—·・:：;；/\\,~.!！?？()（）\[\]【】]+$',
  );
  static final RegExp _trimEdgeCjkPunctRegex = RegExp(
    r'^[？?！!。，、；：\-~·・.()（）\[\]【】]+|[？?！!。，、；：\-~·・.()（）\[\]【】]+$',
  );
  static final RegExp _trimEdgeLatinPunctRegex = RegExp(
    r'^[!！?？:：;；\-~·・.,，。/\\()（）\[\]【】]+|[!！?？:：;；\-~·・.,，。/\\()（）\[\]【】]+$',
  );

  /// Detects and splits a mixed Latin + CJK title at script boundaries.
  ///
  /// Returns `null` when either side has fewer than 3 effective script
  /// characters (Latin letters `[A-Za-zÀ-ɏ]` >= 3 and CJK Hanzi/Kana >= 3),
  /// or when the Latin side is only a season/version marker (`Season 2`).
  static MixedScriptTitleSegments? splitMixedScriptTitle(String cleanTitle) {
    final trimmed = cleanTitle.trim();
    if (trimmed.isEmpty) return null;

    var latinCount = 0;
    var cjkCount = 0;
    for (final rune in trimmed.runes) {
      if (_isLatinLetterRune(rune)) {
        latinCount++;
      } else if (_isCjkRune(rune)) {
        cjkCount++;
      }
    }
    if (latinCount < 3 || cjkCount < 3) return null;

    // Insert a single space at Latin<->CJK script boundaries.
    final spacedBuf = StringBuffer();
    var lastStrong = 0; // 0 = none, 1 = latin, 2 = cjk
    var hadSpace = false;
    for (final rune in trimmed.runes) {
      if (_isWhitespaceRune(rune)) {
        if (!hadSpace && spacedBuf.isNotEmpty) {
          spacedBuf.writeCharCode(0x20);
        }
        hadSpace = true;
      } else if (_isCjkRune(rune)) {
        if (lastStrong == 1 && !hadSpace) {
          spacedBuf.writeCharCode(0x20);
        }
        spacedBuf.writeCharCode(rune);
        lastStrong = 2;
        hadSpace = false;
      } else if (_isLatinLetterRune(rune)) {
        if (lastStrong == 2 && !hadSpace) {
          spacedBuf.writeCharCode(0x20);
        }
        spacedBuf.writeCharCode(rune);
        lastStrong = 1;
        hadSpace = false;
      } else {
        spacedBuf.writeCharCode(rune);
      }
    }

    final spacedFullTitle = spacedBuf
        .toString()
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceFirst(_trailingQueryPunctRegex, '')
        .trim();
    if (spacedFullTitle.isEmpty) return null;

    final tokens = spacedFullTitle.split(' ');
    final kinds = <int>[
      for (final token in tokens) _classifyMixedToken(token),
    ];

    final cjkTokens = <String>[];
    final latinTokens = <String>[];
    for (var i = 0; i < tokens.length; i++) {
      final token = tokens[i];
      final kind = kinds[i];
      if (kind == 1) {
        latinTokens.add(token);
      } else if (kind == 2) {
        cjkTokens.add(token);
      } else {
        if (_neutralSeparatorOnlyRegex.hasMatch(token)) {
          final prev = i > 0 ? kinds[i - 1] : 0;
          final next = i + 1 < kinds.length ? kinds[i + 1] : 0;
          if (prev != 0 && prev == next) {
            if (prev == 1) {
              latinTokens.add(token);
            } else if (prev == 2) {
              cjkTokens.add(token);
            }
          }
          continue;
        }
        // Numeric / alphanumeric-neutral tokens (e.g. "0", "2", "17"): attach
        // to the adjacent strong script.
        final prev = i > 0 ? kinds[i - 1] : 0;
        final next = i + 1 < kinds.length ? kinds[i + 1] : 0;
        final target = prev != 0 ? prev : next;
        if (target == 1) {
          latinTokens.add(token);
        } else if (target == 2) {
          cjkTokens.add(token);
        }
      }
    }

    final cjkSegment =
        cjkTokens.join(' ').replaceAll(_trimEdgeCjkPunctRegex, '').trim();
    final latinSegment =
        latinTokens.join(' ').replaceAll(_trimEdgeLatinPunctRegex, '').trim();

    if (cjkSegment.isEmpty || latinSegment.isEmpty) return null;
    if (_seasonOnlyLatinRegex.hasMatch(latinSegment)) return null;

    var finalCjkCount = 0;
    for (final rune in cjkSegment.runes) {
      if (_isCjkRune(rune)) finalCjkCount++;
    }
    var finalLatinCount = 0;
    for (final rune in latinSegment.runes) {
      if (_isLatinLetterRune(rune)) finalLatinCount++;
    }
    if (finalCjkCount < 3 || finalLatinCount < 3) return null;

    return MixedScriptTitleSegments(
      cjkSegment: cjkSegment,
      latinSegment: latinSegment,
      spacedFullTitle: spacedFullTitle,
    );
  }

  /// Generates ordered, deduplicated, privacy-sanitized search candidates.
  static List<String> buildSearchCandidates(
    String rawOrCleanTitle, {
    int maxCandidates = 4,
  }) {
    if (maxCandidates <= 0) return const <String>[];
    final extracted = _looksLikeRawPathOrReleaseFilename(rawOrCleanTitle)
        ? parseFilename(rawOrCleanTitle).cleanSeriesTitle
        : rawOrCleanTitle;
    final clean = sanitizeForNetworkQuery(extracted);
    if (clean.isEmpty) return const <String>[];

    final candidates = <String>[];
    void addCandidate(String raw) {
      if (candidates.length >= maxCandidates) return;
      final sanitized = sanitizeForNetworkQuery(raw);
      if (sanitized.isEmpty || candidates.contains(sanitized)) return;
      candidates.add(sanitized);
    }

    final split = splitMixedScriptTitle(clean);
    if (split != null) {
      addCandidate(split.cjkSegment);
      addCandidate(split.spacedFullTitle);
      addCandidate(split.latinSegment);
      addCandidate(clean);
    } else {
      addCandidate(clean);
      final hasCjk = clean.runes.any(_isCjkRune);
      final strippedPunct = hasCjk
          ? clean.replaceFirst(_trailingQueryPunctRegex, '').trim()
          : clean.replaceFirst(RegExp(r'[？?！]+$'), '').trim();
      if (strippedPunct.isNotEmpty) {
        addCandidate(strippedPunct);
      }
    }
    return List<String>.unmodifiable(candidates);
  }

  static bool _looksLikeRawPathOrReleaseFilename(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return false;
    if (trimmed.contains(r'\') ||
        RegExp(r'^[A-Za-z]:').hasMatch(trimmed) ||
        trimmed.startsWith('/') ||
        RegExp(r'[\[\]【】［］]').hasMatch(trimmed)) {
      return true;
    }
    final dot = trimmed.lastIndexOf('.');
    if (dot > 0 &&
        _videoExtensions.contains(trimmed.substring(dot).toLowerCase())) {
      return true;
    }
    return false;
  }

  static int _classifyMixedToken(String token) {
    var hasLatin = false;
    var hasCjk = false;
    for (final rune in token.runes) {
      if (_isLatinLetterRune(rune)) {
        hasLatin = true;
      } else if (_isCjkRune(rune)) {
        hasCjk = true;
      }
    }
    if (hasCjk && !hasLatin) return 2;
    if (hasLatin && !hasCjk) return 1;
    return 0;
  }

  static bool _isWhitespaceRune(int rune) =>
      rune == 0x20 ||
      rune == 0x3000 ||
      (rune >= 0x09 && rune <= 0x0D) ||
      rune == 0x00A0;

  static bool _isLatinLetterRune(int rune) =>
      (rune >= 0x41 && rune <= 0x5A) ||
      (rune >= 0x61 && rune <= 0x7A) ||
      (rune >= 0xC0 && rune <= 0x024F && rune != 0xD7 && rune != 0xF7);

  static bool _isCjkRune(int rune) =>
      (rune >= 0x4E00 && rune <= 0x9FFF) ||
      (rune >= 0x3400 && rune <= 0x4DBF) ||
      (rune >= 0xF900 && rune <= 0xFAFF) ||
      (rune >= 0x3041 && rune <= 0x3096) ||
      (rune >= 0x30A1 && rune <= 0x30FA) ||
      (rune >= 0x30FC && rune <= 0x30FE) ||
      (rune >= 0x31F0 && rune <= 0x31FF) ||
      (rune >= 0xFF66 && rune <= 0xFF9F);

  static String _sanitizeTitle(String raw, {bool preserveForwardSlashes = false}) {
    var s = raw
        .replaceAll(RegExp(r'[A-Za-z]:\\'), ' ')
        .replaceAll(
          preserveForwardSlashes ? RegExp(r'\\+') : RegExp(r'[/\\]+'),
          ' ',
        )
        .replaceAll(RegExp(r'[-.\s]+$'), '')
        .replaceAll(RegExp(r'^[-.\s]+'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (s.length > 80) {
      s = s.substring(0, 80).trim();
    }
    return s;
  }

  /// Extracts an explicit season number from a title string if present.
  static int? extractSeasonHint(String title) {
    // Follow declaration order across scripts. R1/R2 and Roman suffixes
    // are weaker hints than an explicit season.
    final first = _earliestMatch(title, [
      _seasonOrdinal, _seasonDigit, _seasonEpisode, _englishOrdinal,
    ]);
    if (first != null) {
      return int.tryParse(first[1]!) ?? _parseChineseNumber(first[1]!);
    }
    final revision = RegExp(r'(?<![a-z0-9])r([12])$', caseSensitive: false)
        .firstMatch(title.trim());
    if (revision != null) return int.parse(revision[1]!);
    final roman = _romanSuffix.firstMatch(title);
    if (roman != null) return _roman.indexOf(roman[1]!.toUpperCase()) + 1;
    return null;
  }

  static String? _matchResolution(String s) {
    if (RegExp(r'(?:^|[\W_])(2160p|4K|UHD)(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return '2160p';
    }
    if (RegExp(r'(?:^|[\W_])(1440p|2K)(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return '1440p';
    }
    if (RegExp(r'(?:^|[\W_])(1080p|1080i|FHD)(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return '1080p';
    }
    if (RegExp(r'(?:^|[\W_])720p(?:$|[\W_])', caseSensitive: false).hasMatch(s)) {
      return '720p';
    }
    if (RegExp(r'(?:^|[\W_])(480p|576p)(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return '480p';
    }
    return null;
  }

  static String? _matchVideoCodec(String s) {
    if (RegExp(r'(?:^|[\W_])AV1(?:$|[\W_])', caseSensitive: false).hasMatch(s)) {
      return 'AV1';
    }
    if (RegExp(r'(?:^|[\W_])(HEVC|H\.?265|x265)(?:$|[\W_])',
            caseSensitive: false)
        .hasMatch(s)) {
      return 'HEVC';
    }
    if (RegExp(r'(?:^|[\W_])(AVC|H\.?264|x264)(?:$|[\W_])',
            caseSensitive: false)
        .hasMatch(s)) {
      return 'AVC';
    }
    if (RegExp(r'(?:^|[\W_])VP9(?:$|[\W_])', caseSensitive: false).hasMatch(s)) {
      return 'VP9';
    }
    return null;
  }

  static String? _matchBitDepth(String s) {
    if (RegExp(r'(?:^|[\W_])(10[-_\s]?bit|Hi10P?)(?:$|[\W_])',
            caseSensitive: false)
        .hasMatch(s)) {
      return '10bit';
    }
    if (RegExp(r'(?:^|[\W_])8[-_\s]?bit(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return '8bit';
    }
    return null;
  }

  static String? _matchHdr(String s) {
    if (RegExp(r'(?:^|[\W_])(DoVi|Dolby[\s._-]?Vision|DV)(?:$|[\W_])',
            caseSensitive: false)
        .hasMatch(s)) {
      return 'DV';
    }
    if (RegExp(r'(?:^|[\W_])HDR10\+(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return 'HDR10+';
    }
    if (RegExp(r'(?:^|[\W_])HDR10(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return 'HDR10';
    }
    if (RegExp(r'(?:^|[\W_])HLG(?:$|[\W_])', caseSensitive: false).hasMatch(s)) {
      return 'HLG';
    }
    return null;
  }

  static String? _matchAudioCodec(String s) {
    if (RegExp(r'(?:^|[\W_])FLAC(?:$|[\W_])', caseSensitive: false).hasMatch(s)) {
      return 'FLAC';
    }
    if (RegExp(r'(?:^|[\W_])TrueHD(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return 'TrueHD';
    }
    if (RegExp(r'(?:^|[\W_])DTS(?:-HD)?(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return 'DTS';
    }
    if (RegExp(r'(?:^|[\W_])(EAC3|DDP)(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return 'EAC3';
    }
    if (RegExp(r'(?:^|[\W_])AC3(?:$|[\W_])', caseSensitive: false).hasMatch(s)) {
      return 'AC3';
    }
    if (RegExp(r'(?:^|[\W_])Opus(?:$|[\W_])', caseSensitive: false).hasMatch(s)) {
      return 'Opus';
    }
    if (RegExp(r'(?:^|[\W_])AAC(?:$|[\W_])', caseSensitive: false).hasMatch(s)) {
      return 'AAC';
    }
    return null;
  }

  static String? _matchSource(String s) {
    if (RegExp(r'(?:^|[\W_])(BDRemux|BDMV)(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return 'BDRemux';
    }
    if (RegExp(r'(?:^|[\W_])(BDRip|Blu-?Ray)(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return 'BDRip';
    }
    if (RegExp(r'(?:^|[\W_])(WEB-?DL|WEBRip|Baha|B-Global)(?:$|[\W_])',
            caseSensitive: false)
        .hasMatch(s)) {
      return 'WEB';
    }
    if (RegExp(r'(?:^|[\W_])(TVRip|HDTV)(?:$|[\W_])', caseSensitive: false)
        .hasMatch(s)) {
      return 'TVRip';
    }
    return null;
  }
}

// Shared with the episode filter so the display and queue agree on tags.
String? matchFilenameFeatureToken(String rawPathOrName) =>
    MediaTitleSanitizer._parseFilename(rawPathOrName).featureToken;

