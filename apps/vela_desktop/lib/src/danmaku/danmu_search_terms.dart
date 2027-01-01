import 'package:vela_core/vela_core.dart';

/// Verified catalogue evidence travels separately from the query strings.
final class DanmuSearchContext {
  DanmuSearchContext(
    Iterable<String> names, {
    this.title = '',
    this.originalTitle = '',
    this.bangumiId,
    this.budget,
    this.year,
    this.absolute,
    this.seasonEpisode,
    this.season,
    this.part,
    this.isMovie = false,
    this.singleFeature = false,
    this.mainEpisodeCount,
    this.isSpecial = false,
    this.online = false,
    this.complete = false,
    this.nonMain = false,
    this.episodeTitle = '',
  }) : aliases = List<String>.unmodifiable({
         ...names,
         if (originalTitle.isNotEmpty) originalTitle,
       });

  final List<String> aliases;
  final String title, originalTitle;
  final int? bangumiId;
  final Duration? budget;

  DanmuSearchContext withBudget(Duration remaining) => DanmuSearchContext(
    aliases,
    title: title,
    originalTitle: originalTitle,
    bangumiId: bangumiId,
    budget: budget != null && budget! < remaining ? budget : remaining,
    year: year,
    absolute: absolute,
    seasonEpisode: seasonEpisode,
    season: season,
    part: part,
    isMovie: isMovie,
    singleFeature: singleFeature,
    mainEpisodeCount: mainEpisodeCount,
    isSpecial: isSpecial,
    online: online,
    complete: complete,
    nonMain: nonMain,
    episodeTitle: episodeTitle,
  );

  final int? year;
  final int? absolute;
  final int? seasonEpisode;
  final int? season;
  final int? part;
  final bool isMovie, singleFeature, isSpecial, online;
  final int? mainEpisodeCount;
  final bool complete;
  final bool nonMain;
  final String episodeTitle;

  bool vetoesFeature(int? episode) =>
      (mainEpisodeCount ?? 0) > 1 || (season ?? 1) > 1 || part != null || isSpecial ||
      [absolute, seasonEpisode, episode].nonNulls.any((n) => n != 1);

  bool? requiredFeature(int? episode) =>
      vetoesFeature(episode) ? false : isMovie ? true : null;

  int? mapped(DanmakuSeriesBinding binding, int number) => binding.mapEpisode(
    absolute ?? number,
    season: season,
    part: part,
    seasonEpisode: seasonEpisode,
    nonMain: nonMain,
  );
}

/// Pure title expansion and comparison for sidecar searches.
abstract final class DanmuSearchTerms {
  static const int _maxSearchKeywords = 6;

  static final specialToken = RegExp(
    r'(?<![a-z0-9])(ova|oad|sp|special)\s*0*(\d+)?(?![a-z0-9])',
    caseSensitive: false,
  );
  static String? specialKind(String text) => specialToken.allMatches(text)
      .map((m) => m[1]!.toLowerCase()).map((kind) => kind == 'special' ? 'sp' : kind)
      .toSet().singleOrNull;

  // Inspect the original catalogue fields before cleanProviderTitle drops
  // bracketed edition information. Unknown specials are left to manual search.
  static final special = RegExp(
    r'特典|总集篇|總集篇|総集編|总结篇|總結篇|特别篇|特別篇|番外篇|'
    r'(?:^|[^a-z0-9])(?:ova|oad|sp|special|recap|pv)(?:\s*\d+)?(?![a-z0-9])',
    caseSensitive: false,
  );
  static final extraEpisode = RegExp(
    r'^(?:【[^】]+】\s*)?(?:(?:S|SP|C|OVA|OAD)\s*\d+\b|'
    r'预告|預告|予告|PV\s*\d*\b|特典|总集篇|總集篇|総集編|特别篇|特別篇|番外篇|(?:OVA|OAD|SP|Special|Recap)\b)',
    caseSensitive: false,
  );

  // Provider prefixes may themselves be type tags (【SP】). A marker
  // following the ordinal is equally significant, e.g. "第12话 总集篇".
  static final _seasonTag = RegExp(
    r'(?<![a-z0-9])(?:season\s*|s)\d{1,2}(?=e\d|\W|$)|'
    r'第\s*[一二三四五六七八九十百\d]+\s*(?:季|期)|'
    r'(?<!\d)\d{1,2}[x×]\d{1,3}(?!\d)',
    caseSensitive: false,
  );
  static const _englishOrdinal =
      r'(?:(?:episode|ep?)\.?\s*(?:(?:no\.?|[#:_-])\s*)?|(?:no\.?|#)\s*)';
  static final _partialOrRange = RegExp(
    r'(?:^(?:【[^】]+】\s*)?|[\[【(（])\s*\d{1,3}\s*[-~～–—至]\s*\d{1,3}(?![a-z0-9])|'
    r'(?:第\s*|(?<![a-z0-9])' '$_englishOrdinal' r'|s\d{1,2}e)\d+\s*[.~～\-–—至]\s*(?:第|ep?)?\s*\d+|'
    r'\d+\s*[.~～\-–—至]\s*\d+\s*[话集話回]',
    caseSensitive: false,
  );

  static String episodeLabel(String label, String? catalogue) {
    final prefix = '$catalogue · ';
    return catalogue != null && label.startsWith(prefix)
        ? label.substring(prefix.length)
        : label;
  }

  static final _specialPrefix = RegExp(
    r'^(?:ova|oav|oad|sp|special|recap|pv|cm|[总総總]集[篇編编]|特[别別][篇編编]|'
    r'特典|番外篇?|预告|預告|予告)\d*(?=$|[\s\p{P}\p{S}])',
    caseSensitive: false, unicode: true,
  );

  static final _strongSpecial = RegExp(
    r'(?<![a-z0-9])(?:ova|oav|oad|sp)(?:\s*\d+)?(?![a-z0-9])|'
    r'(?:^|[\s\p{P}\p{S}])(?:[总総總]集[篇編编]|特[别別][篇編编]|特典|番外篇?|剧场版|劇場版)'
    r'(?:\s*\d+)?(?=$|[\s\p{P}\p{S}])',
    caseSensitive: false, unicode: true,
  );

  static String _stripOrdinals(String value) {
    // Season, ordinal and release revision may all precede a structural
    // marker. A resolution such as 4K is not a bare episode number.
    while (value.isNotEmpty && _technical.matchAsPrefix(value) == null) {
      final token = _structure.matchAsPrefix(value) ?? _revision.matchAsPrefix(value);
      if (token == null) break;
      value = value.substring(token.end).replaceFirst(_separators, '');
    }
    return value;
  }

  static String _episodeProse(String text) =>
      _stripOrdinals(text.replaceAll(_brackets, ' ').trim());

  static bool nonTvEpisode(String label, {required int season}) {
    final text = MediaTitleSanitizer.normalizeTitleSymbols(label);
    if (RegExp(r'^(?:【[^】]+】\s*)?(?:S|C)\s*\d+\b', caseSensitive: false).hasMatch(text) ||
        _specialPrefix.hasMatch(_episodeProse(text)) ||
        !mediaAgrees(false, _tags(text, episode: true)) ||
        _sequel.hasMatch(text) || episodeEvidence(text).conflict) {
      return true;
    }
    for (final tag in _seasonTag.allMatches(text)) {
      final marker = tag[0]!;
      final cross = RegExp(r'^(\d+)[x×]', caseSensitive: false).firstMatch(marker);
      final explicit = cross == null ? seasonOf(marker) : int.parse(cross[1]!);
      if (explicit != season) return true;
    }
    return false;
  }

  // The core parser reads one ordinal and expects whitespace around tokens.
  // A catalogue can run its provider prefix directly into the ordinal, or
  // put a second, contradictory one after a subtitle separator. Feed each
  // explicit token to the same parser. A year or a film's part is not an EP.
  static const _explicitOrdinal =
      r'(?:第\s*)?(?:\d+|[零〇一二三四五六七八九十百兩两]+)\s*[话集話回]|'
      r'第\s*\d+(?!\s*[季期部章])(?=$|[\s\]】):：·])|'
      r'(?<![a-z0-9])(?:s\d{1,2}\s*e\s*|\d{1,2}\s*[x×]\s*|' '$_englishOrdinal' r')\d+'
      r'(?=v(?:er\.?)?\s*\d+|end\b|fin\b|[^a-z0-9]|$)';
  static final _episodeToken = RegExp(_explicitOrdinal, caseSensitive: false);
  static final _englishPrefix = RegExp('^$_englishOrdinal', caseSensitive: false);

