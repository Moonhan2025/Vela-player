import '../../danmaku/danmaku_text_converter.dart';
import '../media_display_info.dart';

import 'identity_data.dart';

String fold(String text) => DanmakuTextConverter.convert(
  MediaTitleSanitizer.normalizeTitleSymbols(text).toLowerCase(),
  DanmakuScriptMode.toSimplified,
);

final _punctuation = RegExp(r'[^\p{L}\p{N}]+', unicode: true);
String titleKey(String title) => fold(title).replaceAll(_punctuation, '');

final _features = {
  for (final entry in featurePatterns.entries) entry.key: RegExp(entry.value),
};
final _year = RegExp(r'(?<!\d)((?:19|20)\d{2})(?!\d|p)');
final _season = RegExp(
  r'第\s*(\d+|[一二三四五六七八九十])\s*[季期]|'
  r'(?<![a-z])s(?:eason)?\s*(\d+|[ivx]+)(?=ep?\d|[^a-z0-9]|$)|'
  r'(\d+)(?:st|nd|rd|th)\s+season\b|'
  r'(?<=[\s.\-]|[^\x00-\x7f])([ivx]+)(?=\s|$|[.\-])',
);
final _part = RegExp(r'(?:part|cour)\s*(\d+|[ivx]+)\b|(前篇|后篇|後篇)');
final _episode = RegExp(
  r'第\s*(\d+(?:\.\d+)?)\s*[集话話]|'
  r'(?<![a-z])(?:ep?|episode)\s*(\d+(?:\.\d+)?)|'
  r'(?:^|[\s\-])(\d+(?:\.\d+)?)(?:v\d+)?(?:\s*-?\s*end)?\s*$',
);
final _tags = RegExp(r'\[([^\]]*)\]|\(([^)]*)\)|【([^】]*)】');
final _technical = RegExp(
  r'(?<![a-z0-9])(?:\d{3,4}[pi]|[xh]\.?26[45]|av1|hevc|aac|flac|'
  r'web[- ]?dl|bdrip|chs|cht|jpn|eng|简中|繁中|简繁|10bit|8bit|v\d+)(?![a-z0-9])',
);
String _token(Match m) => m
    .groups([for (var i = 1; i <= m.groupCount; i++) i])
    .whereType<String>()
    .first;

final class TitleEvidence {
  TitleEvidence._(
    this.base,
    this.year,
    this.season,
    this.part,
    this.episode,
    this.feature,
    this.conflict,
    this.absoluteLabel,
  );
  final String base;
  final int? year, season, part;
  final num? episode;
  final Feature feature;
  final bool conflict, absoluteLabel;

  factory TitleEvidence.parse(String input) {
    final claims = MediaTitleSanitizer.parseFilename(input);
    var text = fold(MediaTitleSanitizer.stripVideoExtension(claims.rawFileName))
        .replaceAll('_', ' ');
    final years = <int>{};
    final types = <Feature>{};
    final seasons = <int>{}, parts = <int>{};
    final episodes = <num>{};
    var conflict = false;
    String ordinal(Match m, Set<int> set) {
      final token = _token(m);
      final n = int.tryParse(token) ?? ordinalWords[token];
      if (n == null || n < 1) {
        conflict = true;
      } else {
        set.add(n);
      }
      return ' ';
    }

    text = text.replaceAllMapped(_year, (m) {
      years.add(int.parse(m[1]!));
      return ' ';
    });
    text = text.replaceAllMapped(_tags, (m) {
      final tag = _token(m).replaceAll(_technical, ' ').trim();
      if (_season.hasMatch(tag) ||
          _part.hasMatch(tag) ||
          _episode.hasMatch(tag) ||
          _features.values.any((p) => p.hasMatch(tag))) {
        return ' $tag ';
      }
      return ' ';
    });
    text = text.replaceAll(_technical, ' ');
    for (final entry in _features.entries) {
      text = text.replaceAllMapped(entry.value, (m) {
        types.add(entry.key);
        return ' ';
      });
    }
    text = text
        .replaceAllMapped(_part, (m) => ordinal(m, parts))
        .replaceAllMapped(_season, (m) => ordinal(m, seasons));
    final absolute = text.contains(RegExp(r'第\s*\d+\s*集'));
    text = text.replaceAllMapped(_episode, (m) {
      // A second E label is season-relative, even when the digits agree.
      if (absolute && m[2] != null) conflict = true;
      final n = num.tryParse(_token(m));
      if (n == null || !n.isFinite) {
        conflict = true;
      } else {
        episodes.add(n);
      }
      return ' ';
    });
    if (seasons.isEmpty && parts.isEmpty && claims.seasonNumber != null) {
      seasons.add(claims.seasonNumber!);
    }
    final episode =
        episodes.firstOrNull ??
        claims.fractionalEpisodeNumber ??
        (parts.isEmpty && seasons.isEmpty ? claims.episodeNumber : null);
    if (episode != null && episode != episode.truncate() && types.isEmpty) {
      types.add(Feature.sp);
    }
    if (types.isEmpty && claims.isMovieHint) types.add(Feature.movie);
    if (types.isEmpty && claims.isSpecialOrExtra) types.add(Feature.extra);
    final base = titleKey(text).isEmpty ? claims.cleanSeriesTitle : text.trim();
    return TitleEvidence._(
      base,
      years.firstOrNull ?? claims.claimedYear,
      seasons.firstOrNull,
      parts.firstOrNull,
      episode,
      types.firstOrNull ?? Feature.regular,
      conflict ||
          [years, seasons, parts, episodes, types].any((s) => s.length > 1),
      absolute,
    );
  }
}
