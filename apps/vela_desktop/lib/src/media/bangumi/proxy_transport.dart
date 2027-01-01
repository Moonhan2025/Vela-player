import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart';
import '../../quality/vela_http_client_factory.dart';
import '../../quality/network_acceleration_policy.dart';
import '../../quality/windows_proxy_resolver.dart';
import '../bangumi_data_fallback_client.dart';
import 'catalog_models.dart';

final class _DeadProxyFallbackClient extends http.BaseClient {
  _DeadProxyFallbackClient({required this.proxied, required this.createDirectClient});

  final http.Client proxied;
  final http.Client Function() createDirectClient;
  http.Client? _direct;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final settings = bangumiNetwork;
    if (settings.loading) await settings.ensureLoaded();
    final revision = settings.bangumiScopeRevision;
    final watcher = BangumiAbortWatcher(request is http.AbortableRequest ? request.abortTrigger : null);
    if (!settings.value.allowsBangumiUri(request.url)) throw http.RequestAbortedException(request.url);
    final clone = cloneBangumiRequest(request);
    try {
      return await proxied.send(request);
    } on http.RequestAbortedException {
      rethrow;
    } catch (e) {
      if (clone == null || (e is! SocketException && e is! http.ClientException)) rethrow;
      if (await watcher.settled() ||
          revision != settings.bangumiScopeRevision ||
          settings != bangumiNetwork ||
          !settings.value.allowsBangumiUri(clone.url)) {
        throw http.RequestAbortedException(clone.url);
      }
      return (_direct ??= createDirectClient()).send(clone);
    }
  }

  @override
  void close() {
    proxied.close();
    _direct?.close();
    _direct = null;
    super.close();
  }
}

/// Keeps a proxy-aware [http.Client] in sync with the Windows system proxy.
///
/// The proxy configuration is re-resolved after [ttl] so toggling a proxy
/// client or switching nodes recovers without restarting the app.
final class ProxyAwareHttpClientProvider {
  ProxyAwareHttpClientProvider({
    Future<ResolvedProxy> Function()? resolve,
    http.Client Function(ResolvedProxy proxy)? createClient,
    bool Function()? isWindows,
    DateTime Function()? clock,
    this.ttl = defaultTtl,
  }) : _resolve = resolve ?? (() => WindowsProxyResolver().resolveFromSettings()),
       _createClient = createClient ?? _defaultCreateClient,
       _isWindows = isWindows ?? (() => Platform.isWindows),
       _clock = clock ?? DateTime.now;

  static const String directSignature = 'DIRECT';
  static const Duration defaultTtl = Duration(seconds: 4);

  final Future<ResolvedProxy> Function() _resolve;
  final http.Client Function(ResolvedProxy proxy) _createClient;
  final bool Function() _isWindows;
  final DateTime Function() _clock;
  final Duration ttl;

  http.Client? _client;
  String? _signature;
  DateTime? _lastResolvedAt;
  int _lastSettingsRevision = -1;
  Future<http.Client>? _refreshing;

  bool get usesProxy {
    final signature = _signature;
    return signature != null && signature != directSignature;
  }

  @visibleForTesting
  static http.Client withDeadProxyFallback(http.Client proxy, http.Client Function() direct) =>
      _DeadProxyFallbackClient(proxied: proxy, createDirectClient: direct);

  static http.Client _defaultCreateDirectClient() {
    return IOClient(VelaHttpClientFactory.open(ResolvedProxy.direct));
  }

  static http.Client _defaultCreateClient(ResolvedProxy resolved) {
    final ioClient = IOClient(VelaHttpClientFactory.open(resolved));
    if (resolved.diagnosticMode == DiagnosticProxyMode.system && !resolved.isDirect && !resolved.hasError) {
      return _DeadProxyFallbackClient(proxied: ioClient, createDirectClient: _defaultCreateDirectClient);
    }
    return ioClient;
  }