  static ({int? number, bool conflict}) episodeEvidence(String label) {
    final text = MediaTitleSanitizer.normalizeTitleSymbols(label);
    if (_partialOrRange.hasMatch(text)) return (number: null, conflict: true);
    int? number;
    for (final token in _episodeToken.allMatches(text)) {
      final part = token[0]!.replaceFirst(_englishPrefix, 'EP');
      final value = MediaTitleSanitizer.parseEpisodeNumberFromLabel(
        '', episodeTitle: part,
      );
      if (value == null || (number != null && number != value)) {
        return (number: null, conflict: true);
      }
      number = value;
    }
    number ??= MediaTitleSanitizer.parseEpisodeNumberFromLabel('', episodeTitle: text);
    return (number: number, conflict: false);
  }

  // Keep the whole episode label, including provider brackets and subtitles
  // separated by " · ". A film marker itself is legitimate on a feature.
  static bool featureEpisode(String label, {String? catalogue}) =>
      isVerifiedFeatureEntryTitle(episodeLabel(label, catalogue), catalogue: catalogue);

  static bool isVerifiedFeatureEntryTitle(String title, {
    String? catalogue, Iterable<String> matchTitles = const [],
  }) {
    final text = MediaTitleSanitizer.normalizeTitleSymbols(title).trim();
    if (incompatibleFilmTitle(text) || featureExtra(text) || _seasonTag.hasMatch(text)) return false;
    if (text.contains('/')) {
      // Compare title keys, but retain the original separators in the tail.
      // A second 1/2 after a complete title still splits the feature.
      final segments = text.replaceAll(_featureDate, ' ');
      final key = featureName(segments);
      var titleLength = 0;
      for (final raw in [?catalogue, ...matchTitles]) {
        if (!_featureFraction.hasMatch(normalizeWidth(raw))) continue;
        final name = featureName(raw);
        if (name.isEmpty) continue;
        for (final prefix in [name, '正片$name']) {
          if (prefix.length > titleLength && key.startsWith(prefix)) titleLength = prefix.length;
        }
      }
      for (final m in _featureFraction.allMatches(segments)) {
        if (int.parse(m[1]!) > int.parse(m[2]!)) continue;
        if (titleLength > 0 && featureName(segments.substring(0, m.end)).length <= titleLength) continue;
        return false;
      }
    }
    if (_splitFeature.hasMatch(text)) {
      // An E01 followed by the complete theatrical title can name a
      // franchise installment. A standalone segment is never a feature.
      final named = _numberedFilm.firstMatch(text);
      if (catalogue == null || named == null || _splitFeature.hasMatch(named[1]!) ||
          featureName(named[1]!).isEmpty || featureName(named[1]!) != featureName(catalogue)) {
        return false;
      }
    }
    final evidence = episodeEvidence(text);
    return !evidence.conflict && (evidence.number == null || evidence.number == 1);
  }

  static bool incompatibleFilmTitle(String title) =>
      special.hasMatch(title) || !mediaAgrees(true, _tags(title)) || _sequel.hasMatch(title);

  static bool incompatibleFilmType(String type) {
    final text = MediaTitleSanitizer.normalizeTitleSymbols(type);
    return special.hasMatch(text) || !mediaAgrees(true, [text]) || _sequel.hasMatch(text);
  }

  static final _sequel = RegExp(r'[（(【\[]\s*(?:续篇|續篇|続編)\s*[)）】\]]');
  static final _liveAction = RegExp(r'真人|电视剧|電視劇|live.action', caseSensitive: false);

  static bool unrequestedSequel(String raw, String query, int? season) =>
      (season ?? 1) <= 1 && _sequel.hasMatch(raw) && !_sequel.hasMatch(query);

  static bool nonTv(String raw, [String type = '']) =>
      !mediaAgrees(false, [..._tags(raw), type]) || movieTag.hasMatch(raw) ||
      MediaTitleSanitizer.hasMovieHint(raw) ||
      special.hasMatch(raw) ||
      special.hasMatch(type) || filmType(type) ||
      _liveAction.hasMatch(type) ||
      RegExp(r'【(?:电视剧|電視劇|真人[^】]*)】').hasMatch(raw) ||
      RegExp(r'电影|電影|剧场|劇場|movie|film', caseSensitive: false)
          .hasMatch(type);

  // Some catalogues put the feature marker only in the type field. Use
  // this key exclusively for tagged films, never for TV or untyped hits.
  static final movieTag = RegExp(
    r'【(?:3D)?(?:剧场版|劇場版|(?:动画|動畫)?(?:电影|電影)版?|劇場アニメ|映画|movie|film|theatrical)】',
    caseSensitive: false,
  );
  static final _featureYear = RegExp(r'(?:^|[\s.(【\[-])((?:19|20)\d{2})(?=$|[\s.)】\]-])');
  static final _featureMarker = RegExp(r'剧场版|劇場版|电影版|電影版|\bgekijou?ban\b', caseSensitive: false);
  static final _featurePunctuation = RegExp(r'[\s\p{P}\u200b]+', unicode: true);

  static String _featureTitle(String raw) => MediaTitleSanitizer.normalizeTitleSymbols(raw)
      .toLowerCase()
      .replaceFirst(RegExp(r'\bfrom\s+\S+\s*$'), '')
      .replaceFirst(movieTag, '')
      .trim();

  static int? featureYear(String raw) =>
      int.tryParse(_featureYear.firstMatch(_featureTitle(raw))?[1] ?? '');

  static String releaseKey(String raw) {
    if (movieTag.hasMatch(raw)) return _titleKey(featureName(raw));
    final e = edition(raw);
    final key = _titleKey(e.base);
    return key.isEmpty ? '' : '$key|${e.season ?? 1}|${e.part}';
  }

  // An adjacent year can be the January broadcast of a December release.
  // A known exact year still takes precedence at catalogue selection.
  static bool yearCompatible(String raw, int? expected) {
    final actual = featureYear(raw);
    if (expected == null || actual == null || expected == actual) return true;
    return !nonTv(raw) && (actual - expected).abs() == 1;
  }

  static final _dub = RegExp(r'国[语配]|中配|中文配音|普通话');
  static bool dubbed(String raw) => _dub.hasMatch(
      DanmakuTextConverter.convert(raw, DanmakuScriptMode.toSimplified));

  // Keep contradictory kinds: "电影(真人)" must never collapse to movie.
  static String _normalized(String value) => DanmakuTextConverter.convert(
      normalizeWidth(value), DanmakuScriptMode.toSimplified).toLowerCase().trim();

  static final _kinds = <String, RegExp>{
    'tv': RegExp(r'电视动画|テレビアニメ|テレビシリーズ|番剧|连载动画|动画剧集|日番|'
        r'(?<![a-z0-9])(?:tv(?:\s*(?:动画|series))?|anime\s+series)(?![a-z0-9])'),
    'movie': RegExp(r'剧场版|动画电影|电影版?|剧场アニメ|映画|'
        r'(?<![a-z0-9])(?:movie|film|theatrical)(?![a-z0-9])'),
    'ova': RegExp(r'(?<![a-z0-9])(?:ova|oav|oad)\d*(?![a-z0-9])'),
    'ona': RegExp(r'(?<![a-z0-9])ona(?![a-z0-9])'),
    'special': RegExp(r'特[别別][篇编編]|番外篇?|特典|(?<![a-z0-9])(?:sp|special)\d*(?![a-z0-9])'),
    'recap': RegExp(r'[总総]集[篇編编]|总结篇|(?<![a-z])recap(?![a-z])'),
    'promo': RegExp(r'预告|予告|特报|(?<![a-z])(?:pv|cm|mv)\d*(?![a-z])'),
    'liveAction': RegExp(r'真人版?|电视剧|[日韩美]剧|実写|连续剧|影集|ドラマ|'
        r'(?<![a-z])(?:tv[\s_-]*)?drama(?![a-z])|(?<![a-z])live[\s_-]*action(?![a-z])'),
  };

