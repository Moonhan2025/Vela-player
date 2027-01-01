import 'dart:async';

import 'package:http/http.dart' as http;

import 'catalog_models.dart';
import 'proxy_transport.dart';
import 'request_transport.dart';
import 'subject_details.dart';

enum _EpisodeApi { next, v0, legacy, mirror }

/// Tracks cancellation across all pages and fallback API attempts.
final class BangumiEpisodeRequests {
  BangumiEpisodeRequests(this._requests, this._details);

  static const Duration nextCooldownDuration = Duration(seconds: 60);

  static Uri nextSubjectUri(int id) {
    final api = Uri.parse(BangumiProxyTransport.defaultRoot);
    return api.replace(host: api.host.replaceFirst('api.', 'next.'), path: '/p1/subjects/$id');
  }

  final BangumiRequests _requests;
  final BangumiSubjectDetails _details;
  final _episodeCancels = <void Function()>{};
  DateTime? _nextUnhealthyUntil;
  int _nextHealthRevision = -1;

  bool _isNextHealthy(int revision) {
    if (_nextHealthRevision != revision) {
      _nextHealthRevision = revision;
      _nextUnhealthyUntil = null;
      return true;
    }
    final until = _nextUnhealthyUntil;
    if (until == null) return true;
    if (!_requests.clock().isBefore(until)) {
      _nextUnhealthyUntil = null;
      return true;
    }
    return false;
  }

  void _recordNextHealth(int revision, BangumiEpisodeCatalog result) {
    _nextHealthRevision = revision;
    if (result.isComplete && result.episodes.isNotEmpty) {
      _nextUnhealthyUntil = null;
      return;
    }
    final status = result.httpStatus ?? 0;
    if (status >= 500 ||
        result.issue == BangumiFetchIssue.timeout ||
        result.issue == BangumiFetchIssue.offline ||
        result.issue == BangumiFetchIssue.invalidPayload) {
      _nextUnhealthyUntil = _requests.clock().add(nextCooldownDuration);
    }
  }

  void cancelAll() {
    for (final cancel in _episodeCancels) {
      cancel();
    }
  }

  Future<BangumiEpisodeCatalog> fetchEpisodeCatalog(
    int subjectId, {
    required int pageSize,
    required int maxPages,
    int? knownCount,
    required int trustedTotal,
    required bool mainOnly,
    Future<void>? abortTrigger,
  }) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    final watcher = BangumiAbortWatcher(abortTrigger);
    final settings = bangumiNetwork;
    if (settings.corrupt) {
      return BangumiEpisodeCatalog(
        subjectId: subjectId,
        episodes: const [],
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.configuration,
      );
    }
    final revision = settings.bangumiScopeRevision;
    final root = _requests.baseUrl;
    final official = _requests.officialDefault;
    final route = official
        ? [
            if (_isNextHealthy(revision)) _EpisodeApi.next,
            _EpisodeApi.v0,
            _EpisodeApi.legacy,
          ]
        : const [_EpisodeApi.v0];
    final done = Completer<BangumiEpisodeCatalog>();
    final stop = Completer<void>();
    final attempts = <_EpisodeApi, BangumiEpisodeCatalog>{};
    final started = <_EpisodeApi>{};
    var observedTotal = trustedTotal;
    void finish(BangumiEpisodeCatalog result) {
      if (done.isCompleted) return;
      stop.complete();
      done.complete(result);
    }

