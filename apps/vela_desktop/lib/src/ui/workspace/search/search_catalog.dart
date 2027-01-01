import 'dart:async';

import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart' show mergeSearchResults;
import '../stream_discovery/models.dart';
import '../stream_discovery/requests.dart' show SectionState;

enum SeriesScope {
  local('仅本地'),
  catalog('在线目录'),
  sources('播放来源');

  const SeriesScope(this.label);
  final String label;
}

/// The full-page entry uses the discovery owner's request, response and
/// pagination model. Only committed items travel back from a detail page.
extension SearchCatalog on SectionState {
  void revoke({bool clear = false}) {
    requestId++;
    final pending = abort;
    abort = null;
    loading = refreshing = loadingMore = false;
    if (pending != null && !pending.isCompleted) pending.complete();
    cancelSeries();
    if (clear) {
      items = const [];
      nextPage = 0;
      cursor = null;
      hasMore = retryMore = stale = partial = offline = false;
      notice = localCaption = null;
      localRevision = null;
      searchPrefix = null;
      clearSeries();
    }
  }

  // Preserve the exact supplied target for dispatch. Alias enrichment is
  // necessary only where two snapshots actually overlap.
  void _commit(Iterable<BangumiSubjectCandidate> page, {required bool append}) {
    final byId = <int, BangumiSubjectCandidate>{
      if (append) for (final item in items) item.id: item,
    };
    for (final item in page) {
      if (item.id <= 0 || item.type != 2) continue;
      final prior = byId[item.id];
      byId[item.id] = prior == null ? item : mergeSearchResults([prior, item]).single;
    }
    items = List.unmodifiable(byId.values);
  }

  Future<void> submitIndex({
    required String keyword,
    required StreamDiscoveryPageLoader loader,
    required bool Function() current,
    required void Function() publish,
    bool more = false,
    bool refresh = false,
  }) async {
    if (busy || !current() || more && !hasMore) return;
    revoke(clear: keyword != query);
    query = keyword;
    final serial = requestId;
    final pending = abort = Completer<void>();
    final page = more ? nextPage : 0;
    loadingMore = more;
    loading = !more;
    notice = null;
    retryMore = false;
    publish();
    bool owns() => current() && requestId == serial && abort == pending;
    final request = StreamDiscoveryPageRequest(
      section: StreamDiscoverySection.search,
      query: keyword,
      filters: filters,
      page: page,
      pageSize: 20,
      refresh: refresh,
      cursor: more ? cursor : null,
      localContinuation: more && localCaption != null,
      abortTrigger: pending.future,
      onLocal: (snapshot) {
        if (!owns() || more || nextPage > 0) return;
        localCaption = snapshot.localCaption;
        _commit(snapshot.items, append: false);
        publish();
      },
    );
    StreamDiscoveryPageResult result;
    try {
      result = await Future.any([
        loader(request),
        pending.future.then((_) => const StreamDiscoveryPageResult(
          items: [], status: StreamDiscoveryPageStatus.cancelled,
        )),
      ]).timeout(const Duration(seconds: 15));
    } on TimeoutException {
      result = const StreamDiscoveryPageResult(
        items: [], status: StreamDiscoveryPageStatus.failed,
        message: '在线搜索超时，请重试',
      );
    } catch (_) {
      result = const StreamDiscoveryPageResult(
        items: [], status: StreamDiscoveryPageStatus.failed,
      );
    }
    if (!owns()) return;
    abort = null;
    loading = loadingMore = false;
    final failed = result.status == StreamDiscoveryPageStatus.failed ||
        result.status == StreamDiscoveryPageStatus.cancelled || result.invalidated;
    if (more && localRevision != null && result.localCaption != null &&
        result.localRevision != localRevision) {
      if (!pending.isCompleted) pending.complete();
      notice = '本地资料已更新，请从第一页重新搜索';
      hasMore = retryMore = false;
      publish();
      return;
    }
    if (more && result.items.isNotEmpty &&
        (result.localCaption != null) != request.localContinuation) {
      // The local and upstream indexes have unrelated totals and ordering.
      if (!pending.isCompleted) pending.complete();
      notice = result.message ?? '本页来源不可用，请重试或重新搜索';
      retryMore = true;
      publish();
      return;
    }
    if (failed) {
      if (!pending.isCompleted) pending.complete();
      notice = result.message ?? '在线搜索失败，请重试';
      retryMore = more;
    }
    if (!failed || result.stale && result.items.isNotEmpty) {
      final prefix = more ? searchPrefix : null;
      if (prefix != null) {
        items = prefix.items;
        localCaption = prefix.caption;
      }
      final before = (items: items, caption: localCaption);
      _commit(result.items, append: more);
      if (!more || result.localCaption != null) {
        localCaption = result.localCaption;
        localRevision = result.localRevision;
      }
      offline = result.offline;
      stale = result.stale;
      partial = result.status == StreamDiscoveryPageStatus.partial;
      if (!failed && result.localCaption != null && result.hasMore) {
        if (offline && result.message != null) {
          localCaption = '${result.message} · ${result.localCaption}';
        }
      } else if (partial || offline || stale) {
        notice ??= result.message ?? '在线目录暂不完整，正在显示可用结果';
        retryMore = more;
      }
      if (retryMore) {
        // Preview the incomplete page but retry from its original cursor.
        searchPrefix = before;
      } else {
        searchPrefix = null;
        nextPage = page + 1;
        cursor = result.nextCursor;
        hasMore = result.hasMore;
      }
    }
    publish();
    final enrich = result.loadSeries;
    if (failed || enrich == null || more || filters != null || !current()) return;
    final token = graphAbort = Completer<void>();
    try {
      final extra = await Future.any([
        enrich(token.future),
        token.future.then((_) => const <BangumiSubjectCandidate>[]),
      ]).timeout(const Duration(seconds: 15));
      if (current() && requestId == serial && !token.isCompleted && extra.isNotEmpty) {
        _commit(extra, append: true);
        publish();
      }
    } catch (_) {
      // Optional graph failure leaves the original page and cursor intact.
      if (!token.isCompleted) token.complete();
    } finally {
      if (graphAbort == token) graphAbort = null;
    }
  }
}
