import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

const primary = 'https://primary.invalid';
const secondary = 'https://secondary.invalid';
const cooldown = Duration(seconds: 2);

void main() {
  var now = DateTime.utc(2026);
  late DanmuApiSidecarClient client;
  late Future<http.Response> Function() respond;
  var calls = 0;

  void setupClient({int threshold = 1}) {
    now = DateTime.utc(2026);
    calls = 0;
    respond = () async => http.Response('', 503);
    client = DanmuApiSidecarClient(
      baseEndpoint: primary,
      clock: () => now,
      circuitFailureThreshold: threshold,
      circuitCooldown: cooldown,
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('/favorite/list')) {
          return http.Response('', 404);
        }
        calls++;
        return respond();
      }),
    );
    addTearDown(client.dispose);
  }

  Future<void> search([String server = primary]) async {
    await client.searchAnime('Orbit', server: server);
  }

  // Wait for actual transport entry before changing generations.
  Future<({Completer<http.Response> reply, Future<void> done})> hold([
    String server = primary,
  ]) async {
    final entered = Completer<void>();
    final reply = Completer<http.Response>();
    final previous = respond;
    respond = () {
      entered.complete();
      return reply.future;
    };
    final done = search(server);
    await entered.future.timeout(const Duration(seconds: 3));
    respond = previous;
    return (reply: reply, done: done);
  }

  Future<void> resetPrimary() async {
    expect(await client.ensureSidecarAvailable(), isTrue);
  }

  for (final error in [null, TimeoutException('late'), http.ClientException('late')]) {
    test('A reset ignores late ${error?.runtimeType ?? 503}', () async {
      setupClient();
      final old = await hold('https://PRIMARY.invalid/');
      await resetPrimary();
      if (error == null) {
        old.reply.complete(http.Response('', 503));
      } else {
        old.reply.completeError(error);
      }
      await old.done;
      expect(client.isServerCircuitOpen(primary), isFalse);
      await search();
      expect(calls, 2);
      expect(client.isServerCircuitOpen(primary), isTrue);
    });
  }

  for (final threshold in [1, 2]) {
    test('B late success preserves new failure at threshold $threshold', () async {
      setupClient(threshold: threshold);
      final old = await hold();
      await resetPrimary();
      await search();
      expect(client.isServerCircuitOpen(primary), threshold == 1);
      old.reply.complete(http.Response('{}', 200));
      await old.done;
      if (threshold == 2) await search();
      expect(client.isServerCircuitOpen(primary), isTrue);
    });
  }

  for (final status in [200, 503]) {
    test('C old probe $status cannot release the new probe', () async {
      setupClient();
      await search();
      now = now.add(cooldown);
      final old = await hold();
      await resetPrimary();
      await search();
      expect(client.isServerCircuitOpen(primary), isTrue);
      now = now.add(cooldown);
      final current = await hold();
      old.reply.complete(http.Response('{}', status));
      await old.done;
      // Even a wrongly restarted cooldown must expire before testing the lock.
      now = now.add(cooldown);
      await search();
      final duringProbe = calls;
      current.reply.complete(http.Response('{}', 200));
      await current.done;
      expect(duringProbe, 4);
      expect(client.isServerCircuitOpen(primary), isFalse);
    });
  }

  test('stop clears all endpoints and isolates late failure and success', () async {
    setupClient();
    final first = await hold();
    final second = await hold(secondary);
    await client.stop();
    await resetPrimary();
    await search(secondary);
    first.reply.complete(http.Response('', 503));
    second.reply.complete(http.Response('{}', 200));
    await Future.wait([first.done, second.done]);
    expect(client.isServerCircuitOpen(primary), isFalse);
    expect(client.isServerCircuitOpen(secondary), isTrue);
  });

  test('primary reset keeps an in-flight secondary failure valid', () async {
    setupClient();
    final other = await hold(secondary);
    await resetPrimary();
    other.reply.complete(http.Response('', 503));
    await other.done;
    expect(client.isServerCircuitOpen(secondary), isTrue);
  });
}