  Future<http.Client> acquire() {
    final existing = _client;
    final last = _lastResolvedAt;
    final currentRevision = bangumiNetwork.bangumiScopeRevision;
    if (existing != null &&
        last != null &&
        _lastSettingsRevision == currentRevision &&
        _clock().difference(last) < ttl) {
      return Future<http.Client>.value(existing);
    }
    final mode = bangumiNetwork.value.proxyMode;
    if (!_isWindows() && mode == VelaProxyMode.direct) {
      if (existing != null && _signature == directSignature) {
        _lastSettingsRevision = currentRevision;
        _lastResolvedAt = _clock();
        return Future<http.Client>.value(existing);
      }
      final client = _defaultCreateDirectClient();
      _client = client;
      _signature = directSignature;
      _lastSettingsRevision = currentRevision;
      _lastResolvedAt = _clock();
      if (existing != null) {
        try {
          existing.close();
        } catch (_) {}
      }
      return Future<http.Client>.value(client);
    }
    final inFlight = _refreshing;
    if (inFlight != null) return inFlight;
    final future = _resolveAndSwap();
    _refreshing = future;
    return future.whenComplete(() {
      if (identical(_refreshing, future)) _refreshing = null;
    });
  }

  /// Forces an immediate proxy re-resolution; changed proxy settings swap in a
  /// fresh client and close the old one.
  Future<http.Client> refresh() {
    final inFlight = _refreshing;
    if (inFlight != null) return inFlight;
    final future = _resolveAndSwap();
    _refreshing = future;
    return future.whenComplete(() {
      if (identical(_refreshing, future)) _refreshing = null;
    });
  }

  Future<http.Client> _resolveAndSwap() async {
    final revisionAtStart = bangumiNetwork.bangumiScopeRevision;
    ResolvedProxy resolved;
    try {
      resolved = await _resolve();
    } catch (_) {
      resolved = ResolvedProxy.direct;
    }
    if (revisionAtStart != bangumiNetwork.bangumiScopeRevision) {
      return _resolveAndSwap();
    }
    var signature = resolved.hasError || resolved.isDirect
        ? directSignature
        : '${resolved.diagnosticMode.name}:${resolved.proxyUri}';
    final now = _clock();
    final old = _client;
    final oldSignature = _signature;
    if (old != null && oldSignature == signature) {
      _lastResolvedAt = now;
      _lastSettingsRevision = revisionAtStart;
      return old;
    }
    http.Client client;
    try {
      client = _createClient(resolved);
    } catch (_) {
      client = _defaultCreateDirectClient();
      signature = directSignature;
      if (old != null && oldSignature == signature) {
        _lastResolvedAt = now;
        _lastSettingsRevision = revisionAtStart;
        client.close();
        return old;
      }
    }
    _client = client;
    _signature = signature;
    _lastResolvedAt = now;
    _lastSettingsRevision = revisionAtStart;
    if (old != null) {
      try {
        old.close();
      } catch (_) {}
    }
    return client;
  }

  void close() {
    final client = _client;
    _client = null;
    _signature = null;
    _lastResolvedAt = null;
    _lastSettingsRevision = -1;
    _refreshing = null;
    if (client != null) {
      try {
        client.close();
      } catch (_) {}
    }
  }
}

// Always resolve the current store. Its instance can change between awaits.
VelaNetworkSettingsStore get bangumiNetwork => VelaNetworkSettingsStore.instance;
String? bangumiBackup(VelaNetworkSettingsStore settings) => NetworkAccelerationPolicy(settings.value).backup;

/// Resolves endpoint policy on each request and owns the selected proxy provider.
final class BangumiProxyTransport {
  BangumiProxyTransport({
    required http.Client? client,
    required this.explicitBaseUrl,
    required this.readBaseUrl,
    required this.isOfficial,
    required this.allowsUri,
    required this.requestTimeout,
    required this.parseCandidate,
    DateTime Function()? clock,
    ProxyAwareHttpClientProvider? proxyClientProvider,
  }) : _client = client,
       ownsClient = client == null,
       _clock = clock ?? DateTime.now,
       proxyProvider = client == null
           ? (proxyClientProvider ?? ProxyAwareHttpClientProvider(clock: clock))
           : null;

