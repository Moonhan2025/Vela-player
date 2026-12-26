import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import '../quality/vela_http_client_factory.dart';
import 'bangumi/catalog_models.dart';
import 'bangumi/offline_catalog.dart';
import 'bangumi/subject_details.dart' show hasBangumiError;
import 'bangumi_series_graph.dart';

typedef BangumiExternalIds = ({int? malId, int? aniDbId});
typedef _Index = (
  Map<int, BangumiSubjectCandidate>,
  Map<int, BangumiExternalIds>,
  OfflineCatalog,
);
typedef _Stamp = (String, int, DateTime);

typedef BroadcastEntry = ({int weekday, BangumiSubjectCandidate subject});

/// bangumi-data (https://github.com/bangumi-data/bangumi-data).
/// Only metadata is projected. Site URLs and playback links are never read.
final class BangumiDataFallbackClient {
  BangumiDataFallbackClient({this.cache, this.download});
  static final shared = BangumiDataFallbackClient();
  final File? cache;
  final Future<Uint8List> Function()? download;
  static const _limit = 16 * 1024 * 1024;
  final _pending = <(int, int, int), Future<List<BroadcastEntry>>>{};
  final _updates = <(int, int, int), Future<List<BroadcastEntry>>>{};
  bool usingStale = false;
  String diagnostic = '未检测';
  File get _file =>
      cache ?? File(VelaDataDir.current().child('bangumi_data.json'));

  Future<_Index>? _index;
  _Stamp? _indexedFile;
  var _evidence = OfflineEvidence(1);
  final _changes = StreamController<void>.broadcast(sync: true);
  int _revision = 0;
  int get catalogRevision => _revision;
  Stream<void> get catalogChanges => _changes.stream;

  void _publishRevision([OfflineEvidence? evidence]) {
    _invalidateIndex(evidence);
    _revision++;
    _changes.add(null);
  }

  /// Replace the whole revision, including withdrawals. Never contacts a provider.
  void replaceOfflineEvidence({
    required int identityVersion,
    BangumiSeriesGraph? graph,
    Iterable<BangumiEpisodeCatalog> catalogs = const [],
  }) {
    final evidence = OfflineEvidence(
      identityVersion,
      graph: graph,
      catalogs: catalogs,
    );
    _publishRevision(evidence);
  }

  void _invalidateIndex([OfflineEvidence? replacement]) {
    // A file replacement may reuse IDs. Never transfer verified chapters
    // into another snapshot until its owner installs fresh evidence.
    _evidence = replacement ?? OfflineEvidence(_evidence.version);
    _indexedFile = null;
    _index = null;
  }

  Future<OfflineCatalog> offlineCatalog() async => (await _offlineIndex()).$3;

  Future<({
    OfflineCatalog catalog,
    Map<int, BangumiSubjectCandidate> subjects,
  })> offlineSnapshot() async {
    final snapshot = await _offlineIndex();
    return (catalog: snapshot.$3, subjects: snapshot.$1);
  }

  Future<Map<int, BangumiSubjectCandidate>> offlineSubjects() async =>
      (await _offlineIndex()).$1;

  Future<BangumiExternalIds?> offlineExternalIds(int subjectId) async =>
      (await _offlineIndex()).$2[subjectId];

  static Future<_Stamp?> _stamp(File file) async {
    final stat = await file.stat();
    if (stat.size <= 0 || stat.size > _limit) return null;
    return (file.path, stat.size, stat.modified);
  }

  Future<_Index> _offlineIndex() async {
    final evidence = _evidence;
    _Index empty() => (const {}, const {}, emptyCatalog(_evidence.version));
    Future<_Index>? pending;
    try {
      final file = _file;
      final stamp = await _stamp(file);
      if (evidence != _evidence) return empty();
      if (stamp == null) {
        _invalidateIndex();
        return empty();
      }
      if (stamp != _indexedFile) {
        if (_indexedFile != null) _invalidateIndex();
        _indexedFile = stamp;
        _index = _readIndex(file, _evidence);
      }
      pending = _index!;
      final result = await pending;
      if (stamp != await _stamp(file) || pending != _index) {
        if (pending == _index) _invalidateIndex();
        return empty();
      }
      return result;
    } on FileSystemException {
      if (pending == _index) _invalidateIndex();
      return empty();
    } on FormatException {
      return empty();
    }
  }

