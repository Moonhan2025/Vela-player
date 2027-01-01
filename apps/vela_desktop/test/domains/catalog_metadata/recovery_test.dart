import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';

import 'fixtures/loopback.dart';

void main() {
  test(
    'recovery receives a display patch only, even with alien user fields',
    () async {
      final server = await Loopback.start(memory: true);
      addTearDown(server.shutdown);
      server.faults.add(Fault.slow);
      final client = HttpBangumiSearchClient(client: server);
      addTearDown(client.close);
      var progress = Duration.zero;
      var preference = const SeriesPreference();
      ManualBangumiSeriesBinding? binding;
      MetadataPatch? display;
      final session = OfflineSession(
        key: 'bangumi:12',
        chain: client.metadataChain(),
        snapshot: () => (
          progress: progress,
          manualTitle: binding?.displayTitle,
          cached: display,
        ),
        commit: (patch) => display = patch,
        queue: () => fail('unexpected queue access'),
        calendar: () => [],
        searchIndex: (_) => [],
        searchSource: (_) => [],
        open: (_) => fail('unexpected playback'),
        startDanmaku: (_) => fail('unexpected danmaku'),
      );
      final work = session.recover();
      await server.waiting.future.timeout(const Duration(seconds: 3));
      progress = const Duration(minutes: 24);
      preference = const SeriesPreference(
        danmakuEnabled: false,
        audioLanguage: 'ja',
      );
      binding = const ManualBangumiSeriesBinding(
        seriesScopeKey: 'title:helios',
        bangumiSubjectId: 12,
        bangumiChineseTitle: 'Custom',
        updatedAtUtcIso: '2026-01-01T00:00:00Z',
      );
      server.release.complete();
      await work;
      expect(display?.synopsis, 'New detail');
      expect(session.detailTitle, 'Custom');
      expect(binding.bangumiSubjectId, 12);
      expect(preference.toJson(), {
        'danmakuEnabled': false,
        'audioLanguage': 'ja',
      });
      expect(
        EffectiveWatchPolicy.completed(
          positionMs: progress.inMilliseconds,
          durationMs: 1440000,
        ),
        isTrue,
      );
    },
  );

  test(
    'the opt-in memory fixture also exercises the real HTTP codec',
    () async {
      final server = await Loopback.start(memory: true);
      addTearDown(server.shutdown);
      server.faults.addAll([Fault.envelope, Fault.ok]);
      final client = HttpBangumiSearchClient(client: server);
      addTearDown(client.close);
      final writes = <MetadataPatch>[];
      final result = await client.metadataChain().refresh('12', writes.add);
      expect(result.attempts.first.failure, MetadataFailure.invalid);
      expect(result.source, MetadataSourceTier.bangumiNext);
      expect(writes.single.title, 'Updated');
    },
  );

  test(
    'a late cancelled refresh cannot overwrite a replacement flight',
    () async {
      final clock = ManualClock();
      final old = Completer<MetadataPatch?>();
      final newer = Completer<MetadataPatch?>();
      var starts = 0;
      final writes = <String>[];
      final chain = MetadataChain({
        MetadataSourceTier.bangumiPrimary: (key, abort) =>
            starts++ == 0 ? old.future : newer.future,
      }, alarm: clock.schedule);
      void publish(MetadataPatch p) => writes.add(p.title);
      final first = chain.refresh('a', publish);
      chain.disconnect();
      final second = chain.refresh('a', publish);
      expect((await first).attempts.single.failure, MetadataFailure.cancelled);
      expect(identical(chain.refresh('a', publish), second), isTrue);
      newer.complete(const MetadataPatch('a', 'current'));
      await second;
      old.complete(const MetadataPatch('a', 'stale'));
      await old.future;
      expect(writes, ['current']);
      expect(clock.pending, 0);
    },
  );
  test(
    'a programming error is visible and does not leak a refresh slot',
    () async {
      final chain = MetadataChain({
        MetadataSourceTier.bangumiPrimary: (_, _) =>
            throw StateError('adapter'),
      });
      for (var i = 0; i < 2; i++) {
        await expectLater(
          chain.refresh('a', (_) => fail('unexpected write')),
          throwsStateError,
        );
      }
    },
  );
  test(
    'offline lookup skips all remote tiers, including optional adapters',
    () async {
      final chain = MetadataChain({
        for (final tier in MetadataSourceTier.values)
          tier: (key, _) async => null,
      });
      final result = await chain.lookup('a', offline: true);
      expect(result.attempts.map((a) => a.tier), [
        MetadataSourceTier.localCache,
        MetadataSourceTier.bangumiDataOffline,
        MetadataSourceTier.streamSourceFallback,
      ]);
      expect(result.patch, isNull);
    },
  );
}
