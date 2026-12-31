import 'dart:convert';
import 'dart:typed_data';

import 'package:vela_core/vela_core.dart';

import 'danmaku_parser.dart';
import 'danmu_api_models.dart';
import 'danmu_search_terms.dart';

/// A single HTTP search response. Only the validated final document settles
/// the request. Legacy JSON and committed batches share the same row decoder.
final class DanmuSearchResponse {
  DanmuSearchResponse(
    this.server,
    this.keyword,
    this.generation,
    this._managed,
    this._publish,
  );

  static const mime = 'application/vnd.vela.search+ndjson';
  static const _batchLimit = 512 * 1024;
  final DanmuServer server;
  final String keyword;
  final int generation;
  final bool _managed;
  final void Function(List<DanmuAnimeSearchResult>) _publish;
  final _line = BytesBuilder(copy: false);
  Uint8List? _terminal;
  DanmuPartialEvidence? evidence;
  bool timedOut = false;
  bool rateLimited = false;

  void add(List<int> bytes) {
    var start = 0;
    while (start < bytes.length) {
      if (_terminal != null) throw const FormatException('trailing_frame');
      final end = bytes.indexOf(10, start);
      if (end < 0) {
        _line.add(bytes.sublist(start));
        return;
      }
      _line.add(bytes.sublist(start, end));
      start = end + 1;
      final line = _line.takeBytes();
      // A large line can only be the last one. Decode it via the normal
      // isolate path after EOF. A large batch never reaches a listener.
      if (line.length + 1 > _batchLimit) {
        _terminal = line;
        continue;
      }
      final frame = jsonDecode(utf8.decode(line));
      if (frame is! Map<String, Object?> ||
          frame['success'] != true ||
          frame['animes'] is! List) {
        throw const FormatException('invalid_frame');
      }
      switch (frame['kind']) {
        case 'batch':
          _publish(_rows(frame['animes'], true));
        case 'final':
          _terminal = line;
        default:
          throw const FormatException('unknown_frame');
      }
    }
  }

  Uint8List finish() {
    if (_line.isNotEmpty || _terminal == null) {
      throw const FormatException('missing_final');
    }
    return _terminal!;
  }

  Future<List<DanmuAnimeSearchResult>> parse(Uint8List data) async {
    final streamed = _terminal != null;
    final decoded = await DanmakuParser.decodeJson(
      data,
      allowMalformed: !streamed,
    );
    if (decoded is! Map<String, Object?> ||
        decoded['success'] == false ||
        (streamed &&
            (decoded['kind'] != 'final' ||
                decoded['success'] != true ||
                decoded['animes'] is! List)) ||
        decoded['kind'] == 'batch') {
      throw const FormatException('invalid_search');
    }
    final timeouts = decoded['timedOutSources'];
    final failures = decoded['failedSources'];
    final limited = decoded['rateLimitedSources'];
    timedOut =
        decoded['timedOut'] == true ||
        (timeouts is List && timeouts.isNotEmpty);
    rateLimited = limited is List && limited.isNotEmpty;
    final failed = failures is List && failures.isNotEmpty;
    if (timedOut || rateLimited || failed || decoded['partial'] == true) {
      const known = {
        'dandan',
        'bilibili',
        'bahamut',
        'tencent',
        'iqiyi',
        'youku',
        'imgo',
        'renren',
        'animeko',
      };
      final feeds = timeouts is List
          ? timeouts
                .map(
                  (v) => v is String ? DanmuSearchTerms.normalizeFeed(v) : '',
                )
                .toSet()
          : <String>{};
      evidence = (
        serverUrl: server.url,
        keyword: keyword,
        generation: generation,
        timedOutSources: Set.unmodifiable(feeds.where(known.contains)),
        unidentifiedFailure:
            feeds.isEmpty ||
            !feeds.every(known.contains) ||
            rateLimited ||
            (failures is List &&
                failures.any(
                  (v) =>
                      v is! String ||
                      !feeds.contains(DanmuSearchTerms.normalizeFeed(v)),
                )),
      );
    }
    return _rows(decoded['animes'], streamed);
  }

  // Only a negotiated response reserves this namespace. Check each row
  // before the first publication can occupy an otherwise valid dedupe key.
  static final _reference = RegExp(
    r'^vl1\.([a-zA-Z0-9_-]{1,32})\.([a-zA-Z0-9_-]{1,96})\.[a-zA-Z0-9_-]+$',
  );

  // The last component identifies a particular episode allocation. A new
  // list may rotate it without changing the provider and its catalog key.
  static ({String source, String catalog})? identityOf(String id) {
    if (!DanmakuSeriesBinding.validCatalogId(id)) return null;
    final match = _reference.firstMatch(id);
    if (match == null) return null;
    return (source: match[1]!, catalog: match[2]!);
  }

  List<DanmuAnimeSearchResult> _rows(Object? animes, bool framed) {
    if (animes is! List<Object?>) return const [];

    final results = <DanmuAnimeSearchResult>[];
    for (final raw in animes) {
      if (raw is! Map<Object?, Object?>) continue;
      final rawId = raw['bangumiId'] ?? raw['animeId'];
      final title = (raw['animeTitle']?.toString() ?? '').trim();
      if (rawId == null || title.isEmpty) continue;
      if (framed &&
          ((rawId is! String && rawId is! int) ||
              !DanmakuSeriesBinding.validCatalogId('$rawId') ||
              raw['animeTitle'] is! String)) {
        continue;
      }
      if (_managed && rawId is String && rawId.trim().startsWith('vl1.')) {
        final ref = identityOf(rawId);
        if (ref == null || ref.source != raw['source']) continue;
      }
      final aliasesRaw = raw['aliases'];
      final aliases = aliasesRaw is List<Object?>
          ? aliasesRaw.whereType<String>().toList(growable: false)
          : const <String>[];
      results.add(
        DanmuAnimeSearchResult(
          bangumiId: '$rawId',
          animeTitle: title,
          posterHintUrl: posterHint(raw),
          typeDescription: catalogueType(raw),
          episodeCount: parseBangumiId(raw['episodeCount']) ?? 0,
          source: (raw['source']?.toString() ?? '').trim(),
          aliases: aliases,
          serverUrl: server.url,
          serverLabel: server.label,
        ),
      );
    }
    return results;
  }

  // Both fields may independently qualify the release. Keep a boundary
  // between them so exact type recognition can inspect each original value.
  static String catalogueType(Map<Object?, Object?> data) => {
    for (final key in ['typeDescription', 'type'])
      if (data[key]?.toString().trim() case final String value
          when value.isNotEmpty)
        value,
  }.join('\n');

  static final _poster = RegExp(
    r'^https://assets\.anixplayer\.net/image/poster/(?:small|medium|large)/'
    r'([1-9][0-9]*)-[0-9a-fA-F]{32}\.jpg$',
  );

  // Check the unmodified wire value. Never forward credentials, query
  // parameters, custom ports or a poster belonging to a different release.
  static String? posterHint(Map<Object?, Object?> raw, {bool direct = false}) {
    final url = raw['imageUrl'];
    final id = raw['animeId'];
    if (url is! String || id is! int || _poster.firstMatch(url)?[1] != '$id') {
      return null;
    }
    if (raw['bangumiId'] != null && '${raw['bangumiId']}' != '$id') return null;
    // The sidecar's direct match DTO omits source but keeps the provider suffix.
    if ((!direct || raw['source'] != null) && raw['source'] != 'dandan') {
      return null;
    }
    final title = raw['animeTitle'];
    return title is String && title.endsWith('from dandan') ? url : null;
  }

  static int? parseBangumiId(Object? raw) {
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }
}