  static final _tagNumber = RegExp(r'\d+$');
  static final _englishWord = RegExp(r'^[a-z]+$');

  static String? _wholeKind(String value) => _kinds.entries
      .where((e) => e.value.matchAsPrefix(value)?.end == value.length)
      .firstOrNull?.key;

  // A subtitle is prose. Only delimited metadata or a whole standalone
  // label can classify it. In particular, "电影之夜" is not a film tag.
  static Iterable<String> _tags(String raw, {bool episode = false}) sync* {
    final text = _normalized(raw).replaceFirst(_feedSuffix, '');
    for (final m in _brackets.allMatches(text)) {
      final value = (m[1] ?? m[2] ?? m[3]!).trim();
      if (!episode || _wholeKind(value) != null) {
        yield value;
      } else {
        final tokens = value.split(_tagSeparators);
        // Keep compound release names together when looking for prose.
        final words = value.replaceAll(_releaseSource, ' ').replaceAll(_technical, ' ');
        final prose = words.split(_tagSeparators).any((word) =>
            _englishWord.hasMatch(word) && _wholeKind(word) == null && !_revision.hasMatch(word));
        for (final token in tokens) {
          // Classify the stem so numbered Latin tags retain their word boundary.
          final stem = token.replaceFirst(_tagNumber, '');
          final kind = _wholeKind(stem);
          if (kind == null || kind == 'tv' || kind == 'ona') continue;
          if (prose && (token == 'movie' || token == 'film' || token == 'special')) continue;
          yield stem;
        }
      }
    }
    final plain = episode ? _episodeProse(text) : text.replaceAll(_brackets, ' ').trim();
    if (episode) {
      for (final marker in _strongSpecial.allMatches(plain)) {
        yield marker[0]!;
      }
    }
    for (final segment in plain.split(_segments)) {
      final part = segment.trim();
      for (final pattern in _kinds.values) {
        for (final m in pattern.allMatches(part)) {
          if (m.end == part.length && (m.start == 0 || !episode && part[m.start - 1].trim().isEmpty)) {
            yield m[0]!;
          }
        }
      }
    }
  }

  static Set<String> mediaKind(String raw) {
    final text = _normalized(raw).replaceFirst(_feedSuffix, '');
    return {for (final e in _kinds.entries) if (e.value.hasMatch(text)) e.key};
  }

  // ONA is also used for ordinary serialized streaming releases.
  static bool mediaAgrees(bool movie, Iterable<String> fields) => fields.expand(mediaKind)
      .every((kind) => movie ? kind == 'movie' : kind == 'tv' || kind == 'ona');

  static final _feedSuffix = RegExp(r'\bfrom\s+\S+\s*$');
  // U+30FB (・) is punctuation inside the kana range.
  static final _tagSeparators = RegExp(r'[^A-Za-z0-9\u4e00-\u9fff\u3040-\u30ff]+|・');
  static final _brackets = RegExp(r'【([^【】]*)】|\[([^\[\]]*)\]|\(([^()]*)\)');
  // Preserve compound release names but split a separator after bare WEB.
  static final _segments = RegExp(r'[·|:：/—]+|-(?!(?:ray|dl)\b)');
  static final _editionLabels = <String, String>{
    '4k': r'(?<![a-z0-9])4k(?![a-z0-9])',
    'hdr': r'(?<![a-z0-9])hdr\d*(?![a-z0-9])',
    'audio-source': r'新音源',
    'web': r'网络(?:放送|版)|网路版|(?<![a-z0-9])web(?:[\s_-]*(?:dl|rip))?(?![a-z0-9])',
    'bd': r'蓝光|(?<![a-z0-9])(?:bd(?:rip)?|blu[\s_-]*ray)(?![a-z0-9])',
    'dvd': r'(?<![a-z0-9])dvd(?![a-z0-9])',
    'tv-cut': r'(?<![a-z0-9])tv版',
    'remake': r'重制|重製|(?<![a-z])(?:remake|remaster(?:ed)?)(?![a-z])',
    'director': r"导演剪辑|director['’]?s\s+cut",
    'special-cut': r'特别剪辑',
    'theatrical-cut': r'剧场剪辑',
    'edit': r'剪辑',
    'full': r'完整版',
    'uncut': r'未删减|无修正?|uncensored|uncut',
    'cut': r'删减',
    'correction': r'修正版',
    'revision': r'修订版',
    'recap': r'[总総]集[篇編编]',
    'extended': r'加长',
    'restored': r'修复',
    'zh': r'国语|国配|中配|中文配音|普通话|(?:chinese|mandarin)[\s_-]*dub(?:bed)?',
    'yue': r'粤语|粤配|cantonese[\s_-]*dub(?:bed)?',
    'tw': r'台配',
    'hk': r'港配',
    'en': r'英配|英语|英文|english[\s_-]*dub(?:bed)?',
    'ja': r'日配|日语|japanese[\s_-]*dub(?:bed)?',
    'ko': r'韩配|韩语|korean[\s_-]*dub(?:bed)?',
    'fr': r'法语|法配|法文版',
    'de': r'德语|德配|德文版',
    'es': r'西语|西配|西文版',
    'original': r'原声配音',
    'dual': r'双语',
    'multi': r'多语',
    'dub': r'配音|吹替(?:え)?|(?<![a-z])dub(?:bed)?(?![a-z])',
  };
  static final _releaseSource = RegExp(
    ['bd', 'web', 'dvd'].map((key) => _editionLabels[key]!).join('|'),
  );
  static final _languageEdition = RegExp(
    r'(?<![a-z])(english|chinese|mandarin|cantonese|french|german|spanish|korean|japanese)'
    r'[\s_-]*(?:dub(?:bed)?|audio|version|ver)(?![a-z])',
  );
  static const _languages = {
    'english': 'en', 'chinese': 'zh', 'mandarin': 'zh', 'cantonese': 'yue',
    'french': 'fr', 'german': 'de', 'spanish': 'es', 'korean': 'ko', 'japanese': 'ja',
  };
  static final _unknownEdition = RegExp(r'[\u4e00-\u9fff]{1,3}(?:语|配音?|文)?版');
  static final _qualifierPatterns = {
    for (final e in _editionLabels.entries)
      e.key: RegExp('(?:${e.value})(?:配音)?版?'),
  };

  // The sidecar uses whole 【...】 fields for broadcast formats. In other
  // positions WEB can be a release qualifier, including compound rip tags.
  static const _onaTags = {'web', '网络放送', 'ona'};

