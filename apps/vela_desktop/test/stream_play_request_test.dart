import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

const String _baseUrl = 'https://alpha.example.test';

final LogicalEpisodeKey fixtureEpisode = LogicalEpisodeKey('series-target', 's02e01');

StreamEpisodeQuery fixtureWork({int? episode = 1, int? season = 2}) => StreamEpisodeQuery(
  aliases: const <String>['Target Work'],
  seasonNumber: season,
  kind: StreamEpisodeKind.episode,
  episodeNumber: episode,
);

Map<String, Object?> fixtureRulePayload({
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

CompiledStreamRule fixtureCompile(Map<String, Object?> raw) {
  final entry = const StreamRuleImporter().importPayload(raw).entries.single;
  if (entry.disposition != StreamRuleImportDisposition.added || entry.compiled == null) {
    throw StateError(
      'Invalid test rule: '
      '${entry.diagnostics.map((item) => item.code).join(',')}',
    );
  }
  return entry.compiled!;
}

String fixtureSearchBody(String title, String href) =>
    "<root><li class='hit'><span class='name'>$title</span>"
    '<a href="$href">x</a></li></root>';

String fixtureChapterBody({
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

String fixturePlainSeasonChapterBody() =>
    '<root>'
    '<div class="road" data-road="线路一">'
    '<a href="/r1/play/1">第1集</a>'
    '<a href="/r1/play/2">第2集</a>'
    '<a href="/r1/play/3">第3集</a>'
    '</div>'
    '</root>';

StreamRuleHttpResult fixtureOk(String body, {String? finalUri}) => StreamRuleHttpResult.success(
  StreamRuleTransportResponse(statusCode: 200, bodyText: body, finalUri: finalUri == null ? null : Uri.parse(finalUri)),
);

final class FakeRuleHttpClient implements StreamRuleHttpClient {
  FakeRuleHttpClient(this._handler);

  final FutureOr<StreamRuleHttpResult> Function(StreamRuleTransportRequest) _handler;
  final List<StreamRuleTransportRequest> requests = <StreamRuleTransportRequest>[];
  final List<StreamRequestCancellation> cancellations = <StreamRequestCancellation>[];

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

final class FakeLeaseFactory {
  FakeLeaseFactory({this.evidenceBuilder});

  final StreamPlayAssetEvidence? Function(StreamMediaLeaseGrant grant)? evidenceBuilder;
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
      uri: Uri.parse('http://127.0.0.1:${4100 + index}/session-$index/media.m3u8'),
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

StreamPlayAssetEvidence fixtureStrongEvidence(
  StreamMediaLeaseGrant grant, {
  String etag = '"etag-1"',
  String binding = 'binding-1',
}) => StreamPlayAssetEvidence(
  strongEtag: etag,
  etagOrigin: grant.mediaUri.origin,
  etagResourcePath: grant.mediaUri.path,
  confirmedBindingRevision: binding,
);

StreamPlayAssetEvidence fixtureStrongEtagEvidence(StreamMediaLeaseGrant grant, {String etag = '"etag-1"'}) =>
    StreamPlayAssetEvidence(strongEtag: etag, etagOrigin: grant.mediaUri.origin, etagResourcePath: grant.mediaUri.path);

final class LeaseFallbackSniffer extends StreamWebViewSniffer {
  final List<WebViewSniffRequest> requests = <WebViewSniffRequest>[];

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    requests.add(request);
    if (requests.length == 1) {
      return const WebViewSniffResult.found(
        mediaUrl: 'https://media.cdn.test/v/rejected.m3u8',
        mediaKind: StreamMediaKind.hls,
      );
    }
    return const WebViewSniffResult.found(
      mediaUrl: 'https://media.cdn.test/v/from-webview.m3u8',
      mediaKind: StreamMediaKind.hls,
      headers: <String, String>{'Referer': 'https://alpha.example.test/r1/play/1'},
    );
  }

  @override
  Future<bool> showChallengeWindow(String sessionId) async => true;

  @override
  Future<void> hideChallengeWindow(String sessionId) async {}

  @override
  Future<void> cancelSession(String sessionId) async {}
}

final class SiteBlockedSniffer extends StreamWebViewSniffer {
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

final class ChallengeClosedSniffer extends StreamWebViewSniffer {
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

final class PageFallbackSniffer extends StreamWebViewSniffer {
  final List<WebViewPageRequest> pageRequests = <WebViewPageRequest>[];
  final String Function(WebViewPageRequest request) pageBody;

  PageFallbackSniffer(this.pageBody);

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
    return WebViewPageResult.page(html: pageBody(request), text: pageBody(request), finalUrl: request.url);
  }

  @override
  Future<bool> showChallengeWindow(String sessionId) async => true;

  @override
  Future<void> hideChallengeWindow(String sessionId) async {}

  @override
  Future<void> cancelSession(String sessionId) async {}
}

void main() {
  test('total timeout unloads before lease release even with a late open result', () async {
    final leases = FakeLeaseFactory();
    final late = Completer<bool>();
    final events = <String>[];
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: [fixtureCompile(fixtureRulePayload(name: 'Timeout Rule'))],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: FakeRuleHttpClient((request) => switch (request.uri.path) {
          '/r1/search' => fixtureOk(fixtureSearchBody('Target Work S2', '/r1/work/1')),
          '/r1/work/1' => fixtureOk(fixtureChapterBody()),
          _ => fixtureOk('<video src="/media/timeout.m3u8"></video>'),
        }),
        leaseFactory: leases.open,
        budgetConfig: const StreamOpenBudgetConfig(
          totalTimeout: Duration(milliseconds: 350),
          outputTimeout: Duration(seconds: 3),
        ),
        open: (_) {
          events.add('open');
          return late.future;
        },
        onCancel: (_) => events.add('cancel'),
        awaitUnloadBarrier: (_) async {
          events.add('unload:${leases.releaseCalls}');
        },
      ),
    );
    expect(result.shardFailures, contains(StreamOpenShardFailure.totalTimeout));
    expect(events, ['open', 'cancel', 'unload:0']);
    expect(leases.releaseCalls, 1);
    late.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(leases.releaseCalls, 1);
  });

  test('probe rejects a wrong season without resolving or opening', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Season Rule'));
    final client = FakeRuleHttpClient(
      (request) async => fixtureOk(fixtureSearchBody('Target Work Season 1', '/r1/work/1')),
    );
    final leases = FakeLeaseFactory();
    var openCalls = 0;
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(season: 2),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openCalls += 1;
          return true;
        },
      ),
    );

    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.businessFailures, {StreamOpenBusinessFailure.wrongSeason});
    expect(client.requests, hasLength(1));
    expect(client.requests.single.stage, StreamRuleStageKind.search);
    expect(leases.issued, 0);
    expect(openCalls, 0);
  });

  test('probe rejects a wrong episode before any page fetch', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Episode Rule'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      return fixtureOk(fixtureChapterBody(episodeName: '第二季 第2集'));
    });
    final leases = FakeLeaseFactory();
    var openCalls = 0;
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(episode: 1),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openCalls += 1;
          return true;
        },
      ),
    );

    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.businessFailures, {StreamOpenBusinessFailure.wrongEpisode});
    expect(client.requests.map((request) => request.stage).toList(), <StreamRuleStageKind>[
      StreamRuleStageKind.search,
      StreamRuleStageKind.chapter,
    ]);
    expect(leases.issued, 0);
    expect(openCalls, 0);
  });

  test('season 2 search binds plain chapter labels to the confirmed season', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Plain Season Rule'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work S2', '/r1/work/2'));
      }
      if (request.uri.path == '/r1/work/2') {
        return fixtureOk(fixturePlainSeasonChapterBody());
      }
      if (request.uri.path == '/r1/play/2') {
        return fixtureOk('<video src="/media/s2e2.m3u8"></video>');
      }
      return fixtureOk('<video src="/media/wrong.m3u8"></video>');
    });
    final handoffs = <StreamPlayOpenHandoff>[];
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(season: 2, episode: 2),
        episode: LogicalEpisodeKey('series-target', 's02e02'),
        httpClient: client,
        leaseFactory: FakeLeaseFactory().open,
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

  test('season 2 search still rejects other mixed and cross-work chapters', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Plain Season Negative Rule'));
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
      final client = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return fixtureOk(fixtureSearchBody('Target Work S2', '/r1/work/2'));
        }
        if (request.uri.path == '/r1/work/2') {
          return fixtureOk(entry.value.body);
        }
        return fixtureOk('<video src="/media/never.m3u8"></video>');
      });
      final leases = FakeLeaseFactory();
      var openCalls = 0;
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: fixtureWork(season: 2, episode: 2),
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
      expect(client.requests.map((request) => request.stage).toList(), <StreamRuleStageKind>[
        StreamRuleStageKind.search,
        StreamRuleStageKind.chapter,
      ], reason: entry.key);
    }
  });

  test('V4 synthetic season 2 token update keeps binding and resumes', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'V4 Token Season Rule'));
    final handoffs = <StreamPlayOpenHandoff>[];
    for (final token in <String>['one', 'two']) {
      final client = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return fixtureOk(fixtureSearchBody('星 海&+ S2', '/r1/work/2'));
        }
        if (request.uri.path == '/r1/work/2') {
          return fixtureOk(fixturePlainSeasonChapterBody());
        }
        if (request.uri.path == '/r1/play/2') {
          return fixtureOk('<video src="/media/s2e2.m3u8?t=$token"></video>');
        }
        return fixtureOk('<video src="/media/wrong.m3u8"></video>');
      });
      final leases = FakeLeaseFactory(evidenceBuilder: (grant) => fixtureStrongEtagEvidence(grant, etag: '"v4-s2e2"'));
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: const StreamEpisodeQuery(aliases: <String>['星 海&+'], seasonNumber: 2, episodeNumber: 2),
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
    final resumed = StreamAdmissionPolicy().decide(target: handoffs[1].identity, reference: handoffs[0].identity);
    expect(resumed.admitted, isTrue);
    expect(resumed.exactInheritance, isTrue);
    expect(resumed.inheritProgress, isTrue);
    expect(resumed.inheritTiming, isTrue);
    await handoffs[0].release();
    await handoffs[1].release();
  });

  test('resolves once with cached search and chapter, respects line intent, '
      'and hands community source to external I', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Happy Rule'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody());
      }
      if (request.uri.path == '/r1/play/2') {
        return fixtureOk('<video src="/media/right.m3u8"></video>');
      }
      return fixtureOk('<video src="/media/wrong.m3u8"></video>');
    });
    final leases = FakeLeaseFactory(evidenceBuilder: (grant) => fixtureStrongEvidence(grant));
    final handoffs = <StreamPlayOpenHandoff>[];
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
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
    expect(result.openedSource!.episodeKey, fixtureEpisode.episodeKey);
    expect(result.openedSource!.seriesCanonicalId, fixtureEpisode.resolvedSeriesId);
    expect(result.openedSource!.locator ?? '', isNot(contains('127.0.0.1')));
    expect(result.openedSource!.providerItemId, startsWith('stream:'));
    expect(result.toString(), isNot(contains('127.0.0.1')));

    expect(client.requests.map((request) => request.uri.path).toList(), <String>[
      '/r1/search',
      '/r1/work/1',
      '/r1/play/2',
    ]);
    expect(handoffs, hasLength(1));
    final handoff = handoffs.single;
    expect(result.openedSource!.key, handoff.source.key);
    expect(handoff.source.key, result.openedSource!.key);
    expect(handoff.source.kind, MediaSourceKind.communityExtension);
    expect(handoff.identity.episode, fixtureEpisode);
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
  });

  test('same URL content version change yields distinct revisions and no inheritance', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Content Version Rule'));
    final handoffs = <StreamPlayOpenHandoff>[];
    for (final etag in <String>['"v1"', '"v2"']) {
      final client = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return fixtureOk(fixtureChapterBody());
        }
        return fixtureOk('<video src="/media/same.m3u8"></video>');
      });
      final leases = FakeLeaseFactory(
        evidenceBuilder: (grant) => fixtureStrongEvidence(grant, etag: etag, binding: 'bind-same'),
      );
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: fixtureWork(),
          episode: fixtureEpisode,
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
    expect(handoffs[0].identity.bindingRevision, handoffs[1].identity.bindingRevision);
    expect(handoffs[0].identity.assetRevision, isNotNull);
    expect(handoffs[0].identity.assetRevision, isNot(handoffs[1].identity.assetRevision));
    expect(handoffs[0].identity, isNot(handoffs[1].identity));
    final decision = StreamAdmissionPolicy().decide(target: handoffs[1].identity, reference: handoffs[0].identity);
    expect(decision.exactInheritance, isFalse);
    expect(decision.inheritProgress, isFalse);
    await handoffs[0].release();
    await handoffs[1].release();
  });

  test('unknown cut without evidence stays unknown and can be confirmed or recovered', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Evidence Rule'));
    Future<StreamPlayOpenHandoff> run({
      StreamPlayEvidenceCallback? evidence,
      StreamPlayRecoveryCallback? recovery,
      StreamPlayConfirmCallback? confirmation,
      List<StreamPlayEvidenceContext>? contexts,
    }) async {
      final client = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return fixtureOk(fixtureChapterBody());
        }
        return fixtureOk('<video src="/media/same.m3u8"></video>');
      });
      final handoffs = <StreamPlayOpenHandoff>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: client,
          leaseFactory: FakeLeaseFactory().open,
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
    final firstAdmission = StreamAdmissionPolicy().decide(target: unknown.identity);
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
      confirmation: (context) async => const StreamPlayAssetEvidence(confirmedBindingRevision: 'bind-confirmed'),
      contexts: confirmedContexts,
    );
    expect(confirmed.identity.isolated, isFalse);
    expect(confirmed.identity.assetRevision, isNull);
    expect(confirmed.identity.bindingRevision, isNotNull);
    expect(confirmed.identity.bindingRevision, isNot(unknown.identity.bindingRevision));
    expect(confirmed.identity.bindingRevision, isNot(rule.document.version));
    expect(confirmedContexts, hasLength(3));
    expect(confirmedContexts.every((context) => context.source.key == confirmed.source.key), isTrue);
    expect(confirmedContexts.map((context) => context.ruleId).toSet(), <String>{rule.document.id});

    final recoveryContexts = <StreamPlayEvidenceContext>[];
    final recovered = await run(
      evidence: (context) async => StreamPlayAssetEvidence(
        strongEtag: '"v1"',
        etagOrigin: 'https://untrusted.example.test',
        etagResourcePath: context.mediaUri.path,
      ),
      recovery: (context) async => const StreamPlayAssetEvidence(sourceRevision: 'source-rev-1'),
      confirmation: (context) async => throw StateError('confirmation should not be called'),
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

  test('HLS without evidence can zero-start but never claims same version', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'HLS Unknown Rule'));
    final handoffs = <StreamPlayOpenHandoff>[];
    for (var i = 0; i < 2; i++) {
      final client = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return fixtureOk(fixtureChapterBody());
        }
        return fixtureOk('<video src="/media/hls.m3u8"></video>');
      });
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: client,
          leaseFactory: FakeLeaseFactory().open,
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
    final second = policy.decide(target: handoffs[1].identity, reference: handoffs[0].identity);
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
    final rule = fixtureCompile(fixtureRulePayload(name: 'Weak Evidence Rule'));
    Future<StreamPlayOpenHandoff> open(StreamPlayEvidenceCallback evidence) async {
      final client = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return fixtureOk(fixtureChapterBody());
        }
        return fixtureOk('<video src="/media/same.m3u8"></video>');
      });
      final handoffs = <StreamPlayOpenHandoff>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: client,
          leaseFactory: FakeLeaseFactory(
            evidenceBuilder: (grant) {
              return null;
            },
          ).open,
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
    final decision = StreamAdmissionPolicy().decide(target: weak.identity, reference: reference.identity);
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

  test('same version with strong ETag evidence resumes progress and timing', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Same Version Rule'));
    final handoffs = <StreamPlayOpenHandoff>[];
    for (var i = 0; i < 2; i++) {
      final client = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return fixtureOk(fixtureChapterBody());
        }
        return fixtureOk('<video src="/media/same.m3u8"></video>');
      });
      final leases = FakeLeaseFactory(evidenceBuilder: (grant) => fixtureStrongEtagEvidence(grant, etag: '"same"'));
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: fixtureWork(),
          episode: fixtureEpisode,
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
    final decision = StreamAdmissionPolicy().decide(target: handoffs[1].identity, reference: handoffs[0].identity);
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

  test('revocation and conflict reject while rebinding changes binding revision', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Revoke Rebind Rule'));
    Future<StreamPlayOpenHandoff> open(StreamPlayAssetEvidence Function(StreamPlayEvidenceContext) evidence) async {
      final client = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return fixtureOk(fixtureChapterBody());
        }
        return fixtureOk('<video src="/media/same.m3u8"></video>');
      });
      final handoffs = <StreamPlayOpenHandoff>[];
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: client,
          leaseFactory: FakeLeaseFactory().open,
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

    final original = await open((context) => withBinding(context, 'bind-a'));
    expect(original.identity.isolated, isFalse);
    expect(original.identity.bindingRevision, isNotNull);

    final revoked = await open((context) => withBinding(context, 'bind-a', revoked: true));
    expect(revoked.identity.revoked, isTrue);
    expect(revoked.identity.isolated, isTrue);
    final revokedDecision = StreamAdmissionPolicy().decide(target: revoked.identity, reference: original.identity);
    expect(revokedDecision.admitted, isFalse);
    expect(revokedDecision.outcome, StreamAdmissionOutcome.isolated);
    expect(revokedDecision.inheritProgress, isFalse);
    expect(revokedDecision.retainTracker, isFalse);

    final conflicted = await open((context) => withBinding(context, 'bind-a', conflicted: true));
    expect(conflicted.identity.conflicted, isTrue);
    expect(conflicted.identity.isolated, isTrue);
    expect(StreamAdmissionPolicy().decide(target: conflicted.identity, reference: original.identity).admitted, isFalse);

    final rebound = await open((context) => withBinding(context, 'bind-b'));
    expect(rebound.identity.isolated, isFalse);
    expect(rebound.identity.bindingRevision, isNotNull);
    expect(rebound.identity.bindingRevision, isNot(original.identity.bindingRevision));
    expect(rebound.identity.assetRevision, original.identity.assetRevision);
    final rebindDecision = StreamAdmissionPolicy().decide(target: rebound.identity, reference: original.identity);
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

  test('token change keeps stable source identity and scoped revision', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Token Rule'));
    final handoffs = <StreamPlayOpenHandoff>[];
    for (final token in <String>['one', 'two']) {
      final client = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return fixtureOk(fixtureChapterBody());
        }
        return fixtureOk('<video src="/media/one.m3u8?t=$token"></video>');
      });
      final leases = FakeLeaseFactory(evidenceBuilder: (grant) => fixtureStrongEtagEvidence(grant));
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: fixtureWork(),
          episode: fixtureEpisode,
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
    expect(handoffs[0].identity.bindingRevision, handoffs[1].identity.bindingRevision);
    final resumed = StreamAdmissionPolicy().decide(target: handoffs[1].identity, reference: handoffs[0].identity);
    expect(resumed.admitted, isTrue);
    expect(resumed.exactInheritance, isTrue);
    expect(resumed.inheritProgress, isTrue);
    expect(resumed.inheritTiming, isTrue);
    await handoffs[0].release();
    await handoffs[1].release();
  });

  test('different line or chapter at same URL has distinct source identity', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Line Rule'));
    final handoffs = <StreamPlayOpenHandoff>[];
    for (final roadName in <String>['线路一', '线路二']) {
      final client = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return fixtureOk(fixtureChapterBody(firstHref: '/r1/play/same', secondHref: '/r1/play/same'));
        }
        return fixtureOk('<video src="/media/same.m3u8"></video>');
      });
      final leases = FakeLeaseFactory(evidenceBuilder: (grant) => fixtureStrongEvidence(grant));
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: fixtureWork(),
          episode: fixtureEpisode,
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
    expect(handoffs[0].source.providerItemId, isNot(handoffs[1].source.providerItemId));
    expect(handoffs[0].source.providerItemId, startsWith('stream:'));
    expect(handoffs[0].identity.sourceKey, isNot(handoffs[1].identity.sourceKey));
    expect(handoffs[0].identity.assetRevision, isNot(handoffs[1].identity.assetRevision));
    expect(
      StreamAdmissionPolicy().decide(target: handoffs[1].identity, reference: handoffs[0].identity).exactInheritance,
      isFalse,
    );
    await handoffs[0].release();
    await handoffs[1].release();
  });

  test('different chapter at same URL has distinct source identity and revision', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Chapter Rule'));
    const chapterBody =
        '<root>'
        '<div class="road" data-road="线路一">'
        '<a href="/r1/play/same">第二季 第1集</a>'
        '<a href="/r1/play/same">第二季 第2集</a>'
        '</div>'
        '</root>';
    final handoffs = <StreamPlayOpenHandoff>[];
    for (final episodeNumber in <int>[1, 2]) {
      final client = FakeRuleHttpClient((request) async {
        if (request.uri.path == '/r1/search') {
          return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
        }
        if (request.uri.path == '/r1/work/1') {
          return fixtureOk(chapterBody);
        }
        return fixtureOk('<video src="/media/same.m3u8"></video>');
      });
      final leases = FakeLeaseFactory(evidenceBuilder: (grant) => fixtureStrongEvidence(grant));
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: <CompiledStreamRule>[rule],
          work: fixtureWork(episode: episodeNumber),
          episode: fixtureEpisode,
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
    expect(handoffs[0].identity.sourceKey, isNot(handoffs[1].identity.sourceKey));
    expect(handoffs[0].identity.assetRevision, isNot(handoffs[1].identity.assetRevision));
    expect(
      StreamAdmissionPolicy().decide(target: handoffs[1].identity, reference: handoffs[0].identity).exactInheritance,
      isFalse,
    );
    await handoffs[0].release();
    await handoffs[1].release();
  });
}
