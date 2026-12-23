import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../quality/network_acceleration_policy.dart';
import '../quality/network_settings.dart';
import '../startup/session_events.dart';
import 'bangumi_search_client.dart';

typedef _Index = Map<String, (int, String)?>;

/// Preview only. The pinned public bangumi-data directory (CC BY 4.0) is
/// reduced in memory to unique TV titles. No file-derived strings leave Vela.
class BangumiPosterCatalog {
  BangumiPosterCatalog() : _fixtureDigest = null;

  @visibleForTesting
  BangumiPosterCatalog.fixture(String digest) : _fixtureDigest = digest;

  final String? _fixtureDigest;
  bool get _eligible => _fixtureDigest != null || HttpBangumiSearchClient.searchUnavailable;
  static const _digest = '9ef8475160005bff56011d514a86b7eee3729976857560a69cb9a030197ba242';
  static final _uri = Uri.https('cdn.jsdelivr.net', '/npm/bangumi-data@0.3.240/dist/data.json');
  static final _pending = <Completer<void>>{};
  static int _generation = 0;
  static int get generation => _generation;
  static bool _enabled = true;
  static bool get enabled => _enabled;
  static set enabled(bool value) {
    if (value == _enabled) return;
    _enabled = value;
    _generation++;
    for (final abort in _pending) {
      if (!abort.isCompleted) abort.complete();
    }
    _pending.clear();
  }

  static void track(Completer<void> abort) => _pending.add(abort);
  static void untrack(Completer<void> abort) => _pending.remove(abort);

  bool _closed = false;
  Future<_Index>? _loading;
  final _seen = <int, Future<String?>>{};
  DateTime? _retryAt;
  DateTime? _nextPage;
  final _owned = <Completer<void>>{};

  void close() {
    _closed = true;
    for (final abort in _owned) {
      if (!abort.isCompleted) abort.complete();
    }
    _seen.clear();
    _loading = null;
  }

  Future<String?> lookup(http.Client client, FilenameMediaClaims claims,
      {required bool recordEvents}) async {
    final network = VelaNetworkSettingsStore.instance;
    if (network.loading) await network.ensureLoaded();
    if (network.value.usesCustomBangumiBaseUrl) return null;
    final epoch = generation;
    bool stopped() => _closed || !enabled || epoch != generation || !_eligible;
    if (stopped() || (_retryAt?.isAfter(DateTime.now()) ?? false)) return null;
    final title = _key(claims.cleanSeriesTitle);
    if (title.length < 2 || title.length > 128 || claims.isSpecialOrExtra ||
        (claims.seasonNumber ?? 1) != (MediaTitleSanitizer.extractSeasonHint(title) ?? 1)) {
      return null;
    }
    final loading = _loading ??= _load(client, recordEvents);
    final index = await loading;
    if (index.isEmpty && identical(loading, _loading)) {
      _loading = null;
      // Allow the home shelf's next recovery pass to retry a cold index.
      if (!stopped()) _retryAt = DateTime.now().add(const Duration(seconds: 30));
    }
    final match = index[title];
    if (match == null || stopped()) return null;
    final (id, original) = match;
    final previous = _seen[id];
    if (previous != null) return _cover(await previous);
    if ((_nextPage?.isAfter(DateTime.now()) ?? false) || _seen.length >= 32 ||
        (_retryAt?.isAfter(DateTime.now()) ?? false)) {
      return null;
    }
    _nextPage = DateTime.now().add(const Duration(seconds: 2));
    final future = _page(client, id, original, recordEvents);
    _seen[id] = future;
    final result = await future;
    if (result == null || stopped()) {
      _seen.remove(id);
      if (!stopped()) _retryAt = DateTime.now().add(const Duration(minutes: 1));
      return null;
    }
    return _cover(result);
  }

  String? _cover(String? url) =>
      NetworkAccelerationPolicy(VelaNetworkSettingsStore.instance.value).cover(url);