  static Future<_Index> _readIndex(File file, OfflineEvidence evidence) async {
    final bytes = await file.readAsBytes();
    if (bytes.length > _limit) throw const FormatException('oversize');
    return Isolate.run(() {
      final data = jsonDecode(utf8.decode(bytes));
      if (data is! Map || data['items'] is! List || hasBangumiError(data)) {
        throw const FormatException('Missing bangumi-data items');
      }
      final rows = <int, OfflineSubject>{};
      final conflicts = <int>{};
      final result = <int, BangumiSubjectCandidate>{};
      final external = <int, (Set<int>, Set<int>)>{};
      for (final item
          in (data['items'] as List).whereType<Map<String, Object?>>()) {
        final sites = item['sites'];
        if (sites is! List) continue;
        Set<int> ids(String key) {
          final values = <int>{};
          for (final site in sites.whereType<Map<Object?, Object?>>()) {
            if (site['site'] != key) continue;
            final raw = site['id'].toString();
            final id = int.tryParse(raw);
            if (id == null || id <= 0 || '$id' != raw) return {};
            values.add(id);
          }
          return values;
        }

        final id = ids('bangumi').singleOrNull;
        if (id == null || conflicts.contains(id)) continue;
        final translations = item['titleTranslate'];
        final names = <String>[
          if (translations is Map)
            for (final lang in ['zh-Hans', 'zh-Hant'])
              if (translations[lang] case final List<Object?> list)
                for (final name in list.whereType<String>())
                  if (name.trim().isNotEmpty) name.trim(),
        ];
        final original = item['title'];
        final title = original is String ? original.trim() : '';
        final aliases = <String>{
          if (title.isNotEmpty) title,
          ...names,
          if (translations is Map)
            for (final list in translations.values.whereType<List<Object?>>())
              ...list.whereType<String>(),
          if (item['aliases'] case final List<Object?> list)
            ...list.whereType<String>(),
        }..removeWhere((name) => name.trim().isEmpty);
        if (aliases.isEmpty) continue;
        final previous = rows[id];
        final label = TitleEvidence.parse(aliases.first);
        final feature = switch (item['type']) {
          'movie' => Feature.movie,
          'ova' => Feature.ova,
          'oad' => Feature.oad,
          'sp' => Feature.sp,
          'tv' || 'web' || null => label.feature,
          _ => Feature.extra,
        };
        final year = parseBangumiDate(item['begin'])?.year;
        if (label.conflict ||
            (previous != null &&
                (previous.year != year ||
                    previous.title != aliases.first ||
                    previous.feature != feature))) {
          conflicts.add(id);
          result.remove(id);
          external.remove(id);
          rows.remove(id);
          continue;
        }
        final pair = external.putIfAbsent(id, () => (<int>{}, <int>{}));
        pair.$1.addAll(ids('mal'));
        pair.$2.addAll(ids('anidb'));
        final old = result[id];
        result[id] = BangumiSubjectCandidate(
          id: id,
          name: title.isEmpty ? aliases.first : title,
          nameCn: old?.nameCn ?? names.firstOrNull ?? '',
          aliases: List.unmodifiable({
            ...?old?.aliases,
            ...names.skip(old == null ? 1 : 0),
          }),
          episodeCount: feature == Feature.movie ? 1 : null,
        );
        rows[id] = OfflineSubject(
          id: id,
          title: aliases.first,
          year: year,
          series: 'bgm:$id',
          season: label.season ?? 1,
          part: label.part,
          feature: feature,
          count: feature == Feature.movie ? 1 : null,
          aliases: {
            ...?previous?.aliases,
            ...aliases,
            if (label.base.isNotEmpty) label.base,
          },
        );
      }
      return (
        Map<int, BangumiSubjectCandidate>.unmodifiable(result),
        <int, BangumiExternalIds>{
          for (final e in external.entries)
            if (e.value.$1.length == 1 || e.value.$2.length == 1)
              e.key: (
                malId: e.value.$1.singleOrNull,
                aniDbId: e.value.$2.singleOrNull,
              ),
        },
        evidence.project(rows),
      );
    });
  }

  Future<List<BroadcastEntry>> load({DateTime? now}) {
    final network = VelaNetworkSettingsStore.instance;
    if (network.loading) return network.ensureLoaded().then((_) => load(now: now));
    final date = now ?? DateTime.now();
    final key = (
      VelaNetworkSettingsStore.instance.revision,
      date.year,
      (date.month - 1) ~/ 3,
    );
    return _pending.putIfAbsent(
      key,
      () => _load(date, key).whenComplete(() {
        _pending.remove(key);
      }),
    );
  }

  Future<List<BroadcastEntry>> _local(DateTime now) async {
    try {
      final size = await _file.length();
      if (size > 0 && size <= _limit) {
        return await _decode(await _file.readAsBytes(), now);
      }
    } catch (_) {
      // A corrupt cache can be replaced by a valid download.
    }
    return [];
  }

  Future<String> localStatus() async {
    final now = DateTime.now();
    if ((await _local(now)).isEmpty) return '无可用本地缓存';
    return await _fresh(now) ? '本地缓存可用' : '本地缓存已过期，可离线使用';
  }

  Future<bool> _fresh(DateTime now) async {
    final age = now.difference((await _file.stat()).modified);
    return !age.isNegative && age < const Duration(hours: 12);
  }

