import 'dart:async';
import 'dart:convert';
import 'dart:io';

// Flutter 3.50 exports the project Material host through this compatibility library.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_search_query_planner.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

import '../../stream_play_request_test.dart'
    show
        fixtureCompile,
        fixtureRulePayload,
        fixtureOk,
        fixtureSearchBody,
        FakeLeaseFactory,
        FakeRuleHttpClient;

const _long = '赛博朋克：边缘行者 2';
const _short = '边缘行者 第二季';
const _english = 'Cyberpunk: Edgerunners 2';
const _other = '边缘行者 第一季';
const _chapter = 's2-e10';

final _rule = const StreamRuleImporter()
    .importPayload({
      'name': '目录测试',
      'version': '1',
      'enabled': true,
      'baseUrl': 'https://example.invalid',
      'searchMode': 'xpath',
      'searchURL': '/search?q=@keyword',
      'searchList': '//li',
      'searchName': './a/text()',
      'searchResult': './a/@href',
      'chapterMode': 'xpath',
      'chapterRoads': '//div',
      'chapterRoadName': './b/text()',
      'chapterResult': './a',
    })
    .entries
    .single
    .compiled!;

// Only replace the transport origin. Query encoding, parsing, selection and
// episode validation still go through the shipping rule and directory code.
final class _LocalSource implements StreamRuleHttpClient {
  _LocalSource(this.port);
  final int port;
  final client = HttpClient()..findProxy = (_) => 'DIRECT';

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    expect(request.uri.host, 'example.invalid');
    expect(cancellation.isCancelled, isFalse);
    final local = request.uri.replace(
      scheme: 'http',
      host: '127.0.0.1',
      port: port,
    );
    final outgoing = await client.getUrl(local);
    outgoing.followRedirects = false;
    final response = await outgoing.close();
    return StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: response.statusCode,
        bodyText: await response.transform(utf8.decoder).join(),
        finalUri: request.uri,
      ),
    );
  }
}