  // Remove only recognized metadata from each bracket. An unknown remainder
  // is significant even when the same bracket also contains a known tag.
  static Set<String> editionQualifiers(String raw, {
    bool ignorePresentation = false, bool typeField = false, bool episode = false,
    Set<String>? broadcasts,
  }) {
    final text = _normalized(raw).replaceFirst(_feedSuffix, '').trim();
    final result = <String>{};
    String extract(String value) {
      value = value.replaceAllMapped(_languageEdition, (m) {
        result.add(_languages[m[1]]!);
        return ' ';
      });
      for (final e in _qualifierPatterns.entries) {
        if (e.value.hasMatch(value)) {
          result.add(e.key);
          value = value.replaceAll(e.value, ' ');
        }
      }
      // A media marker such as 剧场版 is not an unknown language.
      for (final p in _kinds.values) {
        value = value.replaceAll(p, ' ');
      }
      return value.replaceAllMapped(_unknownEdition, (m) {
        result.add('edition:${m[0]}');
        return ' ';
      });
    }

    // An episode can contain prose on either side of a metadata segment.
    // Inspect standalone editions, retaining release tokens before stripping.
    void segment(String value, {bool bracket = false}) {
      final body = bracket ? value : _stripReleaseSuffix(value, onToken: (token) {
        if (!token.endsWith('字幕') && token != '中日双语') extract(token);
      });
      for (final pattern in [_languageEdition, ..._qualifierPatterns.values, _unknownEdition]) {
        for (final m in pattern.allMatches(body)) {
          if (m.end == body.length && (m.start == 0 ||
              !bracket && body[m.start - 1].trim().isEmpty)) {
            extract(m[0]!);
          }
        }
      }
    }

    final plain = text.replaceAll(_brackets, ' ').trim();
    if (episode) {
      for (final part in text.split(_brackets)) {
        for (final piece in part.split(_segments)) {
          segment(_stripOrdinals(piece.trim()));
        }
      }
    } else if (typeField) {
      for (final line in plain.split('\n')) {
        final field = line.trim();
        // Generic ONA types also describe streamed TV episodes.
        if (field == 'web' || field == '网络放送') {
          broadcasts?.add('ona');
        } else {
          if (_wholeKind(field) == 'tv') broadcasts?.add('tv');
          extract(field);
        }
      }
    } else {
      extract(ignorePresentation ? plain.replaceFirst(_presentation, '') : plain);
    }
    for (final m in _brackets.allMatches(text)) {
      final tag = (m[1] ?? m[2] ?? m[3]!).trim();
      if (m[1] != null && _onaTags.contains(tag)) {
        broadcasts?.add('ona');
        if (episode) result.add('web');
        continue;
      }
      if (_wholeKind(tag) == 'tv') broadcasts?.add('tv');
      if (episode) {
        // Keep multi-word qualifiers such as English Dub and Blu-ray.
        final rest = tag
            .replaceAllMapped(_languageEdition, (m) => extract(m[0]!))
            .replaceAllMapped(_qualifierPatterns['bd']!, (m) => extract(m[0]!));
        segment(rest.trim(), bracket: true);
        if (_tagSeparators.hasMatch(rest)) {
          for (final token in rest.split(_tagSeparators)) {
            if (token.isNotEmpty) segment(token, bracket: true);
          }
        }
        continue;
      }
      if (tag.isEmpty || RegExp(r'^(?:\d{4}|from\s+\S+|dandan(?:play)?|animeko|bilibili\d*|bahamut|renren|youku|tencent|iqiyi)$').hasMatch(tag) ||
          RegExp(r'^(?:第\s*\d+\s*[话話集回]|(?:episode|ep?\.?)\s*\d+)$').hasMatch(tag) ||
          (!typeField && (tag == plain ||
              (m.start == 0 && tag == cleanProviderTitle(text))))) {
        continue;
      }
      var rest = extract(tag);
      rest = rest.replaceAll(RegExp(r'日本动画|日本动漫|动漫|动画|动画片|アニメ'), '')
          .replaceAll(_featurePunctuation, '');
      if (rest.isNotEmpty) result.add('tag:$rest');
    }
    return result;
  }

  // Legacy unqualified titles can use 【WEB】 as a release name synonymous
  // with a parenthesized web edition. Provider metadata removes that ambiguity.
  static final _webAlias = RegExp('^([^【】()]+)\\((?:${_editionLabels['web']})\\)\$');

  static bool sameQualifiers(String a, String b, {bool presentationOnly = false}) {
    final formats = <String>{};
    final left = editionQualifiers(a, broadcasts: formats);
    final right = editionQualifiers(b, broadcasts: formats, ignorePresentation: presentationOnly);
    if (formats.length > 1) return false;
    if (presentationOnly) return !formats.contains('ona') && left.isEmpty && right.isEmpty;
    if (formats.contains('ona') && (left.contains('web') || right.contains('web'))) {
      final label = _normalized(left.contains('web') ? b : a);
      final alias = _webAlias.firstMatch(_normalized(left.contains('web') ? a : b));
      if (alias != null && label == '${alias[1]}【web】') return true;
    }
    return left.length == right.length && left.containsAll(right);
  }

  // Encoding metadata can remain visible in an untrusted preview. The full
  // label still goes through detailEditionAgrees before trust or promotion.
  static final _encodeLabel = RegExp(
    r'(?<![a-z0-9])(?:4k|hdr\d*|webrip|双语(?=\s|$))(?![a-z0-9版])',
    caseSensitive: false,
  );

  static bool episodeEditionAgrees(String catalogue, String label) {
    final formats = <String>{};
    final expected = editionQualifiers(catalogue, broadcasts: formats);
    final actual = editionQualifiers(label.replaceAll(_encodeLabel, ' '),
        episode: true, broadcasts: formats);
    return formats.length <= 1 && expected.containsAll(actual);
  }

  static String versionIdentity(String raw, {bool includeBroadcast = true}) {
    final formats = <String>{};
    final tags = editionQualifiers(raw, broadcasts: formats).toList()..sort();
    if (includeBroadcast && formats.contains('ona')) tags.add('ona');
    return (AnimeAliasCatalog.seasonNumberFor(cleanProviderTitle(raw)), tags).toString();
  }

  // A word or fraction embedded in the same name is not a separate release tag.
  static final _specialProse = RegExp(
      r'^(?:(?:电影|预告(?=.[(（【])|\d+/\d+)(?![版片辑第话話集回篇部卷章季期段])'
      r'(?=[\u4e00-\u9fff]+[(（【])|([\u4e00-\u9fff]+)(?<!第)\d+/\d+(?=[(（【]|$))');
  // Details can omit metadata. They cannot introduce an unrequested cut,
  // language or media kind, even when their title field is absent.
  static bool detailEditionAgrees(String raw, String detail, {
    String searchType = '', String detailType = '', String episodeTitle = '', bool? movie, String? selectedExtra,
  }) {
    final titles = selectedExtra == null ? '' : raw == detail && !_splitFeature.hasMatch(raw)
        ? normalizeWidth(raw).replaceFirstMapped(_specialProse, (m) => m[1] ?? '') : '$raw | $detail';
    final catalogue = selectedExtra == null ? '' : normalizeWidth('$titles | $searchType | $detailType');
    if (selectedExtra != null && specialToken.hasMatch(catalogue)) {
      // Compare printed ordinals independently of the provider's list position.
      final row = normalizeWidth(selectedExtra);
      final all = '$catalogue | $row';
      final kind = specialKind(row);
      if (movie != false || kind == null || kind != specialKind(all)) return false;
      final type = normalizeWidth(detailType).replaceAll(specialToken, ' ');
      if (type.replaceAll(_episodeToken, '').trim().isNotEmpty) return false;
      if (RegExp(r'#\s*[.~～/:,+&–—至-]\s*\d').hasMatch(all.replaceAll(specialToken, '#'))) return false;
      final other = all.replaceAllMapped(specialToken, (m) =>
          m[0]!.trim() == m[1] ? ' ' : ' EP${m[2] ?? '0'}');
      if (other.contains('特殊篇') || featureExtra(other) || mediaKind(other).isNotEmpty) return false;
      final ordinal = episodeEvidence(other);
      if (ordinal.conflict || ordinal.number == 0 || _featureFraction.hasMatch(other)) return false;
    } else if (movie != null && !mediaAgrees(movie, [
      ..._tags(raw), searchType, ..._tags(detail), detailType, ..._tags(episodeTitle, episode: true),
    ])) {
      return false;
    }
    final formats = <String>{};
    final expected = editionQualifiers(raw, broadcasts: formats);
    if (!expected.containsAll(editionQualifiers(episodeTitle, episode: true, broadcasts: formats)) ||
        (detail.isNotEmpty && !expected.containsAll(editionQualifiers(detail, broadcasts: formats))) ||
        [searchType, detailType].any((value) => value.isNotEmpty &&
            !expected.containsAll(editionQualifiers(value, typeField: true, broadcasts: formats))) ||
        formats.length > 1 || movie == true && formats.contains('ona')) {
      return false;
    }
    if (detail.isEmpty) return true;
    final season = AnimeAliasCatalog.seasonNumberFor(cleanProviderTitle(detail));
    return (season == null || season == AnimeAliasCatalog.seasonNumberFor(cleanProviderTitle(raw))) &&
        (!_namedEdition.hasMatch(detail) || compatibleEdition(raw, detail));
  }