  final http.Client? _client;
  final String? explicitBaseUrl;
  final bool ownsClient;
  final DateTime Function() _clock;
  final ProxyAwareHttpClientProvider? proxyProvider;
  final String Function() readBaseUrl;
  final bool Function() isOfficial;
  final bool Function(Uri) allowsUri;
  final Duration Function() requestTimeout;
  final BangumiSubjectCandidate? Function(Object?) parseCandidate;

  String get baseUrl => readBaseUrl();
  bool get officialDefault => isOfficial();
  Duration get timeout => requestTimeout();
  DateTime Function() get clock => _clock;
  static const defaultRoot = VelaNetworkSettings.defaultBangumiBaseUrl;

  /// Descriptive User-Agent as required by the Bangumi API usage policy.
  static const String userAgent =
      'Moonhan2025/VelaPlayer/$kAppVersion (https://github.com/Moonhan2025/Vela-player)';

  // Use the public getters when checking a request so client overrides
  // and settings changes remain visible even during an in-flight retry.
  String get configuredBaseUrl =>
      explicitBaseUrl?.trim().replaceFirst(RegExp(r'/+$'), '') ??
      bangumiNetwork.value.effectiveBangumiBaseUrl;

  bool get usesOfficialRoot =>
      explicitBaseUrl == null &&
      !bangumiNetwork.value.usesCustomBangumiBaseUrl &&
      Uri.tryParse(baseUrl)?.origin == defaultRoot &&
      const ['', '/'].contains(Uri.parse(baseUrl).path);

  bool acceptsUri(Uri uri) {
    if (!bangumiNetwork.value.allowsBangumiUri(uri)) return false;
    if (officialDefault) return true;
    final root = Uri.tryParse(baseUrl);
    return root != null && VelaNetworkSettings.withinBangumiRoot(root, uri);
  }

  Future<BangumiConnectivityResult> testConnectivity({Duration? timeout}) async {
    final network = bangumiNetwork;
    if (network.loading) await network.ensureLoaded();
    if (network.corrupt) {
      return const BangumiConnectivityResult(ok: false, elapsedMs: 0, errorMessage: 'Bangumi 配置损坏，请重新设置');
    }
    final stop = Completer<void>();
    void cancel() {
      if (!stop.isCompleted) stop.complete();
    }

    network.bangumiChanges.addListener(cancel);
    try {
      return await Future.any([
        _probeConnectivity(stop, timeout),
        stop.future.then(
          (_) => const BangumiConnectivityResult(ok: false, elapsedMs: 0, errorMessage: '网络设置已变更'),
        ),
      ]);
    } finally {
      network.bangumiChanges.removeListener(cancel);
      cancel();
    }
  }