Future<void> _exercise({
  required String title,
  required String accept,
  required bool shouldMatch,
  String matchedTitle = _short,
  String chapter = '第10集',
  String chapterKey = _chapter,
  bool wrongFirst = true,
  String road = '主线',
  List<String> extraAliases = const [],
  bool history = false,
  bool requireSelection = false,
  bool manual = false,
  bool pool = false,
}) async {
  final queries = <String>[];
  final reads = <String>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    final q = request.uri.queryParameters['q'];
    final response = request.response;
    if (q != null) {
      queries.add(q);
      final hit = q == accept;
      final name = hit ? matchedTitle : _other;
      final row = hit || wrongFirst && queries.length == 1
          ? '<li><a href="/${hit ? 'target' : 'first'}">$name</a></li>'
          : '';
      response.add(utf8.encode('<root>$row</root>'));
    } else {
      reads.add(request.uri.path);
      response.add(
        utf8.encode(
          '<root><div><b>$road</b>'
          '<a href="/prev">第9集</a><a href="/selected">$chapter</a>'
          '<a href="/next">第11集</a></div></root>',
        ),
      );
    }
    await response.close();
  });
  final client = _LocalSource(server.port);
  final roadNames = <String>[];
  final input = StreamEpisodeProbeInput(
    rules: [_rule],
    onRoads: (_, roads) => roadNames.addAll(roads.map((e) => e.name)),
    manualRuleId: manual ? _rule.document.id : null,
    manualWorkKeyword: manual ? accept : null,
    manualWorkIndex: manual ? 0 : null,
    work: StreamEpisodeQuery(
      primaryTitle: history ? null : title,
      aliases: history
          ? expandStreamSearchAliases([title, ...extraAliases])
          : StreamWorkAliases(
              expandStreamWorkAliases([
                title,
                ...extraAliases,
                _english,
              ], seasonNumber: 2),
              originalTitle: _english,
            ),
      seasonNumber: 2,
      episodeNumber: 10,
      year: 2026,
    ),
    episode: LogicalEpisodeKey('season-two', chapterKey),
    httpClient: client,
  );
  final source = StreamProbeSource(input, _rule);
  try {
    if (pool) {
      final update = await StreamSourceProbePool(httpClient: client)
          .probeAll(
            rules: [_rule],
            keywords: [title, for (var i = 0; i < 25; i++) '译名$i', accept],
            target: input.work,
          )
          .last;
      debugPrint('pool sent=$queries accepted=${update.matchedKeyword}');
      expect(
        queries.length,
        lessThanOrEqualTo(StreamSearchQueryPlanner.keywordLimit),
      );
      expect(queries, contains(accept));
      expect(update.matchedKeyword, accept);
      return;
    }
    final result = await StreamEpisodeProbe(
      input,
      null,
    ).runProbe(source, StreamRequestCancellation());
    final match = result.match;
    final selection = match?.chapterSelection;
    final selected = match == null || selection == null
        ? null
        : match.chapterRoads[selection.roadIndex].episodes[selection
              .episodeIndex];
    debugPrint(
      'title=$title queries=$queries reads=$reads '
      'match=${match?.selectedItem.name} selected=${selected?.name} '
      'failure=${result.probe.businessFailure}',
    );
    expect(queries, isNotEmpty);
    expect(
      queries.length,
      lessThanOrEqualTo(StreamSearchQueryPlanner.keywordLimit),
    );
    expect(reads, isNot(contains('/first')));
    if (road != '主线') expect(roadNames, contains(road));
    if (requireSelection) {
      expect(reads, isEmpty);
      expect(
        result.probe.businessFailure,
        StreamOpenBusinessFailure.selectionRequired,
      );
    }
    if (shouldMatch) {
      expect(queries.last, accept);
      expect(reads, ['/target']);
      expect(match?.selectedItem.name, matchedTitle);
      expect(selected?.name, '第10集');
      expect(selected?.url?.path, '/selected');
    } else {
      expect(queries, contains(accept));
      expect(match, isNull);
    }
  } finally {
    source.session.closeOwnedOnce();
    client.client.close(force: true);
    await server.close(force: true);
  }
}

class _Io extends HttpOverrides {}