  static final _structure = RegExp(
    r'^(?:' '$_explicitOrdinal' r'|第\s*[零〇一二三四五六七八九十百兩两\d]+\s*[季期部章]|'
    r'(?:season|part|cour|s)\s*\.?\s*\d+|\d+)',
    caseSensitive: false,
  );
  static const _technicalToken =
      r'(?:\d{3,4}\s*[x×]\s*\d{3,4}|\d{3,4}[pi]|[248]k|hdr\d*|hevc|avc|av1|vp9|'
      r'x26[45]|h\.?26[45]|(?:10|8)bit|aac|flac|ac3|dts|opus|remux|raw|'
      r'(?:(?:中日|简繁|简体|繁体|双语|中文|英文|日文|内嵌|内封|外挂|官方|精校|特效|中英|简中|繁中|繁日|简日)*(?:无字幕|字幕|[简繁]体中文)|'
      r'[繁简中日英双多官内嵌封外挂特精生熟无]{1,6}(?:双语|中英|中日|简繁|繁日|简日|中文|日文|英文|语|文|字幕|字)|'
      r'简中|繁中|内封|生肉|熟肉|简体|繁体|简繁|内嵌|外挂)(?=$|[\s\p{P}\p{S}])|'
      r'chs|cht|gb|big5|jpsc|jptc|sc|tc|sub|ass|srt|web-dl|(?:web|bd)(?:rip)?)(?![a-z0-9])';
  static final _technical = RegExp(_technicalToken, unicode: true, caseSensitive: false);
  static const _revisionToken = r'(?:v(?:er\.?)?\s*\d+|改|修正|end|fin|完)';
  static final _revision = RegExp(
    '$_revisionToken' r'(?=$|[\s\p{P}\p{S}]|v\d|改|修正|end|fin|完)',
    unicode: true, caseSensitive: false,
  );
  static final _releaseSuffix = RegExp(
    r'(?:^|[\s\p{P}\p{S}]+)(' '$_technicalToken|$_revisionToken' r')[\s\p{P}\p{S}]*$',
    unicode: true, caseSensitive: false,
  );

  static String _stripReleaseSuffix(String value, {void Function(String)? onToken}) {
    // Peel tokens from the right as well. In edition checks WEB/BD are
    // evidence even when followed by an encode or revision marker.
    while (value.isNotEmpty) {
      final m = _releaseSuffix.firstMatch(value);
      if (m == null) break;
      onToken?.call(m[1]!);
      value = value.substring(0, m.start);
    }
    return value;
  }

  static final _separators = RegExp(r'^[\s\p{P}\p{S}]+', unicode: true);

  static String episodeBody(String label) {
    final text = DanmakuTextConverter.convert(normalizeWidth(label), DanmakuScriptMode.toSimplified).trim()
        .replaceFirst(RegExp(r'^【[^】]+】\s*'), '');
    if (episodeEvidence(text).conflict) return '';
    final body = _stripOrdinals(_stripReleaseSuffix(text).replaceFirst(_separators, ''));
    // Only discard a language or encode prefix if the entire body is metadata.
    var rest = body;
    while (rest.isNotEmpty) {
      final token = _technical.matchAsPrefix(rest);
      if (token == null) return RegExp(r'[\p{L}]', unicode: true).hasMatch(rest) ? body : '';
      rest = _stripOrdinals(rest.substring(token.end).replaceFirst(_separators, ''));
    }
    return '';
  }

  static final _namedEdition = RegExp(
    r'最终季|完结篇|[前后上下]篇|\[\s*re\s*\]|续篇|続編',
    caseSensitive: false,
  );

  // An alias may translate a title, but cannot erase a named installment.
  static bool compatibleEdition(String wanted, String raw) {
    String markers(String value) => _namedEdition.allMatches(
        DanmakuTextConverter.convert(DanmakuMatchScorer.normalizeEditionTokens(value),
            DanmakuScriptMode.toSimplified).toLowerCase(),
      ).map((m) => m[0]!.replaceAll(' ', '')).join();
    return markers(wanted) == markers(raw);
  }

  static String featureName(String title) => DanmakuTextConverter.convert(
      _featureTitle(title), DanmakuScriptMode.toSimplified)
      .replaceFirst(_featureYear, '')
      .replaceAll(_featureMarker, '')
      .replaceAll(_featurePunctuation, '')
      .replaceFirst(RegExp(r'^电锯人'), '链锯人');

  static bool sameFeature(String first, String other) =>
      versionIdentity(first) == versionIdentity(other) && compatibleEdition(first, other) &&
      featureYear(first) == featureYear(other) &&
      featureName(first).isNotEmpty && featureName(first) == featureName(other);

  static String normalizeFeed(String name) => switch (name.trim().toLowerCase()) {
    'dandanplay' => 'dandan',
    'bilibili1' => 'bilibili',
    'qq' => 'tencent',
    final feed => feed,
  };

  static String normalizeWidth(String text) => String.fromCharCodes(
      text.runes.map((c) => c >= 0xff01 && c <= 0xff5e ? c - 0xfee0 : c));

  static bool filmType(String type) => type.split('\n').any((field) => const {
    '剧场版', '电影', '电影版', '动画电影', '剧场アニメ', '映画', 'movie', 'film', 'theatrical',
  }.contains(_normalized(field)));

  static final _featureExtra = RegExp(
    r'预告|預告|予告|特报|特報|番宣|宣传片|宣傳片|花絮|幕后|幕後|访谈|訪談|'
    r'(?:[纯純]|[仅僅][有含]?|只[有含]|背景|原[声聲])\s*音[频頻讯訊乐樂声聲]|音[乐樂]版|'
    r'音[频頻讯訊声聲轨軌]|[无無](?:画面|畫面|视频|視頻|影像|映像)|[画畫]面なし|特典|片[头頭尾]曲|主[题題]曲|插曲|番外|[纯純仅僅](?:声音|聲音)|只有声音|只有聲音|'
    r'原声|原聲|广播剧|廣播劇|ドラマcd|音声のみ|映像なし|コメンタリー|インタビュー|'
    r'(?<![a-z0-9])(?:instrumental|(?:audio|voice|music)[\s_-]*only|no[\s_-]*video|ost|bgm|sound[\s_-]*track|'
    r'audio(?:[\s_-]*track)?|interview|bonus|extras?|behind[\s_-]*the[\s_-]*scenes|'
    r'pv|cm|trailer|teaser|commentary|op|ed|ncop|nced|'
    r'opening|ending|mv|sp|ova|oav|oad|recap)\d*(?![a-z0-9])',
    caseSensitive: false,
  );

  static bool featureExtra(String raw) => [raw, normalizeWidth(raw)].any(
      (s) => special.hasMatch(s) || extraEpisode.hasMatch(s) || _featureExtra.hasMatch(s));

  static final _featureDate = RegExp(
    r'(?<!\d)(?:(?:19|20)\d{2}/\d{1,2}/\d{1,2}|'
    r'(?:19|20)\d{2}-\d{1,2}-\d{1,2}|\d{1,2}/\d{1,2}/(?:19|20)\d{2})(?!\d)',
  );
  static final _featureFraction = RegExp(
    // A compact parenthesized year label (YYYY-M/D) is not a standalone part.
    r'(?<!\d)(?!(?<=\((?:19|20)\d{2}-)\d{1,2}/\d{1,2}\))'
    r'0*([1-9])\s*/\s*0*([2-9])(?!\d)',
  );
  static final _splitFeature = RegExp(
    r'[上中下前后後][集篇編编部卷巻半]|分段|分割|第\s*0?[一二三四五1-9]\s*(?:部分|[部篇編编章卷巻节節])|'
    r'(?<![a-z0-9])(?:part|pt\.?|disc|vol\.?)\s*0*[1-9]\d*(?![a-z0-9])',
    caseSensitive: false,
  );

  static final _numberedFilm = RegExp(
    r'^第\s*0*1\s*[话話集回]\s*(?:剧场版|劇場版)\s+(.+?)\s+第[一二三四1-4]部$',
  );

  static bool featureBinding(String title, String row, {required bool explicit}) {
    if ((!explicit && !mediaKind(title).contains('movie')) ||
        incompatibleFilmTitle(title) || !isVerifiedFeatureEntryTitle(row, catalogue: title) ||
        !detailEditionAgrees(title, '', episodeTitle: row, movie: true)) {
      return false;
    }
    return RegExp(r'正片|本篇|本編|本片').hasMatch(row) ||
        (featureName(row).isNotEmpty && featureName(row) == featureName(title));
  }

