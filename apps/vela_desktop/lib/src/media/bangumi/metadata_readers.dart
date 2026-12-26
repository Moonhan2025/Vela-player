import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../bangumi_data_fallback_client.dart';
import '../bangumi_discovery_cache.dart';
import '../bangumi_search_client.dart' show HttpBangumiSearchClient;
import 'catalog_models.dart';
import 'discovery_store.dart';
import 'episode_catalog.dart';
import 'proxy_transport.dart';
import 'subject_details.dart';

/// Adapts snapshots and the client's existing transports. No reader commits
/// results. OfflineSession owns publication against the current watch snapshot.
final class BangumiMetadataReaders {
  BangumiMetadataReaders(this._transport, this._details, this._fallback);

  final BangumiProxyTransport _transport;
  final BangumiSubjectDetails _details;
  final BangumiDataFallbackClient? _fallback;
  final _active = <void Function()>{};
  bool _closed = false;

  void close() {
    _closed = true;
    for (final cancel in _active.toList()) {
      cancel();
    }
  }

  MetadataChain chain({
    required HttpBangumiSearchClient client,
    required BangumiDiscoveryStore? store,
    required bool episodes,
    required MetadataPatch? Function(String)? source,
    required MetadataRead? secondary,
    required Duration budget,
  }) {
    final network = bangumiNetwork;
    final revision = network.bangumiScopeRevision;
    final root = client.baseUrl;
    final official = client.officialDefault;
    final disk = store?.diskCache ?? BangumiDiscoveryCache.instance;
    final fallback = _fallback;
    bool current() =>
        !_closed &&
        identical(network, bangumiNetwork) &&
        revision == network.bangumiScopeRevision &&
        root == client.baseUrl &&
        official == client.officialDefault;

    MetadataRead guarded(MetadataRead read) => (key, abort) async {
      if (!current()) throw MetadataFailure.cancelled;
      final stop = Completer<void>();
      void cancel() {
        if (!stop.isCompleted) stop.complete();
      }

      abort.then((_) => cancel());
      _active.add(cancel);
      network.bangumiChanges.addListener(cancel);
      try {
        final result = await Future.any([
          read(key, stop.future),
          stop.future.then<MetadataPatch?>(
            (_) => throw MetadataFailure.cancelled,
          ),
        ]);
        if (stop.isCompleted || !current()) throw MetadataFailure.cancelled;
        return result;
      } on TimeoutException {
        cancel();
        throw MetadataFailure.timeout;
      } on http.RequestAbortedException {
        throw MetadataFailure.cancelled;
      } on TlsException {
        throw MetadataFailure.tls;
      } on IOException catch (error) {
        throw _transportFailure(error);
      } on http.ClientException catch (error) {
        throw _transportFailure(error);
      } on FormatException {
        throw MetadataFailure.invalid;
      } finally {
        network.bangumiChanges.removeListener(cancel);
        _active.remove(cancel);
      }
    };

    return MetadataChain({
      MetadataSourceTier.localCache: guarded((key, _) async {
        final scope = store?.scope;
        if (episodes) {
          final (subject, episode) = _episodeKey(key);
          final hit = await store?.readCachedEpisodeCatalog(subject);
          if (scope != store?.scope) throw MetadataFailure.cancelled;
          if (hit == null) return null;
          return _episode(key, subject, episode, hit.value);
        }
        final id = _subjectKey(key);
        final detail = _details.cachedDetail(id);
        if (detail != null) return _detail(key, detail);
        final memory = store?.cachedSubject(id);
        if (memory != null) return _candidate(key, id, memory);
        final graph = client.cachedSeriesGraph(id);
        if (graph != null &&
            graph.rootId == id &&
            graph.complete &&
            !graph.truncated &&
            !graph.rejectedIds.contains(id)) {
          final node = graph.nodes
              .where((n) => n.subject.id == id)
              .singleOrNull;
          if (node != null) return _candidate(key, id, node.subject);
        }
        final policy = BangumiDiscoveryCache.sourcePolicyHash(
          baseUrl: root,
          official: official,
        );
        if (policy != BangumiDiscoveryCache.sourcePolicyHash()) return null;
        final hit = (await disk.offlineSubjects())[id];
        if (scope != store?.scope) throw MetadataFailure.cancelled;
        return _candidate(key, id, hit);
      }),
      // The episode loader already owns its entire route, including Next.
      // Never schedule a second Next reader for an episode key.
      MetadataSourceTier.bangumiPrimary: guarded((key, abort) async {
        if (!network.canRequestBangumi) throw MetadataFailure.disconnected;
        if (!episodes) {
          final id = _subjectKey(key);
          return _subject(
            key,
            id,
            Uri.parse('$root/v0/subjects/$id'),
            abort,
          ).timeout(_transport.timeout);
        }
        final (id, episode) = _episodeKey(key);
        final page = await client.fetchEpisodeCatalog(id, abortTrigger: abort);
        return _episode(key, id, episode, page);
      }),
      if (!episodes && official)
        MetadataSourceTier.bangumiNext: guarded((key, abort) async {
          final id = _subjectKey(key);
          if (!network.canRequestBangumi) throw MetadataFailure.disconnected;
          return _subject(
            key,
            id,
            BangumiEpisodeRequests.nextSubjectUri(id),
            abort,
          ).timeout(_transport.timeout);
        }),
      if (!episodes && fallback != null)
        MetadataSourceTier.bangumiDataOffline: guarded((key, _) async {
          final id = _subjectKey(key);
          return _candidate(key, id, (await fallback.offlineSubjects())[id]);
        }),
      if (secondary != null && official)
        MetadataSourceTier.secondaryMetadata: guarded((key, abort) {
          // Never forward a malformed ID or local locator to another provider.
          if (episodes) {
            _episodeKey(key);
          } else {
            _subjectKey(key);
          }
          return secondary(key, abort);
        }),
      if (source != null)
        MetadataSourceTier.streamSourceFallback: guarded(
          (key, _) async => source(key),
        ),
    }, budget: budget);
  }

