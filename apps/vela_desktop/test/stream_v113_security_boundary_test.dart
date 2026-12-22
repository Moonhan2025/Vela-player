import 'dart:io';
import 'package:vela_desktop/src/media/remote/auth/stream_media_lease.dart';
import 'stream_fix3_v112_test.dart' show getLocal;

import 'package:vela_desktop/src/media/webview_media_sniffer.dart';
import 'stream_session_binding_test.dart' show streamFixtures;
import 'stream_startup_speedup_s1_test.dart' show Sniffer;
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'stream_play_request_test.dart' hide main;
import 'stream_f1_v112_test.dart' show respond;
import 'dart:async';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';

import 'package:vela_desktop/src/media/stream_session_cookie_jar.dart';
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'stream_f1_v112_test.dart' show source;
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';

// Substitute only socket creation. Production URI policy, injected headers,
// redirect handling, HLS parsing and the local player lease all stay active.
class _LocalDial extends HttpOverrides {
  _LocalDial(this.port);
  final int port;
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _LocalWire(port,super.createHttpClient(context)..findProxy = (_) => 'DIRECT');
}

class _LocalWire extends Fake implements HttpClient {
  _LocalWire(this.port,this.client);
  final int port;
  final HttpClient client;
  @override
  Future<HttpClientRequest> openUrl(String method,Uri url) =>
      client.openUrl(method,Uri.http('127.0.0.1:$port',url.path));
  @override
  void close({bool force=false}) => client.close(force:force);
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.isSetter) return null;
    return super.noSuchMethod(invocation);
  }
}

Future<void> _exerciseMedia(List<StreamProbeSource> sources) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4,0);
  final calls = <String,(String?,String?)>{};
  final base = sources.first.rule.baseUri!;
  server.listen((r) async {
    final path = r.uri.path;
    calls[path] = (r.headers.value('cookie'),r.headers.value('user-agent'));
    final response = r.response;
    if (path.endsWith('.m3u8')) {
      response.headers.set('content-type','application/vnd.apple.mpegurl');
      response.write('#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nseg.ts\n#EXT-X-ENDLIST\n');
    } else if (path.endsWith('/start')) {
      final next = Uri.https('other.example.test',path.replaceFirst('/start','/jump'));
      await response.redirect(next);
      return;
    } else if (path.endsWith('/jump')) {
      await response.redirect(base.resolve(path.replaceFirst('/jump','/back')));
      return;
    } else {
      if (r.headers.value('range') != null) {
        response.statusCode = 206;
        response.headers.set('content-range','bytes 0-3/32');
      }
      response.headers.set('content-type','video/mp2t');
      response.contentLength = 4;
      response.add([71,1,2,3]);
    }
    await response.close();
  });
  try {
    await Future.wait(sources.map((source) async {
      final name = source.rule.document.name;
      final transport = StreamTransport(allowedHosts:const {},
          addressPolicy:source.addressPolicy,hostPolicy:StreamTransportHostPolicy.publicHttpsMediaOnly,
          minimumRequestInterval:Duration.zero,resolveHostForTesting:(_) async => [InternetAddress('11.12.13.14')]);
      Future<T> local<T>(Future<T> Function() operation) => HttpOverrides.runWithHttpOverrides(operation,_LocalDial(server.port));
      try {
        final lease = await local(()=>StreamMediaLease.start(transport:transport,
          sourceUri:base.resolve('/$name/stream.m3u8'),prefetchInitialSegments:false));
        try {
          final playlist = await getLocal(lease.manifestUri);
          final segment = Uri.parse(utf8.decode(playlist.body).split('\n').firstWhere((line)=>line.startsWith('http')));
          expect((await getLocal(segment)).body,[71,1,2,3]);
        } finally {
          await lease.release();
        }
        final response = await local(()=>transport.openRange(base.resolve('/$name/start'),start:0,end:3));
        expect(response.redirects,2);
        expect(await response.response!.body.expand((chunk)=>chunk).toList(),[71,1,2,3]);
        for (final target in ['stream.m3u8','seg.ts','start']) {
          expect(calls['/$name/$target'],('proof=$name','ua-$name'));
        }
        for (final target in ['jump','back']) {
          final headers = calls['/$name/$target']!;
          expect(headers.$1,isNull);
          expect(headers.$2,isNot(startsWith('ua-')));
        }
      } finally {
        transport.close();
      }
    }));
  } finally {
    await server.close(force:true);
  }
}

class _SentHeaders extends Fake implements HttpHeaders {
  final values = <String,String>{};
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    values[name] = value.toString();
  }
}

class _Hop extends Fake implements HttpClientRequest {
  @override
  final _SentHeaders headers = _SentHeaders();
}

