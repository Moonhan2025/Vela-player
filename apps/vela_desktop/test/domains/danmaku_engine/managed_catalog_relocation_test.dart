import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';

import 'fixtures/match_catalog.dart' show json, name;

class _Child extends Fake implements Process {
  final done = Completer<int>();
  @override
  Future<int> get exitCode => done.future;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  late final IOSink stdin = IOSink(
    StreamController<List<int>>()..stream.listen(null, onDone: _exit),
  );
  void _exit() => done.complete(0);
}

const _base = 'http://127.0.0.1:9321';
String _ref(String f, int i, String t) => 'vl1.$f.$i.${t * 64}';

void main() {
  const modes = ['wrong', 'unknown', 'changed', 'same', 'legacy', 'external'];
  // Stored catalogue tag, exact row, then current provider type.
  final typed = {
    'liveTaggedOVA': ('OVA', 'OVA1', 'OVA'),
    'liveTaggedSP': ('SP', 'SP1', 'Special'),
    'liveTaggedOAD': ('OAD', 'OAD1', ''),
    'liveTaggedType': ('', 'OVA1', 'OVA'),
    'liveTaggedPad': ('OVA', 'OVA1', 'OVA01'),
    'liveTaggedHash': ('OVA', 'OVA1', 'OVA#1'),
    'changedTaggedHash': ('OVA', 'OVA1', 'OVA#2'),
    'changedTaggedCN': ('OVA', 'OVA1', 'OVA 第2话'),
    'changedTaggedEP': ('OVA', 'OVA1', 'OVA EP2'),
    'changedTaggedThird': ('OVA', 'OVA1', 'OVA 第3话'),
    'changedTaggedHash3': ('OVA', 'OVA1', 'OVA #3'),
    'changedTaggedZero': ('OVA', 'OVA', 'OVA0'),
    'changedTaggedRange': ('OVA', 'OVA1', 'OVA #1-2'),
    for (final invalid
        in 'OVA0 OVA1.5 OVA1-2 OVA-3 OVA1/12 OVA1+2 OVA:2 OVA/特殊篇 OVA/NCOP OVA/Trailer OVA9999999999999999999999'
            .split(' '))
      'changedTagged$invalid': ('OVA', 'OVA1', invalid),
    'changedTaggedKind': ('OVA', 'OVA1', 'SP'),
    'changedTaggedRow': ('OVA', 'SP1', 'OVA'),
    'changedTaggedOAD': ('OVA', 'OVA1', 'OAD'),
    'changedTaggedMixed': ('OVA', 'OVA1', 'OVA / Movie'),
    'changedTaggedCut': ('OVA', 'OVA1', 'OVA / Remake'),
    'changedTaggedTV': ('OVA', 'OVA1', 'TV'),
    'changedTaggedAuto': ('OVA', 'OVA1', 'OVA'),
    'changedTaggedYear': ('OVA', 'OVA1', 'OVA'),
    'changedTaggedNumber': ('OVA2', 'OVA1', 'OVA'),
    'changedTaggedDual': ('OVA', 'OVA1', 'OVA1'),
    'changedTaggedDuplicate': ('OVA', 'OVA1', 'OVA'),
    'expiredTagged': ('OVA', 'OVA1', 'OVA'),
    for (final stem
        in '预告片 作品·Trailer 作品·1/2 电影少女【TV】 乱马1/2【PV】 1/2话 作品第1/2 预告视频 预告短片 预告第1集 作品分段1/2 1/2上篇 预告合集 1/2下集'
            .split(' '))
      'changedStem$stem': ('OVA', 'OVA1', 'OVA'),
    for (final title in ['电影少女', '1/2王子', '预告犯', '乱马1/2'])
      'liveTitle$title': ('OVA', 'OVA1', 'OVA'),
    for (final tag in ['电影', '1/2', '预告', 'TV', 'PV', 'OVA2', '真人', 'NCOP'])
      'changedTitle$tag': ('OVA】【$tag', 'OVA1', 'OVA'),
  };
  for (final scenario in [
    for (final key in typed.keys) 'special $key',
    ...modes,
    ...'mixed disabled ambiguous bare partial quota cancel stale auto early edition'
        .split(' '),
    for (final state
        in 'same wrong disabled quota limited cancel legacy external inherited live auto secondary'
            .split(' '))
      'session $state',
    for (final issue
        in 'auto malformed damaged partial failed timeout limited quota empty'
            .split(' '))
      'health $issue',
    for (final variant
        in 'expired numbered chinese restart liveMovie liveSP liveSP1 liveChinese changedLabel changedId changedOrdinal offset offsetConflict'
            .split(' '))
      'special $variant',
  ]) {
    test('manual restore with new episode $scenario', () async {
      final health = scenario.startsWith('health ');
      final special = scenario.startsWith('special ');
      final bound = special || scenario.startsWith('session ');
      final inherited = scenario == 'session inherited';
      final mode = inherited ? 'same' : scenario.split(' ').last;
      final movie = mode == 'liveMovie';
      final (tag, row, type) = typed[mode] ?? ('', '', '');
      final plain = movie ? '$name【剧场版】' : name;
      final stem = mode.startsWith('liveTitle')
          ? mode.substring('liveTitle'.length)
          : mode.startsWith('changedStem')
          ? mode.substring('changedStem'.length)
          : name;
      final catalogue = tag.isEmpty ? plain : '$stem(2022)【$tag】';
      final selected = switch (mode) {
        'liveMovie' => '【剧场版】正片',
        'numbered' || 'liveSP1' || 'changedLabel' => 'SP1',
        'chinese' || 'liveChinese' => '特殊篇',
        'offset' || 'offsetConflict' => 'Episode 12',
        _ when row.isNotEmpty => row,
        _ => special ? 'SP' : 'Episode 2',
      };
      final live = mode.startsWith('live');
      final conflict = mode.startsWith('changed') && special;
      final exactId = live || (conflict && mode != 'changedId');
      final detailLabel = switch (mode) {
        'changedLabel' => 'SP2',
        'offset' => 'Episode 12',
        _ => live || conflict ? selected : 'Episode 2',
      };
      const otherServer = 'https://external.invalid';
      final details = <String>[];
      final external = mode == 'external';
      final old = switch (mode) {
        'legacy' => '99',
        'malformed' => 'vl1.renren..token',
        _ => _ref('renren', 123, 'a'),
      };
      final original = DanmakuSeriesBinding.fromJson({
        'seriesKey': 'show',
        'bangumiId': old,
        'bangumiTitle': catalogue,
        'serverUrl': _base,
        'isManual': true,
        'updatedAt': '2026-01-01T00:00:00Z',
      })!;
      final saved = DanmakuSeriesBinding.fromJson(original.toJson())!;
      expect(saved.isManual, isTrue);
      expect(saved.catalogId, old);
      final feed = switch (mode) {
        'wrong' || 'legacy' || 'external' => 'bilibili',
        'unknown' => '',
        _ => 'renren',
      };
      final id = mode == 'changed' ? 456 : 123;
      final comments = <int>[];
      final searches = <String?>[];
      final run = DanmuMatchRun();
      if (mode == 'auto' || mode == 'changedTaggedAuto') {
        DanmuMatchService.guardAutomaticLookup(
          run,
          DanmuSearchContext([name]),
          2,
        );
      }
      late final DanmuApiSidecarClient client;
      client = DanmuApiSidecarClient(
        baseEndpoint: _base,
        serverEndpoints: mode == 'secondary'
            ? const [(url: otherServer, label: 'other')]
            : null,
        startProcess: external ? null : () async => _Child(),
        probePort: () async => true,
        portOccupied: (_, _) async => false,
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/favorite/list')) {
            return external ? json([]) : http.Response('', 503);
          }
          if (path.endsWith('/admin/sources')) return http.Response('', 404);
          if (path.endsWith('/prime')) return http.Response('', 503);
          if (path.contains('/bangumi/')) {
            details.add(request.url.pathSegments.last);
          }
          if (!live && !conflict && path.endsWith('/$old')) {
            return http.Response('', 404);
          }
          if (path.endsWith('/search/anime')) {
            final accept = request.headers['accept'];
            searches.add(accept);
            final scoped = accept == 'application/vnd.vela.search+ndjson';
            if (mode == 'quota') return http.Response('', 429);
            if (mode == 'cancel') run.cancel();
            if (mode == 'stale') {
              await client.switchActiveEndpoint('http://127.0.0.1:9322', []);
            }
            final hit = {
              'animeId': mode == 'mixed' ? 777 : 123,
              'bangumiId': scoped && mode != 'bare'
                  ? _ref(feed, id, 'b')
                  : '$id',
              'animeTitle': mode == 'edition' ? '$name OVA' : name,
              if (feed.isNotEmpty) 'source': feed,
            };
            final other = {
              ...hit,
              'source': 'bilibili',
              'bangumiId': scoped ? _ref('bilibili', id, 'c') : '$id',
            };
            if (mode == 'early') {
              String frame(String kind, Object row) => jsonEncode({
                'kind': kind,
                'success': true,
                'animes': [row],
              });
              return http.Response.bytes(
                utf8.encode(
                  '${frame("batch", hit)}\n${frame("final", other)}\n',
                ),
                200,
                headers: {'content-type': 'application/vnd.vela.search+ndjson'},
              );
            }
            return json({
              'partial': mode == 'partial',
              if (mode == 'failed') 'failedSources': ['renren'],
              if (mode == 'timeout') 'timedOutSources': ['renren'],
              if (mode == 'limited') 'rateLimitedSources': ['renren'],
              'animes': [
                if (mode == 'mixed' || mode == 'limited') other,
                if (mode != 'disabled' && mode != 'empty') hit,
                if (mode == 'ambiguous')
                  {...hit, 'bangumiId': _ref(feed, id, 'e')},
              ],
            });
          }
          if (path.contains('/bangumi/')) {
            return json({
              'bangumi': {
                'animeTitle': mode == 'changedTaggedYear'
                    ? catalogue.replaceFirst('2022', '2021')
                    : catalogue,
                if (mode == 'changedTaggedDual') 'type': 'OVA2',
                if (type.isNotEmpty) 'typeDescription': type,
                'source': feed,
                'episodes': [
                  if (mode == 'changedTaggedDuplicate')
                    {'episodeNumber': 3, 'episodeId': 777},
                  if (!movie) {'episodeNumber': 1, 'episodeId': 41},
                  {
                    'episodeNumber': movie
                        ? 1
                        : mode == 'changedOrdinal'
                        ? 3
                        : 2,
                    'episodeId': special && exactId ? 777 : 42,
                    if (special) 'episodeTitle': detailLabel,
                  },
                ],
              },
            });
          }
          comments.add(int.parse(request.url.pathSegments.last));
          const message = {'p': '1,1,16777215', 'm': 'fixture'};
          return json({
            'comments': [message],
          });
        }),
      );
      addTearDown(client.dispose);
      expect(await client.ensureSidecarAvailable(), isTrue);
      expect(client.isManagedRunning, !external);
      if (health) {
        await client.fetchBangumiEpisodes('prime');
        final prior = (await client.fetchSourceHealthSnapshots()).first;
        expect(prior.consecutiveFailures, 1);
        expect(prior.hitCount, 0);
      }
      if (mode == 'damaged') {
        final imported = DanmakuEpisodeBinding.fromJson({
          'episodeKey': '2',
          'episodeId': 777,
          'catalogId': 'vl1.renren./.token',
          'bangumiTitle': name,
          'providerEpisodeNumber': 2,
          'serverUrl': _base,
          'isManual': true,
          'updatedAt': '2026-01-01T00:00:00Z',
        })!;
        expect(await client.fetchBinding(imported, execution: run), isNull);
        expect([...details, ...searches, ...comments], isEmpty);
        final state = (await client.fetchSourceHealthSnapshots()).first;
        expect(state.consecutiveFailures, 1);
        expect(state.hitCount, 0);
        return;
      }
      final session = client.sidecarSessionId;
      final result = bound
          ? await client.fetchBinding(
              DanmakuEpisodeBinding(
                mediaCanonicalId: 'fixture',
                episodeKey: movie ? '1' : '2',
                episodeId: 777,
                providerEpisodeNumber: movie ? 1 : 2,
                sidecarSessionId: mode == 'restart' ? null : session,
                catalogId: saved.catalogId,
                bangumiTitle: catalogue,
                label: '$catalogue · $selected',
                serverUrl: mode == 'secondary' ? otherServer : _base,
                serverLabel: '',
                isManual: !inherited,
                updatedAt: DateTime.now().subtract(const Duration(minutes: 6)),
              ),
              execution: run,
              budget: const Duration(seconds: 2),
            )
          : await client.fetchEpisodeByBangumiId(
              execution: run,
              sourceId: 'danmu_api',
              bangumiId: saved.catalogId,
              bangumiTitle: saved.bangumiTitle,
              serverUrl: saved.serverUrl,
              episodeNumber: 2,
            );
      if (special) {
        final accepted = live || mode == 'offset';
        final expectedId = live ? 777 : 42;
        expect(comments, accepted ? [expectedId] : isEmpty);
        expect(result?.episodeId, accepted ? expectedId : null);
        expect(result?.trusted, accepted ? true : null);
        if (mode == 'changedTitle电影') {
          expect([...details, ...searches], isEmpty);
          return;
        }
        expect(details.first, old);
        expect(searches.length, lessThanOrEqualTo(1));
        if (live || conflict || mode == 'expiredTagged') {
          expect(searches, isEmpty);
          expect(details, [old]);
        }
        if (live) {
          expect(result?.label, '$catalogue · $selected');
          if (movie) expect(result?.verifiedFeature, isTrue);
          expect(result?.catalogId, old);
        }
        if (mode == 'offset') {
          expect(result?.catalogId, _ref('renren', 123, 'b'));
        }
        return;
      }
      if (bound) {
        expect(client.sidecarSessionId, same(session));
        if (mode == 'legacy' || mode == 'secondary') {
          expect(details, isEmpty);
          expect(searches, isEmpty);
          expect(comments, [777]);
          expect(result?.episodeId, 777);
          return;
        }
        expect(comments, isNot(contains(777)));
        expect(details, [
          old,
          if (mode == 'same') _ref('renren', 123, 'b'),
          if (external) '123',
        ]);
        if (mode == 'live') expect(searches, isEmpty);
      }
      final allow = [
        'same',
        'legacy',
        'external',
        'mixed',
        'live',
      ].contains(mode);
      expect(searches.length, lessThanOrEqualTo(1));
      if (external || mode == 'legacy') {
        expect(searches, ['application/json']);
      }
      expect(comments, allow ? [42] : isEmpty);
      expect(result?.episodeId, allow ? 42 : null);
      expect(result?.trusted, allow ? true : null);
      if (mode == 'same' || mode == 'mixed') {
        expect(searches, ['application/vnd.vela.search+ndjson']);
        expect(result?.catalogId, _ref('renren', 123, 'b'));
      }
      if (mode == 'quota') expect(run.rateLimited, isTrue);
      if (mode == 'auto') expect(searches, isEmpty);
      if (health) {
        final local = mode == 'auto' || mode == 'malformed';
        expect(searches.length, local ? 0 : 1);
        final state = (await client.fetchSourceHealthSnapshots()).first;
        final complete = mode == 'empty';
        expect(state.consecutiveFailures, complete ? 0 : 1);
        expect(state.hitCount, complete ? 1 : 0);
        expect(
          state.state,
          complete
              ? DanmakuSourceHealthState.hit
              : DanmakuSourceHealthState.unavailable,
        );
        expect(run.rateLimited, mode == 'quota' || mode == 'limited');
        await client.fetchBangumiEpisodes('probe');
        expect(details.contains('probe'), mode != 'quota');
      }
    });
  }
}