  Future<BangumiConnectivityResult> _probeConnectivity(Completer<void> stop, Duration? timeout) async {
    final watch = Stopwatch()..start();
    final baseLimit = timeout ?? this.timeout;
    final limit = timeout == null &&
            !officialDefault &&
            baseLimit >= const Duration(seconds: 3) &&
            baseLimit < const Duration(seconds: 12)
        ? const Duration(seconds: 12)
        : baseLimit;
    final labels = <String>[
      '日历',
      '当季新番',
      '分集接口',
      '封面',
      if (officialDefault) '分集接口(next)',
    ];
    final details = List.filled(labels.length, '', growable: true);
    final failures = <String>[];
    Uri? cover;
    int? status;
    void checkEnvelope(Object? data) {
      final code = jsonErrorEnvelopeStatus(data);
      if (code != null) {
        status ??= code;
        throw HttpException('HTTP $code');
      }
    }

    Future<void> probe(
      String label,
      http.Request request,
      void Function(http.Response) check, {
      bool allowImageMirror = false,
    }) async {
      final slot = labels.indexOf(label);
      final timer = Stopwatch()..start();
      request.followRedirects = false;
      request.headers['User-Agent'] = userAgent;
      try {
        final response = await ensureClient()
            .then((client) {
              final permitted = allowImageMirror
                  ? bangumiNetwork.value.allowsBangumiUri(request.url)
                  : allowsUri(request.url);
              if (stop.isCompleted || !permitted) throw const FormatException();
              return client.send(
                http.AbortableRequest(request.method, request.url, abortTrigger: stop.future)
                  ..followRedirects = false
                  ..headers.addAll(request.headers)
                  ..bodyBytes = request.bodyBytes,
              );
            })
            .then(http.Response.fromStream)
            .timeout(limit);
        if (response.statusCode != 200) {
          status ??= response.statusCode;
          throw HttpException('HTTP ${response.statusCode}');
        }
        check(response);
        details[slot] = '$label ✓ 200 · ${timer.elapsedMilliseconds} ms';
      } catch (error) {
        final reason = classifyBangumiProbeError(error);
        failures.add('$label $reason');
        details[slot] = '$label ✗ $reason · ${timer.elapsedMilliseconds} ms';
      }
    }

    void validate(Iterable<Object?> items) {
      final parsed = items.map(parseCandidate).whereType<BangumiSubjectCandidate>();
      if (parsed.isEmpty) throw const FormatException();
      for (final item in parsed) {
        final uri = Uri.tryParse(item.coverUrl ?? '');
        if (uri == null || uri.userInfo.isNotEmpty || uri.scheme != 'https') continue;
        final isOfficialImg = uri.port == 443 &&
            (uri.host == 'bgm.tv' || uri.host.endsWith('.bgm.tv'));
        if (isOfficialImg || bangumiNetwork.value.allowsBangumiUri(uri)) {
          cover ??= uri;
        }
      }
    }

    final tasks = <Future<void> Function()>[
      () => probe('日历', http.Request('GET', Uri.parse('$baseUrl/calendar')), (r) {
        final data = jsonDecode(utf8.decode(r.bodyBytes));
        checkEnvelope(data);
        if (data is! List ||
            !data.every(
              (d) => d is Map && d['weekday'] is Map && d['weekday']['id'] is int && d['items'] is List,
            )) {
          throw const FormatException();
        }
        validate(data.expand((d) => d['items'] as List));
      }),
      () => probe(
        '当季新番',
        http.Request('POST', Uri.parse('$baseUrl/v0/search/subjects?limit=20&offset=0'))
          ..headers['Content-Type'] = 'application/json'
          ..body = jsonEncode(seasonBody(_clock())),
        (r) {
          final data = jsonDecode(utf8.decode(r.bodyBytes));
          checkEnvelope(data);
          if (data is! Map || data['total'] is! int || data['data'] is! List) {
            throw const FormatException();
          }
          validate(data['data'] as List);
        },
      ),
      () => probe('分集接口', http.Request('GET', Uri.parse('$baseUrl/v0/episodes?subject_id=12&limit=1&offset=0')), (
        r,
      ) {
        final json = jsonDecode(utf8.decode(r.bodyBytes));
        checkEnvelope(json);
        if (json is! Map ||
            json['total'] is! int ||
            (json['total'] as int) <= 0 ||
            json['data'] is! List ||
            json['data'].length != 1 ||
            parseEpisodeEntry(json['data'][0], 0) == null ||
            json['data'][0]['subject_id'] != 12) {
          throw const FormatException();
        }
      }),
      if (officialDefault)
        () => probe(
          '分集接口(next)',
          http.Request('GET', Uri.parse('https://next.bgm.tv/p1/subjects/12/episodes?limit=1&offset=0')),
          (r) {
            final json = jsonDecode(utf8.decode(r.bodyBytes));
            checkEnvelope(json);
            if (json is! Map ||
                json['total'] is! int ||
                (json['total'] as int) <= 0 ||
                json['data'] is! List ||
                json['data'].length != 1 ||
                json['data'][0] is! Map ||
                json['data'][0]['subjectID'] != 12 ||
                parseEpisodeEntry({...json['data'][0] as Map, 'name_cn': json['data'][0]['nameCN']}, 0) == null) {
              throw const FormatException();
            }
          },
        ),
    ];
    var nextTask = 0;
    Future<void> worker() async {
      while (!stop.isCompleted && nextTask < tasks.length) {
        await tasks[nextTask++]();
      }
    }
    await Future.wait([worker(), worker()]);
    final settings = bangumiNetwork.value;
    final hasCustomImageMirror = settings.usesCustomBangumiBaseUrl &&
        settings.effectiveBangumiImageBaseUrl.isNotEmpty;
    Uri? probeCover;
    if ((officialDefault || hasCustomImageMirror) && cover != null) {
      final rewritten = NetworkAccelerationPolicy(settings).cover(cover!.toString());
      final candidate = rewritten == null ? null : Uri.tryParse(rewritten);
      if (candidate != null && (officialDefault || settings.allowsBangumiUri(candidate))) {
        probeCover = candidate;
      }
    }
    if (!officialDefault && !hasCustomImageMirror) {
      details[3] = '封面未检测（当前仅允许访问自定义源）';
    } else if (probeCover != null) {
      await probe('封面', http.Request('GET', probeCover), (r) {
        final ct = (r.headers['content-type'] ?? '').trim().toLowerCase();
        if (r.bodyBytes.isEmpty || !ct.startsWith('image/')) {
          throw const FormatException('非图片响应');
        }
      }, allowImageMirror: true);
    } else {
      details[3] = officialDefault ? '封面未检测（无官方图片地址）' : '封面未检测（自定义源未返回图片地址）';
    }
    details.add('离线放送表 · ${await BangumiDataFallbackClient.shared.localStatus()}');
    return BangumiConnectivityResult(
      ok: failures.isEmpty,
      elapsedMs: watch.elapsedMilliseconds,
      statusCode: status ?? (failures.isEmpty ? 200 : null),
      errorMessage: failures.isEmpty
          ? null
          : '${details[0].contains('✓') ? '部分接口异常，' : ''}${failures.join('，')}',
      details: details,
    );
  }