  static bool matchesFilm(
    String raw,
    Iterable<String> titles, {
    required int? year,
    Iterable<String> aliases = const [],
    bool requireTag = true,
    String typeDescription = '',
  }) {
    if (year != null && featureYear(raw) != year) return false;
    final type = normalizeWidth(typeDescription);
    if (incompatibleFilmTitle(raw) || incompatibleFilmType(type)) {
      return false;
    }
    if (!movieTag.hasMatch(raw) && !filmType(type)) {
      // Legacy untyped single-item catalogues require an intact exact name.
      if (requireTag || RegExp(r'【(?:TV[^】]*|番剧|日番|WEB|网络放送|OVA|特典)】',
          caseSensitive: false).hasMatch(raw)) {
        return false;
      }
      final name = cleanProviderTitle(raw).toLowerCase();
      return name.isNotEmpty && titles.any((t) => t.trim().toLowerCase() == name);
    }
    final keys = titles.map(featureName).where((key) => key.isNotEmpty).toSet();
    return keys.contains(featureName(raw)) ||
        aliases.any((alias) => keys.contains(featureName(alias)));
  }

  /// Keep an intact film title or a specific season subtitle when a UI
  /// label contains only the franchise name. Never invent a translation.
  static String preferredTitle(
    String primary,
    String fileName, [
    List<String> extraTitles = const [],
  ]) {
    final title = primary.trim();
    final file = MediaTitleSanitizer.parseFilename(fileName);
    final options = [
      title, ...extraTitles.map((t) => t.trim()), file.cleanSeriesTitle,
    ].where((t) => t.isNotEmpty).toSet();
    for (final option in options) {
      if (MediaTitleSanitizer.hasMovieHint(option) &&
          RegExp(r'[A-Za-z]{2,}').hasMatch(option) &&
          RegExp(r'[\u3400-\u9fff]').hasMatch(option) &&
          (title.isEmpty || option == title ||
              MediaTitleSanitizer.buildSearchCandidates(option).contains(title))) {
        return option;
      }
    }
    final specific = options.where((t) =>
        subtitleRoot(t) == title &&
        MediaTitleSanitizer.extractSeasonHint(t) == null &&
        !MediaTitleSanitizer.hasMovieHint(t)).toSet();
    return specific.length == 1 ? specific.single : title;
  }

  // A shortened subtitle is a discovery hint only, never a scoring alias.
  static String? latinSubtitleRoot(String raw) {
    final parts = raw.trim().split(RegExp(r'[:：]'));
    if (parts.length != 2 || parts.last.trim().length < 4) return null;
    final root = parts.first.trim();
    return RegExp(r"^[a-zA-Z][a-zA-Z0-9 .&'-]{3,}$").hasMatch(root)
        ? root : null;
  }

  static bool sameFullTitle(String a, String b) =>
      _titleKey(a).isNotEmpty && _titleKey(a) == _titleKey(b);

  static String? subtitleRoot(String title) =>
      RegExp(r'^((?:[a-zA-Z]+[:：])?[\u3400-\u9fff]+)\s*(?:[:：—–]|\s-\s|\s)\s*(?=[\u3400-\u9fff]{2,})')
          .firstMatch(title.trim())?[1];

  /// Some TV catalogues use only a subtitle to distinguish a sequel.
  /// Accept the complete supplied name, never a franchise or an alias hit.
  static bool exactNamedSeason(String raw, String primary, int expectedSeason) {
    final name = cleanProviderTitle(raw);
    if (expectedSeason <= 1 ||
        !sameFullTitle(name, cleanProviderTitle(primary)) ||
        MediaTitleSanitizer.extractSeasonHint(name) != null ||
        RegExp(r'第\s*[一二三四五六七八九十百\d]+\s*[季部]|\bS\d+\b',
            caseSensitive: false).hasMatch(raw) ||
        RegExp(r'剧场版|总集篇|【(?:电影|OVA|特典)】', caseSensitive: false).hasMatch(raw)) {
      return false;
    }
    return MediaTitleSanitizer.splitMixedScriptTitle(name) != null ||
        RegExp(r'\s(?:[中下]|\S+篇)$').hasMatch(name) ||
        (subtitleRoot(name) != null && RegExp(r'【(?:TV动画|TV|日番)】').hasMatch(raw));
  }

  static final _partSuffix = RegExp(
    r'(?:第\s*(\d+)\s*(?:部分|クール)|\b(?:part|cour)\s*\.?\s*(\d+))\s*$',
    caseSensitive: false,
  );

  // Only the complete sequel name denotes S2. Never promote bare CLANNAD.
  static const _afterStory = 'CLANNAD AFTER STORY';
  static const _afterStoryCn = '团子大家族 第二季';
  static String _editionTitle(String raw) {
    final title = cleanProviderTitle(raw);
    if (title.toLowerCase().startsWith('clannad') && sameFullTitle(title, _afterStory)) {
      return _afterStoryCn;
    }
    return DanmakuMatchScorer.normalizeEditionTokens(title);
  }

  static String? _knownAlias(String title) {
    if (sameFullTitle(title, _afterStory)) return _afterStoryCn;
    if (sameFullTitle(title, _afterStoryCn)) return _afterStory;
    if (title.startsWith('链锯人')) return title.replaceFirst('链锯人', '电锯人');
    if (title.startsWith('电锯人')) return title.replaceFirst('电锯人', '链锯人');
    return null;
  }

  static ({String base, int? season, int? part}) edition(String title) {
    final clean = _editionTitle(title);
    final suffix = _partSuffix.firstMatch(clean);
    final stem = suffix == null ? clean : clean.substring(0, suffix.start).trim();
    return (
      base: baseTitleOf(stem),
      season: MediaTitleSanitizer.extractSeasonHint(stem) ??
          (seasonOf(stem) > 1 ? seasonOf(stem) : null),
      part: suffix == null ? null : int.tryParse(suffix[1] ?? suffix[2]!),
    );
  }

  static ({
    List<String> tier1,
    List<String> tier2,
    List<String> providerAliases,
    String scoringQueryTitle,
    List<String> queryAliases,
    List<String> matchTitles,
  }) buildSearchPlan(
    String primary,
    String fileName, [
    List<String> extraTitles = const <String>[],
    DanmuSearchContext? context,
  ]) {
    extraTitles = {...?context?.aliases, ...extraTitles}.toList(growable: false);
    final preferred = preferredTitle(primary, fileName, extraTitles);
    final trimmedPrimary = !nonTv(preferred) && (featureYear(preferred) != null ||
        RegExp(r'【(?:TV动画|TV動畫|动漫|動畫|动画|番剧|番劇)】').hasMatch(preferred))
        ? cleanProviderTitle(preferred) : preferred;
    final fileClaims = MediaTitleSanitizer.parseFilename(fileName);
    final parsedFileTitle = fileClaims.cleanSeriesTitle.trim();

    final primaryCandidates = trimmedPrimary.isNotEmpty
        ? MediaTitleSanitizer.buildSearchCandidates(trimmedPrimary)
        : const <String>[];
    final fileCandidates = parsedFileTitle.isNotEmpty &&
            parsedFileTitle.toLowerCase() != trimmedPrimary.toLowerCase()
        ? MediaTitleSanitizer.buildSearchCandidates(parsedFileTitle)
        : const <String>[];

    final tier1 = <String>[];
    final tier2 = <String>[];
    final seenKeywords = <String>{};

    bool addKeyword(List<String> target, String? raw) {
      if (seenKeywords.length >= _maxSearchKeywords ||
          (identical(target, tier1) && tier1.length >= 4) ||
          (identical(target, tier2) && tier2.length >= 2)) {
        return false;
      }
      final trimmed = MediaTitleSanitizer.stripSearchDecorations(raw ?? '');
      if (trimmed.isEmpty) return false;
      if (!seenKeywords.add(trimmed.toLowerCase())) return false;
      target.add(trimmed);
      return true;
    }

    final cleanExtraTitles = <String>[];
    final seenExtra = <String>{};
    for (final raw in extraTitles) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;
      if (seenExtra.add(trimmed.toLowerCase())) {
        cleanExtraTitles.add(trimmed);
      }
    }

