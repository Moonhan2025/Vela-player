import 'dart:async';

import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'v113_danmu_partial_trust_test.dart' show probe;

void main() {
  const raw = '星之旅(2022)【TV动画】from ';
  const shows = ['${raw}renren', '${raw}animeko'];
  const counts = {1: 60, 2: 178};
  test('B203 cross-endpoint competition uses score in either order', () async {
    for (final first in [true, false]) {
      final hit = await probe(['${raw}dandan', shows.first], title: '星之旅',
          counts: {1: 360, 2: 60}, duration: 720000, secondaryFirst: first);
      expect(hit?.episodeId, 103, reason: 'secondary first $first');
    }
  });
  test('B01 second endpoint cannot promote a sparse peer', () async {
    final hit = await probe(shows, title: '星之旅', counts: counts, secondaryOnly: true);
    expect(hit?.episodeId, 103);
  });
  for (final feed in ['animeko', 'dandan']) {
    test('sparse primary upgrades to $feed before publication', () async {
      final result = await probe([shows.first, '$raw$feed'], title: '星之旅', counts: counts);
      expect(result?.episodeId, 203);
      expect(result?.catalogId, '2');
      expect(result?.label, contains(feed));
      expect(result?.comments.length, 178);
      expect(result?.quality?.effectiveCount, 178);
    });
  }
  test('cancellation while probing a sparse peer cannot publish a stale result', () async {
    final run = DanmuMatchRun();
    final started = Completer<void>();
    final release = Completer<void>();
    final old = probe(shows, title: '星之旅', counts: counts, run: run,
      onProbe: (id) async {
        if (id == 203) {
          started.complete();
          await release.future;
        }
      });
    await started.future.timeout(const Duration(seconds: 2));
    run.cancel();
    expect(await old.timeout(const Duration(seconds: 2)), isNull);
    release.complete();
  });
  test('unknown duration supports strong identity and lazy reserve reuse', () async {
    final calls = <int>[];
    final result = await probe(shows, title: '星之旅', counts: counts, calls: calls, seconds: 0);
    expect(result?.episodeId, 203);
    expect((await result?.fetchSupplement?.call())?.episodeId, 103);
    expect(calls, [103, 203]);
  });
  test('density requires clean, broad, safe, same episode evidence', () async {
    for (final result in [
      await probe(shows, title: '星之旅', counts: counts, clustered: true),
      await probe(shows, title: '星之旅', counts: {1: 60, 2: 500}, duplicate: true),
      await probe(shows, title: '星之旅', counts: counts, duration: 720000),
      await probe(shows, title: '星之旅', counts: counts, labels: {2: '第4话'}),
      await probe(shows, title: '星之旅', counts: counts, custom: true),
      for (final n in [119, 0, -429, -504])
        await probe(shows, title: '星之旅', counts: {1: 60, 2: n}),
      for (final other in ['星之旅(2010)', '星之旅 第二季(2022)', '星之旅(2022)【WEB】'])
        await probe([shows.first, '$other from animeko'], title: '星之旅', counts: counts),
    ]) {
      expect(result?.episodeId, 103);
    }
  });
}