  /// Resolves the owned client; honours unified [VelaNetworkSettings] and
  /// periodically refreshes (fail-open to a plain client on any error).
  Future<http.Client> ensureClient() {
    final existing = _client;
    if (existing != null) return Future<http.Client>.value(existing);
    final provider = proxyProvider;
    if (provider != null) return provider.acquire();
    return Future<http.Client>.error(StateError('HttpBangumiSearchClient has no HTTP client'));
  }

  static Future<http.Client> createProxiedClient() async {
    return VelaHttpClientFactory.create(bangumi: true);
  }

  void close() {
    proxyProvider?.close();
    if (ownsClient) _client?.close();
  }
}

/// Detects HTTP 200 responses that masquerade as an API error envelope
/// (e.g. `{"code": 404, "error": "Not Found"}` or `{"status": 404}`).
int? jsonErrorEnvelopeStatus(Object? body) {
  if (body is! Map<Object?, Object?>) return null;
  final code = body['code'] ?? body['status'];
  if (code is! int || code < 400) return null;
  final isEnvelope = body.containsKey('error') ||
      body.containsKey('message') ||
      body.containsKey('title') ||
      body.containsKey('description') ||
      (!body.containsKey('data') && !body.containsKey('eps'));
  if (!isEnvelope) return null;
  return code < 600 ? code : 404;
}

/// Classifies probe transport errors without mislabeling TLS/SNI resets as TCP.
String classifyBangumiProbeError(Object error) {
  bool matchesTls(String s) =>
      s.contains('tls') ||
      s.contains('ssl') ||
      s.contains('sni') ||
      s.contains('handshake') ||
      s.contains('certificate');
  bool matchesDns(String s) =>
      s.contains('lookup') ||
      s.contains('no such host') ||
      s.contains('name or service not known') ||
      s.contains('getaddrinfo') ||
      s.contains('nodename nor servname');
  switch (error) {
    case TimeoutException():
      return 'Bangumi 服务响应超时';
    case HandshakeException():
    case TlsException():
      return 'TLS/SNI 握手失败或被阻断';
    case SocketException(:final message, :final osError):
      final lower = '$message ${osError?.message ?? ''}'.toLowerCase();
      if (matchesDns(lower)) return 'DNS 解析失败';
      if (matchesTls(lower) ||
          (lower.contains('reset') && lower.contains('peer') && (lower.contains('443') || lower.contains('connect')))) {
        return 'TLS/SNI 握手失败或被阻断';
      }
      return 'TCP 连接失败';
    case http.ClientException(:final message):
      final lower = message.toLowerCase();
      if (matchesDns(lower)) return 'DNS 解析失败';
      if (matchesTls(lower)) return 'TLS/SNI 握手失败或被阻断';
      return 'TCP 连接失败';
    case HttpException(:final message):
      return message;
    case FormatException(:final message):
      return message.isNotEmpty ? message : '数据解析失败或为空';
    case ProxyUnavailable():
      return '代理不可用';
    default:
      return matchesTls(error.toString().toLowerCase()) ? 'TLS/SNI 握手失败或被阻断' : '网络连接失败';
  }
}

