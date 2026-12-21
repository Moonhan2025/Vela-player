import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_health_store.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';

import 'stream_f1_v112_test.dart' show respond, source;
import 'stream_play_request_test.dart' hide main;
import 'stream_startup_speedup_s1_test.dart' show Sniffer;

class _Browser extends Sniffer {
  final events = StreamController<WebViewChallengeEvent>.broadcast();
  final closed = StreamController<String>.broadcast();
  final pages = <WebViewPageRequest>[];
  final media = <WebViewSniffRequest>[];
  final page = Completer<WebViewPageResult>();
  final shown = <String>[];
  String? failure;
  @override
  Stream<WebViewChallengeEvent> get challengeRequired => events.stream;
  @override
  Stream<String> get challengeWindowClosed => closed.stream;
  @override
  Future<bool> showChallengeWindow(String id) async {
    shown.add(id);
    return true;
  }

  void challenge(String id) => events.add(WebViewChallengeEvent(sessionId: id));

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest r) async {
    pages.add(r);
    if (failure != null || !r.interactiveChallengeAllowed) {
      return WebViewPageResult.error(errorCode: failure ?? 'challenge_detected');
    }
    return page.future;
  }

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest r) async {
    media.add(r);
    if (!r.interactiveChallengeAllowed) {
      return const WebViewSniffResult.error(errorCode: 'challenge_detected');
    }
    return pending.future;
  }
}

Future<StreamOpenResult> _play(
  StreamWebViewSniffer browser, {
  required bool directory,
  bool manual = false,
  String? backup,
  StreamOpenLifecycle? lifecycle,
  Duration verification = const Duration(seconds: 90),
}) {
  final first = source('verify', web: !directory);
  return openStreamPlayRequest(
    StreamPlayRequest(
      lifecycle: lifecycle ?? StreamOpenLifecycle(),
      rules: [
        first,
        if (manual || backup != null) source('backup', web: backup == 'blocked'),
      ],
      manualRuleId: manual ? first.document.id : null,
      automatic: !manual,
      work: fixtureWork(),
      episode: fixtureEpisode,
      healthStore: StreamSourceHealthStore(),
      httpClient: FakeRuleHttpClient((r) async {
        if (r.uri.host.startsWith('backup')) {
          if (backup == 'stall') return Completer<StreamRuleHttpResult>().future;
          if (backup == 'ok') {
            await Future<void>.delayed(const Duration(milliseconds: 50));
            return respond(r);
          }
        }
        if (directory && r.stage == StreamRuleStageKind.search) {
          return const StreamRuleHttpResult.failure(StreamFetchStatus.httpError, statusCode: 403);
        }
        return respond(r);
      }),
      webViewSniffer: browser,
      webViewTimeout: verification,
      onWebViewChallengeRequired: (e) async {
        await browser.showChallengeWindow(e.sessionId);
      },
      leaseFactory: FakeLeaseFactory().open,
      open: (h) async {
        await h.release();
        return true;
      },
    ),
  );
}

