import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';

class _Owner extends DanmuApiSidecarClient {
  _Owner(http.Client transport)
    : super(httpClient: transport, baseEndpoint: 'http://127.0.0.1:9321');

  String? instance = 'fixture';

  @override
  bool get isManagedRunning => instance != null;

  @override
  String? get adminToken => instance;
}

void main() {
  for (final managed in [false, true]) {
    for (final cooling in [false, true]) {
      test(
        'manual readback with managed=$managed, auto cooldown=$cooling',
        () async {
          var admin = 0;
          var manual = 0;
          final client = _Owner(
            MockClient((request) async {
              if (request.url.path == '/api/v2/favorite/list') {
                return http.Response('{"favorites":[]}', 200);
              }
              if (request.url.path == '/_vela/admin/sources') {
                admin++;
                return http.Response('', 404);
              }
              if (request.url.queryParameters['keyword'] == 'Auto') {
                return http.Response('', 503);
              }
              manual++;
              return http.Response(
                '{"animes":[{"animeId":1,"animeTitle":"Koori"}]}',
                200,
              );
            }),
          );
          if (!managed) client.instance = null;
          final pipeline = VelaDanmakuPipeline(sidecarClient: client);
          addTearDown(pipeline.dispose);
          expect(await client.ensureSidecarAvailable(), isTrue);
          if (cooling) {
            for (var i = 0; i < client.circuitFailureThreshold; i++) {
              await client.searchAnime('Auto');
            }
          }
          final autoState = cooling
              ? DanmakuSourceHealthState.cooldown
              : DanmakuSourceHealthState.unqueried;
          expect(
            (await client.fetchSourceHealthSnapshots()).single.state,
            autoState,
          );
          final run = DanmuManualQuery();
          final results = await pipeline.searchSidecarAnime(
            'Koori',
            query: run,
          );
          expect(results.single.bangumiId, '1');
          expect(manual, 1);
          expect(admin, managed ? 1 : 0);
          expect(
            (await client.fetchSourceHealthSnapshots()).single.state,
            autoState,
          );
          expect(client.isServerCircuitOpen(client.baseEndpoint), cooling);
          expect(run.sourceHealth.single.state, DanmakuSourceHealthState.hit);
          expect(run.sourceHealth.single.cooldownRemainingMs, 0);
        },
      );
    }
  }

  test('empty alias replies only establish endpoint connectivity', () async {
    final words = <String>[];
    final client = _Owner(
      MockClient((request) async {
        if (request.url.path == '/api/v2/favorite/list') {
          return http.Response('{"favorites":[]}', 200);
        }
        words.add(request.url.queryParameters['keyword']!);
        return http.Response('{"animes":[]}', 200);
      }),
    )..instance = null;
    final pipeline = VelaDanmakuPipeline(sidecarClient: client);
    addTearDown(pipeline.dispose);
    final query = DanmuManualQuery()..aliases = ['Ice', 'Snow'];
    final rows = await pipeline.searchSidecarAnime('Koori', query: query);
    expect(rows, isEmpty);
    expect(words.length, greaterThan(1));
    expect(query.sourceHealth.single.state, DanmakuSourceHealthState.hit);
    expect(query.sourceHealth.single.providerManaged, isFalse);
  });

  test(
    'external status stays endpoint-only without a management request',
    () async {
      var requests = 0;
      final client = _Owner(
        MockClient((request) async {
          requests++;
          return http.Response('', 503);
        }),
      )..instance = null;
      addTearDown(client.dispose);
      final query = DanmuManualQuery();
      await client.readSearchHealth(query);
      expect(requests, 0);
      expect(query.sourceHealth.single.providerManaged, isFalse);
      expect(query.sourceHealth.single.sourceKey, 'endpoint:0');
    },
  );

  test(
    'managed snapshot retains disabled rows and cannot be modified',
    () async {
      final client = _Owner(
        MockClient(
          (request) async => http.Response(
            '{"apiVersion":1,"sources":['
            '{"sourceKey":"bahamut","enabled":false,"state":"disabled"},'
            '{"sourceKey":"dandan","state":"hit","hitCount":7}]}',
            200,
          ),
        ),
      );
      addTearDown(client.dispose);
      final query = DanmuManualQuery();
      await client.readSearchHealth(query);
      final managed = query.sourceHealth.where((row) => row.providerManaged);
      expect(managed.map((row) => row.sourceKey), ['bahamut', 'dandan']);
      expect(managed.first.enabled, isFalse);
      expect(managed.last.hitCount, 7);
      expect(query.sourceHealth.clear, throwsUnsupportedError);
    },
  );

  test('an obsolete search cannot read the replacement session', () async {
    var requests = 0;
    final client = _Owner(
      MockClient((_) async {
        requests++;
        return http.Response('', 404);
      }),
    );
    addTearDown(client.dispose);
    final query = DanmuManualQuery()..sidecarSessionId = Object();
    await client.readSearchHealth(query);
    expect(requests, 0);
    expect(query.sourceHealth, isEmpty);
  });

  for (final status in [404, 503]) {
    test(
      'managed readback $status keeps hits and identifies partial visibility',
      () async {
        final requests = <String>[];
        final client = _Owner(
          MockClient((request) async {
            requests.add(request.url.path);
            return http.Response('unavailable', status);
          }),
        );
        addTearDown(client.dispose);
        final query = DanmuManualQuery();
        await client.readSearchHealth(query);
        expect(requests, ['/_vela/admin/sources']);
        expect(query.failed, isFalse);
        expect(query.notice(hasResults: true), contains('无法查看各来源状态'));
        expect(query.notice(hasResults: true), isNot(contains('外部')));
      },
    );
  }

  for (final cancel in [true, false]) {
    test(
      'a late response is ignored after ${cancel ? "cancel" : "restart"}',
      () async {
        final ready = Completer<void>();
        final release = Completer<http.Response>();
        final client = _Owner(
          MockClient((request) async {
            ready.complete();
            return release.future;
          }),
        );
        addTearDown(client.dispose);
        final query = DanmuManualQuery();
        final pending = client.readSearchHealth(query);
        await ready.future;
        if (cancel) {
          query.cancel();
        } else {
          client.instance = 'other';
        }
        release.complete(http.Response('', 404));
        await pending;
        expect(query.notice(hasResults: true), isNull);
        expect(query.sourceHealth, isEmpty);
      },
    );
  }
}