  Future<_Index> _load(http.Client client, bool events) async {
    final bytes = await _read(client, _uri, 10 * 1024 * 1024, events);
    if (bytes == null) return {};
    try {
      final expected = _fixtureDigest ?? _digest;
      return await Isolate.run(() => _parse(bytes, expected));
    } catch (_) {
      return {};
    }
  }

  static String _key(String title) =>
      title.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

  static _Index _parse(Uint8List bytes, String expected) {
    if (sha256.convert(bytes).toString() != expected) return {};
    final data = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    final result = <String, (int, String)?>{};
    for (final item in (data['items'] as List<Object?>).whereType<Map<String, Object?>>()) {
      final name = item['title'];
      if (name is! String || name.isEmpty || item['sites'] is! List) continue;
      final ids = (item['sites'] as List<Object?>).whereType<Map<String, Object?>>()
          .where((s) => s['site'] == 'bangumi')
          .map((s) => int.tryParse(s['id'].toString())).nonNulls.toSet();
      final id = ids.length == 1 ? ids.single : 0;
      final translations = item['titleTranslate'];
      final aliases = <String>{name};
      if (translations is Map) {
        for (final lang in ['zh-Hans', 'zh-Hant', 'en']) {
          final titles = translations[lang];
          if (titles is List) aliases.addAll(titles.whereType<String>());
        }
      }
      for (final title in aliases) {
        final key = _key(title);
        if (key.isEmpty) continue;
        if (id <= 0 || item['type'] != 'tv' ||
            (result.containsKey(key) && result[key]?.$1 != id)) {
          result[key] = null;
        } else {
          result[key] = (id, name);
        }
      }
    }
    return result;
  }

  Future<String?> _page(http.Client client, int id, String name, bool events) async {
    final bytes = await _read(client, Uri.https('bangumi.tv', '/subject/$id'),
        1024 * 1024, events);
    if (bytes == null) return null;
    final html = utf8.decode(bytes, allowMalformed: true);
    if (!RegExp('href="/subject/$id"[^<>]{0,512}property="v:itemreviewed">'
        '${RegExp.escape(name)}</a>').hasMatch(html)) {
      return null;
    }
    final cover = RegExp('href="//lain[.]bgm[.]tv/(pic/cover/l/[a-f0-9]{2}/[a-f0-9]{2}/'
        '$id(?:_[A-Za-z0-9_-]+)?[.]jpg)"').firstMatch(html);
    return cover == null ? null : 'https://lain.bgm.tv/${cover[1]}';
  }

  Future<Uint8List?> _read(http.Client client, Uri uri, int limit, bool events) async {
    final stop = Completer<void>();
    track(stop);
    _owned.add(stop);
    final request = http.AbortableRequest('GET', uri, abortTrigger: stop.future)
      ..followRedirects = false
      ..headers['User-Agent'] = HttpBangumiSearchClient.userAgent;
    Future<Uint8List?> read() async {
      if (VelaNetworkSettingsStore.instance.value.usesCustomBangumiBaseUrl) return null;
      final response = await client.send(request);
      if (events) SessionEvents.network(NetworkStage.alternate, response.statusCode);
      if (response.statusCode != 200 || (response.contentLength ?? 0) > limit) {
        unawaited(response.stream.listen((_) {}).cancel());
        return null;
      }
      final data = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        if (stop.isCompleted || data.length + chunk.length > limit) return null;
        data.add(chunk);
      }
      return data.takeBytes();
    }

    try {
      // A cold directory fetch transfers more than a single subject page.
      return await read().timeout(Duration(seconds: uri == _uri ? 10 : 5));
    } catch (_) {
      if (events && !stop.isCompleted) SessionEvents.network(NetworkStage.alternate, 0);
      return null;
    } finally {
      untrack(stop);
      _owned.remove(stop);
      if (!stop.isCompleted) stop.complete();
    }
  }
}