void main() {
  for (final directory in [true, false]) {
    final stage = directory ? 'capturePage' : 'sniff';
    testWidgets('$stage automatic race skips challenge and opens backup', (tester) async {
      final browser = _Browser();
      final future = _play(browser, directory: directory, backup: 'ok');
      await tester.pump();
      final id = directory ? browser.pages.single.sessionId : browser.media.single.sessionId;
      browser.challenge(id);
      await tester.pump(const Duration(seconds: 1));
      final result = await future;
      expect(result.openedSource?.endpointId, 'stream-rule:${source('backup').document.id}');
      expect(browser.shown, isEmpty);
      expect(
        directory ? browser.pages.single.interactiveChallengeAllowed : browser.media.single.interactiveChallengeAllowed,
        isFalse,
      );
    });

    testWidgets('$stage verification survives stage, browser and total deadlines', (tester) async {
      final browser = _Browser();
      final future = _play(browser, directory: directory, manual: directory);
      await tester.pump();
      final args = directory ? browser.pages.single.toChannelArguments() : browser.media.single.toChannelArguments();
      final id = args['sessionId'] as String;
      await tester.pump(const Duration(seconds: 9));
      browser.challenge(id);
      await tester.pump();
      await tester.pump(const Duration(seconds: 85));
      final premature = List.of(browser.cancelled);
      if (directory) {
        final html = fixtureSearchBody('Target Work S2', '/work');
        browser.page.complete(
          WebViewPageResult.page(html: html, text: html, statusCode: 200, finalUrl: browser.pages.single.url),
        );
      } else {
        browser.pending.complete(
          const WebViewSniffResult.found(
            mediaUrl: 'https://verify.example.invalid/real.mp4',
            mediaKind: StreamMediaKind.mp4,
          ),
        );
      }
      await tester.pump();
      final result = await future;
      expect(browser.shown, [id]);
      expect(premature, isEmpty);
      expect(args['timeoutMs'] as int, inInclusiveRange(9000, 10000));
      expect(args['verificationTimeoutMs'] as int, greaterThanOrEqualTo(90000));
      expect(result.opened, isTrue);
    });

    testWidgets('$stage MethodChannel retains a full verification window after late challenge', (tester) async {
      const channel = MethodChannel('test/fix7b');
      final messenger = tester.binding.defaultBinaryMessenger;
      final browser = MethodChannelWebViewSniffer(channel: channel);
      final pending = Completer<Object?>();
      final calls = <String>[];
      late Map<Object?, Object?> args;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (call.method == 'showChallengeWindow') return true;
        if (call.method == (directory ? 'capturePage' : 'sniffMediaPage')) {
          args = call.arguments as Map<Object?, Object?>;
          return pending.future;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      addTearDown(browser.dispose);
      final future = _play(browser, directory: directory);
      await tester.pump();
      await tester.pump(const Duration(seconds: 9));
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(MethodCall('challengeRequired', {'sessionId': args['sessionId']})),
        (_) {},
      );
      await tester.pump(const Duration(seconds: 89));
      pending.complete(
        directory
            ? {
                'status': 'page',
                'html': fixtureSearchBody('Target Work S2', '/work'),
                'statusCode': 200,
                'finalUrl': args['url'],
              }
            : {'status': 'found', 'mediaUrl': 'https://verify.example.invalid/real.mp4', 'mediaKind': 'mp4'},
      );
      await tester.pump();
      final result = await future;
      expect(calls, [directory ? 'capturePage' : 'sniffMediaPage', 'showChallengeWindow']);
      for (final key in ['initialTimeoutMs', 'verificationTimeoutMs', 'timeoutMs']) {
        expect(args[key] as int, greaterThanOrEqualTo(99000));
      }
      expect(result.opened, isTrue);
    });

    testWidgets('$stage all sources require verification', (tester) async {
      final browser = _Browser()..failure = 'challenge_detected';
      final future = _play(browser, directory: directory, backup: 'blocked');
      await tester.pump();
      await tester.pump(const Duration(seconds: 31));
      final result = await future;
      expect(result.opened, isFalse);
      expect(directory ? browser.pages.length : browser.media.length, 2);
      expect(StreamSessionBinding.failureMessage(result), contains('人机验证'));
      expect(StreamSessionBinding.failureMessage(result), contains('手动选源'));
    });
  }

  testWidgets('MethodChannel reserve cannot extend a sniff without a matching challenge', (tester) async {
    const channel = MethodChannel('test/fix7b');
    final messenger = tester.binding.defaultBinaryMessenger;
    final browser = MethodChannelWebViewSniffer(channel: channel);
    final pending = Completer<Object?>();
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'sniffMediaPage') return pending.future;
      if (call.method == 'cancelSession') pending.complete({'errorCode': 'cancelled'});
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    addTearDown(browser.dispose);
    final future = _play(browser, directory: false, manual: true);
    await tester.pump();
    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(const MethodCall('challengeRequired', {'sessionId': 'stale'})),
      (_) {},
    );
    await tester.pump(const Duration(seconds: 10));
    expect(calls, ['sniffMediaPage', 'cancelSession']);
    expect((await future).shardFailures, contains(StreamOpenShardFailure.resolveTimeout));
  });

  testWidgets('directory challenge outranks unrelated probe timeout', (tester) async {
    final browser = _Browser()..failure = 'challenge_detected';
    final future = _play(browser, directory: true, backup: 'stall');
    await tester.pump();
    await tester.pump(const Duration(seconds: 12));
    final result = await future;
    expect(result.shardFailures, contains(StreamOpenShardFailure.probeTimeout));
    expect(StreamSessionBinding.failureMessage(result), contains('人机验证'));
  });

  testWidgets('closing verification ends directory capture immediately', (tester) async {
    final browser = _Browser();
    final future = _play(browser, directory: true);
    await tester.pump();
    final id = browser.pages.single.sessionId;
    browser.challenge(id);
    await tester.pump();
    browser.closed.add(id);
    await tester.pump();
    final result = await future;
    expect(browser.cancelled, [id]);
    expect(StreamSessionBinding.failureMessage(result), contains('人机验证'));
  });

  testWidgets('verification expires once even if challenge repeats', (tester) async {
    final browser = _Browser();
    final future = _play(browser, directory: false, verification: const Duration(seconds: 15));
    await tester.pump();
    final id = browser.media.single.sessionId;
    browser.challenge(id);
    await tester.pump(const Duration(seconds: 8));
    browser.challenge(id);
    await tester.pump(const Duration(seconds: 7));
    final result = await future;
    expect(browser.cancelled, [id]);
    expect(browser.shown, [id]);
    expect(StreamSessionBinding.failureMessage(result), contains('人机验证'));
  });

  testWidgets('hard site block remains distinct from verification', (tester) async {
    final browser = _Browser()..failure = 'site_blocked';
    final future = _play(browser, directory: true);
    await tester.pump();
    final result = await future;
    expect(StreamSessionBinding.failureMessage(result), contains('拦截'));
  });

  for (final directory in [true, false]) {
    testWidgets('native timeout after verification is actionable (directory=$directory)', (tester) async {
      final browser = _Browser();
      final future = _play(browser, directory: directory);
      await tester.pump();
      browser.challenge(directory ? browser.pages.single.sessionId : browser.media.single.sessionId);
      await tester.pump();
      if (directory) {
        browser.page.complete(const WebViewPageResult.error(errorCode: 'timeout'));
      } else {
        browser.pending.complete(const WebViewSniffResult.error(errorCode: 'timeout'));
      }
      await tester.pump();
      expect(StreamSessionBinding.failureMessage(await future), contains('人机验证'));
    });
  }

  testWidgets('explicit cancellation during verification still owns cleanup', (tester) async {
    final browser = _Browser();
    final lifecycle = StreamOpenLifecycle();
    final future = _play(browser, directory: true, lifecycle: lifecycle);
    await tester.pump();
    final id = browser.pages.single.sessionId;
    browser.challenge(id);
    await tester.pump(const Duration(seconds: 40));
    lifecycle.cancel();
    await tester.pump();
    expect((await future).outcome, StreamOpenOutcome.cancelled);
    expect(browser.cancelled, [id]);
    browser.challenge(id);
    await tester.pump();
    expect(browser.shown, [id]);
  });

  for (final stage in [StreamRuleStageKind.search, StreamRuleStageKind.chapter]) {
    test('empty $stage capture preserves challenge in resolver', () async {
      final browser = _Browser()..failure = 'challenge_detected';
      final result =
          await StreamRuleResolver(
            approvedHosts: {'verify.example.invalid'},
            transport: FakeRuleHttpClient((r) => r.stage == stage ? fixtureOk('<root/>') : respond(r)),
            webViewSniffer: browser,
          ).resolve(
            rule: source('verify', web: true),
            keyword: 'Target Work',
            workMatchIndex: StreamRuleCallbackWorkMatchIndex((_) => 0),
            chapterSelection: const StreamRuleChapterSelection(roadIndex: 0, episodeIndex: 0),
          );
      expect(browser.pages, hasLength(1));
      expect(result.status, StreamRuleResolutionStatus.challengeDetected);
    });
  }
}
