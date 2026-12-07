import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:vela_core/vela_core.dart';

import '../app/app_version.dart';
import '../quality/windows_proxy_resolver.dart';

typedef BangumiSubjectLookup = ({
  BangumiSubjectCandidate? subject,
  String? failureReason,
  bool invalid,
});

/// Thin HTTP adapter for the official Bangumi subject search API.
///
/// Reuse audit (AGENTS.md §7): `package:http` is already a dependency and the
/// injectable-client + `.timeout()` + silent-failure pattern mirrors
/// `ReleaseUpdateChecker` (`src/app/release_update_check.dart`). The
/// `DanmuApiSidecarClient` request chain targets local danmu_api sidecar
/// servers for danmaku binding and cannot be reused for official `api.bgm.tv`
/// title lookups.
///
/// Privacy: only the path-free `cleanKeyword` produced by
/// [BangumiTitleMatcher] / `MediaTitleSanitizer` is ever transmitted; this
/// adapter never inspects or concatenates local file paths.
class HttpBangumiSearchClient implements AbortableBangumiSearchClient {
  HttpBangumiSearchClient({
    http.Client? client,
    this.baseUrl = 'https://api.bgm.tv',
    this.timeout = const Duration(seconds: 5),
  })  : _client = client,
        _ownsClient = client == null;

  http.Client? _client;
  final bool _ownsClient;
  Future<http.Client>? _clientFuture;

  /// API root, overridable for tests.
  final String baseUrl;

  /// Hard upper bound for the single request (contract: <= 5s).
  final Duration timeout;

  /// Descriptive User-Agent as required by the Bangumi API usage policy.
  static const String userAgent =
      'VelaPlayer/$kAppVersion (https://github.com/Moonhan2025/Vela-player)';

  /// The exact endpoint queried; exposed so tests can assert the contract.
  Uri get searchUri => Uri.parse('$baseUrl/v0/search/subjects?limit=10');

  /// Lazily resolves the owned client once. On Windows the system proxy is
  /// honoured (fail-open to a plain client on any error or non-Windows).
  Future<http.Client> _ensureClient() {
    final existing = _client;
    if (existing != null) return Future<http.Client>.value(existing);
    return _clientFuture ??= _createClient();
  }

  Future<http.Client> _createClient() async {
    return _client = await createProxiedClient();
  }

  static Future<http.Client> createProxiedClient() async {
    if (!Platform.isWindows) return http.Client();
    try {
      final resolved = await WindowsProxyResolver().resolve();
      return IOClient(
        HttpClient()..findProxy = resolved.findProxyString,
      );
    } catch (_) {
      return http.Client();
    }
  }

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(
    String cleanKeyword, {
    Future<void>? abortTrigger,
  }) async {
    final keyword = cleanKeyword.trim();
    if (keyword.isEmpty) return const <BangumiSubjectCandidate>[];

    final request = http.AbortableRequest(
      'POST',
      searchUri,
      abortTrigger: abortTrigger,
    )
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode(<String, Object?>{
        'keyword': keyword,
        'filter': <String, Object?>{'type': <int>[2]},
      });
    final decoded = await _readResponse(request);
    final data = decoded.body?['data'];
    if (data is! List<Object?>) return const <BangumiSubjectCandidate>[];
    return [for (final entry in data) ?_parseCandidate(entry)];
  }

  /// Redirects are evidence of an obsolete binding. Never follow Location.
  Future<BangumiSubjectLookup> lookupAnimeSubject(
    int id, {
    Future<void>? abortTrigger,
  }) async {
    final request = http.AbortableRequest(
      'GET',
      Uri.parse('$baseUrl/v0/subjects/$id'),
      abortTrigger: abortTrigger,
    )..followRedirects = false;
    final response = await _readResponse(request);
    if (const {301, 302, 303, 307, 308}.contains(response.status)) {
      return (subject: null, failureReason: 'bangumi_subject_redirect', invalid: true);
    }
    if (response.status == 404 || response.status == 410) {
      return (subject: null, failureReason: 'bangumi_subject_missing', invalid: true);
    }
    final actualId = response.body?['id'];
    if (actualId is int && actualId != id) {
      return (subject: null, failureReason: 'bangumi_subject_id_mismatch', invalid: true);
    }
    final subject = _parseCandidate(response.body);
    return (
      subject: subject,
      failureReason: subject == null ? 'bangumi_subject_unavailable' : null,
      invalid: false,
    );
  }

  Future<({int status, Map<Object?, Object?>? body})> _readResponse(
    http.BaseRequest request,
  ) async {
    request.headers.addAll(const {
      'User-Agent': userAgent,
      'Accept': 'application/json',
    });
    try {
      final client = await _ensureClient();
      return await client.send(request).then((response) async {
        if (response.statusCode != 200) {
          unawaited(response.stream.listen((_) {}).cancel());
          return (status: response.statusCode, body: null);
        }
        final bytes = await response.stream.toBytes();
        final decoded = jsonDecode(utf8.decode(bytes));
        return (status: 200, body: decoded is Map<Object?, Object?> ? decoded : null);
      }).timeout(timeout);
    } catch (_) {
      return (status: 0, body: null);
    }
  }

  BangumiSubjectCandidate? _parseCandidate(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final id = raw['id'];
    final name = raw['name'];
    if (id is! int || id <= 0 || name is! String) return null;
    final nameCn = switch (raw['name_cn']) {
      final String value => value.trim(),
      _ => '',
    };
    final aliases = <String>{};
    void addAlias(Object? value) {
      if (value is! String) return;
      final alias = value.trim();
      if (alias.isEmpty) return;
      if (alias.contains('、') || alias.contains('；')) {
        for (final part in alias.split(RegExp(r'[、；]+'))) {
          final trimmedPart = part.trim();
          if (trimmedPart.isNotEmpty) aliases.add(trimmedPart);
        }
      } else {
        aliases.add(alias);
      }
    }

    final legacyAliases = raw['aliases'];
    if (legacyAliases is List<Object?>) {
      legacyAliases.forEach(addAlias);
    }
    final infobox = raw['infobox'];
    if (infobox is List<Object?>) {
      for (final field in infobox.whereType<Map<Object?, Object?>>()) {
        final key = field['key'];
        if (key is! String ||
            !const {'别名', '英文名', '中文名'}.contains(key.trim())) {
          continue;
        }
        final value = field['value'];
        if (value is List<Object?>) {
          for (final item in value.whereType<Map<Object?, Object?>>()) {
            addAlias(item['v']);
          }
        } else {
          addAlias(value);
        }
      }
    }
    final images = raw['images'];
    String? coverUrl;
    if (images is Map<Object?, Object?>) {
      for (final size in const ['common', 'medium', 'large', 'grid']) {
        coverUrl = MediaDisplayInfo.normalizeCoverUrl(images[size]);
        if (coverUrl != null) break;
      }
    }
    return BangumiSubjectCandidate(
      id: id,
      name: name,
      nameCn: nameCn,
      type: raw['type'] is int ? raw['type'] as int : 2,
      aliases: List<String>.unmodifiable(aliases),
      coverUrl: coverUrl,
    );
  }

  /// Releases the client owned by this adapter (no-op for injected clients).
  void close() {
    if (_ownsClient) _client?.close();
  }
}
