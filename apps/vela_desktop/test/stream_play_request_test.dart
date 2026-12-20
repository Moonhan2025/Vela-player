import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

const String _baseUrl = 'https://alpha.example.test';

final LogicalEpisodeKey _episode = LogicalEpisodeKey(
  'series-target',
  's02e01',
);

StreamEpisodeQuery _work({
  int? episode = 1,
  int? season = 2,
}) => StreamEpisodeQuery(
  aliases: const <String>['Target Work'],
  seasonNumber: season,
  kind: StreamEpisodeKind.episode,
  episodeNumber: episode,
);

Map<String, Object?> _rulePayload({
  required String name,
  String prefix = '/r1',
  String baseUrl = _baseUrl,
  Map<String, Object?> extra = const <String, Object?>{},
}) => <String, Object?>{
  ...extra,
  'name': name,
  'version': '7',
  'enabled': true,
  'baseUrl': baseUrl,
  'searchMode': 'xpath',
  'searchURL': '$prefix/search?q=@keyword',
  'searchList': "//li[@class='hit']",
  'searchName': ".//span[@class='name']/text()",
  'searchResult': ".//a/@href",
  'chapterMode': 'xpath',
  'chapterRoads': "//div[@class='road']",
  'chapterResult': './a',
  'userAgent': 'VelaFixture/1.0',
};

CompiledStreamRule _compile(Map<String, Object?> raw) {
  final entry = const StreamRuleImporter().importPayload(raw).entries.single;
  if (entry.disposition != StreamRuleImportDisposition.added ||
      entry.compiled == null) {
    throw StateError(
      'Invalid test rule: '
      '${entry.diagnostics.map((item) => item.code).join(',')}',
    );
  }
  return entry.compiled!;
}

String _searchBody(String title, String href) =>
    "<root><li class='hit'><span class='name'>$title</span>"
    '<a href="$href">x</a></li></root>';

String _chapterBody({
  String firstHref = '/r1/play/1',
  String secondHref = '/r1/play/2',
  String episodeName = '第二季 第1集',
}) =>
    '<root>'
    '<div class="road" data-road="线路一">'
    '<a href="$firstHref">$episodeName</a>'
    '</div>'
    '<div class="road" data-road="线路二">'
    '<a href="$secondHref">$episodeName</a>'
    '</div>'
    '</root>';

String _plainSeasonChapterBody() =>
    '<root>'
    '<div class="road" data-road="线路一">'
    '<a href="/r1/play/1">第1集</a>'
    '<a href="/r1/play/2">第2集</a>'
    '<a href="/r1/play/3">第3集</a>'
    '</div>'
    '</root>';

StreamRuleHttpResult _ok(String body, {String? finalUri}) =>
    StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: 200,
        bodyText: body,
        finalUri: finalUri == null ? null : Uri.parse(finalUri),
      ),
    );

final class _FakeRuleHttpClient implements StreamRuleHttpClient {
  _FakeRuleHttpClient(this._handler);

  final FutureOr<StreamRuleHttpResult> Function(StreamRuleTransportRequest)
  _handler;
  final List<StreamRuleTransportRequest> requests =
      <StreamRuleTransportRequest>[];
  final List<StreamRequestCancellation> cancellations =
      <StreamRequestCancellation>[];

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    requests.add(request);
    cancellations.add(cancellation);
    if (cancellation.isCancelled) {
      return StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    }
    return await _handler(request);
  }
}

final class _FakeLeaseFactory {
  _FakeLeaseFactory({this.evidenceBuilder});

  final StreamPlayAssetEvidence? Function(StreamMediaLeaseGrant grant)?
  evidenceBuilder;
  int issued = 0;
  int releaseCalls = 0;
  final List<Completer<void>> _releases = <Completer<void>>[];
  final List<StreamPlayIssuedLease> leases = <StreamPlayIssuedLease>[];

  Future<StreamPlayIssuedLease> open(
    StreamMediaLeaseGrant grant, {
    required StreamTransport transport,
    required StreamAddressPolicy addressPolicy,
    required StreamRequestCancellation cancellation,
  }) async {
    final index = ++issued;
    final released = Completer<void>();
    _releases.add(released);
    final lease = StreamPlayIssuedLease(
      uri: Uri.parse(
        'http://127.0.0.1:${4100 + index}/session-$index/media.m3u8',
      ),
      evidence: evidenceBuilder?.call(grant),
      release: () async {
        releaseCalls += 1;
        if (!released.isCompleted) released.complete();
      },
    );
    leases.add(lease);
    return lease;
  }
}

StreamPlayAssetEvidence _strongEvidence(
  StreamMediaLeaseGrant grant, {
  String etag = '"etag-1"',
  String binding = 'binding-1',
}) => StreamPlayAssetEvidence(
  strongEtag: etag,
  etagOrigin: grant.mediaUri.origin,
  etagResourcePath: grant.mediaUri.path,
  confirmedBindingRevision: binding,
);

StreamPlayAssetEvidence _strongEtagEvidence(
  StreamMediaLeaseGrant grant, {
  String etag = '"etag-1"',
}) => StreamPlayAssetEvidence(
  strongEtag: etag,
  etagOrigin: grant.mediaUri.origin,
  etagResourcePath: grant.mediaUri.path,
);

final class _LeaseFallbackSniffer extends StreamWebViewSniffer {
  final List<WebViewSniffRequest> requests = <WebViewSniffRequest>[];

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    requests.add(request);
    return const WebViewSniffResult.found(
      mediaUrl: 'https://media.cdn.test/v/from-webview.m3u8',
      mediaKind: StreamMediaKind.hls,
      headers: <String, String>{
        'Referer': 'https://alpha.example.test/r1/play/1',
      },
    );
  }

  @override
  Future<bool> showChallengeWindow(String sessionId) async => true;

  @override
  Future<void> hideChallengeWindow(String sessionId) async {}

  @override
  Future<void> cancelSession(String sessionId) async {}
}

final class _SiteBlockedSniffer extends StreamWebViewSniffer {
  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async =>
      const WebViewSniffResult.error(errorCode: 'site_blocked');

  @override
  Future<bool> showChallengeWindow(String sessionId) async => true;

  @override
  Future<void> hideChallengeWindow(String sessionId) async {}

  @override
  Future<void> cancelSession(String sessionId) async {}
}

final class _ChallengeClosedSniffer extends StreamWebViewSniffer {
  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async =>
      const WebViewSniffResult.error(errorCode: 'challenge_window_closed');

  @override
  Future<bool> showChallengeWindow(String sessionId) async => true;

  @override
  Future<void> hideChallengeWindow(String sessionId) async {}

  @override
  Future<void> cancelSession(String sessionId) async {}
}

final class _PageFallbackSniffer extends StreamWebViewSniffer {
  final List<WebViewPageRequest> pageRequests = <WebViewPageRequest>[];
  final String Function(WebViewPageRequest request) pageBody;

  _PageFallbackSniffer(this.pageBody);

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    return const WebViewSniffResult.found(
      mediaUrl: 'https://media.cdn.test/v/fallback.m3u8',
      mediaKind: StreamMediaKind.hls,
    );
  }

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    pageRequests.add(request);
    return WebViewPageResult.page(
      html: pageBody(request),
      text: pageBody(request),
      finalUrl: request.url,
    );
  }

  @override
  Future<bool> showChallengeWindow(String sessionId) async => true;

  @override
  Future<void> hideChallengeWindow(String sessionId) async {}

  @override
  Future<void> cancelSession(String sessionId) async {}
}

