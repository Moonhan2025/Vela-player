import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';

import 'stream_f1_v112_test.dart' show respond, source;
import 'stream_play_request_test.dart' hide main;

void main() {
  test('AUD-04 counts a directory delivered on the winning open boundary', () async {
    SourceItemRef item(String id) => SourceItemRef(
      endpointId: id, providerItemId: id, kind: MediaSourceKind.localFile,
      seriesCanonicalId: 'series', episodeKey: 'ep', locator: '$id.mkv',
    );
    final a = item('a'), b = item('b');
    final second = Completer<StreamProbeResult>();
    var closes = 0;
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: StreamOpenIntent(
        episode: LogicalEpisodeKey('series', 'ep'), candidates: [a, b],
        selection: SourceSelectionPolicy(identity: IdentityResolutionEngine(const [])),
      ),
      callbacks: StreamOpenCallbacks(
        singleWinner: true,
        probe: (c, control) {
          if (c == a) return Future.value(const StreamProbeResult.matched());
          control.registerClose(() async { closes++; });
          return second.future;
        },
        resolve: (c, control) async => StreamResolvedRequest(sourceKey: c.key),
        open: (c, request, control) async {
          second.complete(const StreamProbeResult.matched());
          return const StreamOpenAttemptResult.opened();
        },
      ),
    );
    expect(result.stats.qualifiedCandidates, 2);
    expect(result.stats.completedProbes, 2);
    expect(closes, 1);
    expect(result.stats.openAttempts, 1);
  });

  testWidgets('a late lease from an expired road is released once and cannot displace the winner', (tester) async {
    final gate = Completer<void>();
    final leases = FakeLeaseFactory();
    final tokens = <StreamRequestCancellation>[];
    final played = <String>[];
    final result = openStreamPlayRequest(StreamPlayRequest(
      rules: [source('late')], lifecycle: StreamOpenLifecycle(), work: fixtureWork(), episode: fixtureEpisode,
      httpClient: FakeRuleHttpClient((r) {
        if (r.uri.path == '/work') return fixtureOk(fixtureChapterBody());
        if (r.uri.path.contains('/play/')) return fixtureOk('<video src="/${r.uri.pathSegments.last}.mp4"></video>');
        return respond(r);
      }),
      leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
        tokens.add(cancellation);
        if (tokens.length == 1) await gate.future;
        return leases.open(grant, transport: transport, addressPolicy: addressPolicy, cancellation: cancellation);
      },
      open: (handoff) async {
        played.add(handoff.request.uri);
        await handoff.release();
        return true;
      },
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 5100));
    expect(tokens, hasLength(2));
    expect(tokens.first.isCancelled, isTrue);
    expect(tokens.last.isCancelled, isFalse);
    expect((await result).opened, isTrue);
    gate.complete();
    await tester.pump();
    expect(played, [leases.leases.first.uri.toString()]);
    expect(leases.issued, 2);
    expect(leases.releaseCalls, 2);
  });

  test('two prepared leases cancel loser synchronously and transfer only one', () async {
    final tokens = <StreamRequestCancellation>[];
    final gate = Completer<void>();
    final leases = FakeLeaseFactory();
    final events = <int>[];
    StreamPlayOpenHandoff? winner;
    final result = await openStreamPlayRequest(StreamPlayRequest(
      rules: [source('one', api: true), source('two', api: true)],
      lifecycle: StreamOpenLifecycle(), work: fixtureWork(), episode: fixtureEpisode,
      httpClient: FakeRuleHttpClient(respond),
      leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
        tokens.add(cancellation);
        if (tokens.length == 2) gate.complete();
        await gate.future;
        return leases.open(grant, transport: transport, addressPolicy: addressPolicy, cancellation: cancellation);
      },
      open: (handoff) async {
        events.add(tokens.where((c) => c.isCancelled).length);
        winner = handoff;
        return true;
      },
    ));
    expect(result.opened, isTrue);
    expect(events, [1]);
    expect(leases.releaseCalls, 1);
    await winner!.release();
    await winner!.release();
    expect(leases.releaseCalls, 2);
  });
}
