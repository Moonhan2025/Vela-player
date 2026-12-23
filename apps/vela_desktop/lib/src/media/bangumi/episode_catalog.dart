import 'dart:async';

import 'package:http/http.dart' as http;

import 'catalog_models.dart';
import 'proxy_transport.dart';
import 'request_transport.dart';
import 'subject_details.dart';

enum _EpisodeApi { v0, next, legacy, mirror }

/// Tracks cancellation across all pages and concurrent API attempts.
final class BangumiEpisodeRequests {
  BangumiEpisodeRequests(this._requests, this._details);

  final BangumiRequests _requests;
  final BangumiSubjectDetails _details;
  final _episodeCancels = <void Function()>{};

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
    final hedge = _requests.officialDefault;
    final done = Completer<BangumiEpisodeCatalog>();
    final stop = Completer<void>();
    final attempts = <_EpisodeApi, BangumiEpisodeCatalog>{};
    final started = <_EpisodeApi>{};
    BangumiEpisodeCatalog? denied;
    var observedTotal = trustedTotal;
    Timer? timer;
    void finish(BangumiEpisodeCatalog result) {
      if (done.isCompleted) return;
      timer?.cancel();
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
    late final void Function() armHedge;
    Future<void> start(_EpisodeApi api) async {
      if (done.isCompleted || denied != null || !started.add(api)) return;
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
          onSend: api == _EpisodeApi.v0 && hedge ? armHedge : null,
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
      attempts[api] = result;
      final status = result.httpStatus ?? 0;
      if (!hedge || result.isComplete && result.episodes.isNotEmpty) {
        finish(result);
        return;
      }
      if (const [400, 401, 403, 429].contains(status)) denied ??= result;
      if (denied != null) {
        timer?.cancel();
        if (attempts.length == started.length) finish(denied!);
        return;
      }
      if (api == _EpisodeApi.v0) {
        timer?.cancel();
        if (status >= 500 ||
            result.issue == BangumiFetchIssue.timeout ||
            result.issue == BangumiFetchIssue.offline) {
          unawaited(start(_EpisodeApi.next));
        }
      } else if (api == _EpisodeApi.next) {
        unawaited(start(_EpisodeApi.legacy));
      }
      if (attempts.length != started.length) return;
      final results = _EpisodeApi.values.map((a) => attempts[a]).nonNulls;
      if (!started.contains(_EpisodeApi.mirror) &&
          attempts.containsKey(_EpisodeApi.legacy) &&
          bangumiBackup(settings) != null &&
          results.any(
            (r) =>
                r.issue == BangumiFetchIssue.timeout ||
                r.issue == BangumiFetchIssue.offline ||
                (r.httpStatus ?? 0) >= 500,
          )) {
        unawaited(start(_EpisodeApi.mirror));
        return;
      }
      finish(
        results.where((r) => r.isPartial).firstOrNull ??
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
      armHedge = () {
        if (!done.isCompleted) {
          timer ??= Timer(const Duration(milliseconds: 4500), () => start(_EpisodeApi.next));
        }
      };
      unawaited(start(_EpisodeApi.v0));
      return await done.future;
    } finally {
      _episodeCancels.remove(cancel);
      settings.bangumiChanges.removeListener(cancel);
      timer?.cancel();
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
            'https://next.bgm.tv/p1/subjects/$subjectId/episodes?limit=$pageSize&offset=$offset',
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