void main() {
  test('probe rejects a wrong season without resolving or opening', () async {
    final rule = _compile(_rulePayload(name: 'Season Rule'));
    final client = _FakeRuleHttpClient(
      (request) async => _ok(
        _searchBody('Target Work Season 1', '/r1/work/1'),
      ),
    );
    final leases = _FakeLeaseFactory();
    var openCalls = 0;
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: _work(season: 2),
        episode: _episode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openCalls += 1;
          return true;
        },
      ),
    );

    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.businessFailures, {
      StreamOpenBusinessFailure.wrongSeason,
    });
    expect(client.requests, hasLength(1));
    expect(client.requests.single.stage, StreamRuleStageKind.search);
    expect(leases.issued, 0);
    expect(openCalls, 0);
  });

  test('probe rejects a wrong episode before any page fetch', () async {
    final rule = _compile(_rulePayload(name: 'Episode Rule'));
    final client = _FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
      }
      return _ok(_chapterBody(episodeName: '第二季 第2集'));
    });
    final leases = _FakeLeaseFactory();
    var openCalls = 0;
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: _work(episode: 1),
        episode: _episode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openCalls += 1;
          return true;
        },
      ),
    );

    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.businessFailures, {
      StreamOpenBusinessFailure.wrongEpisode,
    });
    expect(
      client.requests.map((request) => request.stage).toList(),
      <StreamRuleStageKind>[
        StreamRuleStageKind.search,
        StreamRuleStageKind.chapter,
      ],
    );
    expect(leases.issued, 0);
    expect(openCalls, 0);
  });

  test('season 2 search binds plain chapter labels to the confirmed season',
      () async {
    final rule = _compile(_rulePayload(name: 'Plain Season Rule'));
    final client = _FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return _ok(_searchBody('Target Work S2', '/r1/work/2'));
      }
      if (request.uri.path == '/r1/work/2') {
        return _ok(_plainSeasonChapterBody());
      }
      if (request.uri.path == '/r1/play/2') {
        return _ok('<video src="/media/s2e2.m3u8"></video>');
      }
      return _ok('<video src="/media/wrong.m3u8"></video>');
    });
    final handoffs = <StreamPlayOpenHandoff>[];
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: _work(season: 2, episode: 2),
        episode: LogicalEpisodeKey('series-target', 's02e02'),
        httpClient: client,
        leaseFactory: _FakeLeaseFactory().open,
        open: (handoff) async {
          handoffs.add(handoff);
          return true;
        },
      ),
    );

    expect(result.outcome, StreamOpenOutcome.opened);
    expect(handoffs, hasLength(1));
    expect(handoffs.single.identity.episode.episodeKey, 's02e02');
    expect(handoffs.single.source.providerItemId, startsWith('stream:'));
    expect(client.requests.map((request) => request.uri.path).toList(), <String>[
      '/r1/search',
      '/r1/work/2',
      '/r1/play/2',
    ]);
    await handoffs.single.release();
  });

  test('season 2 search still rejects other mixed and cross-work chapters',
      () async {
    final rule = _compile(_rulePayload(name: 'Plain Season Negative Rule'));
    final cases = <String, ({String body, StreamOpenBusinessFailure failure})>{
      'other season': (
        body:
            '<root><div class="road" data-road="线路一">'
            '<a href="/r1/play/2">S1 第2集</a>'
            '</div></root>',
        failure: StreamOpenBusinessFailure.wrongSeason,
      ),
      'mixed season': (
        body:
            '<root><div class="road" data-road="线路一">'
            '<a href="/r1/play/2">S1 第2集</a>'
            '<a href="/r1/play/2">第2集</a>'
            '</div></root>',
        failure: StreamOpenBusinessFailure.wrongSeason,
      ),
      'cross work': (
        body:
            '<root><div class="road" data-road="线路一">'
            '<a href="/r1/play/2">Other Show 第2集</a>'
            '</div></root>',
        failure: StreamOpenBusinessFailure.wrongEpisode,
      ),
    };
    for (final entry in cases.entries) {
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work S2', '/r1/work/2'));
        }
        if (request.uri.path == '/r1/work/2') {
          return _ok(entry.value.body);
        }
        return _ok('<video src="/media/never.m3u8"></video>');
      });
      final leases = _FakeLeaseFactory();
      var openCalls = 0;
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(season: 2, episode: 2),
          episode: LogicalEpisodeKey('series-target', 's02e02'),
          httpClient: client,
          leaseFactory: leases.open,
          open: (handoff) async {
            openCalls += 1;
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.failed, reason: entry.key);
      expect(result.businessFailures, {entry.value.failure}, reason: entry.key);
      expect(openCalls, 0, reason: entry.key);
      expect(leases.issued, 0, reason: entry.key);
      expect(
        client.requests.map((request) => request.stage).toList(),
        <StreamRuleStageKind>[
          StreamRuleStageKind.search,
          StreamRuleStageKind.chapter,
        ],
        reason: entry.key,
      );
    }
  });

  test('V4 synthetic season 2 token update keeps binding and resumes', () async {
    final rule = _compile(_rulePayload(name: 'V4 Token Season Rule'));
    final handoffs = <StreamPlayOpenHandoff>[];
    for (final token in <String>['one', 'two']) {
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('星 海&+ S2', '/r1/work/2'));
        }
        if (request.uri.path == '/r1/work/2') {
          return _ok(_plainSeasonChapterBody());
        }
        if (request.uri.path == '/r1/play/2') {
          return _ok('<video src="/media/s2e2.m3u8?t=$token"></video>');
        }
        return _ok('<video src="/media/wrong.m3u8"></video>');
      });
      final leases = _FakeLeaseFactory(
        evidenceBuilder: (grant) =>
            _strongEtagEvidence(grant, etag: '"v4-s2e2"'),
      );
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: const StreamEpisodeQuery(
            aliases: <String>['星 海&+'],
            seasonNumber: 2,
            episodeNumber: 2,
          ),
          episode: LogicalEpisodeKey('series-target', 's02e02'),
          httpClient: client,
          leaseFactory: leases.open,
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
    }
    expect(handoffs, hasLength(2));
    expect(handoffs[0].source.key, handoffs[1].source.key);
    expect(handoffs[0].identity, handoffs[1].identity);
    expect(handoffs[0].identity.assetRevision, isNotNull);
    expect(handoffs[0].identity.bindingRevision, isNotNull);
    final resumed = StreamAdmissionPolicy().decide(
      target: handoffs[1].identity,
      reference: handoffs[0].identity,
    );
    expect(resumed.admitted, isTrue);
    expect(resumed.exactInheritance, isTrue);
    expect(resumed.inheritProgress, isTrue);
    expect(resumed.inheritTiming, isTrue);
    await handoffs[0].release();
    await handoffs[1].release();
  });

  test('resolves once with cached search and chapter, respects line intent, '
    'and hands community source to external I',
    () async {
      final rule = _compile(_rulePayload(name: 'Happy Rule'));
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        if (request.uri.path == '/r1/play/2') {
          return _ok('<video src="/media/right.m3u8"></video>');
        }
        return _ok('<video src="/media/wrong.m3u8"></video>');
      });
      final leases = _FakeLeaseFactory(
        evidenceBuilder: (grant) => _strongEvidence(grant),
      );
      final handoffs = <StreamPlayOpenHandoff>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          manualRoadName: '线路二',
          httpClient: client,
          leaseFactory: leases.open,
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );

      expect(result.outcome, StreamOpenOutcome.opened);
      expect(result.openedSource, isNotNull);
      expect(result.openedSource!.kind, MediaSourceKind.communityExtension);
      expect(result.openedSource!.episodeKey, _episode.episodeKey);
      expect(result.openedSource!.seriesCanonicalId, _episode.resolvedSeriesId);
      expect(result.openedSource!.locator ?? '', isNot(contains('127.0.0.1')));
      expect(result.openedSource!.providerItemId, startsWith('stream:'));
      expect(result.toString(), isNot(contains('127.0.0.1')));

      expect(
        client.requests.map((request) => request.uri.path).toList(),
        <String>[
          '/r1/search',
          '/r1/work/1',
          '/r1/play/2',
        ],
      );
      expect(handoffs, hasLength(1));
      final handoff = handoffs.single;
      expect(result.openedSource!.key, handoff.source.key);
      expect(handoff.source.key, result.openedSource!.key);
      expect(handoff.source.kind, MediaSourceKind.communityExtension);
      expect(handoff.identity.episode, _episode);
      expect(handoff.identity.sourceKey, handoff.source.key);
      expect(handoff.identity.isolated, isFalse);
      expect(handoff.identity.assetRevision, isNotNull);
      expect(handoff.identity.assetRevision, isNot(rule.document.version));
      expect(handoff.identity.bindingRevision, isNotNull);
      expect(handoff.identity.bindingRevision, isNot(rule.document.version));
      expect(Uri.parse(handoff.request.uri).host, '127.0.0.1');
      expect(handoff.request.uri, contains('/session-1/'));
      expect(leases.releaseCalls, 0);

      await handoff.release();
      expect(leases.releaseCalls, 1);
    },
  );

  test('same URL content version change yields distinct revisions and no inheritance',
      () async {
    final rule = _compile(_rulePayload(name: 'Content Version Rule'));
    final handoffs = <StreamPlayOpenHandoff>[];
    for (final etag in <String>['"v1"', '"v2"']) {
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        return _ok('<video src="/media/same.m3u8"></video>');
      });
      final leases = _FakeLeaseFactory(
        evidenceBuilder: (grant) =>
            _strongEvidence(grant, etag: etag, binding: 'bind-same'),
      );
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          leaseFactory: leases.open,
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
    }
    expect(handoffs, hasLength(2));
    expect(handoffs[0].source.key, handoffs[1].source.key);
    expect(handoffs[0].identity.bindingRevision,
        handoffs[1].identity.bindingRevision);
    expect(handoffs[0].identity.assetRevision, isNotNull);
    expect(
      handoffs[0].identity.assetRevision,
      isNot(handoffs[1].identity.assetRevision),
    );
    expect(handoffs[0].identity, isNot(handoffs[1].identity));
    final decision = StreamAdmissionPolicy().decide(
      target: handoffs[1].identity,
      reference: handoffs[0].identity,
    );
    expect(decision.exactInheritance, isFalse);
    expect(decision.inheritProgress, isFalse);
    await handoffs[0].release();
    await handoffs[1].release();
  });

  test('unknown cut without evidence stays unknown and can be confirmed or recovered',
      () async {
    final rule = _compile(_rulePayload(name: 'Evidence Rule'));
    Future<StreamPlayOpenHandoff> run({
      StreamPlayEvidenceCallback? evidence,
      StreamPlayRecoveryCallback? recovery,
      StreamPlayConfirmCallback? confirmation,
      List<StreamPlayEvidenceContext>? contexts,
    }) async {
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        return _ok('<video src="/media/same.m3u8"></video>');
      });
      final handoffs = <StreamPlayOpenHandoff>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          leaseFactory: _FakeLeaseFactory().open,
          evidence: evidence == null
              ? null
              : (context) {
                  contexts?.add(context);
                  return evidence(context);
                },
          recovery: recovery == null
              ? null
              : (context) {
                  contexts?.add(context);
                  return recovery(context);
                },
          confirmation: confirmation == null
              ? null
              : (context) {
                  contexts?.add(context);
                  return confirmation(context);
                },
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
      return handoffs.single;
    }

    final unknown = await run();
    expect(unknown.identity.isolated, isFalse);
    expect(unknown.identity.assetRevision, isNull);
    expect(unknown.identity.bindingRevision, isNotNull);
    expect(unknown.identity.assetRevision, isNot(rule.document.version));
    expect(unknown.identity.bindingRevision, isNot(rule.document.version));
    final firstAdmission = StreamAdmissionPolicy().decide(
      target: unknown.identity,
    );
    expect(firstAdmission.admitted, isTrue);
    expect(firstAdmission.outcome, StreamAdmissionOutcome.zeroStart);
    expect(firstAdmission.inheritProgress, isFalse);
    expect(firstAdmission.inheritCompletion, isFalse);
    expect(firstAdmission.retainTracker, isFalse);
    expect(firstAdmission.inheritTiming, isFalse);
    expect(firstAdmission.inheritOffset, isFalse);

    final confirmedContexts = <StreamPlayEvidenceContext>[];
    final confirmed = await run(
      evidence: (context) async => StreamPlayAssetEvidence(
        strongEtag: 'W/"weak"',
        etagOrigin: context.mediaUri.origin,
        etagResourcePath: context.mediaUri.path,
      ),
      recovery: (context) async => null,
      confirmation: (context) async =>
          const StreamPlayAssetEvidence(confirmedBindingRevision: 'bind-confirmed'),
      contexts: confirmedContexts,
    );
    expect(confirmed.identity.isolated, isFalse);
    expect(confirmed.identity.assetRevision, isNull);
    expect(confirmed.identity.bindingRevision, isNotNull);
    expect(confirmed.identity.bindingRevision, isNot(unknown.identity.bindingRevision));
    expect(confirmed.identity.bindingRevision, isNot(rule.document.version));
    expect(confirmedContexts, hasLength(3));
    expect(
      confirmedContexts.every(
            (context) => context.source.key == confirmed.source.key,
      ),
      isTrue,
    );
    expect(
      confirmedContexts.map((context) => context.ruleId).toSet(),
      <String>{rule.document.id},
    );

    final recoveryContexts = <StreamPlayEvidenceContext>[];
    final recovered = await run(
      evidence: (context) async => StreamPlayAssetEvidence(
        strongEtag: '"v1"',
        etagOrigin: 'https://untrusted.example.test',
        etagResourcePath: context.mediaUri.path,
      ),
      recovery: (context) async =>
          const StreamPlayAssetEvidence(sourceRevision: 'source-rev-1'),
      confirmation: (context) async =>
          throw StateError('confirmation should not be called'),
      contexts: recoveryContexts,
    );
    expect(recovered.identity.isolated, isFalse);
    expect(recovered.identity.assetRevision, isNotNull);
    expect(recovered.identity.assetRevision, isNot(rule.document.version));
    expect(recovered.identity.bindingRevision, isNotNull);
    expect(recoveryContexts, hasLength(2));

    await unknown.release();
    await confirmed.release();
    await recovered.release();
  });

  test('HLS without evidence can zero-start but never claims same version',
      () async {
    final rule = _compile(_rulePayload(name: 'HLS Unknown Rule'));
    final handoffs = <StreamPlayOpenHandoff>[];
    for (var i = 0; i < 2; i++) {
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        return _ok('<video src="/media/hls.m3u8"></video>');
      });
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          leaseFactory: _FakeLeaseFactory().open,
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
    }
    expect(handoffs, hasLength(2));
    expect(handoffs[0].identity.isolated, isFalse);
    expect(handoffs[0].identity.assetRevision, isNull);
    expect(handoffs[0].identity.bindingRevision, isNotNull);
    expect(handoffs[0].identity, handoffs[1].identity);
    final policy = StreamAdmissionPolicy();
    final first = policy.decide(target: handoffs[0].identity);
    expect(first.admitted, isTrue);
    expect(first.outcome, StreamAdmissionOutcome.zeroStart);
    expect(first.inheritProgress, isFalse);
    expect(first.inheritTiming, isFalse);
    final second = policy.decide(
      target: handoffs[1].identity,
      reference: handoffs[0].identity,
    );
    expect(second.admitted, isTrue);
    expect(second.exactInheritance, isFalse);
    expect(second.outcome, StreamAdmissionOutcome.zeroStart);
    expect(second.inheritProgress, isFalse);
    expect(second.inheritCompletion, isFalse);
    expect(second.retainTracker, isFalse);
    expect(second.inheritTiming, isFalse);
    expect(second.inheritOffset, isFalse);
    await handoffs[0].release();
    await handoffs[1].release();
  });

  test('weak evidence cannot inherit old version progress or timing', () async {
    final rule = _compile(_rulePayload(name: 'Weak Evidence Rule'));
    Future<StreamPlayOpenHandoff> open(StreamPlayEvidenceCallback evidence) async {
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        return _ok('<video src="/media/same.m3u8"></video>');
      });
      final handoffs = <StreamPlayOpenHandoff>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          leaseFactory: _FakeLeaseFactory(evidenceBuilder: (grant) {
            return null;
          }).open,
          evidence: evidence,
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
      return handoffs.single;
    }

    final reference = await open((context) async {
      return StreamPlayAssetEvidence(
        strongEtag: '"v1"',
        etagOrigin: context.mediaUri.origin,
        etagResourcePath: context.mediaUri.path,
      );
    });
    final weak = await open((context) async {
      return StreamPlayAssetEvidence(
        strongEtag: 'W/"v1"',
        etagOrigin: context.mediaUri.origin,
        etagResourcePath: context.mediaUri.path,
      );
    });
    expect(weak.identity.isolated, isFalse);
    expect(weak.identity.assetRevision, isNull);
    expect(weak.identity.bindingRevision, isNotNull);
    final decision = StreamAdmissionPolicy().decide(
      target: weak.identity,
      reference: reference.identity,
    );
    expect(decision.admitted, isTrue);
    expect(decision.exactInheritance, isFalse);
    expect(decision.outcome, StreamAdmissionOutcome.zeroStart);
    expect(decision.inheritProgress, isFalse);
    expect(decision.inheritCompletion, isFalse);
    expect(decision.retainTracker, isFalse);
    expect(decision.inheritTiming, isFalse);
    expect(decision.inheritOffset, isFalse);
    await reference.release();
    await weak.release();
  });

  test('same version with strong ETag evidence resumes progress and timing',
      () async {
    final rule = _compile(_rulePayload(name: 'Same Version Rule'));
    final handoffs = <StreamPlayOpenHandoff>[];
    for (var i = 0; i < 2; i++) {
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        return _ok('<video src="/media/same.m3u8"></video>');
      });
      final leases = _FakeLeaseFactory(
        evidenceBuilder: (grant) =>
            _strongEtagEvidence(grant, etag: '"same"'),
      );
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          leaseFactory: leases.open,
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
    }
    expect(handoffs[0].identity, handoffs[1].identity);
    expect(handoffs[0].identity.assetRevision, isNotNull);
    expect(handoffs[0].identity.bindingRevision, isNotNull);
    final decision = StreamAdmissionPolicy().decide(
      target: handoffs[1].identity,
      reference: handoffs[0].identity,
    );
    expect(decision.admitted, isTrue);
    expect(decision.exactInheritance, isTrue);
    expect(decision.reason, StreamAdmissionReason.sameAssetImmutableRevision);
    expect(decision.inheritProgress, isTrue);
    expect(decision.inheritCompletion, isTrue);
    expect(decision.retainTracker, isTrue);
    expect(decision.inheritTiming, isTrue);
    await handoffs[0].release();
    await handoffs[1].release();
  });

  test('revocation and conflict reject while rebinding changes binding revision',
      () async {
    final rule = _compile(_rulePayload(name: 'Revoke Rebind Rule'));
    Future<StreamPlayOpenHandoff> open(
      StreamPlayAssetEvidence Function(StreamPlayEvidenceContext) evidence,
    ) async {
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        return _ok('<video src="/media/same.m3u8"></video>');
      });
      final handoffs = <StreamPlayOpenHandoff>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          leaseFactory: _FakeLeaseFactory().open,
          evidence: (context) async => evidence(context),
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
      return handoffs.single;
    }

    StreamPlayAssetEvidence withBinding(
      StreamPlayEvidenceContext context,
      String binding, {
      bool revoked = false,
      bool conflicted = false,
    }) => StreamPlayAssetEvidence(
      strongEtag: '"v1"',
      etagOrigin: context.mediaUri.origin,
      etagResourcePath: context.mediaUri.path,
      confirmedBindingRevision: binding,
      revoked: revoked,
      conflicted: conflicted,
    );

    final original = await open(
      (context) => withBinding(context, 'bind-a'),
    );
    expect(original.identity.isolated, isFalse);
    expect(original.identity.bindingRevision, isNotNull);

    final revoked = await open(
      (context) => withBinding(context, 'bind-a', revoked: true),
    );
    expect(revoked.identity.revoked, isTrue);
    expect(revoked.identity.isolated, isTrue);
    final revokedDecision = StreamAdmissionPolicy().decide(
      target: revoked.identity,
      reference: original.identity,
    );
    expect(revokedDecision.admitted, isFalse);
    expect(revokedDecision.outcome, StreamAdmissionOutcome.isolated);
    expect(revokedDecision.inheritProgress, isFalse);
    expect(revokedDecision.retainTracker, isFalse);

    final conflicted = await open(
      (context) => withBinding(context, 'bind-a', conflicted: true),
    );
    expect(conflicted.identity.conflicted, isTrue);
    expect(conflicted.identity.isolated, isTrue);
    expect(
      StreamAdmissionPolicy()
          .decide(target: conflicted.identity, reference: original.identity)
          .admitted,
      isFalse,
    );

    final rebound = await open(
      (context) => withBinding(context, 'bind-b'),
    );
    expect(rebound.identity.isolated, isFalse);
    expect(rebound.identity.bindingRevision, isNotNull);
    expect(
      rebound.identity.bindingRevision,
      isNot(original.identity.bindingRevision),
    );
    expect(rebound.identity.assetRevision, original.identity.assetRevision);
    final rebindDecision = StreamAdmissionPolicy().decide(
      target: rebound.identity,
      reference: original.identity,
    );
    expect(rebindDecision.exactInheritance, isFalse);
    expect(rebindDecision.reason, StreamAdmissionReason.bindingChanged);
    expect(rebindDecision.inheritProgress, isFalse);
    expect(rebindDecision.inheritCompletion, isFalse);
    expect(rebindDecision.retainTracker, isFalse);
    expect(rebindDecision.inheritTiming, isFalse);

    await original.release();
    await revoked.release();
    await conflicted.release();
    await rebound.release();
  });

  test('external feedback, cancellation and unload barrier callbacks are wired',
      () async {
    final rule = _compile(_rulePayload(name: 'P1 Callback Rule'));
    final pending = Completer<StreamRuleHttpResult>();
    final client = _FakeRuleHttpClient((request) => pending.future);
    final lifecycle = StreamOpenLifecycle();
    final feedback = <StreamOpenFeedback>[];
    final cancelled = <SourceItemRef>[];
    final barriers = <SourceItemRef>[];
    var openCalls = 0;
    final future = openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: lifecycle,
        rules: <CompiledStreamRule>[rule],
        work: _work(),
        episode: _episode,
        httpClient: client,
        leaseFactory: _FakeLeaseFactory().open,
        budgetConfig: const StreamOpenBudgetConfig(
          feedbackDelay: Duration(milliseconds: 20),
          queryTimeout: Duration(seconds: 5),
          totalTimeout: Duration(seconds: 5),
        ),
        onFeedback: feedback.add,
        onCancel: cancelled.add,
        awaitUnloadBarrier: (candidate) async {
          barriers.add(candidate);
        },
        open: (handoff) async {
          openCalls += 1;
          return true;
        },
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(feedback, isNotEmpty);
    expect(feedback.first.phase, StreamOpenFeedbackPhase.querying);
    lifecycle.cancel();
    final result = await future;
    expect(result.outcome, StreamOpenOutcome.cancelled);
    expect(cancelled, hasLength(1));
    expect(barriers, hasLength(1));
    expect(cancelled.single.key, barriers.single.key);
    expect(openCalls, 0);
  });

  test('failed external output releases the lease before next rule opens',
      () async {
    final first = _compile(
      _rulePayload(name: 'First Rule', prefix: '/r1'),
    );
    final second = _compile(
      _rulePayload(name: 'Second Rule', prefix: '/r2'),
    );
    final client = _FakeRuleHttpClient((request) async {
      final round = request.uri.path.startsWith('/r2') ? '/r2' : '/r1';
      if (request.uri.path == '$round/search') {
        return _ok(_searchBody('Target Work 第二季', '$round/work/1'));
      }
      if (request.uri.path == '$round/work/1') {
        return _ok(_chapterBody(firstHref: '$round/play/1'));
      }
      return _ok('<video src="/media/ok.m3u8"></video>');
    });
    final leases = _FakeLeaseFactory();
    final events = <String>[];
    final handoffs = <StreamPlayOpenHandoff>[];
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[first, second],
        work: _work(),
        episode: _episode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          final call = events.length;
          events.add('open-$call');
          handoffs.add(handoff);
          if (call == 0) return false;
          return true;
        },
      ),
    );

    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource!.key, handoffs[1].source.key);
    expect(
      result.openedSource!.endpointId,
      'stream-rule:${second.document.id}',
    );
    expect(events, <String>['open-0', 'open-1']);
    expect(leases.issued, 2);
    expect(leases.releaseCalls, 1);
  });

  test('cancellation during external open reclaims lease and transfers nothing',
      () async {
    final rule = _compile(_rulePayload(name: 'Cancel Rule'));
    final client = _FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return _ok(_chapterBody());
      }
      return _ok('<video src="/media/cancel.m3u8"></video>');
    });
    final leases = _FakeLeaseFactory();
    final lifecycle = StreamOpenLifecycle();
    final started = Completer<StreamPlayOpenHandoff>();
    final gate = Completer<bool>();
    final resultFuture = openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: lifecycle,
        rules: <CompiledStreamRule>[rule],
        work: _work(),
        episode: _episode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) {
          if (!started.isCompleted) started.complete(handoff);
          return gate.future;
        },
      ),
    );
    await started.future;
    lifecycle.cancel();
    await Future<void>.delayed(Duration.zero);
    expect(leases.releaseCalls, 1);
    gate.complete(true);
    final result = await resultFuture;
    expect(result.outcome, StreamOpenOutcome.cancelled);
    expect(result.openedSource, isNull);
    expect(leases.releaseCalls, 1);
  });

  test('manual selection supersedes automatic and opens only manual rule',
      () async {
    final auto = _compile(
      _rulePayload(name: 'Auto Rule', prefix: '/r1'),
    );
    final manual = _compile(
      _rulePayload(name: 'Manual Rule', prefix: '/r2'),
    );
    final client = _FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r2/search') {
        return _ok(_searchBody('Target Work 第二季', '/r2/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return _ok(_chapterBody(firstHref: '/r1/play/1'));
      }
      if (request.uri.path == '/r2/work/1') {
        return _ok(_chapterBody(firstHref: '/r2/play/1'));
      }
      return _ok('<video src="/media/manual.m3u8"></video>');
    });
    final lifecycle = StreamOpenLifecycle();
    final leases = _FakeLeaseFactory();
    final autoOpenStarted = Completer<void>();
    final autoGate = Completer<bool>();
    final openedRules = <String>[];
    final autoFuture = openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: lifecycle,
        rules: <CompiledStreamRule>[auto],
        work: _work(),
        episode: _episode,
        automatic: true,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openedRules.add(handoff.source.endpointId);
          if (!autoOpenStarted.isCompleted) autoOpenStarted.complete();
          return autoGate.future;
        },
      ),
    );
    await autoOpenStarted.future;
    final manualFuture = openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: lifecycle,
        rules: <CompiledStreamRule>[auto, manual],
        work: _work(),
        episode: _episode,
        manualRuleId: manual.document.id,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openedRules.add(handoff.source.endpointId);
          return true;
        },
      ),
    );
    final autoResult = await autoFuture;
    expect(autoResult.outcome, StreamOpenOutcome.superseded);
    final manualResult = await manualFuture;
    expect(manualResult.outcome, StreamOpenOutcome.opened);
    expect(
      manualResult.openedSource!.endpointId,
      'stream-rule:${manual.document.id}',
    );
    expect(manualResult.openedSource!.providerItemId, startsWith('stream:'));
    autoGate.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(openedRules, <String>[
      'stream-rule:${auto.document.id}',
      'stream-rule:${manual.document.id}',
    ]);
    expect(leases.releaseCalls, 1);
  });

  test('unapproved host is rejected; public http rule source still works',
      () async {
    final unapprovedRule = _compile(_rulePayload(name: 'Unapproved Rule'));
    final client = _FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return _ok(
          _searchBody(
            'Target Work 第二季',
            'https://evil.example.test/work/1',
          ),
        );
      }
      return _ok(_chapterBody());
    });
    final leases = _FakeLeaseFactory();
    var openCalls = 0;
    final unapproved = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[unapprovedRule],
        work: _work(),
        episode: _episode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openCalls += 1;
          return true;
        },
      ),
    );
    expect(unapproved.outcome, StreamOpenOutcome.failed);
    expect(client.requests, hasLength(1));
    expect(client.requests.single.stage, StreamRuleStageKind.search);
    expect(leases.issued, 0);
    expect(openCalls, 0);

    final httpRule = _compile(
      _rulePayload(
        name: 'Public HTTP Rule',
        baseUrl: 'http://alpha.example.test',
      ),
    );
    final httpClient = _FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return _ok(_chapterBody());
      }
      return _ok('<video src="/media/http.m3u8"></video>');
    });
    final httpResult = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[httpRule],
        work: _work(),
        episode: _episode,
        httpClient: httpClient,
        leaseFactory: leases.open,
        open: (handoff) async => true,
      ),
    );
    expect(httpResult.outcome, StreamOpenOutcome.opened);
    expect(httpClient.requests, isNotEmpty);
    expect(
      httpClient.requests.every((request) => request.uri.scheme == 'http'),
      isTrue,
    );
  });

  test('token change keeps stable source identity and scoped revision', () async {
    final rule = _compile(_rulePayload(name: 'Token Rule'));
    final handoffs = <StreamPlayOpenHandoff>[];
    for (final token in <String>['one', 'two']) {
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        return _ok('<video src="/media/one.m3u8?t=$token"></video>');
      });
      final leases = _FakeLeaseFactory(
        evidenceBuilder: (grant) => _strongEtagEvidence(grant),
      );
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          leaseFactory: leases.open,
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
    }
    expect(handoffs, hasLength(2));
    expect(handoffs[0].source.key, handoffs[1].source.key);
    expect(handoffs[0].source.providerItemId, handoffs[1].source.providerItemId);
    expect(handoffs[0].source.providerItemId, startsWith('stream:'));
    expect(handoffs[0].identity, handoffs[1].identity);
    expect(handoffs[0].identity.isolated, isFalse);
    expect(handoffs[0].identity.assetRevision, isNotNull);
    expect(
      handoffs[0].identity.bindingRevision,
      handoffs[1].identity.bindingRevision,
    );
    final resumed = StreamAdmissionPolicy().decide(
      target: handoffs[1].identity,
      reference: handoffs[0].identity,
    );
    expect(resumed.admitted, isTrue);
    expect(resumed.exactInheritance, isTrue);
    expect(resumed.inheritProgress, isTrue);
    expect(resumed.inheritTiming, isTrue);
    await handoffs[0].release();
    await handoffs[1].release();
  });

  test('negative: rule A redirect to rule B host is rejected', () async {
    final ruleA = _compile(
      _rulePayload(
        name: 'Rule A',
        prefix: '/a',
        baseUrl: 'https://a.example.test',
      ),
    );
    final ruleB = _compile(
      _rulePayload(
        name: 'Rule B',
        prefix: '/b',
        baseUrl: 'https://b.example.test',
      ),
    );
    final client = _FakeRuleHttpClient((request) async {
      if (request.uri.host == 'a.example.test') {
        if (request.uri.path == '/a/search') {
          return _ok(
            _searchBody('Target Work 第二季', '/a/work/1'),
            finalUri: 'https://b.example.test/landing',
          );
        }
        if (request.uri.path == '/a/work/1') {
          return _ok(_chapterBody(firstHref: '/a/play/1'));
        }
        return _ok('<video src="/media/3.m3u8"></video>');
      }
      if (request.uri.path == '/b/search') {
        return _ok(_searchBody('Wrong Work', '/b/work/1'));
      }
      return _ok('<root></root>');
    });
    var openCalls = 0;
    final leases = _FakeLeaseFactory();
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[ruleA, ruleB],
        work: _work(),
        episode: _episode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openCalls += 1;
          return true;
        },
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(openCalls, 0);
    expect(leases.issued, 0);
    expect(
      client.requests.where((request) => request.uri.host == 'a.example.test'),
      hasLength(1),
    );
  });

  test('negative: payload self-reported CDN domain is not trusted', () async {
    final rule = _compile(
      _rulePayload(
        name: 'Self CDN Rule',
        extra: <String, Object?>{
          'cdnHosts': 'https://cdn.evil.example.test/media',
          'approvedDomains': <Object?>['https://cdn.evil.example.test'],
        },
      ),
    );
    final client = _FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return _ok(_chapterBody());
      }
      return _ok(
        '<video src="https://127.0.0.1/media/3.m3u8"></video>',
      );
    });
    var openCalls = 0;
    final leases = _FakeLeaseFactory();
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: _work(),
        episode: _episode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openCalls += 1;
          return true;
        },
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(openCalls, 0);
    expect(leases.issued, 0);
  });

  test('different line or chapter at same URL has distinct source identity',
      () async {
    final rule = _compile(_rulePayload(name: 'Line Rule'));
    final handoffs = <StreamPlayOpenHandoff>[];
    for (final roadName in <String>['线路一', '线路二']) {
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(
            _chapterBody(
              firstHref: '/r1/play/same',
              secondHref: '/r1/play/same',
            ),
          );
        }
        return _ok('<video src="/media/same.m3u8"></video>');
      });
      final leases = _FakeLeaseFactory(
        evidenceBuilder: (grant) => _strongEvidence(grant),
      );
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          manualRoadName: roadName,
          httpClient: client,
          leaseFactory: leases.open,
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
    }
    expect(handoffs, hasLength(2));
    expect(handoffs[0].source.key, isNot(handoffs[1].source.key));
    expect(
      handoffs[0].source.providerItemId,
      isNot(handoffs[1].source.providerItemId),
    );
    expect(
      handoffs[0].source.providerItemId,
      startsWith('stream:'),
    );
    expect(
      handoffs[0].identity.sourceKey,
      isNot(handoffs[1].identity.sourceKey),
    );
    expect(
      handoffs[0].identity.assetRevision,
      isNot(handoffs[1].identity.assetRevision),
    );
    expect(
      StreamAdmissionPolicy()
          .decide(
            target: handoffs[1].identity,
            reference: handoffs[0].identity,
          )
          .exactInheritance,
      isFalse,
    );
    await handoffs[0].release();
    await handoffs[1].release();
  });

  test('different chapter at same URL has distinct source identity and revision',
      () async {
    final rule = _compile(_rulePayload(name: 'Chapter Rule'));
    const chapterBody =
        '<root>'
        '<div class="road" data-road="线路一">'
        '<a href="/r1/play/same">第二季 第1集</a>'
        '<a href="/r1/play/same">第二季 第2集</a>'
        '</div>'
        '</root>';
    final handoffs = <StreamPlayOpenHandoff>[];
    for (final episodeNumber in <int>[1, 2]) {
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(chapterBody);
        }
        return _ok('<video src="/media/same.m3u8"></video>');
      });
      final leases = _FakeLeaseFactory(
        evidenceBuilder: (grant) => _strongEvidence(grant),
      );
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(episode: episodeNumber),
          episode: _episode,
          httpClient: client,
          leaseFactory: leases.open,
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
    }
    expect(handoffs, hasLength(2));
    expect(handoffs[0].source.key, isNot(handoffs[1].source.key));
    expect(
      handoffs[0].identity.sourceKey,
      isNot(handoffs[1].identity.sourceKey),
    );
    expect(
      handoffs[0].identity.assetRevision,
      isNot(handoffs[1].identity.assetRevision),
    );
    expect(
      StreamAdmissionPolicy()
          .decide(
            target: handoffs[1].identity,
            reference: handoffs[0].identity,
          )
          .exactInheritance,
      isFalse,
    );
    await handoffs[0].release();
    await handoffs[1].release();
  });

  test(
    'non-webview rule falls back to WebView DOM when search and chapter return 403/503',
    () async {
      final rule = _compile(_rulePayload(name: 'WebView Blocked Fallback'));
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return const StreamRuleHttpResult.failure(
            StreamFetchStatus.httpError,
            statusCode: 403,
          );
        }
        if (request.uri.path == '/r1/work/1') {
          return const StreamRuleHttpResult.failure(
            StreamFetchStatus.httpError,
            statusCode: 503,
          );
        }
        return _ok('<video src="/media/dom.m3u8"></video>');
      });
      final sniffer = _PageFallbackSniffer((request) {
        if (request.url.path == '/r1/search') {
          return _searchBody('Target Work 第二季', '/r1/work/1');
        }
        if (request.url.path == '/r1/work/1') {
          return _chapterBody();
        }
        return '';
      });
      final leases = _FakeLeaseFactory();
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          webViewSniffer: sniffer,
          leaseFactory: leases.open,
          open: (_) async => true,
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
      final paths = sniffer.pageRequests
          .map((request) => request.url.path)
          .toList();
      expect(paths, contains('/r1/search'));
      expect(paths, contains('/r1/work/1'));
    },
  );

  test(
    'requiresWebview rule retries hidden WebView sniff when first lease fails',
    () async {
      final rule = _compile(
        _rulePayload(
          name: 'WebView Lease Fallback',
          extra: const <String, Object?>{'useWebview': true},
        ),
      );
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work S2', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        return _ok('<video src="/media/static-fail.m3u8"></video>');
      });
      final sniffer = _LeaseFallbackSniffer();
      final grants = <StreamMediaLeaseGrant>[];
      final leases = <Completer<void>>[];
      var attempts = 0;
      final handoffs = <StreamPlayOpenHandoff>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          webViewSniffer: sniffer,
          leaseFactory: (grant, {
            required transport,
            required addressPolicy,
            required cancellation,
          }) async {
            attempts += 1;
            grants.add(grant);
            if (attempts == 1) {
              throw StateError('first candidate rejected');
            }
            final released = Completer<void>();
            leases.add(released);
            return StreamPlayIssuedLease(
              uri: Uri.parse('http://127.0.0.1:4300/session/media.m3u8'),
              release: () async {
                if (!released.isCompleted) released.complete();
              },
            );
          },
          open: (handoff) async {
            handoffs.add(handoff);
            return true;
          },
        ),
      );

      expect(
        result.outcome,
        StreamOpenOutcome.opened,
        reason:
            'business=${result.businessFailures} shard=${result.shardFailures}',
      );
      expect(attempts, 2);
      expect(
        grants.first.mediaUri.toString(),
        'https://media.cdn.test/v/from-webview.m3u8',
      );
      expect(
        grants.last.mediaUri.toString(),
        'https://media.cdn.test/v/from-webview.m3u8',
      );
      expect(sniffer.requests, hasLength(2));
      expect(
        sniffer.requests.every((request) => request.url.path == '/r1/play/1'),
        isTrue,
      );
      expect(handoffs, hasLength(1));
      await handoffs.single.release();
    },
  );

  test(
    'requiresWebview rule falls back to WebView DOM when search returns empty SPA page',
    () async {
      final rule = _compile(
        _rulePayload(
          name: 'WebView Search DOM',
          extra: const <String, Object?>{'useWebview': true},
        ),
      );
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok('<html><body><div id="app"></div></body></html>');
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        return _ok('<video src="/media/dom.m3u8"></video>');
      });
      final sniffer = _PageFallbackSniffer(
        (request) => request.url.path == '/r1/search'
            ? _searchBody('Target Work 第二季', '/r1/work/1')
            : '',
      );
      final leases = _FakeLeaseFactory();
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          webViewSniffer: sniffer,
          leaseFactory: leases.open,
          open: (_) async => true,
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
      expect(sniffer.pageRequests, isNotEmpty);
      expect(
        sniffer.pageRequests.every(
          (request) => request.url.path == '/r1/search',
        ),
        isTrue,
      );
    },
  );

  test(
    'requiresWebview rule falls back to WebView DOM when chapter page is empty SPA',
    () async {
      final rule = _compile(
        _rulePayload(
          name: 'WebView Chapter DOM',
          extra: const <String, Object?>{'useWebview': true},
        ),
      );
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok('<html><body><div id="app"></div></body></html>');
        }
        return _ok('<video src="/media/dom.m3u8"></video>');
      });
      final sniffer = _PageFallbackSniffer(
        (request) => request.url.path == '/r1/work/1' ? _chapterBody() : '',
      );
      final leases = _FakeLeaseFactory();
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          webViewSniffer: sniffer,
          leaseFactory: leases.open,
          open: (_) async => true,
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
      expect(sniffer.pageRequests, isNotEmpty);
      expect(
        sniffer.pageRequests.every(
          (request) => request.url.path == '/r1/work/1',
        ),
        isTrue,
      );
    },
  );

  test('propagates detailed stream lease failure hint', () async {
    final rule = _compile(_rulePayload(name: 'Lease Hint Rule'));
    final client = _FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return _ok(_chapterBody());
      }
      return _ok('<video src="/media/hint.m3u8"></video>');
    });
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: _work(),
        episode: _episode,
        httpClient: client,
        leaseFactory: (
          grant, {
          required transport,
          required addressPolicy,
          required cancellation,
        }) async {
          throw const StreamMediaLeaseException(
            StreamMediaLeaseError.upstreamFailed,
            detailCode: 'http:403',
          );
        },
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.failureHint, '拉流 403 防盗链拒绝');
  });

  test('propagates site_blocked WebView failure hint', () async {
    final rule = _compile(
      _rulePayload(
        name: 'Site Blocked Rule',
        extra: const <String, Object?>{'useWebview': true},
      ),
    );
    final client = _FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return _ok(_chapterBody());
      }
      return _ok('<html><body>no static media</body></html>');
    });
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: _work(),
        episode: _episode,
        httpClient: client,
        webViewSniffer: _SiteBlockedSniffer(),
        leaseFactory: _FakeLeaseFactory().open,
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.failureHint, '站点拦截（403/503），请切换节点或换源');
  });

  test('probe honors httpRequestTimeout over budget query timeout', () async {
    final rule = _compile(_rulePayload(name: 'Probe Timeout Rule'));
    final client = _FakeRuleHttpClient((request) async {
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (request.uri.path == '/r1/search') {
        return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return _ok(_chapterBody());
      }
      return _ok('<video src="/media/timeout.m3u8"></video>');
    });
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: _work(),
        episode: _episode,
        httpClient: client,
        budgetConfig: const StreamOpenBudgetConfig(
          queryTimeout: Duration(seconds: 2),
          resolveTimeout: Duration(seconds: 2),
          outputTimeout: Duration(seconds: 2),
          totalTimeout: Duration(seconds: 5),
          feedbackDelay: Duration(milliseconds: 10),
        ),
        httpRequestTimeout: const Duration(milliseconds: 30),
        leaseFactory: _FakeLeaseFactory().open,
        open: (_) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.shardFailures, {StreamOpenShardFailure.probeTimeout});
  });

  test(
    'caps WebView page captures to at most 1 across multiple aliases when 403/empty',
    () async {
      final rule = _compile(
        _rulePayload(
          name: 'Multi Alias Guard Rule',
          extra: const <String, Object?>{'useWebview': true},
        ),
      );
      final client = _FakeRuleHttpClient((request) async {
        return StreamRuleHttpResult.success(
          StreamRuleTransportResponse(
            statusCode: 403,
            bodyText: '<html>blocked</html>',
            finalUri: request.uri,
          ),
        );
      });
      final sniffer = _PageFallbackSniffer(
        (_) => '<html><body>empty spa</body></html>',
      );
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: const StreamEpisodeQuery(
            aliases: <String>[
              'Alias One',
              'Alias Two',
              'Alias Three',
              'Alias Four',
              'Alias Five',
            ],
            seasonNumber: 2,
            kind: StreamEpisodeKind.episode,
            episodeNumber: 1,
          ),
          episode: _episode,
          httpClient: client,
          webViewSniffer: sniffer,
          leaseFactory: _FakeLeaseFactory().open,
          open: (_) async => true,
        ),
      );
      expect(result.outcome, StreamOpenOutcome.failed);
      expect(sniffer.pageRequests, hasLength(1));
    },
  );

  test(
    'manualWorkKeyword and manualWorkIndex lock specific search item directly',
    () async {
      final rule = _compile(_rulePayload(name: 'Direct Lock Rule'));
      final requestedUris = <Uri>[];
      final client = _FakeRuleHttpClient((request) async {
        requestedUris.add(request.uri);
        if (request.uri.path == '/r1/search') {
          return _ok(
            "<root><li class='hit'><span class='name'>Unrelated Title A</span>"
            '<a href="/r1/work/a">x</a></li>'
            "<li class='hit'><span class='name'>Custom Alias Entry B</span>"
            '<a href="/r1/work/b">x</a></li></root>',
          );
        }
        if (request.uri.path == '/r1/work/b') {
          return _ok(_chapterBody(firstHref: '/r1/play/b1'));
        }
        return _ok('<video src="/media/direct-lock.m3u8"></video>');
      });
      final leases = _FakeLeaseFactory();
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          manualRuleId: rule.document.id,
          manualWorkKeyword: 'Direct Keyword',
          manualWorkIndex: 1,
          httpClient: client,
          leaseFactory: leases.open,
          open: (_) async => true,
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
      expect(
        requestedUris.any(
          (uri) =>
              uri.path == '/r1/search' &&
              uri.queryParameters['q'] == 'Direct Keyword',
        ),
        isTrue,
      );
      expect(requestedUris.any((uri) => uri.path == '/r1/work/b'), isTrue);
      expect(
        requestedUris.any(
          (uri) => (uri.queryParameters['q'] ?? '').contains('Target'),
        ),
        isFalse,
      );
    },
  );

  test(
    'automatically falls back to second qualifying road when first road lease returns 403',
    () async {
      final rule = _compile(_rulePayload(name: 'Multi Road Fallback Rule'));
      final requestedPaths = <String>[];
      final client = _FakeRuleHttpClient((request) async {
        requestedPaths.add(request.uri.path);
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(
            _chapterBody(firstHref: '/r1/play/road1', secondHref: '/r1/play/road2'),
          );
        }
        if (request.uri.path == '/r1/play/road1') {
          return _ok('<video src="/media/road1-blocked.m3u8"></video>');
        }
        return _ok('<video src="/media/road2-ok.m3u8"></video>');
      });
      final leases = _FakeLeaseFactory();
      final leaseGrants = <StreamMediaLeaseGrant>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          leaseFactory: (
            grant, {
            required transport,
            required addressPolicy,
            required cancellation,
          }) async {
            leaseGrants.add(grant);
            if (grant.mediaUri.path.contains('road1-blocked')) {
              throw const StreamMediaLeaseException(
                StreamMediaLeaseError.upstreamFailed,
              );
            }
            return leases.open(
              grant,
              transport: transport,
              addressPolicy: addressPolicy,
              cancellation: cancellation,
            );
          },
          open: (_) async => true,
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
      expect(leaseGrants, hasLength(2));
      expect(leaseGrants[0].mediaUri.path, '/media/road1-blocked.m3u8');
      expect(leaseGrants[1].mediaUri.path, '/media/road2-ok.m3u8');
      expect(requestedPaths, contains('/r1/play/road1'));
      expect(requestedPaths, contains('/r1/play/road2'));
    },
  );

  test(
    'explicit manualRoadIndex does not fall back to other roads on 403',
    () async {
      final rule = _compile(_rulePayload(name: 'Manual Road No Fallback'));
      final requestedPaths = <String>[];
      final client = _FakeRuleHttpClient((request) async {
        requestedPaths.add(request.uri.path);
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(
            _chapterBody(firstHref: '/r1/play/road1', secondHref: '/r1/play/road2'),
          );
        }
        if (request.uri.path == '/r1/play/road1') {
          return _ok('<video src="/media/road1-blocked.m3u8"></video>');
        }
        return _ok('<video src="/media/road2-ok.m3u8"></video>');
      });
      final leaseGrants = <StreamMediaLeaseGrant>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          manualRoadIndex: 0,
          httpClient: client,
          leaseFactory: (
            grant, {
            required transport,
            required addressPolicy,
            required cancellation,
          }) async {
            leaseGrants.add(grant);
            throw const StreamMediaLeaseException(
              StreamMediaLeaseError.upstreamFailed,
            );
          },
          open: (_) async => true,
        ),
      );
      expect(result.outcome, StreamOpenOutcome.failed);
      expect(leaseGrants, hasLength(1));
      expect(leaseGrants.single.mediaUri.path, '/media/road1-blocked.m3u8');
      expect(requestedPaths, contains('/r1/play/road1'));
      expect(requestedPaths, isNot(contains('/r1/play/road2')));
    },
  );

  test(
    'caps single-source multi-road fallback to at most 2 fallback roads (3 attempts total)',
    () async {
      final rule = _compile(_rulePayload(name: 'Capped Multi Road Fallback'));
      final requestedPaths = <String>[];
      final client = _FakeRuleHttpClient((request) async {
        requestedPaths.add(request.uri.path);
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(
            '<root>'
            '<div class="road" data-road="线路一"><a href="/r1/play/r1">第二季 第1集</a></div>'
            '<div class="road" data-road="线路二"><a href="/r1/play/r2">第二季 第1集</a></div>'
            '<div class="road" data-road="线路三"><a href="/r1/play/r3">第二季 第1集</a></div>'
            '<div class="road" data-road="线路四"><a href="/r1/play/r4">第二季 第1集</a></div>'
            '</root>',
          );
        }
        return _ok('<video src="/media${request.uri.path}.m3u8"></video>');
      });
      final leaseGrants = <StreamMediaLeaseGrant>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          leaseFactory: (
            grant, {
            required transport,
            required addressPolicy,
            required cancellation,
          }) async {
            leaseGrants.add(grant);
            throw const StreamMediaLeaseException(
              StreamMediaLeaseError.upstreamFailed,
            );
          },
          open: (_) async => true,
        ),
      );
      expect(result.outcome, StreamOpenOutcome.failed);
      expect(leaseGrants, hasLength(3));
      expect(requestedPaths, contains('/r1/play/r1'));
      expect(requestedPaths, contains('/r1/play/r2'));
      expect(requestedPaths, contains('/r1/play/r3'));
      expect(requestedPaths, isNot(contains('/r1/play/r4')));
    },
  );

  test(
    'manualWorkItem skips search requests and reuses preloaded chapters across road fallback',
    () async {
      final rule = _compile(_rulePayload(name: 'Preloaded Work Reuse Rule'));
      final requestedPaths = <String>[];
      final client = _FakeRuleHttpClient((request) async {
        requestedPaths.add(request.uri.path);
        if (request.uri.path == '/r1/work/preloaded') {
          return _ok(
            _chapterBody(
              firstHref: '/r1/play/road1',
              secondHref: '/r1/play/road2',
            ),
          );
        }
        if (request.uri.path == '/r1/play/road1') {
          return _ok('<video src="/media/road1-403.m3u8"></video>');
        }
        if (request.uri.path == '/r1/play/road2') {
          return _ok('<video src="/media/road2-ok.m3u8"></video>');
        }
        return _ok('<html>unexpected</html>');
      });
      final leases = _FakeLeaseFactory();
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          manualRuleId: rule.document.id,
          manualWorkKeyword: 'Target Work',
          manualWorkIndex: 0,
          manualWorkItem: StreamRuleSearchItem(
            name: 'Target Work 第二季',
            url: Uri.parse('https://alpha.example.test/r1/work/preloaded'),
            source: '/r1/work/preloaded',
          ),
          httpClient: client,
          leaseFactory: (
            grant, {
            required transport,
            required addressPolicy,
            required cancellation,
          }) async {
            if (grant.mediaUri.path.contains('road1-403')) {
              throw const StreamMediaLeaseException(
                StreamMediaLeaseError.upstreamFailed,
                detailCode: 'http:403',
              );
            }
            return leases.open(
              grant,
              transport: transport,
              addressPolicy: addressPolicy,
              cancellation: cancellation,
            );
          },
          open: (_) async => true,
        ),
      );
      expect(result.outcome, StreamOpenOutcome.opened);
      expect(
        requestedPaths.where((path) => path == '/r1/search'),
        isEmpty,
      );
      expect(
        requestedPaths.where((path) => path == '/r1/work/preloaded'),
        hasLength(1),
      );
      expect(requestedPaths, contains('/r1/play/road1'));
      expect(requestedPaths, contains('/r1/play/road2'));
    },
  );

  test(
    'locked work confirms season for unseasoned title and rejects conflicting season title',
    () async {
      final rule = _compile(_rulePayload(name: 'Alpha'));
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/work/unseasoned' ||
            request.uri.path == '/r1/work/s1-conflict') {
          return _ok(
            '<div class="road"><a href="/r1/play/ep1">第01集</a></div>',
          );
        }
        if (request.uri.path == '/r1/play/ep1') {
          return _ok('<video src="/media/ep1.m3u8"></video>');
        }
        return _ok('<html>unexpected</html>');
      });

      final leases = _FakeLeaseFactory();
      final okResult = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(season: 2, episode: 1),
          episode: _episode,
          manualRuleId: rule.document.id,
          manualWorkKeyword: 'Target Work',
          manualWorkIndex: 0,
          manualWorkItem: StreamRuleSearchItem(
            name: 'Target Work',
            url: Uri.parse('https://alpha.example.test/r1/work/unseasoned'),
            source: '/r1/work/unseasoned',
          ),
          httpClient: client,
          leaseFactory: leases.open,
          open: (_) async => true,
        ),
      );
      expect(okResult.outcome, StreamOpenOutcome.opened);

      final conflictResult = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(season: 2, episode: 1),
          episode: _episode,
          manualRuleId: rule.document.id,
          manualWorkKeyword: 'Target Work',
          manualWorkIndex: 0,
          manualWorkItem: StreamRuleSearchItem(
            name: 'Target Work 第一季',
            url: Uri.parse('https://alpha.example.test/r1/work/s1-conflict'),
            source: '/r1/work/s1-conflict',
          ),
          httpClient: client,
          leaseFactory: leases.open,
          open: (_) async => true,
        ),
      );
      expect(conflictResult.outcome, StreamOpenOutcome.failed);
      expect(
        conflictResult.businessFailures,
        contains(StreamOpenBusinessFailure.wrongSeason),
      );
    },
  );

  test(
    'emits 4-stage startup timing record and precise Chinese failure hints without leaking Cookie',
    () async {
      final rule = _compile(_rulePayload(name: 'Alpha'));
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/work/preloaded') {
          return _ok(
            '<div class="road"><a href="/r1/play/ep1">第01集</a></div>',
          );
        }
        if (request.uri.path == '/r1/play/ep1') {
          return _ok('<video src="/media/ep1.m3u8"></video>');
        }
        return _ok('<html>unexpected</html>');
      });

      final successTimings = <StreamStartupTimingRecord>[];
      final leases = _FakeLeaseFactory();
      final opened = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(season: 2, episode: 1),
          episode: _episode,
          manualRuleId: rule.document.id,
          manualWorkKeyword: 'Target Work',
          manualWorkIndex: 0,
          manualWorkItem: StreamRuleSearchItem(
            name: 'Target Work 第二季',
            url: Uri.parse('https://alpha.example.test/r1/work/preloaded'),
            source: '/r1/work/preloaded',
          ),
          httpClient: client,
          leaseFactory: leases.open,
          onStartupTiming: successTimings.add,
          open: (_) async => true,
        ),
      );
      expect(opened.outcome, StreamOpenOutcome.opened);
      expect(successTimings, hasLength(1));
      expect(successTimings.single.preloadedHit, isTrue);
      expect(successTimings.single.ruleId, rule.document.id);
      expect(successTimings.single.chapterMs, greaterThanOrEqualTo(0));
      expect(successTimings.single.leaseMs, greaterThanOrEqualTo(0));
      expect(successTimings.single.totalMs, greaterThanOrEqualTo(0));
      expect(successTimings.single.failureCode, isNull);

      final failTimings = <StreamStartupTimingRecord>[];
      final failed403 = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(season: 2, episode: 1),
          episode: _episode,
          manualRuleId: rule.document.id,
          manualWorkKeyword: 'Target Work',
          manualWorkIndex: 0,
          manualWorkItem: StreamRuleSearchItem(
            name: 'Target Work 第二季',
            url: Uri.parse('https://alpha.example.test/r1/work/preloaded'),
            source: '/r1/work/preloaded',
          ),
          httpClient: client,
          onStartupTiming: failTimings.add,
          leaseFactory: (
            grant, {
            required transport,
            required addressPolicy,
            required cancellation,
          }) async {
            throw const StreamMediaLeaseException(
              StreamMediaLeaseError.upstreamFailed,
              detailCode: 'http:403',
            );
          },
          open: (_) async => true,
        ),
      );
      expect(failed403.outcome, StreamOpenOutcome.failed);
      expect(failed403.failureHint, contains('403'));
      expect(failed403.failureHint, contains('防盗链'));
      expect(failTimings, hasLength(1));
      expect(failTimings.single.failureCode, 'hls:http:403');
    },
  );

  test(
    'challenge_window_closed reports dedicated hint instead of 403/503',
    () async {
      final rule = _compile(
        _rulePayload(
          name: 'Challenge Closed Rule',
          extra: const <String, Object?>{'useWebview': true},
        ),
      );
      final client = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return _ok(_searchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        return _ok('<html><body>empty</body></html>');
      });
      final closedSniffer = _ChallengeClosedSniffer();
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: _work(),
          episode: _episode,
          httpClient: client,
          webViewSniffer: closedSniffer,
          leaseFactory: _FakeLeaseFactory().open,
          open: (_) async => true,
        ),
      );
      expect(result.outcome, StreamOpenOutcome.failed);
      expect(result.failureHint, '人机验证未完成，请重试');
      expect(result.failureHint, isNot(contains('403')));
    },
  );

  test(
    'probe falls back to WebView capturePage on GET 429/networkError but skips fallback on POST or timeout',
    () async {
      final getRule = _compile(_rulePayload(name: 'Get Fallback Rule'));
      final sniffer = _PageFallbackSniffer(
        (_) => _searchBody('Target Work 第二季', '/r1/work/1'),
      );

      final client429 = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return const StreamRuleHttpResult.failure(
            StreamFetchStatus.httpError,
            statusCode: 429,
          );
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        return _ok('<video src="/media/ok.m3u8"></video>');
      });
      final res429 = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[getRule],
          work: _work(),
          episode: _episode,
          httpClient: client429,
          webViewSniffer: sniffer,
          leaseFactory: _FakeLeaseFactory().open,
          open: (_) async => true,
        ),
      );
      expect(res429.outcome, StreamOpenOutcome.opened);
      expect(sniffer.pageRequests, hasLength(1));

      final clientNetErr = _FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return const StreamRuleHttpResult.failure(
            StreamFetchStatus.tlsError,
          );
        }
        if (request.uri.path == '/r1/work/1') {
          return _ok(_chapterBody());
        }
        return _ok('<video src="/media/ok.m3u8"></video>');
      });
      final resNetErr = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[getRule],
          work: _work(),
          episode: _episode,
          httpClient: clientNetErr,
          webViewSniffer: sniffer,
          leaseFactory: _FakeLeaseFactory().open,
          open: (_) async => true,
        ),
      );
      expect(resNetErr.outcome, StreamOpenOutcome.opened);
      expect(sniffer.pageRequests, hasLength(2));

      final postRule = _compile(
        _rulePayload(
          name: 'Post No Fallback Rule',
          extra: const <String, Object?>{'usePost': true},
        ),
      );
      final postClient = _FakeRuleHttpClient((request) async {
        return const StreamRuleHttpResult.failure(
          StreamFetchStatus.unreachable,
        );
      });
      final resPost = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[postRule],
          work: _work(),
          episode: _episode,
          httpClient: postClient,
          webViewSniffer: sniffer,
          leaseFactory: _FakeLeaseFactory().open,
          open: (_) async => true,
        ),
      );
      expect(resPost.outcome, StreamOpenOutcome.failed);
      expect(sniffer.pageRequests, hasLength(2));
    },
  );
}
