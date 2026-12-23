import 'dart:async';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../bangumi_discovery_cache.dart';
import 'catalog_models.dart';
import 'proxy_transport.dart';
import 'request_transport.dart';

/// Rating distribution returned by Bangumi `/v0/subjects/{id}`.
class BangumiSubjectRating {
  const BangumiSubjectRating({
    required this.score,
    required this.total,
    this.rank,
    this.counts = const <int, int>{},
  });

  final double score;
  final int total;
  final int? rank;

  /// 1..10 score bucket -> vote count.
  final Map<int, int> counts;

  int countFor(int bucket) => counts[bucket] ?? 0;
}

/// Single tag entry from Bangumi `/v0/subjects/{id}`.
class BangumiSubjectTag {
  const BangumiSubjectTag({required this.name, required this.count});

  final String name;
  final int count;
}

List<BangumiSubjectCandidate> mergeSearchResults(Iterable<BangumiSubjectCandidate> items) {
  final byId = <int, BangumiSubjectCandidate>{};
  for (final item in items) {
    if (item.id > 0) byId[item.id] = mergeSearchItem(byId[item.id] ?? item, item);
  }
  return List.unmodifiable(byId.values);
}

BangumiSubjectCandidate mergeSearchItem(BangumiSubjectCandidate item, BangumiSubjectCandidate? previous) {
  if (previous == null) return item;
  final merged = mergeBangumiAliases(item, previous);
  final tags = {...item.seriesTags, ...previous.seriesTags};
  final date = item.seriesAirDate ?? previous.seriesAirDate;
  return withSearchMetadata(merged, tags, date);
}

/// Collection statistics from Bangumi `/v0/subjects/{id}`.
class BangumiSubjectCollectionStats {
  const BangumiSubjectCollectionStats({
    this.collect = 0,
    this.doing = 0,
    this.wish = 0,
    this.onHold = 0,
    this.dropped = 0,
  });

  final int collect;
  final int doing;
  final int wish;
  final int onHold;
  final int dropped;
}

/// Rich metadata for the v1.2.0 WorkDetailView fetched from Bangumi `/v0/subjects/{id}`.
class BangumiSubjectDetail {
  BangumiSubjectDetail({
    required this.subjectId,
    this.name = '',
    this.nameCn = '',
    this.platform = '',
    this.aliases = const [],
    this.summary = '',
    this.date = '',
    this.eps = 0,
    this.studio,
    this.coverUrl,
    this.rating,
    List<BangumiSubjectTag> tags = const <BangumiSubjectTag>[],
    this.collection = const BangumiSubjectCollectionStats(),
  }) : tags = List.unmodifiable(tags);

  final int subjectId;
  final String name;
  final String nameCn;
  final String platform;
  final List<String> aliases;
  static bool _movieLabel(String value) =>
      const {'剧场版', '劇場版', '电影版', '電影版', '电影', '電影', '映画', 'movie'}.contains(value.trim().toLowerCase());

  bool get isMovie =>
      eps <= 1 &&
      (_movieLabel(platform) ||
          tags.any((tag) => _movieLabel(tag.name)) ||
          MediaTitleSanitizer.hasMovieHint(name) ||
          MediaTitleSanitizer.hasMovieHint(nameCn));

  final String summary;
  final String date;
  final int eps;
  final String? studio;
  final String? coverUrl;
  final BangumiSubjectRating? rating;
  final List<BangumiSubjectTag> tags;
  final BangumiSubjectCollectionStats collection;

