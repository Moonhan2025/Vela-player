import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../bangumi_series_graph.dart';
import '../../app/stream_play/index.dart' show stripStreamSeasonBaseAlias;
import 'catalog_models.dart';
import 'proxy_transport.dart';
import 'request_transport.dart';
import 'subject_details.dart';

/// Page queries share search variants, graph flights and their ten-minute caches.
final class BangumiDiscoveryFeeds {
  BangumiDiscoveryFeeds(this._requests, this._clock, this._searchUri, this._cachedGraph);

  final BangumiRequests _requests;
  final DateTime Function() _clock;
  final Uri Function() _searchUri;
  final BangumiSeriesGraph? Function(int) _cachedGraph;
  String get baseUrl => _requests.baseUrl;

  Future<List<BangumiSubjectCandidate>> searchAnime(
    String cleanKeyword, {
    Future<void>? abortTrigger,
    required bool bypassCache,
  }) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    final keyword = cleanKeyword.trim();
    if (keyword.isEmpty) return const <BangumiSubjectCandidate>[];
    final key = (baseUrl, keyword, 10, -1);
    final cached = _cachedSearch(key, bypassCache);
    if (cached != null) return cached.items;
    var items = await _searchOnce(keyword, abortTrigger);
    if (items != null && items.isEmpty) {
      final variant = _variant(keyword);
      if (variant != keyword) items = await _searchOnce(variant, abortTrigger);
    }
    if (items == null) return const [];
    final page = BangumiSubjectPage(
      items: List.unmodifiable(items),
      total: items.length,
      limit: 10,
      offset: 0,
      status: BangumiFetchStatus.complete,
      issue: null,
    );
    _rememberSearch(key, page);
    return page.items;
  }

  Future<List<BangumiSubjectCandidate>?> _searchOnce(String keyword, Future<void>? abortTrigger) async {
    final request = http.AbortableRequest('POST', _searchUri(), abortTrigger: abortTrigger)
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode(<String, Object?>{
        'keyword': keyword,
        'filter': <String, Object?>{
          'type': <int>[2],
        },
      });
    final decoded = await _requests.readResponse(request);
    final data = decoded.body?['data'];
    if (data is! List<Object?>) {
      // A transport failure must not become a persisted negative match.
      if (abortTrigger != null) throw const HttpException('Bangumi unavailable');
      return null;
    }
    return [for (final entry in data) ?parseCandidate(entry)];
  }

  // A negative offset distinguishes the title matcher's unpaged endpoint.
  final _pages = <(String, String, int, int), (DateTime, BangumiSubjectPage, String)>{};
  // Keep resolved page-0 variant terms past the 10-minute page TTL and cache eviction.
  final _terms = <(String, String, int), String>{};

  String? _recallTerm((String, String, int) key) {
    final term = _terms.remove(key);
    if (term != null) _terms[key] = term;
    return term;
  }

  void _rememberTerm((String, String, int) key, String keyword, String term) {
    _terms.remove(key);
    if (term == keyword) return;
    _terms[key] = term;
    if (_terms.length > 64) _terms.remove(_terms.keys.first);
  }

  BangumiSubjectPage? _cachedSearch((String, String, int, int) key, bool bypass) {
    final hit = _pages.remove(key);
    if (bypass || hit == null || _clock().difference(hit.$1) >= const Duration(minutes: 10)) return null;
    _pages[key] = hit;
    return hit.$2;
  }

  void _rememberSearch((String, String, int, int) key, BangumiSubjectPage page, [String? term]) {
    _pages[key] = (_clock(), page, term ?? key.$2);
    if (_pages.length > 64) _pages.remove(_pages.keys.first);
  }

  static String _variant(String keyword) {
    final base = stripStreamSeasonBaseAlias(keyword);
    if (base != null && base.isNotEmpty && base != keyword) return base;
    final simple = DanmakuTextConverter.convert(keyword, DanmakuScriptMode.toSimplified);
    return simple != keyword
        ? simple
        : DanmakuTextConverter.convert(keyword, DanmakuScriptMode.toTraditional);
  }

  Future<BangumiSubjectPage> searchPage(
    String cleanKeyword, {
    required bool baseOnly,
    required bool bypassCache,
    required int limit,
    required int offset,
    Future<void>? abortTrigger,
  }) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    final keyword = cleanKeyword.trim();
    if (keyword.isEmpty || limit < 1 || limit > 100 || offset < 0) {
      return Future<BangumiSubjectPage>.value(
        BangumiSubjectPage(
          items: const <BangumiSubjectCandidate>[],
          total: 0,
          offset: offset,
          limit: limit,
          status: BangumiFetchStatus.failed,
          issue: BangumiFetchIssue.invalidArgument,
        ),
      );
    }
    final revision = bangumiNetwork.bangumiScopeRevision;
    final scope = baseOnly ? 'base:$revision:$baseUrl' : baseUrl;
    final key = (scope, keyword, limit, offset);
    final termKey = ('$revision:$scope', keyword, limit);
    final hit = _cachedSearch(key, bypassCache);
    if (hit != null) {
      if (offset == 0) _rememberTerm(termKey, keyword, _pages[key]?.$3 ?? keyword);
      return Future.value(hit);
    }
    Future<BangumiSubjectPage> fetch(String term) => _fetchSubjectPage(
      <String, Object?>{
        'keyword': term,
        'filter': <String, Object?>{
          'type': <int>[2],
        },
      },
      limit: limit,
      offset: offset,
      abortTrigger: abortTrigger,
    );
    // Subsequent pages must follow the same variant as the first page.
    var term = offset > 0 ? (_recallTerm(termKey) ?? keyword) : keyword;
    return fetch(term).then((first) async {
      var page = first;
      if (offset == 0 && first.isComplete && first.items.isEmpty) {
        if (await BangumiAbortWatcher(abortTrigger).settled()) return first;
        term = _variant(keyword);
        if (term != keyword) page = await fetch(term);
      }
      if (baseOnly &&
          (await BangumiAbortWatcher(abortTrigger).settled() ||
              revision != bangumiNetwork.bangumiScopeRevision)) {
        return BangumiSubjectPage(
          items: const [],
          total: 0,
          offset: offset,
          limit: limit,
          status: BangumiFetchStatus.failed,
          issue: BangumiFetchIssue.cancelled,
        );
      }
      if (page.isComplete) {
        if (offset == 0) {
          if (!baseOnly && page.items.isNotEmpty) {
            page = await _withSeasonLinks(page, abortTrigger);
            if (await BangumiAbortWatcher(abortTrigger).settled()) {
              return BangumiSubjectPage(
                items: const [],
                total: 0,
                offset: offset,
                limit: limit,
                status: BangumiFetchStatus.failed,
                issue: BangumiFetchIssue.cancelled,
              );
            }
          }
          _pages.removeWhere((k, _) => k.$1 == key.$1 && k.$2 == keyword && k.$3 == limit && k.$4 > 0);
          if (revision == bangumiNetwork.bangumiScopeRevision) {
            _rememberTerm(termKey, keyword, term);
          }
        }
        _rememberSearch(key, page, term);
      }
      return page;
    });
  }

  final _graphs = <(String, int, int, int), BangumiSeriesGraph>{};
  final _seriesFlights = <(String, int, int, int), SeriesFlight>{};

  (String, int, int, int) _graphKey(int id) => (baseUrl, bangumiNetwork.bangumiScopeRevision, id, 1);

  BangumiSeriesGraph? cachedSeriesGraph(int subjectId) {
    final key = _graphKey(subjectId);
    final hit = _graphs[key];
    if (hit == null || _clock().difference(hit.fetchedAt) >= const Duration(minutes: 10)) {
      _graphs.remove(key);
      return null;
    }
    return hit;
  }

  Future<BangumiSeriesGraph?> fetchSeriesGraph(
    BangumiSubjectCandidate root, {
    required bool bypassCache,
    Future<void>? abortTrigger,
  }) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    if (await BangumiAbortWatcher(abortTrigger).settled()) return null;
    if (root.id <= 0 || root.type != 2 || (root.name.trim().isEmpty && root.nameCn.trim().isEmpty)) {
      return null;
    }
    final key = _graphKey(root.id);
    final hit = _cachedGraph(root.id);
    if (!bypassCache && hit != null) return hit;
    final pending = _seriesFlights[key];
    if (pending != null && !pending.stop.isCompleted) return pending.observe(abortTrigger);
    final flight = _seriesFlights[key] = SeriesFlight();
    final abort = flight.stop.future;
    bool cancelled() => flight.stop.isCompleted || key != _graphKey(root.id);
    final network = bangumiNetwork.bangumiChanges;
    void invalidate() {
      if (!flight.stop.isCompleted && key != _graphKey(root.id)) flight.stop.complete();
    }

    network.addListener(invalidate);
    flight.result =
        buildSeriesGraph(
              root: root,
              clock: _clock,
              cancelled: cancelled,
              merge: mergeSearchItem,
              parse: parseCandidate,
              date: (item) => item.seriesAirDate,
              adjacent: (id) async {
                final response = await _requests.readJson(
                  http.AbortableRequest(
                    'GET',
                    Uri.parse('$baseUrl/v0/subjects/$id/subjects'),
                    abortTrigger: abort,
                  )..followRedirects = false,
                );
                return response.status == 200 && response.body is List ? response.body as List : null;
              },
              heat: () async {
                final name = root.nameCn.trim().isEmpty ? root.name.trim() : root.nameCn.trim();
                final page = await _fetchSubjectPage(
                  {
                    'keyword': stripStreamSeasonBaseAlias(name) ?? name,
                    'sort': 'heat',
                    'filter': {
                      'type': [2],
                    },
                  },
                  limit: 20,
                  offset: 0,
                  abortTrigger: abort,
                  graphHeat: true,
                );
                return page.isComplete ? page.items : null;
              },
            )
            .then((graph) async {
              await Future<void>.microtask(() {});
              if (cancelled()) return null;
              if (graph != null && graph.complete) {
                _graphs[key] = graph;
                if (_graphs.length > 64) _graphs.remove(_graphs.keys.first);
              }
              return graph;
            })
            .catchError((Object _) => null)
            .whenComplete(() {
              network.removeListener(invalidate);
              if (identical(_seriesFlights[key], flight)) _seriesFlights.remove(key);
            });
    return flight.observe(abortTrigger);
  }

  Future<BangumiSubjectPage> _withSeasonLinks(BangumiSubjectPage page, Future<void>? abort) async {
    final first = page.items.where((item) => item.type == 2).firstOrNull;
    if (first == null || await BangumiAbortWatcher(abort).settled()) return page;
    final stop = Completer<void>();
    final signal = Future.any<void>([stop.future, ?abort]);
    final timer = Timer(const Duration(milliseconds: 900), stop.complete);
    try {
      final request = http.AbortableRequest(
        'GET',
        Uri.parse('$baseUrl/v0/subjects/${first.id}/subjects'),
        abortTrigger: signal,
      )..followRedirects = false;
      final rows = await Future.any<Object?>([
        _requests.readJson(request).then((r) => r.status == 200 ? r.body : null),
        signal.then((_) => null),
      ]);
      if (rows is! List) return page;
      final byId = <int, BangumiSubjectCandidate>{};
      for (final item in page.items) {
        byId[item.id] = mergeSearchItem(item, byId[item.id]);
      }
      for (final row in rows.whereType<Map<Object?, Object?>>()) {
        if (row['type'] != 2 ||
            !const {
              '续集',
              '續集',
              '前传',
              '前傳',
              'prequel',
              'sequel',
            }.contains(row['relation']?.toString().trim().toLowerCase())) {
          continue;
        }
        final item = parseCandidate(row);
        if (item == null || (item.name.trim().isEmpty && item.nameCn.isEmpty)) continue;
        byId[item.id] = mergeSearchItem(byId[item.id] ?? item, item);
      }
      return BangumiSubjectPage(
        items: List.unmodifiable(byId.values),
        searchRowCount: page.items.length,
        total: page.total,
        offset: page.offset,
        limit: page.limit,
        status: page.status,
        issue: page.issue,
        httpStatus: page.httpStatus,
      );
    } catch (_) {
      return page;
    } finally {
      timer.cancel();
      if (!stop.isCompleted) stop.complete();
    }
  }

  void cancelSeriesFlights() {
    for (final flight in _seriesFlights.values) {
      if (!flight.stop.isCompleted) flight.stop.complete();
    }
  }

  Future<BangumiSubjectPage> fetchCurrentSeason({
    required int limit,
    required int offset,
    DateTime? now,
    Future<void>? abortTrigger,
  }) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    if (limit < 1 || limit > 100 || offset < 0) {
      return BangumiSubjectPage(
        items: const <BangumiSubjectCandidate>[],
        total: 0,
        offset: offset,
        limit: limit,
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.invalidArgument,
      );
    }
    final page = await _fetchSubjectPage(
      seasonBody(now ?? _clock()),
      limit: limit,
      offset: offset,
      abortTrigger: abortTrigger,
    );
    if (page.status != BangumiFetchStatus.complete) {
      return page;
    }
    final clean = <BangumiSubjectCandidate>[];
    final coverlessUnknown = <BangumiSubjectCandidate>[];
    for (final item in page.items) {
      final hasCover = item.coverUrl != null && item.coverUrl!.trim().isNotEmpty;
      if (item.episodeCount == 0 && !hasCover) {
        continue;
      }
      if (!hasCover && (item.episodeCount ?? 0) <= 0) {
        coverlessUnknown.add(item);
      } else {
        clean.add(item);
      }
    }
    final ordered = <BangumiSubjectCandidate>[...clean, ...coverlessUnknown];
    final current = _clock();
    final target = now ?? current;
    final targetQuarter = target.year * 4 + (target.month - 1) ~/ 3;
    final currentQuarter = current.year * 4 + (current.month - 1) ~/ 3;
    // A genuinely empty first response still uses the schedule fallback for current/past seasons.
    // Future seasons returning HTTP 200 with zero rows are valid empty states (not yet announced).
    final emptyFirst =
        offset == 0 && page.searchRowCount == 0 && targetQuarter <= currentQuarter;
    return BangumiSubjectPage(
      items: List<BangumiSubjectCandidate>.unmodifiable(ordered),
      total: page.total,
      offset: page.offset,
      limit: page.limit,
      searchRowCount: page.searchRowCount,
      status: emptyFirst ? BangumiFetchStatus.failed : page.status,
      issue: emptyFirst ? BangumiFetchIssue.invalidPayload : page.issue,
      httpStatus: page.httpStatus,
    );
  }

  /// On-demand popular anime discovery.
  Future<BangumiSubjectPage> fetchPopular({
    required int limit,
    required int offset,
    Future<void>? abortTrigger,
  }) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    if (limit < 1 || limit > 100 || offset < 0) {
      return Future<BangumiSubjectPage>.value(
        BangumiSubjectPage(
          items: const <BangumiSubjectCandidate>[],
          total: 0,
          offset: offset,
          limit: limit,
          status: BangumiFetchStatus.failed,
          issue: BangumiFetchIssue.invalidArgument,
        ),
      );
    }
    return _fetchSubjectPage(
      <String, Object?>{
        'keyword': '',
        'sort': 'heat',
        'filter': <String, Object?>{
          'type': <int>[2],
        },
      },
      limit: limit,
      offset: offset,
      abortTrigger: abortTrigger,
    );
  }

  /// On-demand weekly calendar discovery.
  Future<BangumiCalendarResult> fetchCalendar({Future<void>? abortTrigger}) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    BangumiCalendarResult failed(BangumiFetchIssue issue, {int? httpStatus}) => BangumiCalendarResult(
      days: const <BangumiCalendarDay>[],
      status: BangumiFetchStatus.failed,
      issue: issue,
      httpStatus: httpStatus,
    );
    final watcher = BangumiAbortWatcher(abortTrigger);
    if (await watcher.settled()) return failed(BangumiFetchIssue.cancelled);
    final request = http.AbortableRequest('GET', Uri.parse('$baseUrl/calendar'), abortTrigger: abortTrigger);
    final response = await _requests.readJson(request);
    if (await watcher.settled()) return failed(BangumiFetchIssue.cancelled);
    if (response.status == 0) {
      return failed(
        response.body is BangumiFetchIssue ? response.body as BangumiFetchIssue : BangumiFetchIssue.offline,
      );
    }
    if (response.status != 200) {
      return failed(BangumiFetchIssue.httpError, httpStatus: response.status);
    }
    final body = response.body;
    if (body is! List<Object?>) return failed(BangumiFetchIssue.invalidPayload);
    final days = <BangumiCalendarDay>[];
    for (final rawDay in body) {
      if (rawDay is! Map<Object?, Object?>) return failed(BangumiFetchIssue.invalidPayload);
      final weekday = rawDay['weekday'];
      final itemsRaw = rawDay['items'];
      if (weekday is! Map<Object?, Object?> || itemsRaw is! List<Object?>) {
        return failed(BangumiFetchIssue.invalidPayload);
      }
      final weekdayId = weekday['id'];
      if (weekdayId is! int || weekdayId < 1 || weekdayId > 7) {
        return failed(BangumiFetchIssue.invalidPayload);
      }
      final items = <BangumiSubjectCandidate>[];
      for (final rawItem in itemsRaw) {
        final candidate = parseCandidate(rawItem);
        if (candidate != null) items.add(candidate);
      }
      final cn = weekday['cn'];
      final en = weekday['en'];
      final ja = weekday['ja'];
      days.add(
        BangumiCalendarDay(
          weekdayId: weekdayId,
          weekdayCn: cn is String ? cn : '',
          weekdayEn: en is String ? en : '',
          weekdayJa: ja is String ? ja : '',
          items: List<BangumiSubjectCandidate>.unmodifiable(items),
        ),
      );
    }
    if (!days.any((day) => day.items.isNotEmpty)) {
      return failed(BangumiFetchIssue.invalidPayload);
    }
    return BangumiCalendarResult(
      days: List<BangumiCalendarDay>.unmodifiable(days),
      status: BangumiFetchStatus.complete,
      issue: null,
    );
  }

  Future<BangumiSubjectPage> _fetchSubjectPage(
    Map<String, Object?> body, {
    bool graphHeat = false,
    required int limit,
    required int offset,
    Future<void>? abortTrigger,
  }) async {
    BangumiSubjectPage failed(BangumiFetchIssue issue, {int? httpStatus}) => BangumiSubjectPage(
      items: const <BangumiSubjectCandidate>[],
      total: 0,
      offset: offset,
      limit: limit,
      status: BangumiFetchStatus.failed,
      issue: issue,
      httpStatus: httpStatus,
    );
    if (limit < 1 || limit > 100 || offset < 0) {
      return failed(BangumiFetchIssue.invalidArgument);
    }
    final watcher = BangumiAbortWatcher(abortTrigger);
    if (await watcher.settled()) return failed(BangumiFetchIssue.cancelled);
    final request =
        http.AbortableRequest(
            'POST',
            Uri.parse('$baseUrl/v0/search/subjects?limit=$limit&offset=$offset'),
            abortTrigger: abortTrigger,
          )
          ..headers['Content-Type'] = 'application/json'
          ..body = jsonEncode(<String, Object?>{'keyword': '', ...body});
    final response = await _requests.readJson(request);
    if (await watcher.settled()) return failed(BangumiFetchIssue.cancelled);
    if (response.status == 0) {
      return failed(
        response.body is BangumiFetchIssue ? response.body as BangumiFetchIssue : BangumiFetchIssue.offline,
      );
    }
    if (response.status != 200) {
      return failed(BangumiFetchIssue.httpError, httpStatus: response.status);
    }
    final decoded = response.body;
    if (decoded is! Map<Object?, Object?> || hasBangumiError(decoded)) {
      return failed(BangumiFetchIssue.invalidPayload);
    }
    final data = decoded['data'];
    final total = decoded['total'];
    if (data is! List<Object?> || total is! int || total < 0) {
      return failed(BangumiFetchIssue.invalidPayload);
    }
    final items = <BangumiSubjectCandidate>[];
    for (final raw in graphHeat ? data.take(20) : data) {
      if (graphHeat && (raw is! Map || raw['type'] != 2)) continue;
      final candidate = parseCandidate(raw);
      if (candidate != null) items.add(candidate);
    }
    return BangumiSubjectPage(
      items: List<BangumiSubjectCandidate>.unmodifiable(items),
      searchRowCount: data.length,
      total: total,
      offset: offset,
      limit: limit,
      status: BangumiFetchStatus.complete,
      issue: null,
    );
  }
}