    void cancel() => finish(
      BangumiEpisodeCatalog(
        subjectId: subjectId,
        episodes: const [],
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.cancelled,
      ),
    );
    Future<void> runRoute() async {
      for (final api in route) {
        if (done.isCompleted || !started.add(api)) return;
        BangumiEpisodeCatalog result;
        try {
          result = await _episodePages(
            subjectId,
            api,
            root,
            pageSize: pageSize,
            maxPages: maxPages,
            knownCount: knownCount,
            abortTrigger: stop.future,
            mainOnly: mainOnly,
            observedTotal: () => observedTotal,
            observe: (count) {
              if (count > observedTotal) observedTotal = count;
            },
          );
        } catch (_) {
          result = BangumiEpisodeCatalog(
            subjectId: subjectId,
            episodes: const [],
            status: BangumiFetchStatus.failed,
            issue: BangumiFetchIssue.invalidPayload,
          );
        }
        if (done.isCompleted) return;
        if (settings.bangumiScopeRevision != revision || watcher.cancelled) return cancel();
        if (api == _EpisodeApi.next) _recordNextHealth(revision, result);
        attempts[api] = result;
        final status = result.httpStatus ?? 0;
        if (!official || (result.isComplete && result.episodes.isNotEmpty)) {
          finish(result);
          return;
        }
        if (const [400, 401, 403, 429].contains(status) ||
            result.issue == BangumiFetchIssue.pageBudget ||
            result.issue == BangumiFetchIssue.totalChanged ||
            result.issue == BangumiFetchIssue.duplicatePage) {
          finish(result);
          return;
        }
      }
      final results = route.map((a) => attempts[a]).nonNulls.toList();
      if (official &&
          !started.contains(_EpisodeApi.mirror) &&
          bangumiBackup(settings) != null &&
          results.any(
            (r) =>
                r.issue == BangumiFetchIssue.timeout ||
                r.issue == BangumiFetchIssue.offline ||
                (r.httpStatus ?? 0) >= 500,
          )) {
        started.add(_EpisodeApi.mirror);
        final mirrorResult = await _episodePages(
          subjectId,
          _EpisodeApi.mirror,
          root,
          pageSize: pageSize,
          maxPages: maxPages,
          knownCount: knownCount,
          abortTrigger: stop.future,
          mainOnly: mainOnly,
          observedTotal: () => observedTotal,
          observe: (count) {
            if (count > observedTotal) observedTotal = count;
          },
        );
        if (done.isCompleted) return;
        if (settings.bangumiScopeRevision != revision || watcher.cancelled) return cancel();
        attempts[_EpisodeApi.mirror] = mirrorResult;
        if (mirrorResult.isComplete && mirrorResult.episodes.isNotEmpty) {
          finish(mirrorResult);
          return;
        }
        results.add(mirrorResult);
      }
      finish(
        results.where((r) => r.isPartial).firstOrNull ??
            results
                .where(
                  (r) =>
                      r.issue == BangumiFetchIssue.totalChanged ||
                      r.issue == BangumiFetchIssue.duplicatePage,
                )
                .firstOrNull ??
            results.where((r) => (r.httpStatus ?? 0) >= 500).firstOrNull ??
            results.where((r) => r.issue == BangumiFetchIssue.httpError).firstOrNull ??
            results.where((r) => r.issue == BangumiFetchIssue.timeout).firstOrNull ??
            results.first,
      );
    }