  static BangumiSubjectDetail? tryParse(Map<Object?, Object?>? raw) {
    if (raw == null) return null;
    final idRaw = raw['id'];
    final subjectId = idRaw is num ? idRaw.toInt() : 0;
    if (subjectId <= 0) return null;

    final name = raw['name'] is String ? (raw['name']! as String).trim() : '';
    final nameCn = raw['name_cn'] is String ? (raw['name_cn']! as String).trim() : '';
    final platform = raw['platform'] is String ? (raw['platform']! as String).trim() : '';
    final summary = raw['summary'] is String ? (raw['summary']! as String).trim() : '';
    final date = raw['date'] is String ? (raw['date']! as String).trim() : '';
    final epsRaw = raw['total_episodes'] ?? raw['eps'];
    final eps = epsRaw is num ? epsRaw.toInt() : 0;

    String? coverUrl;
    final images = raw['images'];
    if (images is Map<Object?, Object?>) {
      for (final key in const <String>['large', 'common', 'medium', 'grid']) {
        final value = images[key];
        if (value is String && value.trim().isNotEmpty) {
          coverUrl = bangumiCoverUrl(value);
          break;
        }
      }
    }

    BangumiSubjectRating? rating;
    final ratingRaw = raw['rating'];
    if (ratingRaw is Map<Object?, Object?>) {
      final score = ratingRaw['score'] is num ? (ratingRaw['score']! as num).toDouble() : 0.0;
      final total = ratingRaw['total'] is num ? (ratingRaw['total']! as num).toInt() : 0;
      final rank = ratingRaw['rank'] is num ? (ratingRaw['rank']! as num).toInt() : null;
      final counts = <int, int>{};
      final countMap = ratingRaw['count'];
      if (countMap is Map<Object?, Object?>) {
        for (var i = 1; i <= 10; i++) {
          final v = countMap['$i'] ?? countMap[i];
          counts[i] = v is num ? v.toInt() : 0;
        }
      }
      if (score > 0 || total > 0 || counts.values.any((c) => c > 0)) {
        rating = BangumiSubjectRating(
          score: score,
          total: total,
          rank: rank != null && rank > 0 ? rank : null,
          counts: Map<int, int>.unmodifiable(counts),
        );
      }
    }

    final tags = <BangumiSubjectTag>[];
    final tagsRaw = raw['tags'];
    if (tagsRaw is List<Object?>) {
      for (final item in tagsRaw) {
        if (item is String && item.trim().isNotEmpty) {
          tags.add(BangumiSubjectTag(name: item.trim(), count: 0));
          continue;
        }
        if (item is! Map<Object?, Object?>) continue;
        final tagName = item['name'] is String ? (item['name']! as String).trim() : '';
        if (tagName.isEmpty) continue;
        final count = item['count'] is num ? (item['count']! as num).toInt() : 0;
        tags.add(BangumiSubjectTag(name: tagName, count: count));
      }
      tags.sort((a, b) => b.count.compareTo(a.count));
    }

    var collection = const BangumiSubjectCollectionStats();
    final colRaw = raw['collection'];
    if (colRaw is Map<Object?, Object?>) {
      int readInt(String key) => colRaw[key] is num ? (colRaw[key]! as num).toInt() : 0;
      collection = BangumiSubjectCollectionStats(
        collect: readInt('collect'),
        doing: readInt('doing'),
        wish: readInt('wish'),
        onHold: readInt('on_hold'),
        dropped: readInt('dropped'),
      );
    }

    String? studio;
    final infobox = raw['infobox'];
    if (infobox is List<Object?>) {
      for (final entry in infobox) {
        if (entry is! Map<Object?, Object?>) continue;
        final key = entry['key'] is String ? (entry['key']! as String).trim() : '';
        if (key != '动画制作' && key != '制作') continue;
        final value = entry['value'];
        if (value is String && value.trim().isNotEmpty) {
          studio = value.trim();
          if (key == '动画制作') break;
        } else if (value is List<Object?>) {
          final parts = <String>[];
          for (final item in value) {
            if (item is Map<Object?, Object?>) {
              final v = item['v'];
              if (v is String && v.trim().isNotEmpty) parts.add(v.trim());
            } else if (item is String && item.trim().isNotEmpty) {
              parts.add(item.trim());
            }
          }
          if (parts.isNotEmpty) {
            studio = parts.join(' / ');
            if (key == '动画制作') break;
          }
        }
      }
    }

    return BangumiSubjectDetail(
      aliases: parseCandidate(raw)?.aliases ?? const [],
      subjectId: subjectId,
      name: name,
      nameCn: nameCn,
      platform: platform,
      summary: summary,
      date: date,
      eps: eps,
      studio: studio,
      coverUrl: coverUrl,
      rating: rating,
      tags: tags,
      collection: collection,
    );
  }
}

