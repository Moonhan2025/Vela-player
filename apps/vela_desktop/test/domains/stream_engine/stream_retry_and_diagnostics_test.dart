import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/config/versioned_file_store.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_source_health_store.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_diagnostic.dart';

import '../../stream_play_request_test.dart' hide main;

void main() {
  test('transient open throw retries the current stream once before failing or cooling', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Transient Retry Rule', prefix: '/r1'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody(firstHref: '/r1/play/1'));
      }
      return fixtureOk('<video src="/media/retry.m3u8"></video>');
    });
    final leases = FakeLeaseFactory();
    final health = StreamSourceHealthStore();
    var openCalls = 0;

    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        healthStore: health,
        httpClient: client,
        leaseFactory: leases.open,
        open: (handoff) async {
          openCalls++;
          if (openCalls == 1) throw StateError('transient handoff failure');
          return true;
        },
      ),
    );

    expect(result.outcome, StreamOpenOutcome.opened);
    expect(openCalls, 2);
    expect(leases.issued, 2);
    expect(leases.releaseCalls, 1);
    expect(health.read(rule.document.id).successes, 1);
    expect(health.read(rule.document.id).consecutiveFailures, 0);
    expect(health.formatDiagnostics().single, startsWith('Transient Retry Rule:'));
  });

  test('bounded in-place retry stops after 1 retry on repeated transient errors', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Loop Guard Rule', prefix: '/r1'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody(firstHref: '/r1/play/1'));
      }
      return fixtureOk('<video src="/media/always-throw.m3u8"></video>');
    });
    final leases = FakeLeaseFactory();
    var openCalls = 0;

    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        healthStore: StreamSourceHealthStore(),
        httpClient: client,
        leaseFactory: leases.open,
        open: (_) async {
          openCalls++;
          throw StateError('persistent handoff failure');
        },
      ),
    );

    expect(result.outcome, StreamOpenOutcome.failed);
    expect(openCalls, 2);
    expect(leases.issued, 2);
    expect(leases.releaseCalls, 2);
  });

  test('post-first-frame stall retries current road once before switching to fallback road', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'First Frame Retry Rule', prefix: '/r1'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody(firstHref: '/r1/play/road1', secondHref: '/r1/play/road2'));
      }
      if (request.uri.path == '/r1/play/road1') {
        return fixtureOk('<video src="/media/road1.m3u8"></video>');
      }
      return fixtureOk('<video src="/media/road2.m3u8"></video>');
    });
    final leases = FakeLeaseFactory();
    final grantedPaths = <String>[];
    final firstOpen = Completer<bool>();

    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: <CompiledStreamRule>[rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        healthStore: StreamSourceHealthStore(),
        budgetConfig: const StreamOpenBudgetConfig(outputTimeout: Duration(milliseconds: 60)),
        httpClient: client,
        leaseFactory: (grant, {required transport, required addressPolicy, required cancellation}) {
          grantedPaths.add(grant.mediaUri.path);
          return leases.open(grant, transport: transport, addressPolicy: addressPolicy, cancellation: cancellation);
        },
        open: (handoff) async {
          if (grantedPaths.length == 1) {
            handoff.onBackendOpen?.call();
            handoff.onFirstFrame?.call();
            return firstOpen.future;
          }
          return true;
        },
      ),
    );

    expect(result.outcome, StreamOpenOutcome.opened);
    expect(grantedPaths, <String>['/media/road1.m3u8', '/media/road1.m3u8']);
    firstOpen.complete(false);
    await Future<void>.delayed(Duration.zero);
    expect(leases.releaseCalls, 1);
  });

  test('health store maps SHA-256 and timing keys to redacted readable names without persisting plaintext IDs', () {
    final clock = DateTime.utc(2026, 12, 25);
    final store = StreamSourceHealthStore(
      clock: () => clock,
      storage: VersionedFileStore(fileName: 'unused_test_health.json', schemaVersion: 1),
    );
    const ruleId = 'custom-secret-rule-id-123';
    final hashKey = sha256.convert(utf8.encode(ruleId)).toString();
    final timingKey = 'rule_${hashKey.substring(0, 24)}';

    store.registerRuleName(ruleId, 'Demo Anime\nC:\\Users\\alice\\secret.json');
    store.record(ruleId, succeeded: true, elapsedMs: 420);

    // Checkpoint stays strictly SHA-256 hashed with zero plaintext IDs or names.
    final persisted = store.checkpoint();
    expect(persisted.keys, <String>[hashKey]);
    expect(persisted.toString(), isNot(contains(ruleId)));
    expect(persisted.toString(), isNot(contains('alice')));

    // Caller-supplied ruleNames resolve both SHA-256 keys and timing keys.
    expect(
      store.resolveSourceLabel(hashKey, ruleNames: {ruleId: 'Readable Source'}),
      'Readable Source',
    );
    expect(
      store.resolveSourceLabel(timingKey, ruleNames: {ruleId: 'Readable Source'}),
      'Readable Source',
    );

    // Unknown SHA-256 key falls back to short hash label.
    final unknownHash = sha256.convert(utf8.encode('other-rule')).toString();
    expect(store.resolveSourceLabel(unknownHash), 'source:${unknownHash.substring(0, 8)}');

    // Diagnostics output uses sanitized, redacted registered label.
    final lines = store.formatDiagnostics();
    expect(lines, hasLength(1));
    expect(lines.single, startsWith('Demo Anime'));
    expect(lines.single, isNot(contains('alice')));
    expect(lines.single, isNot(contains('\n')));
    expect(lines.single, contains('attempts=1 ok=1 median=420ms fails=0 cooldown=none'));
  });

  test('rule diagnostic step 5 includes sanitized readable source label', () async {
    final rule = fixtureCompile(fixtureRulePayload(name: 'Readable Diag Source', prefix: '/r1'));
    final client = FakeRuleHttpClient((request) async {
      if (request.uri.path == '/r1/search') {
        return fixtureOk(fixtureSearchBody('Target Work 第二季', '/r1/work/1'));
      }
      if (request.uri.path == '/r1/work/1') {
        return fixtureOk(fixtureChapterBody());
      }
      return fixtureOk('<video src="/media/diag.m3u8"></video>');
    });
    final steps = <StreamRuleDiagnosticStep>[];

    await runStreamRuleDiagnostic(
      rule: rule,
      input: const StreamRuleDiagnosticInput(title: 'Target Work', season: 2, episode: 1),
      onProgress: steps.add,
      httpClient: client,
      leaseFactory: FakeLeaseFactory().open,
    );

    expect(steps[4].detail, contains('Readable Diag Source'));
    expect(steps[4].detail, contains('租约已建立'));
  });
}