  Future<List<BroadcastEntry>> _load(DateTime now, (int, int, int) key) async {
    final rows = await _local(now);
    final fresh = rows.isNotEmpty && await _fresh(now);
    if (key.$1 != VelaNetworkSettingsStore.instance.revision) return [];
    usingStale = rows.isNotEmpty && !fresh;
    if (fresh) {
      diagnostic = '本地缓存可用';
      return rows;
    }
    if (VelaNetworkSettingsStore.instance.value.usesCustomBangumiBaseUrl) return rows;
    final update = _updates.putIfAbsent(
      key,
      () => _update(now, key.$1).whenComplete(() {
        _updates.remove(key);
      }),
    );
    if (rows.isEmpty) return update;
    diagnostic = '使用过期放送表，后台更新中';
    return rows;
  }

  Future<List<BroadcastEntry>> _update(DateTime now, int revision) async {
    bool current() => revision == VelaNetworkSettingsStore.instance.revision;
    try {
      final bytes = await (download ?? _fetch)();
      if (!current()) return [];
      if (bytes.length > _limit) throw const FormatException('oversize');
      final entries = await _decode(bytes, now);
      if (!current()) return [];
      if (entries.isEmpty) {
        diagnostic = '当季筛选为空';
        return [];
      }
      try {
        final file = _file;
        await file.parent.create(recursive: true);
        final temp = File(
          '${file.path}.$revision.${now.year}.${now.month}.tmp',
        );
        await temp.writeAsBytes(bytes, flush: true);
        if (!current()) {
          await temp.delete();
          return [];
        }
        temp.renameSync(file.path);
        _publishRevision();
      } on FileSystemException {
        // Read-only profiles can still use the downloaded schedule.
      }
      if (current()) diagnostic = '放送表下载成功';
      return entries;
    } catch (error) {
      if (current()) {
        diagnostic = switch (error) {
          TimeoutException() => '下载超时',
          HttpException(:final message) => message,
          FormatException() => '放送表解析失败',
          _ => '放送表下载失败',
        };
      }
      return [];
    }
  }

  static Future<Uint8List> _fetch() async {
    final client = VelaHttpClientFactory.create();
    final settings = VelaNetworkSettingsStore.instance.listenable;
    settings.addListener(client.close);
    try {
      return await _read(client).timeout(const Duration(seconds: 10));
    } finally {
      settings.removeListener(client.close);
      client.close();
    }
  }

  static Future<Uint8List> _read(http.Client client) async {
    final request = http.Request(
      'GET',
      Uri.parse('https://cdn.jsdelivr.net/npm/bangumi-data@0.3/dist/data.json'),
    )..followRedirects = false;
    if (VelaNetworkSettingsStore.instance.value.usesCustomBangumiBaseUrl) throw const FormatException();
    final response = await client.send(request);
    if (response.statusCode != 200) {
      throw HttpException('HTTP ${response.statusCode}');
    }
    if ((response.contentLength ?? 0) > _limit) {
      throw const FormatException();
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > _limit) throw const FormatException();
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }

  static Future<List<BroadcastEntry>> _decode(Uint8List bytes, DateTime now) =>
      Isolate.run(() {
        final data = jsonDecode(utf8.decode(bytes));
        if (data is! Map || data['items'] is! List || hasBangumiError(data)) {
          throw const FormatException();
        }
        return parse(data, now);
      });

  static List<BroadcastEntry> parse(Object? data, DateTime now) {
    final rows = <BroadcastEntry>[];
    if (data is! Map || data['items'] is! List) return rows;
    final seen = <int>{};
    for (final item
        in (data['items'] as List).whereType<Map<String, Object?>>()) {
      if (!const {'tv', 'web'}.contains(item['type'])) continue;
      final title = item['title'];
      final begin = DateTime.tryParse(item['begin'].toString())?.toLocal();
      if (title is! String ||
          title.trim().isEmpty ||
          begin == null ||
          begin.year != now.year ||
          (begin.month - 1) ~/ 3 != (now.month - 1) ~/ 3) {
        continue;
      }
      final translations = item['titleTranslate'];
      final names = <String>[
        if (translations is Map)
          for (final lang in ['zh-Hans', 'zh-Hant'])
            if (translations[lang] case final List<Object?> values)
              ...values
                  .whereType<String>()
                  .map((e) => e.trim())
                  .where((e) => e.isNotEmpty),
      ];
      final sites = item['sites'];
      final site = sites is List
          ? sites
                .whereType<Map<String, Object?>>()
                .where((s) => s['site'] == 'bangumi')
                .firstOrNull
          : null;
      final id = int.tryParse(site?['id'].toString() ?? '') ?? 0;
      if (id > 0 && !seen.add(id)) continue;
      final broadcast = item['broadcast'].toString().split('/');
      final day = broadcast.length == 3
          ? DateTime.tryParse(broadcast[1])?.toLocal()
          : null;
      rows.add((
        weekday: (day ?? begin).weekday,
        subject: BangumiSubjectCandidate(
          id: id > 0 ? id : 0,
          name: title.trim(),
          nameCn: names.firstOrNull ?? '',
          aliases: List.unmodifiable(names.skip(1)),
        ),
      ));
    }
    return rows;
  }
}