    if (await watcher.settled() || revision != settings.bangumiScopeRevision) {
      cancel();
      return done.future;
    }
    _episodeCancels.add(cancel);
    settings.bangumiChanges.addListener(cancel);
    abortTrigger?.then((_) => cancel());
    try {
      unawaited(runRoute());
      return await done.future;
    } finally {
      _episodeCancels.remove(cancel);
      settings.bangumiChanges.removeListener(cancel);
    }
  }

  Future<BangumiEpisodeCatalog> _episodePages(
    int subjectId,
    _EpisodeApi api,
    String root, {
    required bool mainOnly,
    required int Function() observedTotal,
    required void Function(int) observe,
    void Function()? onSend,
    int? knownCount,
    int pageSize = 100,
    int maxPages = 20,
    Future<void>? abortTrigger,
  }) async {
    BangumiEpisodeCatalog failed(BangumiFetchIssue issue, {int? httpStatus, int? expectedTotal}) =>
        BangumiEpisodeCatalog(
          subjectId: subjectId,
          episodes: const <BangumiEpisodeEntry>[],
          status: BangumiFetchStatus.failed,
          issue: issue,
          httpStatus: httpStatus,
          expectedTotal: expectedTotal,
        );
    if (subjectId <= 0 || pageSize < 1 || pageSize > 100 || maxPages < 1) {
      return failed(BangumiFetchIssue.invalidArgument);
    }
    final watcher = BangumiAbortWatcher(abortTrigger);
    final entries = <BangumiEpisodeEntry>[];
    final seenIds = <int>{};
    int? expectedTotal;
    var offset = 0;
    var pages = 0;
    while (true) {
      if (await watcher.settled()) {
        return failed(BangumiFetchIssue.cancelled, expectedTotal: expectedTotal);
      }
      if (expectedTotal != null && offset >= expectedTotal) break;
      if (pages >= maxPages) {
        return BangumiEpisodeCatalog(
          subjectId: subjectId,
          episodes: List<BangumiEpisodeEntry>.unmodifiable(entries),
          status: BangumiFetchStatus.partial,
          issue: BangumiFetchIssue.pageBudget,
          expectedTotal: expectedTotal,
        );
      }
      final request = http.AbortableRequest(
        'GET',
        Uri.parse(switch (api) {
          _EpisodeApi.v0 || _EpisodeApi.mirror =>
            '$root/v0/episodes?subject_id=$subjectId${mainOnly ? '&type=0' : ''}&limit=$pageSize&offset=$offset',
          _EpisodeApi.next =>
            '${nextSubjectUri(subjectId)}/episodes?limit=$pageSize&offset=$offset',
          _EpisodeApi.legacy => '$root/subject/$subjectId/ep',
        }),
        abortTrigger: abortTrigger,
      );
      final response = await _requests.readJson(
        request,
        catalog: true,
        mirror: api == _EpisodeApi.mirror,
        onSend: onSend,
      );
      if (await watcher.settled()) {
        return failed(BangumiFetchIssue.cancelled, expectedTotal: expectedTotal);
      }
      if (response.status == 0) {
        return failed(
          response.body is BangumiFetchIssue ? response.body as BangumiFetchIssue : BangumiFetchIssue.offline,
          expectedTotal: expectedTotal,
        );
      }
      if (response.status != 200) {
        return failed(BangumiFetchIssue.httpError, httpStatus: response.status, expectedTotal: expectedTotal);
      }
      final body = response.body;
      if (body is! Map<Object?, Object?>) {
        return failed(BangumiFetchIssue.invalidPayload, expectedTotal: expectedTotal);
      }
      final envStatus = jsonErrorEnvelopeStatus(body);
      if (envStatus != null) {
        return failed(BangumiFetchIssue.httpError, httpStatus: envStatus, expectedTotal: expectedTotal);
      }
      if (hasBangumiError(body) ||
          (body.containsKey('subject_id') && body['subject_id'] != subjectId) ||
          (body.containsKey('subjectID') && body['subjectID'] != subjectId)) {
        return failed(BangumiFetchIssue.invalidPayload);
      }
      final legacy = api == _EpisodeApi.legacy;
      final data = body[legacy ? 'eps' : 'data'];
      if (legacy && (body['id'] is! int || body['id'] != subjectId || data is! List || data.isEmpty)) {
        return failed(BangumiFetchIssue.invalidPayload);
      }
      final total = legacy && data is List ? data.length : body['total'];
      if (total is! int || total < 0 || data is! List<Object?>) {
        return failed(BangumiFetchIssue.invalidPayload, expectedTotal: expectedTotal);
      }
      // A declared count is a lower bound for Legacy even if a row in
      // this page later fails decoding. Never reuse the malformed rows.
      if (!legacy) observe(total);
      if (expectedTotal == null) {
        expectedTotal = total;
      } else if (total != expectedTotal) {
        return failed(BangumiFetchIssue.totalChanged, expectedTotal: expectedTotal);
      }
      if (offset > expectedTotal) {
        return failed(BangumiFetchIssue.totalChanged, expectedTotal: expectedTotal);
      }
      pages++;
      final parsedPage = <BangumiEpisodeEntry>[];
      for (var i = 0; i < data.length; i++) {
        final row = data[i];
        if (row is! Map ||
            (api == _EpisodeApi.next && (row['subjectID'] is! int || row['subjectID'] != subjectId)) ||
            (row.containsKey('subject_id') && row['subject_id'] != subjectId)) {
          return failed(BangumiFetchIssue.invalidPayload);
        }
        final entry = parseEpisodeEntry(
          api == _EpisodeApi.next ? {...row, 'name_cn': row['nameCN']} : row,
          entries.length + i,
        );
        if (entry == null) {
          return failed(BangumiFetchIssue.invalidPayload, expectedTotal: expectedTotal);
        }
        if (!seenIds.add(entry.externalId)) {
          return failed(BangumiFetchIssue.duplicatePage, expectedTotal: expectedTotal);
        }
        parsedPage.add(entry);
      }
      if (offset + data.length > expectedTotal) {
        return failed(BangumiFetchIssue.totalChanged, expectedTotal: expectedTotal);
      }
      entries.addAll(parsedPage);
      // A detail request may have completed while V0 and P1 were in flight.
      final detailCount = _details.episodeCount(root, subjectId);
      final minimum = (knownCount ?? 0) > detailCount ? knownCount! : detailCount;
      if (legacy &&
          (observedTotal() > entries.length ||
              minimum > entries.where((e) => e.type == 0).length ||
              (body['total'] is int && (body['total'] as int) > entries.length))) {
        return BangumiEpisodeCatalog(
          subjectId: subjectId,
          episodes: List.unmodifiable(entries),
          status: BangumiFetchStatus.partial,
          issue: BangumiFetchIssue.missingPage,
          expectedTotal: [
            minimum,
            observedTotal(),
            if (body['total'] is int) body['total'] as int,
          ].reduce((a, b) => a > b ? a : b),
        );
      }
      offset += data.length;
      if (offset >= expectedTotal) break;
      if (data.length < pageSize) {
        return BangumiEpisodeCatalog(
          subjectId: subjectId,
          episodes: List<BangumiEpisodeEntry>.unmodifiable(entries),
          status: BangumiFetchStatus.partial,
          issue: BangumiFetchIssue.missingPage,
          expectedTotal: expectedTotal,
        );
      }
    }
    return BangumiEpisodeCatalog(
      subjectId: subjectId,
      episodes: List<BangumiEpisodeEntry>.unmodifiable(entries),
      fromLegacy: api == _EpisodeApi.legacy,
      status: BangumiFetchStatus.complete,
      issue: null,
      expectedTotal: expectedTotal,
    );
  }
}
