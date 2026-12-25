import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_cover_cache.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

import '../../stream_k1_v112_test.dart' as k1;
import '../../stream_play_request_test.dart' hide main;
import '../../stream_startup_speedup_s1_test.dart' show Sniffer;

class _Capture extends Sniffer {
  _Capture(this.code);
  final String code;
  int captures = 0;

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    captures++;
    return WebViewPageResult.error(errorCode: code, iframeDepth: 3);
  }
}

void main() {
  group('rule projection round 5', () {
    final collection = importDirectSourceRule(StreamSourceCollectionSnapshot.empty(),
        ruleJson: jsonEncode(k1.rule()));
    const search = 'https://example.com/search?';
    const category = 'family_animation_and_comedy';
    final safeValues = [
      'sid=; Path=/', 'sid={token}', 'sid="{token}"; Path=/',
      '${search}wd={keyword}&page=1', '?sid=&page=2',
      '${search}wd={keyword}&sid={token}&page=2',
      '${search}category=$category', '${search}page=2&tag=$category&sort=asc',
      for (final key in ['sort', 'order', 'type', 'area', 'year', 'page', 'wd', 'keyword'])
        '$search$key=$category',
      '?wd={keyword}&sid=&page=1',
      '${search}category=qmxzlywdjfrv_pksguhnaitob',
      '${search}tag=0123456789abcdef',
    ];
    final rejected = [
      'sid={token}]', 'sid=}', 'sid=]',
      'sid=&V113_SENTINEL; Path=/; HttpOnly', 'ASP.NET_SessionId=V113_SENTINEL',
      'sid=&', 'sid="&abc"', 'sid={token}&suffix', 'sid=%26abc',
      'Set-Cookie: custom=&abc; Path=/; HttpOnly',
      '${search}page=1; sid=&abc', '?sid=%26abc&page=2',
      for (final key in ['token', 'key', 'auth', 'sig', 'cookie', 'session'])
        '$search$key=$category',
      '${search}category=Gv3Sz2R87xZ4aQ0P91bhmU8x',
      '${search}category=family_animation_and_comedy&key=x',
      '${search}tag=family_animation_and_comedy&signature=abc',
      '${search}api_key=abc', '${search}category=Basic%20abc',
      '${search}tag=0123456789abcdef0123456789abcdef',
      '${search}category=eyJhYmM.eyJkZWY.a1b2',
      '${search}category=Bearer%20abc',
    ];
    for (final layer in ['import', 'compile', 'projection', 'SQLite']) {
      for (final (index, extra) in [...safeValues, ...rejected].indexed) {
        final safe = index < safeValues.length;
        test('P0-01 / P2-R5-02 $layer case $index safe=$safe', () async {
          final payload = {...k1.rule(), 'extra': extra};
          final doc = StreamRuleDocument(id: 'r', version: '1', name: 'r', enabled: true, payload: payload);
          switch (layer) {
            case 'import':
              final entry = k1.imported(payload);
              expect(entry.compiled != null, safe);
              if (!safe) expect(entry.diagnostics.first.code, 'secret_field');
            case 'compile':
              final result = const StreamRuleCompiler().compile(doc);
              expect(result.compiled != null, safe);
              if (!safe) expect(result.diagnostics.first.code, 'secret_field');
            case 'projection':
              final item = collection.directItems.single.copyWith(ruleJson: jsonEncode(doc.toJson()));
              final aggregate = StreamSourceSnapshotAggregate.empty().copyWith(
                  collection: collection.copyWith(directItems: [item]));
              Map<String, Object?> project() => StreamSourceSnapshotCodec.encodeMap(aggregate);
              if (safe) {
                expect(project()['rules'], hasLength(1));
              } else {
                expect(project, throwsA(isA<StreamSourceCollectionException>().having(
                    (e) => e.code, 'code', 'dangerous_rule')));
              }
            case 'SQLite':
              final root = await Directory.systemTemp.createTemp('vela-rule-');
              addTearDown(() => root.delete(recursive: true));
              final db = await SqliteLibraryRepository.open(VelaDataDir.resolve({'LOCALAPPDATA': root.path}));
              addTearDown(db.close);
              const scope = 'workspace:case1';
              StreamRuleSnapshot snapshot() => StreamRuleSnapshot(snapshotId: 'case1', scopeKey: scope,
                  ruleVersion: '1', digest: 'b' * 64, createdAt: DateTime.utc(2026),
                  rules: {'rules': [{'document': doc.toJson()}]});
              if (safe) {
                await db.saveStreamRuleSnapshot(snapshot());
                expect((await db.latestStreamRuleSnapshot(scope))!.rules, snapshot().rules);
              } else {
                await expectLater(() => db.saveStreamRuleSnapshot(snapshot()),
                    throwsA(isA<StreamStorageRejected>().having((e) => e.code, 'code', 'secret_field')));
                expect(await db.latestStreamRuleSnapshot(scope), isNull);
              }
          }
        });
      }
    }

    for (final (status, captureCode) in [
      (StreamFetchStatus.timeout, 'webview_iframe_failed'),
      (StreamFetchStatus.protocolError, 'webview_iframe_failed'),
      (StreamFetchStatus.timeout, 'timeout'),
      (StreamFetchStatus.timeout, 'challenge_detected'),
      (null, 'timeout'),
    ]) {
      test('P1-14 capture $captureCode then HTTP $status', () async {
        final rule = fixtureCompile({
          ...fixtureRulePayload(name: 'paged', extra: {'useWebview': true}),
          'searchURL': '/search?q=@keyword&page=@page',
        });
        final browser = _Capture(captureCode);
        final pages = <String?>[];
        final codes = <String?>[];
        final result = await openStreamPlayRequest(StreamPlayRequest(
          rules: [rule], lifecycle: StreamOpenLifecycle(), work: fixtureWork(), episode: fixtureEpisode,
          httpClient: FakeRuleHttpClient((r) {
            pages.add(r.uri.queryParameters['page']);
            if (status == null) {
              return const StreamRuleHttpResult.failure(StreamFetchStatus.httpError, statusCode: 403);
            }
            return pages.length == 1 ? fixtureOk('<root/>') : StreamRuleHttpResult.failure(status);
          }),
          webViewSniffer: browser,
          onStartupTiming: (record) => codes.addAll([record.sniffCode, record.failureCode]),
          open: (_) async => fail('unexpected open'),
        ));
        expect(browser.captures, 1);
        expect(pages, status == null ? ['1'] : ['1', '2']);
        final shard = captureCode == 'challenge_detected' ? StreamOpenShardFailure.challengeRequired
            : status == StreamFetchStatus.protocolError ? StreamOpenShardFailure.probeTransport
            : StreamOpenShardFailure.probeTimeout;
        expect(result.primaryFailure, shard);
        if (status == null || captureCode == 'challenge_detected') {
          expect(StreamSessionBinding.failureMessage(result), contains('已跟进 3 层嵌套页'));
        } else {
          expect(result.failureHint, isNull);
          expect(StreamSessionBinding.failureMessage(result), isNot(contains('嵌套页')));
          expect(codes, [null, shard.name]);
        }
      });
    }

    for (final (url, still, independent) in [
      ('https://artworks.thetvdb.com/episodes/1.jpg', false, false),
      ('https://image.tmdb.org/t/p/w500/1.jpg', false, true),
      ('https://example.com/frame.jpg', true, true),
    ]) {
      test('P2-R5-03 queue for $url', () async {
        final root = await Directory.systemTemp.createTemp('vela-cover-');
        addTearDown(() => root.delete(recursive: true));
        final started = Completer<void>();
        final release = Completer<void>();
        final cache = StreamCoverCache(
          dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
          resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
          maxConcurrentDownloads: 1,
          urlRewriter: null,
          clientFactory: () async => MockClient((request) async {
            if (request.url.path == '/cover.jpg') {
              started.complete();
              await release.future;
            }
            return http.Response('', 404);
          }),
        );
        addTearDown(cache.close);
        final cover = cache.resolve('https://example.com/cover.jpg');
        await started.future.timeout(const Duration(seconds: 3));
        final next = cache.resolve(url, still: still);
        final bypassed = await next.then((_) => true).timeout(
            const Duration(seconds: 1), onTimeout: () => false);
        release.complete();
        await Future.wait([cover, next]);
        expect(bypassed, independent);
      });
    }
  });

  group('rule projection round 6', () {
    const adapter = StreamRuleAdapter();
    const slug = 'sword-art-online-alicization';
    const phrase = '$slug-war-of-underworld';
    const search = 'https://example.com/search?';
    // 28 Base64 characters, three repeated pairs, 4.59 bits per character.
    const base64 = 'Gv3Sz2R87xZ4aQ0P91bhmU8x/Jk3';

    test('P1-R6-01 search keeps slug with unsafe=0', () {
      final rule = k1.imported(k1.rule()).compiled!;
      int? unsafe;
      final items = adapter.parseSearchResponse(
        rule,
        const StreamRuleTransportResponse(
          statusCode: 200,
          bodyText: '<article><a href="/work?slug=$slug">SAO</a></article>',
        ),
        onStats: (stats) => unsafe = stats.unsafe,
      );
      expect(unsafe, 0);
      expect(items.single.url, Uri.parse('${k1.origin}/work?slug=$slug'));
    });

    test('P1-R6-01 search template preserves ordinary phrases', () {
      final rule = k1.imported({...k1.rule(), 'searchURL': '/search?wd={keyword}'}).compiled!;
      for (final keyword in [phrase, 'Frieren Beyond Journeys End', '葬送的芙莉莲 2023']) {
        final request = adapter.buildSearchRequest(rule, keyword: keyword);
        expect(request.uri.queryParameters['wd'], keyword);
      }
    });

    test('P0-01 all legal Cookie octets survive extraction', () {
      final missed = <int>[];
      for (var unit = 0x21; unit <= 0x7e; unit++) {
        if (const {0x22, 0x2c, 0x3b, 0x5c}.contains(unit)) continue;
        final octet = String.fromCharCode(unit);
        if (!StreamRuleSafety.containsSecretValue('sid=$octet') ||
            !StreamRuleSafety.containsSecretValue('sid={token}$octet')) {
          missed.add(unit);
        }
      }
      expect(missed, isEmpty);
    });

    final collection = importDirectSourceRule(
      StreamSourceCollectionSnapshot.empty(),
      ruleJson: jsonEncode(k1.rule()),
    );
    late SqliteLibraryRepository db;
    setUpAll(() async {
      final root = await Directory.systemTemp.createTemp('vela-rt6-');
      addTearDown(() => root.delete(recursive: true));
      db = await SqliteLibraryRepository.open(
        VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      );
      addTearDown(db.close);
    });

    final cases = [
      for (final octet in [']', '}', '&', '[', '{', "'", '=', ':', '#'])
        ('P0-01 octet ${octet.codeUnitAt(0)}', 'sid=${octet}V113_SENTINEL; Path=/; HttpOnly', false),
      ('P0-01 ASP', 'ASP.NET_SessionId=V113_SENTINEL', false),
      ('P0-01 custom', 'custom=]; Path=/; HttpOnly', false),
      ('P0-01 suffix', 'sid={token}suffix', false),
      ('P0-01 consecutive templates', 'sid={a}{b}', false),
      ('P0-01 malformed template', 'sid={a:b}', false),
      ('P0-01 quoted JSON', jsonEncode({'text': 'sid=}V113_SENTINEL'}), false),
      ('P0-01 empty', 'sid=; Path=/', true),
      ('P0-01 template', 'sid={token}', true),
      ('P0-01 dollar', r'sid=${token}', true),
      ('P0-01 double', 'sid={{token}}', true),
      ('P0-01 JSON template', jsonEncode(['sid={token}']), true),
      ('P0-01 query', '${search}wd={keyword}&page=1', true),
      ('P1-R6-01 slug', '/work?slug=$slug', true),
      ('P1-R6-01 long', '${search}wd=$phrase', true),
      ('P1-R6-01 category', 'https://example.com/list?category=family_animation_and_comedy', true),
      ('P1-R6-01 title', '${search}title=Sword_Art_Online_Alicization', true),
      ('P1-R6-01 Chinese', '${search}keyword=葬送的芙莉莲', true),
      ('P1-R6-01 literal percent', '${search}q=100%', true),
      ('P1-R6-01 malformed UTF-8', '${search}q=%FF', true),
      ('P1-R6-01 words', '${search}q=Frieren+Beyond+Journeys+End', true),
      ('P1-R6-01 season', '${search}name=Sword-Art-Online-Alicization-2024', true),
      ('P1-R6-01 low entropy', '${search}next=${'Ab1' * 10}', true),
      ('P2-R5-02 slash', '${search}q=$base64', false),
      ('P2-R5-02 escaped slash', '${search}q=${Uri.encodeQueryComponent(base64)}', false),
      ('P2-R5-02 plus', '${search}q=${base64.replaceFirst('/', '+')}', false),
      ('P2-R5-02 encoded plus', '${search}q=${base64.replaceFirst('/', '%2B')}', false),
      ('P2-R5-02 second field', '${search}q=$slug&next=$base64', false),
      ('P2-R5-02 encoded key', '$search%73ign=abc', false),
      ('P2-R5-02 template suffix', '${search}token={token}]', false),
      ('P2-R5-02 short hex', '${search}q=0123456789abcdef', true),
      ('P2-R5-02 padding', '${search}q=Gv3Sz2R87xZ4aQ0P91bhmU8x/Jk=', false),
      ('P2-R5-02 JWT', '${search}q=abcdefghij.klmnopqrst.uvwxyzABCD', false),
      ('P2-R5-02 Bearer', '${search}q=Bearer%20fixture', false),
      ('P2-R5-02 hex', '${search}q=${'0123456789abcdef' * 2}', false),
      for (final key in ['token', 'auth', 'cookie', 'session', 'sid', 'key',
          'secret', 'apikey', 'sign', 'sig', 'password']) ...[
        ('P2-R5-02 $key', '$search$key=abc', false),
        ('P2-R5-02 $key placeholder', '$search$key={token}', true),
      ],
    ];
    for (final (index, (name, extra, safe)) in cases.indexed) {
      final payload = {...k1.rule(), 'extra': extra};
      final doc = StreamRuleDocument(
        id: 'r', version: '1', name: 'r', enabled: true, payload: payload,
      );
      group(name, () {
        test('import', () {
          final entry = k1.imported(payload);
          expect(entry.compiled != null, safe);
          if (!safe) expect(entry.diagnostics.first.code, 'secret_field');
        });

        test('compile', () {
          final result = const StreamRuleCompiler().compile(doc);
          expect(result.compiled != null, safe);
          if (!safe) expect(result.diagnostics.first.code, 'secret_field');
        });

        test('projection', () {
          final item = collection.directItems.single.copyWith(ruleJson: jsonEncode(doc.toJson()));
          final aggregate = StreamSourceSnapshotAggregate.empty().copyWith(
            collection: collection.copyWith(directItems: [item]),
          );
          Map<String, Object?> project() => StreamSourceSnapshotCodec.encodeMap(aggregate);
          if (safe) {
            expect(project()['rules'], hasLength(1));
          } else {
            expect(project, throwsA(isA<StreamSourceCollectionException>().having(
              (e) => e.code, 'code', 'dangerous_rule',
            )));
          }
        });

        test('SQLite', () async {
          final scope = 'workspace:rt6-$index';
          final rules = {'rules': [{'document': doc.toJson()}]};
          Future<void> save() async {
            await db.saveStreamRuleSnapshot(StreamRuleSnapshot(
              snapshotId: 'rt6-$index', scopeKey: scope, ruleVersion: '1',
              digest: 'b' * 64, createdAt: DateTime.utc(2026), rules: rules,
            ));
          }
          if (safe) {
            await save();
            expect((await db.latestStreamRuleSnapshot(scope))!.rules, rules);
          } else {
            await expectLater(save(), throwsA(isA<StreamStorageRejected>().having(
              (e) => e.code, 'code', 'secret_field',
            )));
            expect(await db.latestStreamRuleSnapshot(scope), isNull);
          }
        });
      });
    }
  });
}