    final requested = edition(trimmedPrimary);
    final part = requested.part;
    if (part != null) {
      final stem = cleanProviderTitle(trimmedPrimary).replaceFirst(_partSuffix, '').trim();
      addKeyword(tier1, trimmedPrimary);
      addKeyword(tier1, context?.originalTitle);
      addKeyword(tier1, cleanExtraTitles.where((t) =>
          t != trimmedPrimary && t != context?.originalTitle).firstOrNull);
      addKeyword(tier1, '$stem Part $part');
      addKeyword(tier1, '$stem Part$part');
      addKeyword(tier1, stem);
      addKeyword(tier2, stem);
      addKeyword(tier2, '$stem Part$part');
    }
    final movie = MediaTitleSanitizer.hasMovieHint(trimmedPrimary);
    final discoveryTitle = movie
        ? trimmedPrimary.replaceAll(_featureMarker, ' ').replaceAll(RegExp(r'\s+'), ' ').trim()
        : trimmedPrimary;
    final knownAlias = _knownAlias(discoveryTitle);
    if (trimmedPrimary != primary.trim() || movie || knownAlias != null) {
      addKeyword(tier1, trimmedPrimary);
    }
    if (movie) addKeyword(tier1, discoveryTitle);
    addKeyword(tier1, knownAlias);
    if (cleanExtraTitles.isNotEmpty) {
      addKeyword(tier1, cleanExtraTitles.first);
    }
    if (primaryCandidates.isNotEmpty) {
      addKeyword(tier1, primaryCandidates.first);
    }
    // Preserve native-script titles even after a long list of localized aliases.
    final kana = RegExp(r'[\u3040-\u30ff]');
    final latin = RegExp(r'^[a-zA-Z][a-zA-Z0-9 .:!?\-]+$');
    final original = context?.originalTitle.trim().isNotEmpty == true
        ? context!.originalTitle : cleanExtraTitles.where(kana.hasMatch).firstOrNull;
    addKeyword(tier1, original);
    final romanized = cleanExtraTitles.where(latin.hasMatch).firstOrNull;
    if (!latin.hasMatch(trimmedPrimary)) addKeyword(tier1, romanized);
    final root = movie ? null : subtitleRoot(trimmedPrimary) ??
        latinSubtitleRoot(trimmedPrimary);
    final seasonBase = !movie && requested.season != null
        ? baseTitleOf(trimmedPrimary) : null;
    addKeyword(tier1, root);
    addKeyword(tier1, seasonBase);
    if (fileCandidates.isNotEmpty) {
      addKeyword(tier1, fileCandidates.first);
    }
    if (!movie) addKeyword(tier1, subtitleRoot(cleanExtraTitles.firstOrNull ?? trimmedPrimary));
    for (final extra in cleanExtraTitles.skip(1)) {
      addKeyword(tier1, extra);
    }
    addKeyword(tier2, original);
    addKeyword(tier2, root);
    addKeyword(tier2, seasonBase);
    addKeyword(tier2, romanized);
    if (!movie) {
      final core = root ?? seasonBase ?? cleanProviderTitle(trimmedPrimary);
      for (final mode in [DanmakuScriptMode.toSimplified, DanmakuScriptMode.toTraditional]) {
        final converted = DanmakuTextConverter.convert(core, mode);
        if (converted != core) addKeyword(tier2, converted);
      }
    }
    if (context != null || original != null) {
      for (final extra in cleanExtraTitles) {
        addKeyword(tier2, extra);
      }
    }
    for (final candidate in primaryCandidates.skip(1)) {
      addKeyword(tier2, candidate);
    }
    for (final candidate in fileCandidates.skip(1)) {
      addKeyword(tier2, candidate);
    }

    if (tier1.isEmpty && tier2.isEmpty) {
      addKeyword(tier1, _titleFromFileName(fileName));
    }

    final rawScoringBase = trimmedPrimary.isNotEmpty
        ? trimmedPrimary
        : (parsedFileTitle.isNotEmpty
              ? parsedFileTitle
              : (cleanExtraTitles.isNotEmpty
                    ? cleanExtraTitles.first
                    : _titleFromFileName(fileName)));
    final fileSeason = fileClaims.seasonNumber;
    final scoringQueryTitle = rawScoringBase.isNotEmpty &&
            fileSeason != null &&
            fileSeason >= 2 && part == null &&
            edition(rawScoringBase).season == null
        ? '$rawScoringBase S$fileSeason'
        : rawScoringBase;

    final queryAliases = <String>[];
    final seenAliases = <String>{};
    void addAlias(String? raw) {
      final trimmed = (raw ?? '').trim();
      if (trimmed.isEmpty) return;
      if (!seenAliases.add(trimmed.toLowerCase())) return;
      queryAliases.add(trimmed);
    }

    addAlias(knownAlias);
    for (final extra in cleanExtraTitles) {
      addAlias(extra);
    }
    for (final candidate in primaryCandidates) {
      addAlias(candidate);
    }
    for (final candidate in fileCandidates) {
      addAlias(candidate);
    }
    addAlias(parsedFileTitle);

    final matchTitles = <String>[
      if (trimmedPrimary.isNotEmpty) trimmedPrimary,
      if (trimmedPrimary != primary.trim() && primary.trim().isNotEmpty)
        primary.trim(),
      ...queryAliases,
    ];

