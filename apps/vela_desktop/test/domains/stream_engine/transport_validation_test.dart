import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_session_cookie_jar.dart';
import 'package:vela_desktop/src/media/stream_source_collection.dart';
import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/storage/stream_repository/validation.dart' show streamValidatedPayload;
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';

import '../../stream_f1_v112_test.dart' show respond, source;
import '../../stream_k1_v112_test.dart' as k1;
import '../../stream_play_request_test.dart' hide main;
import '../../stream_session_cookie_jar_v113_test.dart' show cookie;
import '../../stream_startup_speedup_s1_test.dart' show Sniffer;

// Redirect socket creation only. Keep production URI policy and session injection.
class _LocalDial extends HttpOverrides {
  _LocalDial(this.port);
  final int port;
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _LocalWire(port, super.createHttpClient(context)..findProxy = (_) => 'DIRECT');
}

class _LocalWire extends Fake implements HttpClient {
  _LocalWire(this.port, this.client);
  final int port;
  final HttpClient client;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      client.openUrl(method, Uri.http('127.0.0.1:$port', url.path));
  @override
  void close({bool force = false}) => client.close(force: force);
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.isSetter) return null;
    return super.noSuchMethod(invocation);
  }
}

class _Roads extends Sniffer {
  _Roads(this.errors);
  final List<(String, int?)> errors;
  int calls = 0;

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    final (code, depth) = errors[calls++];
    return WebViewSniffResult.error(errorCode: code, iframeDepth: depth);
  }
}

final class _FrameFailure implements StreamResolveFailureHint {
  const _FrameFailure();
  @override
  bool get timedOut => false;
  @override
  bool get leaseFailed => false;
  @override
  String get userHint => '嵌套页连接失败（已跟进 2 层嵌套页）';
}