BangumiSubjectCandidate? parseCandidate(Object? raw) {
  if (raw is! Map<Object?, Object?>) return null;
  final id = raw['id'];
  final name = raw['name'];
  if (id is! int || id <= 0 || name is! String) return null;
  final nameCn = switch (raw['name_cn']) {
    final String value => value.trim(),
    _ => '',
  };
  final aliases = <String>{};
  void addAlias(Object? value) {
    if (value is! String) return;
    final alias = value.trim();
    if (alias.isEmpty) return;
    if (alias.contains('、') || alias.contains('；')) {
      for (final part in alias.split(RegExp(r'[、；]+'))) {
        final trimmedPart = part.trim();
        if (trimmedPart.isNotEmpty) aliases.add(trimmedPart);
      }
    } else {
      aliases.add(alias);
    }
  }

  final legacyAliases = raw['aliases'];
  if (legacyAliases is List<Object?>) {
    legacyAliases.forEach(addAlias);
  }
  final infobox = raw['infobox'];
  if (infobox is List<Object?>) {
    for (final field in infobox.whereType<Map<Object?, Object?>>()) {
      final key = field['key'];
      if (key is! String || !const {'别名', '別名', '英文名', '中文名', '其他名称', '罗马字'}.contains(key.trim())) {
        continue;
      }
      final value = field['value'];
      if (value is List<Object?>) {
        for (final item in value) {
          addAlias(item is Map ? item['v'] : item);
        }
      } else {
        addAlias(value);
      }
    }
  }
  final images = raw['images'];
  String? coverUrl;
  if (images is Map<Object?, Object?>) {
    for (final size in const ['large', 'medium', 'common', 'grid']) {
      final image = images[size];
      coverUrl = MediaDisplayInfo.normalizeCoverUrl(bangumiCoverUrl(image));
      if (coverUrl != null) break;
    }
  }
  double? score;
  int? rank;
  final rating = raw['rating'];
  if (rating is Map<Object?, Object?>) {
    final rawScore = rating['score'];
    if (rawScore is num && rawScore.isFinite && rawScore > 0) {
      score = rawScore.toDouble();
    }
    final rawRank = rating['rank'];
    if (rawRank is int && rawRank > 0) {
      rank = rawRank;
    }
  }
  if (rank == null) {
    final topRank = raw['rank'];
    if (topRank is int && topRank > 0) rank = topRank;
  }
  final candidate = BangumiSubjectCandidate(
    id: id,
    name: name,
    nameCn: nameCn,
    episodeCount: raw['eps'] is int ? raw['eps'] as int : null,
    type: raw['type'] is int ? raw['type'] as int : 2,
    aliases: List<String>.unmodifiable(aliases),
    coverUrl: coverUrl,
    score: score,
    rank: rank,
  );
  final series = <String>{};
  for (final key in const ['tags', 'meta_tags', 'metaTags']) {
    final values = raw[key];
    if (values is! List) continue;
    for (final entry in values) {
      final value = entry is Map ? entry['name'] : entry;
      if (value is! String) continue;
      final tag = value.trim();
      if (tag.length > 2 && tag.endsWith('系列')) series.add(tag);
    }
  }
  final date = parseBangumiDate(raw['date'] ?? raw['air_date']);
  return withSearchMetadata(candidate, series, date);
}

/// Rich subject requests and the identities established by their responses.
final class BangumiSubjectDetails {
  BangumiSubjectDetails(this._requests, this._clock);

  final BangumiRequests _requests;
  final DateTime Function() _clock;
  String get baseUrl => _requests.baseUrl;

  int? malId(String root, int id) => _malIds[(root, id)];
  int episodeCount(String root, int id) => _sessionDetailCache[(root, id)]?.$2.eps ?? 0;

