import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart' show VelaRuntimeConfig;
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/storage/file_offline_danmaku_archive.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/danmaku_external_service_card.dart';

import '../../stream_session_binding_test.dart' show streamFixtures;
import 'fixtures/match_catalog.dart' show Rt3MockSidecar, json, name, tv;

const _a = 'https://a.invalid';
const _b = 'https://b.invalid';

DanmakuEpisodeBinding _binding(Object? session) => DanmakuEpisodeBinding(
  mediaCanonicalId: 'series',
  episodeKey: 's01e02',
  episodeId: 102,
  catalogId: '12',
  bangumiTitle: tv,
  providerEpisodeNumber: 2,
  label: '$tv · 第2话',
  serverUrl: _a,
  serverLabel: 'A',
  updatedAt: DateTime.utc(2026),
  isManual: true,
  sidecarSessionId: session,
);

void main() {
  for (final localOnly in [false, true]) {
    test('direct response is aborted on episode change, localOnly=$localOnly', () async {
      final started = Completer<void>();
      final cancelled = Completer<void>();
      final body = StreamController<List<int>>(
        onListen: started.complete,
        onCancel: cancelled.complete,
      );
      addTearDown(body.close);
      final client = Rt3MockSidecar(
        baseEndpoint: _a,
        httpClient: MockClient.streaming((_, _) async => http.StreamedResponse(body.stream, 200)),
      );
      final pipeline = VelaDanmakuPipeline(sidecarClient: client);
      addTearDown(pipeline.dispose);
      await pipeline.loadLocalOnly(episodeKey: 'first');
      final pending = pipeline.loadCommentsByDirectUrl(
        'https://${DanmakuDirectUrlPolicy.allowedHosts.first}/video/av42',
        episodeKey: 'first',
      );
      await started.future.timeout(const Duration(seconds: 2));
      if (localOnly) {
        await pipeline.loadLocalOnly(episodeKey: 'next');
      } else {
        await pipeline.loadForEpisode(episodeKey: 'next', querySidecarApi: false);
      }
      await cancelled.future.timeout(const Duration(seconds: 2));
      expect((await pending).errorCode, 'superseded');
      expect(pipeline.mergedComments, isEmpty);
      expect(client.isServerCircuitOpen(_a), isFalse);
    });
  }

  testWidgets('R10 deleting an inactive endpoint updates the running client', (tester) async {
    final dir = Directory.systemTemp.createTempSync('vela_endpoint_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/vela_runtime.json')..writeAsStringSync('{}');
    const local = DanmakuSourcePreset.localSidecar();
    final client = DanmuApiSidecarClient(
      baseEndpoint: local.endpointUrl,
      serverEndpoints: const [(url: _a, label: 'A')],
    );
    addTearDown(client.dispose);
    final config = VelaRuntimeConfig(
      ajiRuntimeRoot: '',
      animejanaiConfPath: '',
      defaultHwdec: 'nvdec',
      defaultMediaDir: '',
      danmuApiEndpoint: local.endpointUrl,
      danmuApiLauncherPath: '',
      sourcePath: file.path,
      danmakuSourcePresets: DanmakuSourcePreset.parse([
        {'id': 'external-1', 'name': 'A', 'endpointUrl': _a, 'enabled': true, 'type': 'remote'},
      ]),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              const AppearancePreferences(reduceMotion: true),
            ),
            child: SingleChildScrollView(
              child: DanmakuExternalServiceCard(
                initialConfig: config,
                configFilePath: file.path,
                onActiveChanged: (active, rows) => client.switchActiveEndpoint(active, [
                  for (final row in rows)
                    if (!row.isDefault) (url: row.endpointUrl, label: row.name),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
    final delete = find.byKey(const ValueKey('danmaku-service-delete-external-1'));
    expect(client.servers.map((s) => s.url), contains(_a));
    await tester.ensureVisible(delete);
    await tester.tap(delete);
    await tester.pumpAndSettle();
    expect(client.servers.map((s) => s.url), contains(_a));
    expect(find.textContaining('切回内置'), findsNothing);
    await tester.tap(find.text('确认删除'));
    for (var i = 0; i < 80 && delete.evaluate().isNotEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
    }
    expect(delete, findsNothing);
    expect(client.servers.map((s) => s.url), [local.endpointUrl]);
  });

  test('R10 removed endpoint receives zero requests and its IDs never reach B', () async {
    final requests = <Uri>[];
    final client = DanmuApiSidecarClient(
      baseEndpoint: _b,
      serverEndpoints: const [(url: _a, label: 'A')],
      httpClient: MockClient((req) async {
        requests.add(req.url);
        return json({});
      }),
    );
    addTearDown(client.dispose);
    final saved = _binding(client.sidecarSessionId);
    await client.switchActiveEndpoint(_b, const []);
    expect(client.servers.map((s) => s.url), [_b]);
    for (final binding in [saved, _binding(client.sidecarSessionId), _binding(null)]) {
      expect(await client.fetchBinding(binding, execution: DanmuMatchRun()), isNull);
    }
    expect(
      await client.fetchEpisodeByBangumiId(
        sourceId: 'danmu_api',
        bangumiId: '12',
        episodeNumber: 2,
        bangumiTitle: tv,
        serverUrl: _a,
      ),
      isNull,
    );
    expect(await client.fetchCommentsByEpisodeId(102, sourceId: 'danmu_api', server: _a), isEmpty);
    expect(await client.fetchBangumiEpisodes('12', server: _a), isEmpty);
    expect(await client.searchAnime(name, server: _a), isEmpty);
    expect(requests, isEmpty);
  });

  test('R10 deleting A during catalogue lookup prevents any subsequent request', () async {
    final requests = <Uri>[];
    final entered = Completer<void>();
    final response = Completer<http.Response>();
    final client = DanmuApiSidecarClient(
      baseEndpoint: _b,
      serverEndpoints: const [(url: _a, label: 'A')],
      httpClient: MockClient((req) async {
        requests.add(req.url);
        if (entered.isCompleted) return json({});
        entered.complete();
        return response.future;
      }),
    );
    addTearDown(client.dispose);
    final result = client.fetchBinding(_binding(null), execution: DanmuMatchRun());
    await entered.future;
    expect(requests.single.toString(), '$_a/api/v2/bangumi/12');
    await client.switchActiveEndpoint(_b, const []);
    response.complete(
      json({
        'bangumi': {
          'animeTitle': tv,
          'episodes': [
            {'episodeId': 202, 'episodeNumber': 2, 'episodeTitle': '第2话'},
          ],
        },
      }),
    );
    expect(await result, isNull);
    expect(requests, hasLength(1));
  });

  test('R9/R10 switching primary preserves Retry-After for retained A', () async {
    final requests = <Uri>[];
    final client = DanmuApiSidecarClient(
      baseEndpoint: _a,
      clock: () => DateTime.utc(2026),
      serverEndpoints: const [(url: _b, label: 'B')],
      httpClient: MockClient((req) async {
        requests.add(req.url);
        return http.Response('', 429, headers: {'retry-after': '60'});
      }),
    );
    addTearDown(client.dispose);
    await client.fetchCommentsByEpisodeId(102, sourceId: 'danmu_api', server: _a);
    expect(requests.single.host, 'a.invalid');
    await client.switchActiveEndpoint(_b, const [(url: _a, label: 'A')]);
    final run = DanmuMatchRun();
    expect(await client.fetchBinding(_binding(null), execution: run), isNull);
    expect(run.rateLimited, isTrue);
    expect(requests, hasLength(1));
  });

  test('R11 fresh complete E02 archive during 429 cooldown performs no remote work', () async {
    final h = await streamFixtures.start();
    addTearDown(h.close);
    final requests = <Uri>[];
    final client = DanmuApiSidecarClient(
      baseEndpoint: _a,
      clock: () => DateTime.utc(2026),
      httpClient: MockClient((req) async {
        requests.add(req.url);
        return http.Response('', 429, headers: {'retry-after': '60'});
      }),
    );
    addTearDown(client.dispose);
    final archive = FileOfflineDanmakuArchive(h.repo);
    final seed = VelaDanmakuPipeline(offlineArchive: archive, userDanmakuDir: h.root.path);
    await seed.loadLocalWithArchive(episodeKey: 's01e02', mediaCanonicalId: 'series');
    await seed.applyRemoteArchiveComments(
      episodeKey: 's01e02',
      label: tv,
      episodeId: 102,
      serverUrl: _a,
      serverLabel: 'A',
      comments: const [
        DanmakuComment(
          id: '2',
          sourceId: 'danmu_api',
          timestamp: Duration(seconds: 5),
          text: 'archived E02',
          mode: DanmakuMode.scrollRtl,
          colorArgb: 0xffffffff,
        ),
      ],
    );
    await seed.dispose();
    final limited = DanmuMatchRun();
    await client.fetchCommentsByEpisodeId(101, execution: limited, sourceId: 'danmu_api');
    expect(limited.rateLimited, isTrue);
    expect(requests.single.path, endsWith('/comment/101'));
    requests.clear();
    final pipeline = VelaDanmakuPipeline(
      offlineArchive: archive,
      userDanmakuDir: h.root.path,
      sidecarClient: client,
    );
    addTearDown(pipeline.dispose);
    expect(pipeline.canQuerySidecar, isTrue);
    await pipeline.loadEpisodeWithArchive(
      episodeKey: 's01e02',
      mediaCanonicalId: 'series',
      mediaTitle: name,
      episodeNumber: 2,
      expectedSourceIds: const ['danmu_api'],
    );
    expect(pipeline.lastRestoreDecision?.status.name, 'freshComplete');
    expect(pipeline.mergedComments.single.text, 'archived E02');
    expect(pipeline.firstScreenRemoteRequestCount, 0);
    expect(requests, isEmpty);
  });

  test('R12 restart revalidates the catalogue when the old E02 ID now points to E03', () async {
    final requests = <String>[];
    final client = DanmuApiSidecarClient(
      baseEndpoint: _a,
      httpClient: MockClient((req) async {
        final path = req.url.path;
        requests.add(path);
        if (path.endsWith('/bangumi/12')) {
          return json({
            'bangumi': {
              'animeTitle': tv,
              'episodes': [
                {'episodeId': 102, 'episodeNumber': 3, 'episodeTitle': '第3话'},
                {'episodeId': 202, 'episodeNumber': 2, 'episodeTitle': '第2话'},
              ],
            },
          });
        }
        return json({
          'comments': [
            {'p': '3,1,16777215', 'm': path.endsWith('/202') ? 'E02' : 'E03'},
          ],
        });
      }),
    );
    addTearDown(client.dispose);
    final saved = _binding(client.sidecarSessionId);
    await client.stop();
    expect(client.sidecarSessionId, isNot(same(saved.sidecarSessionId)));
    final hit = await client.fetchBinding(saved, execution: DanmuMatchRun());
    expect(requests, ['/api/v2/bangumi/12', '/api/v2/comment/202']);
    expect(hit?.episodeId, 202);
    expect(hit?.comments.single.text, 'E02');
  });
}