void main() {
  group('transport validation round 3', () {
    tearDown(StreamRuleRoute.clear);
    final collection = importDirectSourceRule(StreamSourceCollectionSnapshot.empty(),
        ruleJson: jsonEncode(k1.rule()));
    test('P0-01 structured cookie rejected in non-template storage', () {
      streamValidatedPayload({'extra': {'name': 'theme', 'value': 'dark'}});
      expect(() => streamValidatedPayload({'extra': {
        'name': 'preference', 'value': 'fixture', 'maxAge': 120,
      }}), throwsA(isA<StreamStorageRejected>()));
    });

    for (final layer in ['import', 'compile', 'projection', 'SQLite']) {
      test('P0-01 $layer rejects prefixed and structured cookies only', () async {
        final root = await Directory.systemTemp.createTemp('vela-rule-');
        addTearDown(() => root.delete(recursive: true));
        final db = await SqliteLibraryRepository.open(VelaDataDir.resolve({'LOCALAPPDATA': root.path}));
        addTearDown(db.close);
        var index = 0;
        for (final extra in <Object?>[
          null, false,
          for (final name in ['__Host-SID', '__Secure-custom_abc', '__Host-Http-session',
              '__Http-SID', '__hOsT-anything', '__SECURE-token']) ...[
            {'name': name, 'value': 'fixture'},
            {name: 'fixture'},
            {'name': name, 'value': 'fixture', 'path': '/', 'secure': true},
          ],
          for (final key in ['path', 'domain', 'httpOnly', 'sameSite', 'secure', 'expires', 'maxAge'])
            {'name': 'preference', 'value': 'fixture', key: false},
          jsonEncode([{'name': 'preference', 'value': 'fixture', 'sameSite': 'Lax'}]),
          {'name': 'authToken', 'value': 'fixture'},
        ]) {
          final safe = extra == null || extra == false;
          final payload = {
            ...k1.rule({'url': '/p', 'urlPath': 'u', 'tokenPath': r'$.data.token'}),
            'auth': extra == null ? null : {'enabled': false},
            'headers': {'Accept': 'application/json'},
            'extra': safe ? {'name': 'theme', 'value': 'dark'} : extra,
          };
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
              final scope = 'workspace:case${index++}';
              StreamRuleSnapshot snapshot() => StreamRuleSnapshot(snapshotId: 'case$index', scopeKey: scope,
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
        }
      });
    }

    for (final mode in ['range', 'sequential', 'getRange', 'late', 'binary', 'fallback', 'big5', 'error', 'split']) {
      test('P0-04 GBK bytes 0-3 $mode', () async {
        final old = VelaNetworkSettingsStore.instance;
        VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false,
            initial: const VelaNetworkSettings(streamRuleProxyMode: StreamRuleProxyMode.direct));
        addTearDown(() {
          StreamRuleRoute.clear();
          VelaNetworkSettingsStore.instance = old;
        });
        final route = StreamRuleRoute(source('fixture'));
        final base = route.rule.baseUri!;
        final proxy = await route.resolve();
        final scope = route.scope(proxy);
        expect(StreamRuleRoute.jar.store(scope, verifiedUri: base, cookies: [
          StreamSessionCookie(name: 'pass', value: 'fixture', domain: base.host,
              path: '/', secure: true, httpOnly: true),
        ], userAgent: 'verified-browser'), isTrue);
        route.verifiedWith(proxy);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        final bytes = switch (mode) {
          // Evidence can end mid-character at the 64 KiB inspection boundary.
          'split' => [...List.filled(65525, 32), 199, 235, 205, 234, 179, 201, 209, 233, 214, 164, 199, 235],
          'binary' => [0, 255, 254, 0, 71, 1, 2, 3],
          'big5' => [189, 208, 167, 185, 166, 168, 197, 231, 195, 210], // 請完成驗證
          _ => [199, 235, 205, 234, 179, 201, 209, 233, 214, 164], // 请完成验证
        };
        int? replacement;
        server.listen((request) async {
          expect(request.headers.value('range'), 'bytes=0-3');
          expect(request.headers.value('cookie'), isNotNull);
          if (mode == 'late') {
            expect(StreamRuleRoute.jar.store(scope, verifiedUri: base,
                cookies: [StreamSessionCookie(name: 'pass', value: 'new', domain: base.host,
                    path: '/', secure: true, httpOnly: true)], userAgent: 'fixture'), isTrue);
            replacement = StreamRuleRoute.jar.versionFor(scope);
          }
          final response = request.response;
          if (mode == 'error') response.statusCode = 503;
          response.headers.set('content-type', switch (mode) {
            'binary' => 'video/mp4',
            'fallback' => 'text/plain',
            'big5' => 'text/plain; charset=Big5',
            _ => 'text/plain; charset=gbk',
          });
          response.contentLength = bytes.length;
          response.add(bytes);
          await response.close();
        });
        final transport = StreamTransport(allowedHosts: const {},
            addressPolicy: const StreamAddressPolicy.desktop().forRule(route),
            hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
            minimumRequestInterval: Duration.zero,
            resolveHostForTesting: (_) async => [InternetAddress('11.12.13.14')]);
        addTearDown(transport.close);
        Future<T> local<T>(Future<T> Function() run) =>
            HttpOverrides.runWithHttpOverrides(run, _LocalDial(server.port));

        final target = base.resolve('/check');
        if (mode == 'getRange') {
          final result = await local(() => transport.getRange(target, start: 0, end: 3));
          expect(result.blockCode, 'challenge_detected');
        } else {
          final result = await local(() => transport.openRange(target, start: 0, end: 3,
              allowSequential: mode != 'range' && mode != 'error'));
          if (mode == 'binary') {
            expect(await result.response!.body.expand((c) => c).toList(), bytes);
          } else {
            expect(result.blockCode, 'challenge_detected');
          }
        }
        if (mode == 'late') expect(StreamRuleRoute.jar.versionFor(scope), replacement);
        expect(StreamRuleRoute.jar.headersFor(scope, base).isNotEmpty, mode == 'late' || mode == 'binary');
      });
    }

    for (final (host, domain, valid) in [
      for (final label in 'ah bj cq fj gd gs gx gz ha hb he hi hk hl hn jl js jx ln mo nm nx qh sc sd sh sn sx tj tw xj xz yn zj ac com edu gov mil net org'.split(' '))
        ('www.$label.cn', '.$label.cn', false),
      ('www.sub.example.com', '.example.com', false), ('a.gd.cn', '.gd.cn', false),
      ('foo.github.io', '.github.io', false), ('a.co.uk', '.co.uk', false),
      ('www.tokyo.jp', '.tokyo.jp', false), ('www.workers.dev', '.workers.dev', false),
      ('www.bj.cn', '.other.bj.cn', false), ('sh.cn', 'sh.cn', false),
      ('sub.site.bj.cn', '.site.bj.cn', true), ('img.example.com', '.example.com', true),
      ('a.city.kawasaki.jp', '.city.kawasaki.jp', true), ('a.x.kawasaki.jp', '.x.kawasaki.jp', false),
    ]) {
      test('P1-07 $host $domain', () {
        final jar = StreamSessionCookieJar();
        final uri = Uri.https(host, '/play');
        final key = (ruleId: 'r', ruleRevision: 'a', origin: uri.origin, routeKey: 'x', networkRevision: 1);
        expect(jar.store(key, verifiedUri: uri, cookies: [cookie(domain)], userAgent: 'fixture'), valid);
        expect(jar.headersFor(key, uri).isNotEmpty, valid);
      });
    }

    Future<StreamOpenResult> run(_Roads browser, List<String?> codes) async {
      final rule = source('roads', web: true);
      return openStreamPlayRequest(StreamPlayRequest(
        rules: [rule], manualRuleId: rule.document.id,
        manualRoadIndex: browser.errors.length == 1 ? 0 : null,
        lifecycle: StreamOpenLifecycle(), work: fixtureWork(), episode: fixtureEpisode,
        onStartupTiming: (record) => codes.addAll([record.sniffCode, record.failureCode]),
        httpClient: FakeRuleHttpClient((r) => r.stage == StreamRuleStageKind.chapter
            ? fixtureOk(fixtureChapterBody()) : respond(r)),
        webViewSniffer: browser, leaseFactory: FakeLeaseFactory().open, open: (_) async => false,
      ));
    }

    const frame = ('webview_iframe_failed', 0), site = ('site_blocked', 2);
    for (final order in [[frame, site], [site, frame], [site], [frame]]) {
      test('P1-14 road pair $order', () async {
        final browser = _Roads(order);
        final codes = <String?>[];
        final result = await run(browser, codes);
        expect(browser.calls, order.length);
        final blocked = order.contains(site);
        final depth = blocked ? 2 : 0;
        for (final text in [result.failureHint, StreamSessionBinding.failureMessage(result)]) {
          expect(text, contains(blocked ? '站点拦截' : '嵌套页连接失败'));
          expect(text, contains('已跟进 $depth 层'));
        }
        expect(codes, List.filled(2, '${blocked ? site.$1 : frame.$1}:iframe:$depth'));
      });
    }

    for (final code in ['site_blocked:iframe:2', 'challenge_detected:iframe:1', 'webview_iframe_failed:iframe:0',
        'site_blocked:iframe:16', 'evil_code:iframe:1', 'site_blocked:iframe:-1',
        'site_blocked:iframe:999', 'site_blocked:iframe:2:extra', 'site_blocked:iframe:1:iframe:2']) {
      test('P2-NEW-01 startup $code', () async {
        final codes = <String?>[];
        await run(_Roads([(code, null)]), codes);
        const valid = {'site_blocked:iframe:2', 'challenge_detected:iframe:1',
            'webview_iframe_failed:iframe:0', 'site_blocked:iframe:16'};
        expect(codes, List.filled(2, valid.contains(code) ? code : 'unknown'));
      });
    }
  });

  group('transport validation round 4', () {
    tearDown(StreamRuleRoute.clear);
    final collection = importDirectSourceRule(StreamSourceCollectionSnapshot.empty(),
        ruleJson: jsonEncode(k1.rule()));
    const sentinel = 'V113_SENTINEL';
    const attributes = '; Path=/; Secure; HttpOnly';
    const safeValues = [
      'https://example.com/search?wd={keyword}&page=1',
      'ASP.NET_SessionId=', 'XSRF-TOKEN={token}', 'sid={token}', '__Host-SID=',
      'XSRF-TOKEN=%7Btoken%7D', 'sid=""; Path=/; HttpOnly',
      'theme=dark; Path=/', 'my_site_auth={token}; Path=/; Secure',
    ];
    for (final layer in ['import', 'compile', 'projection', 'SQLite']) {
      for (final extra in [
        ...safeValues,
        for (final key in ['ASP.NET_SessionId', 'XSRF-TOKEN', 'my_site_auth'])
          '$key=$sentinel$attributes',
        'ASP.NET_SessionId=$sentinel', 'theme=dark; XSRF-TOKEN=$sentinel',
        '__Host-user+id=$sentinel', 'other=1; __Secure-key~tag=$sentinel',
        'my_site_auth=$sentinel; Domain=example.com; HttpOnly',
        'Set-Cookie: custom=$sentinel; Max-Age=3600; SameSite=Lax',
        Uri.encodeComponent('ASP.NET_SessionId=$sentinel'),
        jsonEncode({'text': 'XSRF-TOKEN=$sentinel'}),
      ]) {
        test('P0-01 $layer assignment ${extra.replaceAll(sentinel, "value")}', () async {
          final safe = safeValues.contains(extra);
          final payload = {
            ...k1.rule({'url': '/p', 'urlPath': 'u', 'tokenPath': r'$.data.token'}),
            'auth': {'enabled': false},
            'headers': {'Accept': 'application/json'},
            'extra': extra,
          };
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

    test('P0-04 UTF-8 truncated tails and explicit malformed bytes', () {
      final prefix = utf8.encode('请完成验证');
      for (var n = 1; n <= 3; n++) {
        final bytes = Uint8List.fromList([...prefix, ...utf8.encode('🙂').take(n)]);
        expect(StreamFetchResponse.decodeText(bytes, null, partial: true), startsWith('请完成验证'));
      }
      final broken = Uint8List.fromList([0xff, ...prefix]);
      expect(StreamFetchResponse.decodeText(broken, 'text/plain; charset=utf-8', partial: true),
          endsWith('请完成验证'));
    });

    for (final charset in ['gbk', 'gb2312', 'gb18030', 'big5']) {
      test('P0-04 $charset partial final character', () {
        final big5 = charset == 'big5';
        final bytes = Uint8List.fromList(big5
            ? [189, 208, 167, 185, 166, 168, 197, 231, 195, 210, 189]
            : [199, 235, 205, 234, 179, 201, 209, 233, 214, 164, 199]);
        expect(StreamFetchResponse.decodeText(bytes, 'text/plain; charset=$charset', partial: true),
            startsWith(big5 ? '請完成驗證' : '请完成验证'));
      });
    }

    for (final type in ['text/plain; charset=utf-8', 'text/plain; charset=utf8', 'text/plain']) {
      test('P0-04 Range 0-3 UTF-8 65536 $type invalidates Jar', () async {
        final old = VelaNetworkSettingsStore.instance;
        VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false,
            initial: const VelaNetworkSettings(streamRuleProxyMode: StreamRuleProxyMode.direct));
        addTearDown(() {
          StreamRuleRoute.clear();
          VelaNetworkSettingsStore.instance = old;
        });
        final route = StreamRuleRoute(source('fixture'));
        final base = route.rule.baseUri!;
        final proxy = await route.resolve();
        final scope = route.scope(proxy);
        expect(StreamRuleRoute.jar.store(scope, verifiedUri: base, cookies: [
          StreamSessionCookie(name: 'pass', value: 'fixture', domain: base.host,
              path: '/', secure: true, httpOnly: true),
        ], userAgent: 'verified-browser'), isTrue);
        route.verifiedWith(proxy);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        final bytes = [...List.filled(65520, 32), ...utf8.encode('请完成验证请')];
        server.listen((request) async {
          expect(request.headers.value('range'), 'bytes=0-3');
          expect(request.headers.value('cookie'), isNotNull);
          final response = request.response;
          response.headers.set('content-type', type);
          response.contentLength = bytes.length;
          response.add(bytes);
          await response.close();
        });
        final transport = StreamTransport(allowedHosts: const {},
            addressPolicy: const StreamAddressPolicy.desktop().forRule(route),
            hostPolicy: StreamTransportHostPolicy.publicHttpsMediaOnly,
            minimumRequestInterval: Duration.zero,
            resolveHostForTesting: (_) async => [InternetAddress('11.12.13.14')]);
        addTearDown(transport.close);
        Future<T> local<T>(Future<T> Function() run) =>
            HttpOverrides.runWithHttpOverrides(run, _LocalDial(server.port));

        final target = base.resolve('/check');
        final result = await local(() => transport.openRange(target, start: 0, end: 3,
            allowSequential: true));
        expect(result.blockCode, 'challenge_detected');
        expect(StreamRuleRoute.jar.headersFor(scope, base), isEmpty);
      });
    }

    for (final (host, domain, valid) in [
      ('www.example.com.np', '.example.com.np', true), ('www.example.com.np', '.com.np', false),
      ('com.np', '.np', false), ('a.www.ck', '.www.ck', true), ('a.www.ck', '.ck', false),
      ('a.abc.ck', '.abc.ck', false), ('www.bj.cn', '.bj.cn', false),
      ('a.city.kawasaki.jp', '.city.kawasaki.jp', true), ('www.site.invalid', '.site.invalid', false),
    ]) {
      test('P2-NEW-02 $host $domain', () {
        final jar = StreamSessionCookieJar();
        final uri = Uri.https(host, '/play');
        final key = (ruleId: 'r', ruleRevision: 'a', origin: uri.origin, routeKey: 'x', networkRevision: 1);
        expect(jar.store(key, verifiedUri: uri, cookies: [cookie(domain)], userAgent: 'fixture'), valid);
        expect(jar.headersFor(key, uri).isNotEmpty, valid);
      });
    }

    Future<StreamOpenResult> run(_Roads browser, List<String?> codes) async {
      final rule = source('roads', web: true);
      return openStreamPlayRequest(StreamPlayRequest(
        rules: [rule], manualRuleId: rule.document.id,
        manualRoadIndex: browser.errors.length == 1 ? 0 : null,
        lifecycle: StreamOpenLifecycle(), work: fixtureWork(), episode: fixtureEpisode,
        onStartupTiming: (record) => codes.addAll([record.sniffCode, record.failureCode]),
        httpClient: FakeRuleHttpClient((r) => r.stage == StreamRuleStageKind.chapter
            ? fixtureOk(fixtureChapterBody()) : respond(r)),
        webViewSniffer: browser, leaseFactory: FakeLeaseFactory().open, open: (_) async => false,
      ));
    }

    const frame = ('webview_iframe_failed', 2), timeout = ('timeout', null);
    for (final order in [[frame, timeout], [timeout, frame]]) {
      test('P1-14 same source roads $order', () async {
        final browser = _Roads(order);
        final codes = <String?>[];
        final result = await run(browser, codes);
        expect(browser.calls, 2);
        expect(codes, ['webview_timeout', 'webview_timeout']);
        expect(result.shardFailures, {StreamOpenShardFailure.resolveTimeout});
        expect(StreamSessionBinding.failureMessage(result), isNot(contains('嵌套页')));
      });
    }

    for (final reverse in [false, true]) {
      test('P1-14 cross source bare timeout reverse=$reverse', () async {
        final items = [
          for (final id in ['a', 'b'])
            SourceItemRef(endpointId: 'ep-$id', providerItemId: 'item-$id',
                kind: MediaSourceKind.localFile, locator: '$id.mkv',
                seriesCanonicalId: 'orbit', episodeKey: 's01e02'),
        ];
        final result = await openStreamWithBudget(
          lifecycle: StreamOpenLifecycle(),
          config: const StreamOpenBudgetConfig(maxConcurrentResolves: 1,
              resolveTimeout: Duration(milliseconds: 40)),
          intent: StreamOpenIntent(episode: LogicalEpisodeKey('orbit', 's01e02'),
              candidates: items, selection: SourceSelectionPolicy(
                identity: IdentityResolutionEngine(const <IdentityOverride>[]))),
          callbacks: StreamOpenCallbacks(
            probe: (_, _) async => const StreamProbeResult.matched(),
            resolve: (item, control) async {
              if ((item.key == items.first.key) == reverse) {
                return Completer<StreamResolvedRequest>().future;
              }
              const error = _FrameFailure();
              control.recordRoadFailure((roadIndex: 0, code: 'webview_iframe_failed:iframe:2',
                  iframeDepth: 2, shard: StreamOpenShardFailure.resolveTransport, error: error));
              throw error;
            },
            open: (_, _, _) async => throw StateError('unexpected open'),
          ),
        );
        expect(result.shardFailures, {StreamOpenShardFailure.resolveTimeout, StreamOpenShardFailure.resolveTransport});
        expect(result.primaryFailure, StreamOpenShardFailure.resolveTimeout);
        expect(result.failureHint, isNull);
        expect(StreamSessionBinding.failureMessage(result), '在线播放准备超时（嗅探超时），请重试');
      });
    }
  });
}
