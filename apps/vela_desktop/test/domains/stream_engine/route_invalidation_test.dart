import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart' show streamRuleWorkId;
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play/probe_coordinator.dart' show catalogRuleRevision;
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart'
    show StreamAddressPolicy, StreamRuleRoute, StreamTransport;
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/quality/vela_http_client_factory.dart' show ProxyUnavailable;
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart' show StreamRuleSnapshotSaveOutcome;
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

import '../../stream_play_request_test.dart' as play;
import '../../stream_session_binding_test.dart' show streamFixtures;
import '../../stream_startup_speedup_s1_test.dart' show Sniffer;

class _InteractiveSniffer extends Sniffer {
  final challenges = StreamController<WebViewChallengeEvent>.broadcast();
  String? shown;

  @override
  Stream<WebViewChallengeEvent> get challengeRequired => challenges.stream;

  @override
  Future<bool> showChallengeWindow(String sessionId) async {
    shown = sessionId;
    return true;
  }
}

void main() {
  group('rule replacement and work discriminator', () {
    setUp(() {
      final old = VelaNetworkSettingsStore.instance;
      addTearDown(() => VelaNetworkSettingsStore.instance = old);
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        persistToDisk: false,
      );
    });
    test(
      'RT2-10 navigation rejects replacement under the same manual rule ID',
      () async {
        final h = await streamFixtures.start();
        addTearDown(h.close);
        final a = streamFixtures.rule(name: 'Rule', host: 'alpha');
        final b = streamFixtures.rule(name: 'Rule', host: 'alpha', webview: true);
        expect(b.document.id, a.document.id);
        expect(b.document.version, isNot(a.document.version));
        final binding = h.controller.streamPlaybackSession.streamSessionBinding;
        binding.readEnabledRules = () async => [b];
        final result = await binding.navigate(
          streamFixtures.intent(
            rules: [a],
            manualRuleId: a.document.id,
            autoSelectSource: false,
          ),
        );
        expect(result.outcome, StreamSessionOutcome.selectionRequired);
        expect(binding.lastIntent!.manualRuleId, isNull);
        expect(h.server.requests, isEmpty);
        expect(h.backend.openRequests, isEmpty);
      },
    );
    test('RT2-11 opaque work query isolates work and provisional episode', () {
      final rule = streamFixtures.rule(name: 'Rule', host: 'alpha');
      String work(int n) => streamRuleWorkId(
        rule,
        StreamRuleSearchItem(
          name: 'Show',
          url: Uri.parse('https://alpha.example.test/watch?work=$n'),
        ),
        2,
      );
      final a = work(1), b = work(2);
      expect(a, isNot(b));
      expect(a, isNot(work(1)));
      expect(
        provisionalEpisodeKey(a, 2, 1),
        isNot(provisionalEpisodeKey(b, 2, 1)),
      );
    });
  });

  group('route invalidation, hls lease and verification guards', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    setUp(() {
      final old = VelaNetworkSettingsStore.instance;
      VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
        persistToDisk: false,
      );
      addTearDown(() {
        StreamRuleRoute.clear();
        VelaNetworkSettingsStore.instance = old;
      });
    });
    for (final disabled in [true, false]) {
      test('RT6-12 inline WebView rejects changed rule, disabled=$disabled', () async {
        final f = streamFixtures;
        final sniffer = _InteractiveSniffer();
        addTearDown(sniffer.challenges.close);
        final h = await f.start(sniffer: sniffer);
        addTearDown(h.close);
        h.server.playPageOverride = '<html>no static media</html>';
        final rule = f.rule(name: 'Webview Rule', host: 'alpha', webview: true);
        final session = h.controller.streamPlaybackSession;
        var latest = [rule];
        session.streamSessionBinding.readEnabledRules = () async => latest;
        final task = h.controller.openStreamPlay(f.intent(rules: [rule]));
        await f.wait(() => sniffer.started.isNotEmpty);
        final id = sniffer.started.single;
        sniffer.challenges.add(WebViewChallengeEvent(sessionId: id, url: rule.baseUri));
        await f.wait(() => session.streamWebViewChallenge.value != null);
        await session.openStreamWebViewChallenge();
        expect(sniffer.shown, id);
        final d = rule.document;
        final changed = streamRuleCompiler
            .compile(
              StreamRuleDocument(
                id: d.id,
                name: d.name,
                version: d.version,
                enabled: true,
                baseUrl: d.baseUrl,
                payload: {...d.payload, 'userAgent': 'replacement'},
              ),
            )
            .compiled!;
        expect(catalogRuleRevision(changed), isNot(catalogRuleRevision(rule)));
        latest = disabled ? [] : [changed];
        sniffer.pending.complete(
          const WebViewSniffResult.found(
            mediaUrl: 'https://media.cdn.test/ep1.m3u8',
            mediaKind: StreamMediaKind.hls,
          ),
        );
        final result = await task;
        expect(h.backend.openRequests, isEmpty);
        expect(result.opened, isFalse);
        expect(result.message, contains('重新选择'));
        expect(h.leases.issued, greaterThan(0));
        expect(h.leases.releaseCalls, h.leases.issued);
      });
    }

    test('RT6-R4-02 confirmed real HLS reads uncached segment after route change', () async {
      final overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = overrides);
      final network = VelaNetworkSettingsStore.instance;
      await network.setProxyMode(VelaProxyMode.direct);
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => upstream.close(force: true));
      final hits = <String>[];
      upstream.listen((request) async {
        final path = request.uri.path;
        hits.add(path);
        if (path.endsWith('.m3u8')) {
          request.response.write('#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1.0,\nseg.ts\n#EXT-X-ENDLIST\n');
        } else {
          request.response.headers.contentType = ContentType('video', 'mp2t');
          request.response.add([10, 11, 12]);
        }
        await request.response.close();
      });
      final rule = play.fixtureCompile(play.fixtureRulePayload(name: 'HLS'));
      final route = StreamRuleRoute(rule);
      final policy = const StreamAddressPolicy.isolatedLoopbackForTesting(allowInsecureHttp: true)
          .forRule(route);
      late StreamPlayOpenHandoff opened;
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: [rule],
          work: play.fixtureWork(),
          episode: play.fixtureEpisode,
          addressPolicy: policy,
          httpClient: play.FakeRuleHttpClient(
            (r) => switch (r.uri.path) {
              '/r1/search' => play.fixtureOk(play.fixtureSearchBody('Target Work S2', '/r1/work/1')),
              '/r1/work/1' => play.fixtureOk(play.fixtureChapterBody()),
              _ => play.fixtureOk('<video src="/media/video.m3u8"></video>'),
            },
          ),
          leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) async {
            final media = StreamTransport(allowedHosts: {'127.0.0.1'}, addressPolicy: addressPolicy);
            addTearDown(media.close);
            final lease = await StreamMediaLease.start(
              transport: media,
              sourceUri: Uri.parse('http://127.0.0.1:${upstream.port}/media.m3u8'),
              prefetchInitialSegments: false,
              cancellation: cancellation,
            );
            return StreamPlayIssuedLease(uri: lease.manifestUri, release: lease.release);
          },
          open: (handoff) async {
            opened = handoff;
            handoff.onBackendOpen!();
            handoff.onFirstFrame!();
            return true;
          },
        ),
      );
      expect(result.openedSource, isNotNull, reason: hits.toString());
      addTearDown(opened.release);
      final manifest = await http.get(Uri.parse(opened.request.uri));
      final segment = const LineSplitter().convert(manifest.body).firstWhere((line) => line.startsWith('http'));
      expect(hits, isNot(contains('/seg.ts')));
      await network.mutate((s) => s.copyWith(streamRuleProxyMode: StreamRuleProxyMode.direct));
      StreamRuleRoute.clear();
      expect(route.current, isFalse);
      await expectLater(route.resolve(), throwsA(isA<ProxyUnavailable>()));
      final response = await http.get(Uri.parse(segment));
      expect(response.statusCode, 200);
      expect(response.bodyBytes, [10, 11, 12]);
      expect(hits, contains('/seg.ts'));
    });
    for (final cancelled in [true, false]) {
      test(
        'RT3-04 projection holds a lease, invalidate before confirmation: $cancelled',
        () async {
          final h = await streamFixtures.start();
          addTearDown(h.close);
          final rule = streamFixtures.rule(name: 'Projection', host: 'alpha');
          final release = Completer<LogicalEpisodeKey?>();
          final chapter = streamFixtures.chapter(
            catalogId: 801,
            episodeNumber: 1,
            title: '第二季 第1集',
            resolveLocal: () => release.future,
          );
          final store = BangumiDiscoveryStore(
            client: HttpBangumiSearchClient(
              client: MockClient((_) async => http.Response('', 503)),
            ),
          );
          final scope = store.scope;
          final intent = StreamPlayIntent(
            workId: chapter.episode.resolvedSeriesId,
            chapters: [chapter],
            selectedEpisode: chapter.episode,
            rules: [rule],
            detailScope: (
              scope: scope,
              changes: store.memoryChanges,
              isScopeStillValid: () => store.scope == scope,
            ),
          );
          final task = h.controller.openStreamPlay(intent);
          await streamFixtures.wait(() => h.leases.issued == 1);
          expect(h.backend.openRequests, isEmpty);
          if (cancelled) store.clearMemoryCache();
          release.complete(null);
          if (cancelled) {
            expect((await task).opened, isFalse);
            await streamFixtures.wait(() => h.leases.releaseCalls == 1);
            expect(h.leases.released, [1]);
            expect(h.backend.openRequests, isEmpty);
          } else {
            await streamFixtures.wait(() => h.backend.openRequests.isNotEmpty);
            h.backend.emitState(
              streamFixtures.video(
                h.backend.openRequests.last.uri,
                const Duration(seconds: 1),
              ),
            );
            expect((await task).opened, isTrue);
            store.clearMemoryCache();
            expect(
              h
                  .controller
                  .streamPlaybackSession
                  .streamSessionBinding
                  .hasActivePlayback,
              isTrue,
            );
            expect(h.leases.released, isEmpty);
          }
        },
      );
    }
    for (final cold in [true, false]) {
      test(
        'RT5-12 reject verification with ${cold ? "replaced SQLite rule after recent resume" : "no reader"}',
        () async {
          final f = streamFixtures;
          await VelaNetworkSettingsStore.instance.setProxyMode(VelaProxyMode.direct);
          final h = await f.start();
          addTearDown(h.close);
          final binding = h.controller.streamPlaybackSession.streamSessionBinding;
          final rule = f.rule(name: 'manual', host: 'beta');
          final first = f.rule(name: 'first', host: 'alpha');
          final repository = StreamSourceSnapshotBinding(repositoryResolver: () async => h.repo);
          Future<void> save(CompiledStreamRule manual) async {
            final snapshot = StreamRuleBindingSnapshot(
              rules: [
                for (final r in [first, manual])
                  StreamRuleStoredRule(document: r.document, enabled: true, compiled: r),
              ],
            );
            // Recent playback may commit its verified timestamp during the edit.
            for (var attempt = 0; attempt < 3; attempt++) {
              final preview = await repository.preview((a) => a.copyWith(ruleBinding: snapshot));
              final saved = await repository.confirm(preview!);
              if (saved.outcome == StreamRuleSnapshotSaveOutcome.added) return;
              expect(saved.outcome, StreamRuleSnapshotSaveOutcome.conflict);
            }
            fail('Could not commit the fixture rules');
          }

          if (cold) {
            await save(rule);
            final key = f.intent(rules: [first]).selectedEpisode;
            final entry = RecentWatchEntry(
              locator: encodeStreamRecentLocator(key),
              displayTitle: 'Target Work 第二季 第1集',
              episodeKey: key.episodeKey,
              duration: const Duration(minutes: 24),
              lastPosition: Duration.zero,
              lastOpenedAt: DateTime.now(),
              bangumiSubjectId: 8,
              seriesKey: key.resolvedSeriesId,
              episodeNumber: 1,
              bangumiChineseTitle: 'Target Work 第二季',
            );
            await h.controller.historyStore.upsert(entry);
            final opening = h.controller.openRecentEntry(entry);
            await f.wait(() => h.backend.openRequests.isNotEmpty);
            h.backend.emitState(f.video(h.backend.openRequests.last.uri, const Duration(seconds: 1)));
            await opening;
            expect(binding.confirmedIntent?.selectedEpisode, key);
          } else {
            binding.readEnabledRules = null;
          }
          const channel = MethodChannel('vela/webview_sniffer');
          final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
          addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
          var verified = false;
          messenger.setMockMethodCallHandler(channel, (call) async {
            if (call.method != 'capturePage' || call.arguments['mode'] != 'manual_verify') {
              return {'errorCode': 'navigation_failed'};
            }
            verified = true;
            h.server.playPageOverride = null;
            return {
              'status': 'verified',
              'userAgent': 'fixture-browser',
              'cookies': [
                {
                  'name': 'session',
                  'value': 'pass',
                  'domain': rule.baseUri!.host,
                  'path': '/',
                  'secure': true,
                  'httpOnly': true,
                },
              ],
            };
          });
          h.server.playPageOverride = '<form id="challenge-form">Verify you are human</form>';
          final base = binding.confirmedIntent ?? f.intent(rules: [rule]);
          final task = binding.navigate(
            StreamPlayIntent(
              workId: base.workId,
              chapters: base.chapters,
              selectedEpisode: base.selectedEpisode,
              rules: base.rules,
              manualRuleId: rule.document.id,
            ),
          );
          await f.wait(() => binding.challenge.value != null);
          if (cold) {
            final d = rule.document;
            await save(
              streamRuleCompiler
                  .compile(
                    StreamRuleDocument(
                      id: d.id,
                      version: d.version,
                      name: d.name,
                      enabled: true,
                      baseUrl: d.baseUrl,
                      payload: {...d.payload, 'userAgent': 'replacement'},
                    ),
                  )
                  .compiled!,
            );
          }
          final before = h.server.requests.length;
          await binding.openWebViewChallengeWindow();
          final result = await task;
          expect(verified, isTrue);
          expect(h.server.requests, hasLength(before));
          expect(h.backend.openRequests, hasLength(cold ? 1 : 0));
          expect(result.message, contains('重新选择'));
          if (cold) expect(binding.readEnabledRules, isNotNull);
        },
      );
    }
    for (final disabled in [false, true]) {
      test(
        'RT3-05 manual verification rejects ${disabled ? "disabled rule" : "same-version replacement"}',
        () async {
          final f = streamFixtures;
          final rule = f.rule(name: 'manual', host: 'alpha');
          await VelaNetworkSettingsStore.instance.setProxyMode(
            VelaProxyMode.direct,
          );
          const channel = MethodChannel('vela/webview_sniffer');
          final messenger =
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
          addTearDown(() {
            messenger.setMockMethodCallHandler(channel, null);
          });
          final h = await f.start();
          addTearDown(h.close);
          final calls = <String>[];
          messenger.setMockMethodCallHandler(channel, (call) async {
            calls.add(call.method);
            if (call.method != 'capturePage' ||
                call.arguments['mode'] != 'manual_verify') {
              return {'errorCode': 'navigation_failed'};
            }
            h.server.playPageOverride = null;
            return {
              'status': 'verified',
              'userAgent': 'fixture-browser',
              'cookies': [
                {
                  'name': 'session',
                  'value': 'pass',
                  'domain': rule.baseUri!.host,
                  'path': '/',
                  'secure': true,
                  'httpOnly': true,
                },
              ],
            };
          });
          h.server.playPageOverride =
              '<form id="challenge-form">Verify you are human</form>';
          final session = h.controller.streamPlaybackSession;
          var latest = rule;
          session.streamSessionBinding.readEnabledRules = () async =>
              disabled ? [] : [latest];
          final task = h.controller.openStreamPlay(
            f.intent(rules: [rule], manualRuleId: rule.document.id),
          );
          await f.wait(
            () =>
                session.streamWebViewChallenge.value != null || calls.isNotEmpty,
          );
          expect(calls, isEmpty);
          expect(h.backend.openRequests, isEmpty);
          final d = rule.document;
          latest = streamRuleCompiler
              .compile(
                StreamRuleDocument(
                  id: d.id,
                  version: d.version,
                  name: d.name,
                  enabled: true,
                  baseUrl: d.baseUrl,
                  payload: {...d.payload, 'userAgent': 'OtherFixture'},
                ),
              )
              .compiled!;
          expect(latest.document.version, d.version);
          expect(latest.document.id, d.id);
          expect(catalogRuleRevision(latest), isNot(catalogRuleRevision(rule)));
          final before = h.server.requests.length;
          await session.openStreamWebViewChallenge();
          final result = await task;
          expect(
            calls,
            ['capturePage'],
            reason:
                'requests=${h.server.requests.length}, opens=${h.backend.openRequests.length}',
          );
          expect(h.server.requests, hasLength(before));
          expect(h.backend.openRequests, isEmpty);
          expect(result.message, contains('重新选择'));
        },
      );
    }
  });
}