class _Restricted extends Sniffer {
  final flags = <bool>[];
  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    flags.add(request.interactiveChallengeAllowed);
    return const WebViewSniffResult.error(errorCode:'challenge_detected');
  }
}

void main() {

  test('non-success HTTP keeps trusted challenge evidence and discards other headers', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4,0);
    addTearDown(()=>server.close(force:true));
    server.listen((r) async {
      r.response.statusCode = 503;
      r.response.headers.set('cf-mitigated','challenge');
      r.response.headers.set('set-cookie','proof=sensitive');
      r.response.headers.contentType = ContentType.html;
      r.response.write(r.uri.path == '/block' ? 'Error 1020' : 'unavailable');
      await r.response.close();
    });
    final transport = StreamTransport(allowedHosts:{'127.0.0.1'},
      addressPolicy:const StreamAddressPolicy.isolatedLoopbackForTesting(allowInsecureHttp:true));
    addTearDown(transport.close);
    for (final path in ['challenge','block']) {
      final result = await StreamTransportRuleHttpClient(transport).send(StreamRuleTransportRequest(
        method:'GET',uri:Uri.parse('http://127.0.0.1:${server.port}/$path'),
        stage:StreamRuleStageKind.play,format:StreamRuleRequestFormat.api,headers:const {}),
        cancellation:StreamRequestCancellation());
      expect(result.statusCode,503);
      expect(result.response,isNull);
      expect(result.blockCode,path=='block'?'site_blocked':'challenge_detected');
    }
  });
  test('automatic race remains silent after health filter leaves one browser', () async {
    final browser = _Restricted();
    final f = streamFixtures;
    final h = await f.start(sniffer:browser);
    addTearDown(h.close);
    final rules = [f.rule(name:'dead',host:'alpha'), f.rule(name:'live',host:'beta',webview:true)];
    StreamRuleRoute.restricted[rules.first.document.id] = 'unreachable';
    final result = await h.controller.openStreamPlay(f.intent(rules:rules));
    expect(result.opened,isFalse);
    expect(browser.flags,isNotEmpty);
    expect(browser.flags,everyElement(isFalse));
    expect(StreamRuleRoute.restricted[rules.last.document.id],'challenge_detected');
  });

  for (final stage in [StreamRuleStageKind.search,StreamRuleStageKind.chapter,StreamRuleStageKind.play]) {
    test('manual verification pauses the budget and resumes once at ${stage.name}', () async {
      final rule = source('verify');
      var attempts = 0;
      var verified = 0;
      final client = FakeRuleHttpClient((r) {
        if (r.stage == stage && attempts++ == 0) {
          return StreamRuleHttpResult.success(StreamRuleTransportResponse(
            statusCode:503,bodyText:'<script src="/cdn-cgi/challenge-platform/scripts/jsd/a.js"></script>',
            headers:const {'x-challenge':'true'},finalUri:r.uri));
        }
        return respond(r);
      });
      final result = await openStreamPlayRequest(StreamPlayRequest(
        lifecycle:StreamOpenLifecycle(),rules:[rule],manualRuleId:rule.document.id,
        work:fixtureWork(),episode:fixtureEpisode,httpClient:client,
        budgetConfig:const StreamOpenBudgetConfig(totalTimeout:Duration(milliseconds:350),
          queryTimeout:Duration(milliseconds:250),resolveTimeout:Duration(milliseconds:250)),
        addressPolicy:const StreamAddressPolicy.desktop().forRace([],interactive:true,verify:(route) async {
          verified++;
          await Future<void>.delayed(const Duration(milliseconds:400));
          return route.rule == rule;
        }),
        leaseFactory:FakeLeaseFactory().open,open:(h) async {await h.release(); return true;}));
      expect(verified,1);
      expect(attempts,2);
      expect(result.opened,isTrue);
    });
  }
  test('only a display list of credential terms is harmless', () {
    for (final field in ['name','description','author']) {
      const terms = 'Cookie Bearer password';
      expect(StreamRuleSafety.rejectionCode({field:terms}),isNull);
      for (final value in ['Bearer password','Cookie Bearer abc','Cookie Basic YQ==',
          'Cookie Bearer password Bearer secret123','Bearer%20abc','Bearer <token>',
          'eyJ123.ab.cd','-----BEGIN PRIVATE KEY-----']) {
        expect(StreamRuleSafety.rejectionCode({field:value}),'secret_field');
      }
      for (final key in ['headers','credentials','body']) {
        expect(StreamRuleSafety.rejectionCode({key:{field:terms}}),'secret_field');
      }
    }
  });

  test('same-origin race keeps per-rule route and session through media lease', () async {
    final previous = VelaNetworkSettingsStore.instance;
    final rules = [for (final name in ['north','south'])
      fixtureCompile(fixtureRulePayload(name:name,prefix:'/$name'))];
    final settings = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      persistToDisk:false, initial:VelaNetworkSettings(proxyMode:VelaProxyMode.custom,
        customProxyUrl:'http://proxy.invalid:8101',streamSourceRoutes:{
          rules.first.document.id:StreamSourceNetworkRoute.direct,
          rules.last.document.id:StreamSourceNetworkRoute.proxy,
        }));
    addTearDown(() {
      VelaNetworkSettingsStore.instance = previous;
      StreamRuleRoute.clear();
    });
    expect(rules.first.baseUri,rules.last.baseUri);
    for (final rule in rules) {
      final route = StreamRuleRoute(rule);
      final proxy = await route.resolve();
      final uri = rule.baseUri!;
      expect(StreamRuleRoute.jar.store(route.scope(proxy),verifiedUri:uri,cookies:[
        StreamSessionCookie(name:'proof',value:rule.document.name,domain:uri.host,
          path:'/',secure:true,httpOnly:true),
      ],userAgent:'ua-${rule.document.name}'),isTrue);
      route.verifiedWith(proxy);
    }
    final input = StreamEpisodeProbeInput(rules:rules,work:fixtureWork(),episode:fixtureEpisode);
    final sources = [for (final rule in rules) StreamProbeSource(input,rule)];
    for (final s in sources) { addTearDown(s.session.closeOwnedOnce); }
    final exits = await Future.wait(sources.map((s) async {
      final route = s.session.transport.ruleRoute!;
      final hop = _Hop();
      await route.inject(hop,s.rule.baseUri!,false);
      final name = s.rule.document.name;
      expect(hop.headers.values,{'Cookie':'proof=$name','User-Agent':'ua-$name'});
      return (await route.resolve()).isDirect;
    }));
    expect(exits,[true,false]);
    await _exerciseMedia(sources);
    final both = Completer<void>();
    final seen = <String>{};
    final media = <String,String>{};
    final leases = FakeLeaseFactory();
    final result = await openStreamPlayRequest(StreamPlayRequest(
      lifecycle:StreamOpenLifecycle(),rules:rules,work:fixtureWork(),episode:fixtureEpisode,
      httpClient:FakeRuleHttpClient((r) async {
        if (r.stage == StreamRuleStageKind.search) {
          seen.add(r.uri.path);
          if (seen.length == 2 && !both.isCompleted) both.complete();
          await both.future;
          if (r.uri.path.startsWith('/north')) return fixtureOk('<root/>');
        }
        return respond(r);
      }),
      leaseFactory:(grant,{required transport,required addressPolicy,required cancellation}) async {
        final route = addressPolicy.ruleRoute!;
        final hop = _Hop();
        await route.inject(hop,grant.mediaUri,false);
        if (identical(transport.ruleRoute,route) && !(await route.resolve()).isDirect) {
          media.addAll(hop.headers.values);
        }
        return leases.open(grant,transport:transport,addressPolicy:addressPolicy,cancellation:cancellation);
      },open:(handoff) async {await handoff.release(); return true;}));
    expect(result.opened,isTrue);
    expect(media,{'Cookie':'proof=south','User-Agent':'ua-south'});
    StreamRuleRoute.clear();
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      persistToDisk:false,initial:settings.value.copyWith(customProxyUrl:'bad'));
    final blocked = StreamRuleRoute(rules.last);
    expect((await blocked.route).hasError,isTrue);
    await expectLater(blocked.resolve(),throwsA(anything));
    final client = FakeRuleHttpClient(respond);
    final denied = await openStreamPlayRequest(StreamPlayRequest(
      lifecycle:StreamOpenLifecycle(),rules:[rules.last],work:fixtureWork(),episode:fixtureEpisode,
      httpClient:client,leaseFactory:leases.open,open:(_) async => true));
    expect(denied.opened,isFalse);
    expect(client.requests,isEmpty);
  });
  test('last hop strips session on A-B-A and late 403 cannot revoke newer verification', () async {
    final original = VelaNetworkSettingsStore.instance;
    final settings = VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      persistToDisk:false, initial:const VelaNetworkSettings(streamRuleProxyMode: StreamRuleProxyMode.direct));
    addTearDown(() {
      StreamRuleRoute.clear();
      VelaNetworkSettingsStore.instance = original;
    });
    final rule = source('alpha');
    final route = StreamRuleRoute(rule);
    final proxy = await route.resolve();
    final scope = route.scope(proxy);
    final uri = rule.baseUri!;
    void verify(String sentinel) {
      expect(StreamRuleRoute.jar.store(scope, verifiedUri:uri, cookies:[
        StreamSessionCookie(name:'pass',value:sentinel,domain:uri.host,path:'/',secure:true,httpOnly:true),
      ],userAgent:'verified-browser'),isTrue);
      route.verifiedWith(proxy);
    }
    verify('sentinel113');
    final first = _Hop();
    final observe = await route.inject(first,uri,false);
    expect(first.headers.values,{'Cookie':'pass=sentinel113','User-Agent':'verified-browser'});
    for (final url in [Uri.https('beta.example.invalid','/'),uri]) {
      final redirected = _Hop();
      await route.inject(redirected,url,true);
      expect(redirected.headers.values,isEmpty);
    }
    expect(jsonEncode(rule.document.toJson()),isNot(contains('sentinel113')));
    final root = await Directory.systemTemp.createTemp('vela-session-boundary-');
    addTearDown(() => root.delete(recursive:true));
    final data = VelaDataDir.resolve({'LOCALAPPDATA':root.path});
    final logs = <String>[];
    await runZoned(() async {
      final db = await SqliteLibraryRepository.open(data);
      try {
        final saved = await db.saveStreamRuleSnapshot(StreamRuleSnapshot(
          snapshotId:'test',scopeKey:'workspace:stream_rules',ruleVersion:'1',
          digest:route.digest,rules:rule.document.toJson(),createdAt:DateTime.utc(2026)));
        expect(saved.outcome,StreamRuleSnapshotSaveOutcome.added);
        final profile = File('${root.path}/test.vela-profile');
        final service = VelaProfileBackupService(directory:Directory(data.rootPath),repository:db);
        expect((await service.exportToFile(profile)).success,isTrue);
        expect(profile.lengthSync(),greaterThan(0));
        final diagnostics = StartupDiagnosticsSummary.compose(
          snapshot:const StartupEnvironmentSnapshot(status:StartupStatus.ready));
        expect(diagnostics,isNot(contains('sentinel113')));
        for (final file in root.listSync(recursive:true).whereType<File>()) {
          final raw = latin1.decode(await file.readAsBytes());
          expect(raw.contains('sentinel113'),isFalse,reason:file.uri.pathSegments.last);
          expect(raw.contains('verified-browser'),isFalse);
        }
      } finally {
        await db.close();
      }
    },zoneSpecification:ZoneSpecification(print:(_,_,_,line)=>logs.add(line)));
    expect(logs.join(),isNot(contains('sentinel113')));
    verify('replacement');
    observe(403,{},'');
    expect(route.verified,isTrue);
    (await route.inject(_Hop(),uri,false))(200,{'cf-mitigated':'challenge'},'');
    expect(route.verified,isFalse);
    verify('third');
    (await route.inject(_Hop(),uri,false))(403,{},'');
    expect(route.verified,isFalse);
    verify('fourth');
    await settings.update(settings.value.copyWith(streamSourceRoutes:{scope.ruleId:StreamSourceNetworkRoute.direct}));
    expect(route.verified,isFalse);
    await expectLater(route.resolve(),throwsA(anything));
  });
  test('POST preserves absent, empty and typed UTF8 entities', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final seen = <(String?, String)>[];
    server.listen((r) async {
      seen.add((r.headers.value('content-type'), await utf8.decoder.bind(r).join()));
      await r.response.close();
    });
    final transport = StreamTransport(allowedHosts: {'127.0.0.1'},
      addressPolicy: const StreamAddressPolicy.isolatedLoopbackForTesting(allowInsecureHttp: true));
    addTearDown(transport.close);
    final uri = Uri.parse('http://127.0.0.1:${server.port}/');
    for (final pair in <(String, String?)>[
      ('application/json','{}'), ('application/x-www-form-urlencoded','a=b'),
      ('text/plain; charset=utf-8',''), ('text/plain; charset=utf-8','番'),
      ('multipart/form-data; boundary=vela123','--vela123--\r\n'), ('',null),
    ]) {
      expect((await transport.postBody(uri: uri, body: pair.$2, contentType: pair.$1)).ok, isTrue);
      expect(seen.last, (pair.$2 == null ? null : pair.$1, pair.$2 ?? ''));
    }
    expect((await transport.postBody(uri: uri, body: 'x', contentType: 'multipart/form-data')).ok, isFalse);
    expect(seen, hasLength(6));
    final bridge = StreamTransportRuleHttpClient(transport);
    for (final method in ['GET','POST']) {
      final result = await bridge.send(StreamRuleTransportRequest(
        method:method,uri:uri,stage:StreamRuleStageKind.search,
        format:StreamRuleRequestFormat.api,headers:const {},body:method=='GET'?'ignored':null),
        cancellation:StreamRequestCancellation());
      expect(result.ok,isTrue);
      expect(seen.last,(null,''));
    }
    expect(seen,hasLength(8));
  });
}