void main() {
  testWidgets('long title detail continues at 135s via exact short S2 alias', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final requests = <WorkPlayRequest>[];
    final model = WorkDetailViewModel(
      workId: 'season-two',
      title: _long,
      originalTitle: _english,
      selectedSeasonKey: 's2',
      selectedChapterKey: _chapter,
      resume: const WorkResumeViewData(
        chapterKey: _chapter,
        positionMs: 135000,
        durationMs: 1440000,
        knownCut: true,
      ),
      seasons: [
        WorkSeasonViewData(
          seasonKey: 's2',
          label: '第二季',
          chapters: [
            WorkChapterViewData(
              chapterKey: _chapter,
              title: '第10集',
              episodeNumber: 10,
              sources: const [
                WorkPlaySourceViewData(
                  sourceId: 'online',
                  displayName: '目录测试',
                  routes: [
                    WorkPlayRouteViewData(routeId: 'main', label: '主线路'),
                  ],
                ),
              ],
            ),
          ],
        ),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(
            const AppearancePreferences(reduceMotion: true),
          ),
          child: Scaffold(
            body: WorkDetailView(model: model, onPlayChapter: requests.add),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final button = find.byKey(const ValueKey('work-detail-continue'));
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();
    final play = requests.single;
    expect(play.reason, WorkPlayReason.continueWatching);
    expect(play.chapterKey, _chapter);
    expect(play.startPositionMs, 135000);
    debugPrint(
      'detail intent=${play.chapterKey} positionMs=${play.startPositionMs}',
    );
    await tester.runAsync(
      () => HttpOverrides.runWithHttpOverrides(
        () => _exercise(
          title: model.title,
          chapterKey: play.chapterKey,
          accept: _short,
          shouldMatch: true,
        ),
        _Io(),
      ),
    );
    expect(tester.takeException(), isNull);
  });

  for (final title in [_english, '赛博朋克：边缘行者 第二季']) {
    test(
      'second season from $title',
      () => HttpOverrides.runWithHttpOverrides(
        () => _exercise(title: title, accept: _short, shouldMatch: true),
        _Io(),
      ),
    );
  }
  for (final (name, chapter, valid) in [
    (_short, '第10集', true),
    (_other, '第10集', false),
    (_short, 'SP10', false),
    (_short, '第1集', false),
    ('边缘行者 第二季 重制版', '第10集', false),
  ]) {
    test(
      'direct short search $name $chapter',
      () => HttpOverrides.runWithHttpOverrides(
        () => _exercise(
          title: _short,
          accept: _short,
          matchedTitle: name,
          chapter: chapter,
          shouldMatch: valid,
          wrongFirst: false,
        ),
        _Io(),
      ),
    );
  }
  for (final (name, title, hit, chapter, road, aliases, valid) in [
    (
      'compound',
      _short,
      '$_short【重制版国语】',
      '第10集',
      '主线',
      const <String>[],
      false,
    ),
    ('chapter', _short, _short, '第10集【重制版】', '主线', const <String>[], false),
    ('road', _short, _short, '第10集', '重制版', const <String>[], false),
    (
      'mixed wrong',
      _short,
      '$_short 重制版',
      '第10集',
      '主线',
      ['$_short 重制版'],
      false,
    ),
    ('mixed right', _short, _short, '第10集', '主线', ['$_short 重制版'], true),
    ('dub', _short, '$_short【国语】', '第10集', '主线', const <String>[], true),
    (
      'same version',
      '$_short 重制版',
      '$_short 重制版',
      '第10集',
      '主线',
      const <String>[],
      true,
    ),
  ]) {
    test(
      'edition $name',
      () => HttpOverrides.runWithHttpOverrides(
        () => _exercise(
          title: title,
          accept: title,
          matchedTitle: hit,
          chapter: chapter,
          road: road,
          extraAliases: aliases,
          shouldMatch: valid,
          wrongFirst: false,
        ),
        _Io(),
      ),
    );
  }
  for (final (name, hit, chapter, road) in [
    ('quality', '$_short【重制版1080P】', '第10集', '主线'),
    ('quality chapter', _short, '第10集【重制版1080P】', '主线'),
    ('numbered road', _short, '第10集', '重制版线路1'),
    ('subbed', '$_short【重制版·中字】', '第10集', '主线'),
  ]) {
    test(
      'release metadata $name',
      () => HttpOverrides.runWithHttpOverrides(
        () => _exercise(
          title: _short,
          accept: _short,
          matchedTitle: hit,
          chapter: chapter,
          road: road,
          shouldMatch: false,
          wrongFirst: false,
        ),
        _Io(),
      ),
    );
  }
  const remakeTitle = '$_short 重制版';
  const explicitS2 = 'Cyberpunk: Edgerunners S2';
  for (final (hit, manual, alias) in [
    (_short, false, _english),
    (remakeTitle, false, _english),
    (remakeTitle, true, _english),
    (_short, false, explicitS2),
  ]) {
    test(
      'mixed history $alias $hit manual=$manual',
      () => HttpOverrides.runWithHttpOverrides(
        () => _exercise(
          title: remakeTitle,
          extraAliases: [alias],
          history: true,
          accept: StreamSearchQueryPlanner.sanitize(alias),
          matchedTitle: hit,
          wrongFirst: false,
          shouldMatch: manual,
          manual: manual,
          requireSelection: !manual,
        ),
        _Io(),
      ),
    );
  }
  test('stripped history aliases cannot settle a mixed edition', () {
    final names = expandStreamSearchAliases([remakeTitle, _english]);
    final stripped = expandStreamSearchAliases([remakeTitle, explicitS2]);
    expect(stripped.first, 'Cyberpunk: Edgerunners');
    expect(names, containsAll([remakeTitle, _english]));
    for (final aliases in [stripped, names, names.reversed.toList()]) {
      final match = matchStreamSearchResults(
        work: StreamEpisodeQuery(aliases: aliases, seasonNumber: 2),
        candidates: const [
          StreamSearchCandidate(title: _short),
          StreamSearchCandidate(title: remakeTitle),
        ],
      );
      expect(match.allowedIndexes, isEmpty);
      expect(match.ambiguousIndexes, [0, 1]);
    }
  });
  test('a candidate alternate cannot prove a remake', () {
    final match = matchStreamSearchResults(
      work: const StreamEpisodeQuery(
        aliases: [remakeTitle],
        primaryTitle: remakeTitle,
        seasonNumber: 2,
      ),
      candidates: const [
        StreamSearchCandidate(
          title: '$_short【原版】',
          alternateTitles: [remakeTitle],
        ),
        StreamSearchCandidate(title: _short, alternateTitles: [remakeTitle]),
        StreamSearchCandidate(title: remakeTitle, alternateTitles: [_short]),
      ],
    );
    expect(match.allowedIndexes, [2]);
  });
  test(
    'quality labels do not turn plot descriptions into edition evidence',
    () {
      final match = matchStreamSearchResults(
        work: const StreamEpisodeQuery(aliases: [_short], seasonNumber: 2),
        candidates: const [
          StreamSearchCandidate(title: _short, subtitle: '重制版1080P'),
          StreamSearchCandidate(title: _short, subtitle: '重制版·中字'),
          StreamSearchCandidate(title: _short, subtitle: '重制版·中字的幕后故事'),
          StreamSearchCandidate(title: _short, subtitle: '国配'),
          StreamSearchCandidate(title: _short, subtitle: '重制版1080P 修复工作的故事。'),
        ],
      );
      expect(match.allowedIndexes, [2, 3, 4]);
    },
  );
  for (final pool in [false, true]) {
    test(
      pool
          ? 'probeAll keeps supplied short S2 after 25 aliases'
          : 'history queries compact S2 without primaryTitle',
      () => HttpOverrides.runWithHttpOverrides(
        () => _exercise(
          title: _long,
          accept: _short,
          shouldMatch: true,
          history: !pool,
          pool: pool,
        ),
        _Io(),
      ),
    );
  }
  test('early remake cannot win over later original', () async {
    final rules = [
      for (final name in ['early', 'late'])
        fixtureCompile(
          fixtureRulePayload(
            name: name,
            prefix: '/$name',
            baseUrl: 'https://$name.example.test',
          ),
        ),
    ];
    final sent = Completer<void>();
    final client = FakeRuleHttpClient((r) async {
      final early = r.uri.host.startsWith('early');
      if (r.uri.path.endsWith('/search')) {
        if (early && !sent.isCompleted) sent.complete();
        if (!early) {
          await sent.future;
          await Future<void>.delayed(Duration.zero);
        }
        return fixtureOk(
          fixtureSearchBody(early ? '$_short【重制版国语】' : _short, '/detail'),
        );
      }
      if (r.uri.path == '/detail') {
        return fixtureOk(
          '<root><div class="road"><a href="/play">第10集</a></div></root>',
        );
      }
      return fixtureOk('<video src="/media/video.m3u8"></video>');
    });
    final winners = <String>[];
    final result = await openStreamPlayRequest(
      StreamPlayRequest(
        rules: rules,
        lifecycle: StreamOpenLifecycle(),
        work: const StreamEpisodeQuery(
          primaryTitle: _short,
          aliases: [_short],
          seasonNumber: 2,
          episodeNumber: 10,
        ),
        episode: LogicalEpisodeKey('season-two', _chapter),
        httpClient: client,
        leaseFactory: FakeLeaseFactory().open,
        onWinner: (match) => winners.add(match.rule.document.id),
        open: (handoff) async {
          await handoff.release();
          return true;
        },
      ),
    );
    expect(sent.isCompleted, isTrue);
    expect(result.opened, isTrue);
    expect(winners, [rules.last.document.id]);
  });

  test('original and remake are never interchangeable', () {
    const remake = '$_short 重制版';
    const versions = [
      StreamSearchCandidate(title: remake),
      StreamSearchCandidate(title: _short),
      StreamSearchCandidate(title: _short, subtitle: '重製版'),
      StreamSearchCandidate(title: _short, alternateTitles: [remake]),
      StreamSearchCandidate(title: _short, subtitle: '国配'),
      StreamSearchCandidate(title: _short, subtitle: '改编自同名小说，曾被重制为游戏。'),
      StreamSearchCandidate(title: '$_short (Remake)'),
      StreamSearchCandidate(title: _short, subtitle: '重制版国语'),
    ];
    final original = matchStreamSearchResults(
      work: const StreamEpisodeQuery(aliases: [_short], seasonNumber: 2),
      candidates: versions,
    );
    expect(original.allowedIndexes, [1, 4, 5]);
    expect(original.rankedAllowedIndexes.first, 1);
    final special = matchStreamSearchResults(
      work: const StreamEpisodeQuery(aliases: [remake], seasonNumber: 2),
      candidates: versions.take(2).toList(),
    );
    expect(special.allowedIndexes, [0]);
  });

  test(
    'remembered work of a different edition cannot authorize a chapter',
    () async {
      final input = StreamEpisodeProbeInput(
        rules: [_rule],
        work: const StreamEpisodeQuery(
          aliases: [_short],
          seasonNumber: 2,
          episodeNumber: 10,
        ),
        episode: LogicalEpisodeKey('season-two', _chapter),
        confirmedRuleId: _rule.document.id,
        manualWorkKeyword: _short,
        manualWorkIndex: 0,
        manualWorkItem: StreamRuleSearchItem(
          name: '$_short 重制版',
          url: Uri.https('example.invalid', '/wrong'),
        ),
        httpClient: _NoReads(),
      );
      final source = StreamProbeSource(input, _rule);
      addTearDown(source.session.closeOwnedOnce);
      final probe = await StreamEpisodeProbe(
        input,
        null,
      ).runProbe(source, StreamRequestCancellation());
      expect(probe.match, isNull);
      expect(_replayedReads, 0);
    },
  );

  test(
    'a seasonal alias retains a slot even with paging and a crowded plan',
    () {
      final aliases = <String>[for (var i = 0; i < 25; i++) '译名$i', _short];
      final plan = StreamSearchQueryPlanner.plan(
        title: _long,
        aliases: aliases,
        originalTitle: _english,
        rememberedQueries: ['自选名'],
      );
      final label = StreamSearchQueryPlanner.sanitize(_long);
      final sheet = StreamSourceProbePool.normalizeKeywords([
        label,
        _long,
        ...aliases,
      ]);
      expect(sheet.first, label);
      expect(sheet.take(2), contains(_short));
      expect(sheet.length, StreamSearchQueryPlanner.keywordLimit);
      expect(StreamSourceProbePool.normalizeKeywords([_long]), [label]);
      expect(
        StreamSearchQueryPlanner.plan(title: label, aliases: const []),
        isNot(contains(_short)),
      );
      expect(plan.first, '自选名');
      expect(
        plan.take(StreamSearchQueryPlanner.keywordLimit - 1),
        contains(_short),
      );
      expect(plan.indexOf(_short), lessThan(plan.indexOf('赛博朋克 边缘行者')));
      expect(plan.where((s) => s == _short), hasLength(1));
    },
  );
}

int _replayedReads = 0;

final class _NoReads implements StreamRuleHttpClient {
  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    _replayedReads++;
    return StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: 200,
        bodyText: '<root><div><a href="/wrong">第10集</a></div></root>',
        finalUri: request.uri,
      ),
    );
  }
}
