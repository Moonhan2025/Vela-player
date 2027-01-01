import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_diagnostic.dart';

import '../../stream_play_request_test.dart' hide main;
import '../../stream_startup_speedup_s1_test.dart' show Sniffer;
import 'delimited_chapters_test.dart' show delimited;

class _RoadBrowser extends Sniffer {
  _RoadBrowser(this.scenario);
  final String scenario;
  final requests = <WebViewSniffRequest>[];
  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    requests.add(request);
    if (scenario == 'all' || scenario == 'stall' && requests.length == 1) {
      return super.sniff(request);
    }
    if (requests.length == 1) {
      if (scenario == 'slow') {
        await Future<void>.delayed(const Duration(seconds: 4));
      } else {
        return WebViewSniffResult.error(errorCode: scenario, iframeDepth: 2);
      }
    }
    return const WebViewSniffResult.found(
      mediaUrl: 'https://alpha.example.test/ok.mp4',
      mediaKind: StreamMediaKind.mp4,
    );
  }
}

final _rule = fixtureCompile(fixtureRulePayload(name: 'Roads', extra: {'useWebview': true}));
FakeRuleHttpClient _directory(int count) => FakeRuleHttpClient(
  (r) => r.stage == StreamRuleStageKind.search
      ? fixtureOk(fixtureSearchBody('Target Work 第二季', '/work'))
      : fixtureOk(
          '<root>${List.generate(count, (i) => '<div class="road" data-road="Road $i"><a href="/play/$i">第二季 第1集</a></div>').join()}</root>',
        ),
);

void main() {
  test('diagnostic budgets survive automatic caps and never reset remaining time', () {
    final config = const StreamOpenBudgetConfig(
      roadPolicy: StreamRoadBudgetPolicy.diagnostic,
      resolveTimeout: Duration(seconds: 80),
      totalTimeout: Duration(seconds: 100),
    ).forAutomaticWebView();
    expect(config.resolveTimeout, const Duration(seconds: 10));
    expect(config.totalTimeout, const Duration(seconds: 30));
    Duration slice(int count, int ms, {bool manual = false}) => config.roadBudget(
      remaining: Duration(milliseconds: ms),
      remainingRoads: count,
      manual: manual,
    );
    for (final n in [3, 5, 10]) {
      expect(slice(n, 10000), const Duration(seconds: 5));
      expect(slice(n - 1, 9000), const Duration(seconds: 5));
      expect(slice(n, 1500), const Duration(milliseconds: 1500));
      expect(slice(n, 9000, manual: true), const Duration(seconds: 9));
    }
    expect(slice(1, 9000), const Duration(seconds: 9));
    expect(slice(2, 0), Duration.zero);
    expect(slice(2, -1), Duration.zero);
  });

  test('an explicit dead page is not revisited through a duplicate road', () async {
    final web = _RoadBrowser('webview_iframe_failed');
    final client = FakeRuleHttpClient(
      (r) => r.stage == StreamRuleStageKind.search
          ? fixtureOk(fixtureSearchBody('Target Work 第二季', '/work'))
          : fixtureOk(fixtureChapterBody(firstHref: '/dead', secondHref: '/dead')),
    );
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: [_rule],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        webViewSniffer: web,
        leaseFactory: FakeLeaseFactory().open,
        open: (h) async {
          await h.release();
          return true;
        },
      ),
    );
    expect(web.requests.map((r) => r.url.path), ['/dead']);
    expect(result.opened, isFalse);
    expect(result.failureHint, contains('播放器嵌套页连接失败'));
  });
  for (final header in ['Referer', 'User-Agent']) {
    test('same URL with different $header can win after iframe failure', () async {
      final web = _RoadBrowser('webview_iframe_failed');
      final rule = fixtureCompile({
        ...fixtureRulePayload(name: 'Roads', extra: {'useWebview': true}),
        'chapterMode': 'api',
        'chapterApiConfig': {
          ...delimited,
          'episodePage': {
            'url': '/watch',
            'headers': {
              header: header == 'Referer' ? '{baseUrl}/line/@roadNumber' : 'agent/@roadNumber',
            },
          },
        },
      });
      final client = FakeRuleHttpClient(
        (r) => r.stage == StreamRuleStageKind.search
            ? fixtureOk(fixtureSearchBody('Target Work 第二季', '/work'))
            : fixtureOk('{"names":"first|second","episodes":"01:/a|01:/b"}'),
      );
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: [rule],
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: client,
          webViewSniffer: web,
          leaseFactory: FakeLeaseFactory().open,
          open: (h) async {
            await h.release();
            return true;
          },
        ),
      );
      final prefix = header == 'Referer' ? 'https://alpha.example.test/line' : 'agent';
      expect(web.requests.map((r) => r.headers[header]), ['$prefix/1', '$prefix/2']);
      expect(web.requests.map((r) => r.url.path), ['/watch', '/watch']);
      expect(result.opened, isTrue);
    });
  }
  for (final scenario in ['slow', 'webview_iframe_failed', 'navigation_failed', 'stall', 'all']) {
    testWidgets('diagnostic road $scenario respects active deadlines and winner', (tester) async {
      final web = _RoadBrowser(scenario);
      final steps = <StreamRuleDiagnosticStep>[];
      final leases = FakeLeaseFactory();
      final done = runStreamRuleDiagnostic(
        rule: _rule,
        input: const StreamRuleDiagnosticInput(title: 'Target Work', season: 2, episode: 1),
        onProgress: steps.add,
        webViewSniffer: web,
        httpClient: _directory(6),
        leaseFactory: leases.open,
      );
      await tester.pump();
      if (scenario == 'slow') await tester.pump(const Duration(seconds: 4));
      if (scenario == 'all' || scenario == 'stall') await tester.pump(const Duration(seconds: 5));
      final paths = web.requests.map((e) => e.url.path).toList();
      if (scenario == 'all') await tester.pump(const Duration(seconds: 5));
      final finished = steps.length;
      await tester.pump(const Duration(seconds: 12));
      await done;
      expect(paths, ['/play/0', if (scenario != 'slow') '/play/1']);
      expect(finished, 5);
      expect(web.requests.first.timeoutMs, inInclusiveRange(4000, 5000));
      if (scenario == 'all') {
        expect(leases.issued, 0);
        expect(web.cancelled, containsAll(web.started));
        expect(steps.last.detail, contains('未建立租约'));
      } else {
        expect(leases.releaseCalls, 1);
        expect(steps.last.detail, contains('最终线路 ${scenario == 'slow' ? 1 : 2}'));
        expect(steps.last.detail, contains('未验证播放器输出'));
        if (scenario == 'stall') expect(web.cancelled, contains(web.started.single));
        if (scenario == 'webview_iframe_failed') {
          expect(steps[3].detail, contains('线路 1'));
          expect(steps[3].detail, contains('播放器嵌套页连接失败'));
          expect(steps[3].detail, contains('2 层'));
        }
      }
    });
  }
  test('manual road stays locked after a trusted failure', () async {
    final web = _RoadBrowser('webview_iframe_failed');
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: [_rule],
        manualRuleId: _rule.document.id,
        manualRoadIndex: 0,
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: _directory(3),
        webViewSniffer: web,
        leaseFactory: FakeLeaseFactory().open,
        open: (_) async => false,
      ),
    );
    expect(web.requests.single.url.path, '/play/0');
    expect(result.failureHint, contains('播放器嵌套页连接失败'));
  });
}