http.BaseRequest? cloneBangumiRequest(http.BaseRequest request) {
  if (request is http.AbortableRequest) {
    return http.AbortableRequest(request.method, request.url, abortTrigger: request.abortTrigger)
      ..headers.addAll(request.headers)
      ..bodyBytes = request.bodyBytes
      ..followRedirects = request.followRedirects
      ..maxRedirects = request.maxRedirects
      ..persistentConnection = request.persistentConnection;
  }
  if (request is http.Request) {
    return http.Request(request.method, request.url)
      ..headers.addAll(request.headers)
      ..bodyBytes = request.bodyBytes
      ..followRedirects = request.followRedirects
      ..maxRedirects = request.maxRedirects
      ..persistentConnection = request.persistentConnection;
  }
  return null;
}

final class BangumiBudget {
  BangumiBudget({this.spacing = const Duration(milliseconds: 420)});
  final Duration spacing;
  Future<void> _turn = Future.value();
  DateTime _next = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _blocked = DateTime.fromMillisecondsSinceEpoch(0);
  int _active = 0;
  int _failures = 0;
  Completer<void>? _available;

  Future<bool> enter(Future<void>? abort) {
    final ready = Completer<bool>();
    var cancelled = false;
    abort?.then((_) => cancelled = true);
    _turn = _turn.then((_) async {
      while (!cancelled && _active >= (_failures >= 2 ? 1 : 2)) {
        await Future.any([(_available ??= Completer<void>()).future, ?abort]);
      }
      final delay = _next.difference(DateTime.now());
      if (!cancelled && delay > Duration.zero) {
        await Future.any([Future<void>.delayed(delay), ?abort]);
      }
      if (cancelled || DateTime.now().isBefore(_blocked)) {
        ready.complete(false);
        return;
      }
      _active++;
      _next = DateTime.now().add(spacing * (1 << _failures));
      ready.complete(true);
    });
    return ready.future;
  }

  bool get throttled => DateTime.now().isBefore(_blocked);

  static DateTime retryDeadline(String? value) {
    final now = DateTime.now();
    final raw = value?.trim() ?? '';
    final fallback = now.add(const Duration(seconds: 5));
    if (raw.isEmpty) return fallback;
    // Bound untrusted dates and integers before Duration arithmetic.
    const limit = Duration(days: 1);
    final seconds = int.tryParse(raw);
    if (seconds != null) {
      if (seconds < 0) return fallback;
      return now.add(Duration(seconds: seconds.clamp(0, limit.inSeconds)));
    }
    try {
      final date = HttpDate.parse(raw);
      final latest = now.add(limit);
      return date.isAfter(latest) ? latest : date;
    } on HttpException {
      return fallback;
    } on FormatException {
      return fallback;
    }
  }

  void throttle(String? value) {
    final until = retryDeadline(value);
    if (until.isAfter(_blocked)) _blocked = until;
  }

  void observe(int status) {
    if (status == 429 || status == 0 || status >= 500) {
      _failures = (_failures + 1).clamp(0, 3);
    } else if (status == 200 && _failures > 0) {
      _failures--;
    }
  }

  void leave() {
    _active--;
    _available?.complete();
    _available = null;
  }
}

final class BangumiAbortWatcher {
  BangumiAbortWatcher(Future<void>? trigger) : _trigger = trigger {
    trigger?.then((_) => _cancelled = true);
  }

  final Future<void>? _trigger;
  bool _cancelled = false;
  bool get cancelled => _cancelled;

  Future<bool> settled() async {
    if (_trigger == null) return false;
    if (_cancelled) return true;
    await Future<void>.microtask(() {});
    return _cancelled;
  }
}