    // Only try a full, supplied alias or a known equivalent after a hit.
    // Franchise roots and generated season/Part queries are discovery only.
    final providerAliases = <String>{
      for (final alias in [?original, ?knownAlias, ...cleanExtraTitles])
        MediaTitleSanitizer.stripSearchDecorations(alias),
    };
    providerAliases.removeWhere((name) =>
        !seenKeywords.contains(name.toLowerCase()) ||
        name == root || name == seasonBase || nonTv(name) ||
        name.toLowerCase() == MediaTitleSanitizer.stripSearchDecorations(trimmedPrimary).toLowerCase());
    return (
      tier1: tier1,
      tier2: tier2,
      providerAliases: providerAliases.toList(growable: false),
      scoringQueryTitle: scoringQueryTitle,
      queryAliases: queryAliases,
      matchTitles: matchTitles,
    );
  }

  static String _titleFromFileName(String fileName) {
    var value = fileName;
    value = value.replaceAll(RegExp(r'\[[^\]]*\]'), ' ');
    value = _preserveEdition(value);
    value = value.replaceAll(RegExp(r'【[^】]*】'), ' ');
    value = value.replaceAll(RegExp(r'\([^)]*\)'), ' ');
    value = value.replaceAll(RegExp(r'（[^）]*）'), ' ');
    value = value.replaceAll(RegExp(r'\.[A-Za-z0-9]{1,5}$'), ' ');
    value = value.replaceAll(RegExp(r'\s+-\s+\d+.*$'), ' ');
    return value.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static List<String> titleBases(List<String> titles) {
    final bases = <String>[];
    final seenBases = <String>{};
    void addBase(String raw) {
      final base = baseTitleOf(raw);
      if (base.isEmpty || !seenBases.add(base)) return;
      bases.add(base);
    }

    for (final raw in titles) {
      addBase(raw);
      final split = MediaTitleSanitizer.splitMixedScriptTitle(raw);
      if (split != null) {
        addBase(split.cjkSegment);
        addBase(split.spacedFullTitle);
        final latinAlphaNum =
            split.latinSegment.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
        if (latinAlphaNum.length >= 4) {
          addBase(split.latinSegment);
        }
      }
    }
    return bases;
  }

  static String _preserveEdition(String value) =>
      value.replaceAllMapped(
      RegExp(r'[【（(]([^）)】]+)[）)】]'),
      (m) {
        final tag = m[1]!.trim();
        if (_seasonTag.hasMatch(tag) || _partSuffix.hasMatch(tag) ||
            RegExp(r'^0*[1-9]\s*/\s*0*[2-9]$').hasMatch(tag) ||
            RegExp(r'^(?:re|导演剪辑版|導演剪輯版|重制版|重製版)$', caseSensitive: false).hasMatch(tag) ||
            RegExp(r'最终季|最終季|篇$|^Final Season$', caseSensitive: false).hasMatch(tag)) {
          return ' $tag ';
        }
        return m[0]!;
      },
    );

  static String cleanProviderTitle(String raw) {
    var value = raw.trim();
    // A leading lenticular bracket can be the actual name (【我推的孩子】).
    value = value.replaceFirstMapped(
      RegExp(r'^【([^】]+)】(?=\s*(?:$|第|\(|（|【))'),
      (m) => m[1]!,
    );
    value = _preserveEdition(value)
        .replaceAll(RegExp(r'【[^】]*】'), ' ')
        .replaceAllMapped(RegExp(r'[（(]([上中下])[）)]'), (m) => ' ${m[1]}')
        .replaceAll(RegExp(r'（[^）]*）'), ' ')
        .replaceAll(RegExp(r'\([^)]*\)'), ' ')
        .replaceAll(RegExp(r'\bfrom\s+\S+\s*$', caseSensitive: false), ' ');
    return value.replaceFirst(_presentation, '').replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static final _presentation = RegExp(
    r'(?:\s*(?:TV版|无修(?:版)?|無修(?:版)?|(?<![a-z])BD(?:版)?|'
    r'国[语配]|國[語配]|中配|中文配音|普通话|日[語语])(?:版)?\s*)+$',
    caseSensitive: false,
  );

  /// Compare the complete edition. Provider decorations are optional on the
  /// detail response, but any supplied qualifier must agree with the pick.
  static bool sameCatalogue(String expected, String actual,
      {String source = '', bool requireEvidence = false}) {
    if (requireEvidence && !sameQualifiers(expected, actual)) return false;
    final a = cleanProviderTitle(expected);
    final b = cleanProviderTitle(actual);
    if (a.isEmpty || b.isEmpty || !sameFullTitle(a, b)) return false;
    final feed = RegExp(r'\bfrom\s+(\S+)$', caseSensitive: false);
    final wanted = feed.firstMatch(expected)?[1];
    final returned = feed.firstMatch(actual)?[1] ?? source;
    if (wanted != null && (requireEvidence || returned.isNotEmpty) && wanted != returned) {
      return false;
    }
    final year = featureYear(expected);
    final other = featureYear(actual);
    if (year != null && (requireEvidence || other != null) && year != other) return false;
    return !nonTv(actual) || nonTv(expected);
  }

  static bool manualMatch(String keyword, String title, String type) {
    if (!nonTv(keyword) && (nonTv(title, type) ||
        _liveAction.hasMatch(title))) {
      return false;
    }
    final expected = edition(keyword);
    final hit = edition(title);
    if (expected.part != null && expected.part != hit.part) return false;
    if (expected.season != null && expected.season != hit.season) return false;
    if (expected.part == null && (hit.part ?? 1) > 1 ||
        expected.season == null && (hit.season ?? 1) > 1) {
      return false;
    }
    return true;
  }

  static String baseTitleOf(String raw) {
    var value = _editionTitle(raw);
    value = value.replaceAll(
      RegExp(r'第\s*[一二三四五六七八九十百\d]+\s*[季部期]\s*$'),
      ' ',
    );
    value = value.replaceAll(
      RegExp(r'\d+(?:st|nd|rd|th)?\s*season\s*$', caseSensitive: false),
      ' ',
    );
    value = value.replaceAll(
      RegExp(r'(?:\b(?:Season|S)\s*\d+|[Ⅰ-Ⅹ]|(?<![a-z])(II|III|IV|VI{0,3}|IX|X))\s*$', caseSensitive: false),
      ' ',
    );
    return value
        .replaceAll(RegExp(r'[？?！!]+$'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .toLowerCase();
  }

  static int seasonOf(String raw) {
    final clean = _editionTitle(raw);
    final roman = RegExp(r'[Ⅰ-Ⅹ](?=\s|$)').firstMatch(clean);
    if (roman != null) return roman[0]!.codeUnitAt(0) - 0x2160 + 1;
    final trailing = RegExp(r'[\u3400-\u9fff](II|III|IV|VI{0,3}|IX)$').firstMatch(clean);
    if (trailing != null) {
      return MediaTitleSanitizer.extractSeasonHint('Series ${trailing[1]}') ?? 1;
    }
    final chinese = RegExp(r'第\s*([一二三四五六七八九十百\d]+)\s*(?:季|期|部(?!分))')
        .firstMatch(clean);
    if (chinese != null) {
      final parsed = _parseNumberToken(chinese.group(1)!);
      if (parsed > 0) return parsed;
    }
    final latin =
        RegExp(r'(?:Season|S)\s*(\d+)', caseSensitive: false).firstMatch(clean);
    if (latin != null) {
      final parsed = int.tryParse(latin.group(1)!);
      if (parsed != null && parsed > 0) return parsed;
    }
    return MediaTitleSanitizer.extractSeasonHint(clean) ?? 1;
  }

  static int _parseNumberToken(String token) {
    final asInt = int.tryParse(token);
    if (asInt != null) return asInt;
    const digits = <String, int>{
      '一': 1,
      '二': 2,
      '三': 3,
      '四': 4,
      '五': 5,
      '六': 6,
      '七': 7,
      '八': 8,
      '九': 9,
    };
    if (token == '十') return 10;
    if (token.contains('十')) {
      final parts = token.split('十');
      final tens = parts.first.isEmpty ? 1 : (digits[parts.first] ?? 0);
      final ones = parts.length > 1 && parts[1].isNotEmpty
          ? (digits[parts[1]] ?? 0)
          : 0;
      return tens * 10 + ones;
    }
    return digits[token] ?? 0;
  }

  // A translated cour can carry its part marker on the alias as well.
  // Match the complete title, retaining seasons, subtitles and qualifiers.
  static bool namesCour(String primary, String raw, List<String> aliases) {
    final part = edition(raw).part;
    if (part == null || part < 2 || edition(primary).part != null) return false;
    final wanted = _titleKey(primary);
    if (wanted.isEmpty) return false;
    return [raw, ...aliases].any((title) {
      final candidate = edition(title).part;
      if (candidate != null && candidate != part) return false;
      final stem = cleanProviderTitle(title).replaceFirst(_partSuffix, '');
      return _titleKey(stem) == wanted;
    });
  }

  static String _titleKey(String title) =>
      DanmakuTextConverter.convert(MediaTitleSanitizer.normalizeTitleSymbols(title),
              DanmakuScriptMode.toSimplified).toLowerCase()
          .replaceAll(RegExp(r'[\s\p{P}\u200b△〜～~☆★♪♥・]+', unicode: true), '')
          .replaceFirst(RegExp(r'^电锯人'), '链锯人');

  static bool similarTitle(
    String queryBase,
    String candidateBase,
    List<String> aliases,
  ) {
    if (queryBase.isEmpty || candidateBase.isEmpty) return false;
    bool matches(String a, String b) {
      if (a.isEmpty || b.isEmpty) return false;
      if (a == b) return true;
      // Substrings also admit unrelated shows, sequels and film compilations.
      // Keep script splitting below, but compare complete normalized names.
      final left = _titleKey(a);
      return left.isNotEmpty && left == _titleKey(b);
    }

    if (matches(queryBase, candidateBase)) return true;
    final candidateSplit =
        MediaTitleSanitizer.splitMixedScriptTitle(candidateBase);
    if (candidateSplit != null) {
      final cjk = baseTitleOf(candidateSplit.cjkSegment);
      final latin = baseTitleOf(candidateSplit.latinSegment);
      final latinAlphaNum =
          latin.replaceAll(RegExp(r'[^a-z0-9]'), '');
      if (matches(queryBase, cjk) ||
          (latinAlphaNum.length >= 4 && matches(queryBase, latin))) {
        return true;
      }
    }
    for (final alias in aliases) {
      final aliasBase = baseTitleOf(alias);
      if (matches(queryBase, aliasBase)) return true;
      final aliasSplit = MediaTitleSanitizer.splitMixedScriptTitle(aliasBase);
      if (aliasSplit != null) {
        final cjk = baseTitleOf(aliasSplit.cjkSegment);
        final latin = baseTitleOf(aliasSplit.latinSegment);
        final latinAlphaNum =
            latin.replaceAll(RegExp(r'[^a-z0-9]'), '');
        if (matches(queryBase, cjk) ||
            (latinAlphaNum.length >= 4 && matches(queryBase, latin))) {
          return true;
        }
      }
    }
    return false;
  }
}
