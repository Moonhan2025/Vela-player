import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play/resolve_coordinator.dart';
import 'package:vela_desktop/src/app/stream_play/rule_verification.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';

import 'package:vela_desktop/src/media/stream_rule_adapter.dart'
    show CompiledStreamRule, StreamRuleSearchItem;
import 'package:vela_desktop/src/media/stream_rule_resolution.dart'
    show StreamRuleChapterSelection;

import '../../stream_play_request_test.dart'
    show
        FakeRuleHttpClient,
        LeaseFallbackSniffer,
        fixtureCompile,
        fixtureOk,
        fixtureRulePayload;

void main() {
  test('a manual keyword is isolated from a replacement source', () async {
    const word = 'only-for-source-a';
    const work = 'synthetic-series';
    const title = 'Synthetic Story';
    final rules = [
      for (final name in ['a', 'b'])
        fixtureCompile(
          fixtureRulePayload(name: name, baseUrl: 'https://$name.example.test'),
        ),
    ];
    var revision = 1;
    final client = FakeRuleHttpClient((_) => fixtureOk('<root></root>'));
    final verification = StreamRuleVerification(
      currentAttempt: () => 1,
      opening: () => true,
      disposed: () => false,
      reader: () => null,
      reject: fail,
      onFeedback: (_) {},
      timeout: const Duration(seconds: 1),
      onChallengeChanged: null,
      sniffer: LeaseFallbackSniffer(),
    );
    final resolver = StreamResolveCoordinator(
      networkRevision: () => revision,
      verification: verification,
      prefetcher: null,
      httpClient: client,
      leaseFactory: null,
      transport: null,
      addressPolicy: const StreamAddressPolicy.desktop(),
      budgetConfig: const StreamOpenBudgetConfig(),
      clock: null,
    );
    final choice = StreamRuleSearchItem(
      name: title,
      url: rules.first.baseUri!.resolve('/work'),
    );
    StreamResolveRequest prepare(
      String id,
      List<CompiledStreamRule> enabled, {
      int season = 1,
      String? chosen,
      bool current = true,
    }) {
      return resolver.prepare(
        workId: id,
        ruleNetworkRevision: revision,
        snapshot: enabled,
        rules: enabled,
        chapter: StreamPlayChapter(
          episode: LogicalEpisodeKey(id, 'e01'),
          query: StreamEpisodeQuery(
            seasonNumber: season,
            primaryTitle: title,
            aliases: [title],
            episodeNumber: 1,
          ),
          displayTitle: '1',
          seriesTitle: title,
        ),
        following: null,
        useSeasonNumbering: null,
        manualRuleId: chosen == null ? null : enabled.first.document.id,
        manualRoadName: null,
        manualRoadIndex: null,
        manualWorkKeyword: chosen,
        manualWorkIndex: chosen == null ? null : 0,
        manualWorkItem: chosen == null ? null : choice,
        automatic: chosen == null,
        isPlaying: false,
        preferred: null,
        attempt: 1,
        current: () => current,
        lifecycle: StreamOpenLifecycle(),
        open: (_) async => fail('no playback'),
        onSourceAttempt: (_, _, _) {},
        onFeedback: (_) {},
        awaitUnloadBarrier: (_) async {},
        onCancel: (_) {},
        onStartupTiming: (_) {},
      )(Duration.zero);
    }

    void confirm(
      String id,
      String keyword, {
      bool current = true,
      bool late = false,
    }) {
      final rule = rules.first;
      final request = prepare(id, [rule], chosen: keyword, current: current);
      if (late) revision++;
      request.onWinner!(
        StreamEpisodeProbeMatch(
          rule: rule,
          keyword: keyword,
          workIndex: 0,
          selectedItem: choice,
          chapterRoads: const [],
          chapterSelection: const StreamRuleChapterSelection(
            roadIndex: 0,
            episodeIndex: 0,
          ),
          sourceRef: SourceItemRef(
            endpointId: rule.document.id,
            providerItemId: 'e01',
            kind: MediaSourceKind.communityExtension,
          ),
        ),
      );
    }

    Future<List<String>> sent(
      int index,
      String id, {
      int season = 1,
      bool race = false,
      CompiledStreamRule? replacement,
    }) async {
      final rule = replacement ?? rules[index];
      final request = prepare(id, race ? rules : [rule], season: season);
      final source = StreamProbeSource(request, rule);
      client.requests.clear();
      try {
        await StreamEpisodeProbe(
          request,
          null,
        ).runProbe(source, StreamRequestCancellation());
        expect(client.requests, isNotEmpty);
        expect(
          client.requests.every((r) => r.uri.host == rule.baseUri!.host),
          isTrue,
        );
        final words = client.requests
            .map((r) => r.uri.queryParameters['q']!)
            .toList();
        // ignore: avoid_print
        print(
          'rule=$index work=$id remembered=${request.rememberedQueries} sent=$words',
        );
        return words;
      } finally {
        source.session.closeOwnedOnce();
      }
    }

    // Preparing a choice is insufficient. A late or superseded winner must not teach.
    prepare(work, [rules.first], chosen: word);
    confirm(work, word, current: false);
    expect(await sent(0, work), isNot(contains(word)));
    confirm(work, word, late: true);
    expect(await sent(0, work), isNot(contains(word)));
    confirm(work, 'corrected-away');
    confirm(work, word);
    // Replace the one-entry confirmed directory. This forces an actual query.
    confirm('other', 'other-word');
    expect((await sent(0, work)).first, word);
    expect(await sent(0, work), isNot(contains('corrected-away')));
    expect((await sent(0, work, race: true)).first, word);
    expect(await sent(1, work, race: true), isNot(contains(word)));
    expect(await sent(0, work, season: 2), isNot(contains(word)));
    final changed = fixtureCompile(
      fixtureRulePayload(name: 'a', baseUrl: 'https://a.example.test/new/'),
    );
    expect(await sent(0, work, replacement: changed), isNot(contains(word)));
    revision++;
    expect(await sent(0, work), isNot(contains(word)));
    confirm(work, word);
    resolver.invalidate();
    expect(await sent(0, work), isNot(contains(word)));
    expect(await sent(1, 'unrelated-series'), isNot(contains(word)));
    expect(await sent(1, work), isNot(contains(word)));
  });
}