  /// Redirects are evidence of an obsolete binding. Never follow Location.
  Future<BangumiSubjectLookup> lookupAnimeSubject(int id, {Future<void>? abortTrigger}) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    final rich = _detailFlights[(baseUrl, bangumiNetwork.bangumiScopeRevision, id)];
    if (rich != null) {
      final detail = await (abortTrigger == null ? rich : Future.any([rich, abortTrigger.then((_) => null)]));
      if (detail != null) {
        return (
          subject: BangumiSubjectCandidate(
            id: id,
            name: detail.name,
            nameCn: detail.nameCn,
            episodeCount: detail.eps,
            aliases: detail.aliases,
            coverUrl: detail.coverUrl,
          ),
          failureReason: null,
          invalid: false,
        );
      }
      if (await BangumiAbortWatcher(abortTrigger).settled()) {
        return (subject: null, failureReason: 'bangumi_subject_unavailable', invalid: false);
      }
    }
    final request = http.AbortableRequest(
      'GET',
      Uri.parse('$baseUrl/v0/subjects/$id'),
      abortTrigger: abortTrigger,
    )..followRedirects = false;
    final response = await _requests.readResponse(request);
    if (const {301, 302, 303, 307, 308}.contains(response.status)) {
      return (subject: null, failureReason: 'bangumi_subject_redirect', invalid: true);
    }
    if (response.status == 404 || response.status == 410) {
      return (subject: null, failureReason: 'bangumi_subject_missing', invalid: true);
    }
    final actualId = response.body?['id'];
    if (actualId is int && actualId != id) {
      return (subject: null, failureReason: 'bangumi_subject_id_mismatch', invalid: true);
    }
    final subject = parseCandidate(response.body);
    return (
      subject: subject,
      failureReason: subject == null ? 'bangumi_subject_unavailable' : null,
      invalid: false,
    );
  }

  final _malIds = <(String, int), int>{};
  static int? _linkedMalId(Map<Object?, Object?> body) {
    final fields = body['infobox'];
    if (fields is! List) return null;
    final ids = <int>{};
    for (final field in fields.whereType<Map<Object?, Object?>>()) {
      final value = field['value'];
      for (final entry in value is List ? value : [value]) {
        final raw = entry is Map ? entry['v'] : entry;
        if (raw is! String) continue;
        final link = RegExp(r'^https?://(?:www\.)?myanimelist\.net/anime/([1-9]\d*)(?:[/?#]|$)')
            .firstMatch(raw.trim());
        final id = int.tryParse(link?.group(1) ?? '');
        if (id != null) ids.add(id);
      }
    }
    return ids.length == 1 ? ids.single : null;
  }

  final _sessionDetailCache = <(String, int), (DateTime, BangumiSubjectDetail)>{};
  final _detailFlights = <(String, int, int), Future<BangumiSubjectDetail?>>{};

  // Rich requests must never subscribe to history's title-only projection.
  Future<BangumiSubjectDetail?> streamSubjectDetail(
    int id, {
    required Future<BangumiSubjectDetail?> Function(int, {bool bypassCache}) fetchDetail,
    Future<void>? abortTrigger,
    required bool bypassCache,
  }) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    final key = (baseUrl, bangumiNetwork.bangumiScopeRevision, id);
    if (bypassCache) _detailFlights.remove(key);
    final flight = _detailFlights.putIfAbsent(key, () {
      late final Future<BangumiSubjectDetail?> pending;
      pending = fetchDetail(id, bypassCache: bypassCache)
          .then(
            (value) => key.$2 == bangumiNetwork.bangumiScopeRevision && value?.subjectId == id ? value : null,
          )
          .whenComplete(() {
            if (identical(_detailFlights[key], pending)) _detailFlights.remove(key);
          });
      return pending;
    });
    return abortTrigger == null ? flight : Future.any([flight, abortTrigger.then((_) => null)]);
  }

  Future<BangumiSubjectDetail?> fetchSubjectDetail(
    int subjectId, {
    Future<void>? abortTrigger,
    required bool bypassCache,
  }) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    if (subjectId <= 0) return null;
    final key = (baseUrl, subjectId);
    final cached = _sessionDetailCache[key];
    if (!bypassCache && cached != null && _clock().difference(cached.$1) < const Duration(minutes: 10)) {
      return cached.$2;
    }
    try {
      final request = http.AbortableRequest(
        'GET',
        Uri.parse('$baseUrl/v0/subjects/$subjectId'),
        abortTrigger: abortTrigger,
      )..followRedirects = false;
      final response = await _requests.readResponse(request);
      if (response.status != 200 || response.body == null) return null;
      final body = response.body!;
      if (body['id'] != subjectId || (body.containsKey('type') && body['type'] != 2)) {
        return null;
      }
      final detail = BangumiSubjectDetail.tryParse(body);
      if (detail != null && detail.subjectId == subjectId) {
        if (bypassCache || identical(_sessionDetailCache[key], cached)) {
          _malIds.remove(key);
          final mal = _linkedMalId(response.body!);
          if (mal != null) _malIds[key] = mal;
          if (_sessionDetailCache.length >= 256) {
            _sessionDetailCache.remove(_sessionDetailCache.keys.first);
          }
          _sessionDetailCache[key] = (_clock(), detail);
        }
      }
      return detail;
    } catch (_) {
      return null;
    }
  }
}
