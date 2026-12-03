import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:vela_core/vela_core.dart';

import '../app/app_version.dart';
import '../quality/windows_proxy_resolver.dart';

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
class HttpBangumiSearchClient implements BangumiSearchClient {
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
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) async {
    final keyword = cleanKeyword.trim();
    if (keyword.isEmpty) return const <BangumiSubjectCandidate>[];

    final client = await _ensureClient();
    final http.Response response;
    try {
      response = await client
          .post(
            searchUri,
            headers: const <String, String>{
              'User-Agent': userAgent,
              'Accept': 'application/json',
              'Content-Type': 'application/json',
            },
            body: jsonEncode(<String, Object?>{
              'keyword': keyword,
              'filter': <String, Object?>{
                'type': <int>[2], // 2 = Anime
              },
            }),
          )
          .timeout(timeout);
    } catch (_) {
      // Offline, DNS failure, TLS error, timeout: degrade silently.
      return const <BangumiSubjectCandidate>[];
    }
    if (response.statusCode != 200) return const <BangumiSubjectCandidate>[];

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes, allowMalformed: true));
    } catch (_) {
      return const <BangumiSubjectCandidate>[];
    }
    if (decoded is! Map<Object?, Object?>) {
      return const <BangumiSubjectCandidate>[];
    }
    final data = decoded['data'];
    if (data is! List<Object?>) return const <BangumiSubjectCandidate>[];

    final candidates = <BangumiSubjectCandidate>[];
    for (final entry in data) {
      final candidate = _parseCandidate(entry);
      if (candidate != null) candidates.add(candidate);
    }
    return candidates;
  }

  BangumiSubjectCandidate? _parseCandidate(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final id = (raw['id'] as num?)?.toInt();
    final name = raw['name'] as String?;
    if (id == null || id <= 0 || name == null) return null;
    final nameCn = (raw['name_cn'] as String?)?.trim() ?? '';
    final aliases = <String>{};
    void addAlias(Object? value) {
      if (value is! String) return;
      final alias = value.trim();
      if (alias.isNotEmpty) aliases.add(alias);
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
      type: (raw['type'] as num?)?.toInt() ?? 2,
      aliases: List<String>.unmodifiable(aliases),
      coverUrl: coverUrl,
    );
  }

  /// Releases the client owned by this adapter (no-op for injected clients).
  void close() {
    if (_ownsClient) _client?.close();
  }
}
