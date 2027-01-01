import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_request_policy.dart';

const endpoint = 'https://primary.invalid';

void main() {
  test('facade resolves nested before flat and keeps launcher directory', () async {
    final root = await Directory.systemTemp.createTemp('vela-w1b-');
    addTearDown(() => root.delete(recursive: true));
    expect(await resolveSidecarServerEntry(root.path), isNull);
    for (final path in [
      p.join(root.path, 'server.js'),
      p.join(root.path, 'danmu_api', 'server.js'),
    ]) {
      await File(path).create(recursive: true);
      expect(await resolveSidecarServerEntry(root.path),
          (serverEntry: path, workingDirectory: root.path));
    }
  });

  test('external health probe resets the shared primary breaker', () async {
    final client = DanmuApiSidecarClient(
      baseEndpoint: endpoint,
      circuitFailureThreshold: 1,
      httpClient: MockClient((request) async => http.Response(
        '', request.url.path.endsWith('/favorite/list') ? 404 : 503,
      )),
    );
    addTearDown(client.dispose);
    final SidecarLifecycle lifecycle = client;
    final states = client.stateChanges.toList();
    await client.searchAnime('Orbit');
    expect(client.isServerCircuitOpen(endpoint), isTrue);
    expect(await lifecycle.ensureSidecarAvailable(), isTrue);
    expect(lifecycle.state, SidecarLifecycleState.external);
    expect(client.isServerCircuitOpen(endpoint), isFalse);
    await client.dispose();
    expect(await states, [
      SidecarLifecycleState.starting,
      SidecarLifecycleState.external,
      SidecarLifecycleState.stopped,
    ]);
  });

  test('search and match share exactly one half-open probe', () async {
    var now = DateTime.utc(2026);
    final entered = Completer<void>();
    final release = Completer<http.Response>();
    final calls = <String>[];
    final client = DanmuApiSidecarClient(
      baseEndpoint: endpoint,
      clock: () => now,
      circuitFailureThreshold: 1,
      circuitCooldown: const Duration(seconds: 2),
      httpClient: MockClient((request) async {
        calls.add(request.method);
        if (calls.length == 1) return http.Response('', 503);
        if (calls.length == 2) {
          entered.complete();
          return release.future;
        }
        return http.Response('{}', 200);
      }),
    );
    addTearDown(client.dispose);
    Future<DanmuMatchFetchResult?> match() =>
        client.matchAndFetch(sourceId: 'test', fileName: 'Orbit.mkv');
    await client.searchAnime('Orbit');
    await match();
    expect(calls, ['GET']);
    now = now.add(const Duration(seconds: 2));
    final probe = match();
    await entered.future.timeout(const Duration(seconds: 3));
    await client.searchAnime('Orbit', server: '$endpoint/');
    release.complete(http.Response('{}', 200));
    await probe;
    expect(calls, ['GET', 'POST']);
    expect(client.isServerCircuitOpen(endpoint), isFalse);
    await client.searchAnime('Orbit');
    expect(calls, ['GET', 'POST', 'GET']);
  });

  test('discovery reserves a quarter and skips exhausted overrides', () async {
    const deadline = Duration(microseconds: 11);
    var requests = 0;
    final client = DanmuApiSidecarClient(
      baseEndpoint: endpoint,
      matchDeadline: deadline,
      clock: () => DateTime.utc(2026),
      httpClient: MockClient((_) async {
        requests++;
        return http.Response('{}', 200);
      }),
    );
    addTearDown(client.dispose);
    expect(DanmuRequestPolicy.discoveryDeadline(deadline),
        const Duration(microseconds: 9));
    expect(client.matchDiscoveryDeadline, const Duration(microseconds: 9));
    for (final override in [Duration.zero, const Duration(seconds: -1)]) {
      expect(await client.matchAndFetch(
        sourceId: 'test',
        fileName: 'Orbit.mkv',
        fallbackEpisodeNumber: 1,
        fallbackTitle: 'Orbit',
        deadlineOverride: override,
      ), isNull);
    }
    expect(requests, 0);
    expect(client.isServerCircuitOpen(endpoint), isFalse);
  });
}