  Future<MetadataPatch> _subject(
    String key,
    int id,
    Uri uri,
    Future<void> abort,
  ) async {
    final detail = await _details.readMetadata(
      key,
      id,
      uri,
      abort,
      closed: () => _closed,
    );
    final patch = _detail(key, detail);
    final cover = patch.cover;
    if (cover != null &&
        !_transport.officialDefault &&
        !bangumiNetwork.value.usesCustomBangumiBaseUrl &&
        !_transport.allowsUri(Uri.parse(cover))) {
      return MetadataPatch(key, patch.title, synopsis: patch.synopsis);
    }
    return patch;
  }
}

MetadataFailure _transportFailure(Object error) {
  final message = error.toString().toLowerCase();
  if (error is SocketException &&
          const {11001, 11002, 11004}.contains(error.osError?.errorCode) ||
      RegExp(
        r'lookup|dns|no such host|getaddrinfo|name or service not known|nodename nor servname',
      ).hasMatch(message)) {
    return MetadataFailure.dns;
  }
  if (RegExp(r'tls|ssl|handshake|certificate').hasMatch(message)) {
    return MetadataFailure.tls;
  }
  return MetadataFailure.disconnected;
}

int _positive(String raw) {
  final id = int.tryParse(raw);
  if (id == null || id <= 0 || '$id' != raw) throw MetadataFailure.invalid;
  return id;
}

int _subjectKey(String key) =>
    _positive(key.startsWith('bangumi:') ? key.substring(8) : key);

(int, int) _episodeKey(String key) {
  final parts = key.split(':');
  if (parts.length != 4 || parts.first != 'bangumi' || parts[2] != 'episode') {
    throw MetadataFailure.invalid;
  }
  return (_positive(parts[1]), _positive(parts.last));
}

MetadataPatch? _episode(
  String key,
  int subject,
  int episode,
  BangumiEpisodeCatalog page,
) {
  if (page.subjectId != subject) throw MetadataFailure.invalid;
  if (!page.isComplete) {
    throw switch (page.issue) {
      BangumiFetchIssue.timeout => MetadataFailure.timeout,
      BangumiFetchIssue.cancelled => MetadataFailure.cancelled,
      BangumiFetchIssue.offline => MetadataFailure.disconnected,
      BangumiFetchIssue.httpError => MetadataFailure.http,
      _ => MetadataFailure.invalid,
    };
  }
  final hit = page.episodes.where((e) => e.externalId == episode).singleOrNull;
  return hit == null ? null : MetadataPatch(key, hit.title.trim());
}

String? _cover(String? value) =>
    bangumiNetwork.allowedCover(MediaDisplayInfo.normalizeCoverUrl(value));

MetadataPatch _detail(String key, BangumiSubjectDetail detail) => MetadataPatch(
  key,
  detail.nameCn.isEmpty ? detail.name : detail.nameCn,
  cover: _cover(detail.coverUrl),
  synopsis: detail.summary.isEmpty ? null : detail.summary,
);

MetadataPatch? _candidate(String key, int id, BangumiSubjectCandidate? row) {
  if (row == null) return null;
  if (row.id != id || row.type != 2) throw MetadataFailure.invalid;
  return MetadataPatch(
    key,
    row.nameCn.trim().isEmpty ? row.name.trim() : row.nameCn.trim(),
    cover: _cover(row.coverUrl),
  );
}
