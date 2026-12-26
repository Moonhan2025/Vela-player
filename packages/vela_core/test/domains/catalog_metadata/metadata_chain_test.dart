import 'dart:async';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test(
    'disconnect aborts every refresh but leaves ordinary lookup alone',
    () async {
      final cancelled = <String>{};
      final reply = Completer<MetadataPatch?>();
      final chain = MetadataChain({
        MetadataSourceTier.bangumiPrimary: (key, abort) {
          abort.then((_) => cancelled.add(key));
          return key == 'lookup'
              ? reply.future
              : Completer<MetadataPatch?>().future;
        },
      });
      final lookup = chain.lookup('lookup');
      final jobs = [
        for (final key in ['a', 'b']) chain.refresh(key, (_) => fail('stale')),
      ];
      chain.disconnect();
      for (final job in jobs) {
        expect((await job).attempts.single.failure, MetadataFailure.cancelled);
      }
      reply.complete(const MetadataPatch('lookup', 'ok'));
      expect((await lookup).patch!.title, 'ok');
      expect(cancelled, {'a', 'b'});
    },
  );

  test(
    'a late cancelled refresh cannot overwrite a replacement flight',
    () async {
      var pending = 0;
      final old = Completer<MetadataPatch?>();
      final newer = Completer<MetadataPatch?>();
      var starts = 0;
      final writes = <String>[];
      final chain = MetadataChain(
        {
          MetadataSourceTier.bangumiPrimary: (key, abort) =>
              starts++ == 0 ? old.future : newer.future,
        },
        alarm: (_, _) {
          pending++;
          return () {
            pending--;
          };
        },
      );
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
      expect(pending, 0);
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

  test('register before invoking a synchronous reentrant reader', () async {
    late MetadataChain chain;
    late Future<MetadataResult> inner;
    var starts = 0, writes = 0;
    void publish(MetadataPatch p) {
      writes++;
    }

    chain = MetadataChain({
      MetadataSourceTier.bangumiPrimary: (key, _) async {
        if (++starts == 1) inner = chain.refresh(key, publish);
        return MetadataPatch(key, 'title');
      },
    });
    final outer = chain.refresh('a', publish);
    await Future.wait([outer, inner]);
    expect(identical(inner, outer), isTrue);
    expect((starts, writes), (1, 1));
  });
  test(
    'local miss, invalid responses, transport and last usable source',
    () async {
      final result = await MetadataChain({
        MetadataSourceTier.localCache: (_, _) async => null,
        MetadataSourceTier.bangumiPrimary: (_, _) async =>
            const MetadataPatch('b', 'wrong'),
        MetadataSourceTier.bangumiNext: (key, _) async =>
            MetadataPatch(key, ' '),
        MetadataSourceTier.bangumiDataOffline: (_, _) async => null,
        MetadataSourceTier.secondaryMetadata: (_, _) =>
            throw MetadataFailure.tls,
        MetadataSourceTier.streamSourceFallback: (key, _) async =>
            MetadataPatch(key, 'fallback'),
      }).lookup('a');
      expect(result.attempts.map((a) => a.tier), MetadataSourceTier.values);
      expect(result.attempts.map((a) => a.failure), [
        MetadataFailure.miss,
        MetadataFailure.invalid,
        MetadataFailure.invalid,
        MetadataFailure.miss,
        MetadataFailure.tls,
        null,
      ]);
      expect(result.source, MetadataSourceTier.streamSourceFallback);
      expect(() => result.attempts.clear(), throwsUnsupportedError);
    },
  );
  test('timeout aborts I/O and clears alarm', () async {
    late void Function() fire;
    late Future<void> aborted;
    var clears = 0;
    final chain = MetadataChain(
      {
        MetadataSourceTier.bangumiPrimary: (_, abort) {
          aborted = abort;
          return Completer<MetadataPatch?>().future;
        },
      },
      alarm: (limit, callback) {
        expect(limit, const Duration(seconds: 2));
        fire = callback;
        return () {
          clears++;
        };
      },
    );
    final work = chain.refresh('a', (_) => fail('timeout write'));
    fire();
    expect((await work).attempts.single.failure, MetadataFailure.timeout);
    await aborted;
    expect(clears, 1);
  });
}
