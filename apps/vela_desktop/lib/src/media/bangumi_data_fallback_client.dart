import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import '../quality/vela_http_client_factory.dart';
import 'bangumi/broadcast_snapshot.dart';
import 'bangumi/catalog_models.dart';
import 'bangumi/offline_catalog.dart';
import 'bangumi/proxy_transport.dart' show BangumiBudget;
import 'bangumi/subject_details.dart' show hasBangumiError;
import 'bangumi_series_graph.dart';

typedef BangumiExternalIds = ({int? malId, int? aniDbId});
typedef _Index = (
  Map<int, BangumiSubjectCandidate>,
  Map<int, BangumiExternalIds>,
  OfflineCatalog,
  Set<int>, // Published weekly schedule, not an episode assertion.
  DateTime?, // Last successfully decoded local download.
);
typedef _Stamp = (String, int, DateTime);

final class _ScheduleLimit extends HttpException {
  const _ScheduleLimit(this.retryAfter) : super('HTTP 429');
  final String? retryAfter;
}

typedef BroadcastEntry = ({int weekday, BangumiSubjectCandidate subject});

/// bangumi-data (https://github.com/bangumi-data/bangumi-data).
/// Only metadata is projected. Site URLs and playback links are never read.
final class BangumiDataFallbackClient {
  BangumiDataFallbackClient({this.cache, this.download, bool? bundled})
      : bundled = bundled ?? (cache == null && download == null);
  static final shared = BangumiDataFallbackClient();
  final bool bundled;
  final File? cache;
  final Future<Uint8List> Function()? download;
  static const _limit = 16 * 1024 * 1024;
  static final _owners = <String, Object>{};
  static int _tempId = 0;
  DateTime? _retryAt;
  final _pending = <(String, int, int, int),
    ({Set<Object> readers, Future<List<BroadcastEntry>> result})>{};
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

  /// A single generation for the index, local results and schedule.
  Future<({
    OfflineCatalog catalog,
    Map<int, BangumiSubjectCandidate> subjects,
    Set<int> weekly,
    DateTime? cachedAt,
  })> localSchedule() async {
    final data = await _offlineIndex();
    return (catalog: data.$3, subjects: data.$1, weekly: data.$4, cachedAt: data.$5);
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
    _Index empty() => (const {}, const {}, emptyCatalog(_evidence.version), const {}, null);
    final network = VelaNetworkSettingsStore.instance;
    if (bundled && network.loading) await network.ensureLoaded();
    final revision = network.bangumiScopeRevision;
    bool retired() => bundled && (!identical(network, VelaNetworkSettingsStore.instance) ||
        network.value.usesCustomBangumiBaseUrl || network.bangumiScopeRevision != revision);
    if (retired()) return empty();
    final evidence = _evidence;
    Future<_Index>? pending;
    try {
      final file = _file;
      final stamp = await _stamp(file);
      if (retired() || evidence != _evidence) return empty();
      if (_index == null || stamp != _indexedFile) {
        if (_index != null) _invalidateIndex();
        _indexedFile = stamp;
        _index = _readIndex(file, stamp?.$3, _evidence, bundled);
      }
      pending = _index!;
      final result = await pending;
      if (stamp != await _stamp(file) || pending != _index || _file.path != file.path) {
        if (pending == _index) _invalidateIndex();
        return empty();
      }
      return retired() ? empty() : result;
    } on FileSystemException {
      if (pending == _index) _invalidateIndex();
      return bundled && !retired() && pending == null
          ? _readIndex(_file, null, OfflineEvidence(_evidence.version), true)
          : empty();
    }
  }

  static Future<_Index> _readIndex(
    File file, DateTime? cachedAt, OfflineEvidence evidence, bool bundled,
  ) async {
    Uint8List? bytes;
    if (cachedAt != null) {
      try {
        bytes = await file.readAsBytes();
      } on FileSystemException {
        // A missing or unreadable cache must not hide the packaged data.
      }
    }
    final payload = bytes;
    return Isolate.run(() {
      List<Object?> items = const [];
      if (payload != null && payload.length <= _limit) {
        try {
          final data = jsonDecode(utf8.decode(payload));
          if (data is Map && data['items'] is List && !hasBangumiError(data)) {
            items = data['items'] as List<Object?>;
          }
        } on FormatException {
          // Never mix partial JSON with a known-good snapshot.
        }
      }
      final weekly = <int>{};
      final rows = <int, OfflineSubject>{};
      final conflicts = <int>{};
      final result = <int, BangumiSubjectCandidate>{};
      final external = <int, (Set<int>, Set<int>)>{};
      final packaged = {if (bundled) for (final row in broadcastSnapshot) row.$1: row};
      for (final item in items.whereType<Map<String, Object?>>()) {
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
        final begin = _date(item['begin']);
        // Identity uses the source's civil year even when a broadcast falls
        // on a different local day at a time-zone boundary.
        final year = parseBangumiDate(item['begin'])?.year;
        if (bundled && (begin == null || title.isEmpty)) continue;
        if (packaged.containsKey(id) &&
            (begin == null || cachedAt == null || cachedAt.isBefore(broadcastDate) ||
             title != packaged[id]!.$4 || item['type'] != packaged[id]!.$3)) {
          continue;
        }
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
        if (packaged[id] case final seed?) {
          names.addAll(seed.$5.where((name) => !names.contains(name)));
          aliases.addAll(seed.$5);
        }
        final pair = external.putIfAbsent(id, () => (<int>{}, <int>{}));
        pair.$1.addAll(ids('mal'));
        pair.$2.addAll(ids('anidb'));
        final old = result[id];
        if (begin != null && item['broadcast'] == 'R/${item['begin']}/P7D') {
          weekly.add(id);
        }
        result[id] = withSearchMetadata(BangumiSubjectCandidate(
          id: id,
          name: title.isEmpty ? aliases.first : title,
          nameCn: old?.nameCn ?? names.firstOrNull ?? '',
          aliases: List.unmodifiable({
            ...?old?.aliases,
            ...names.skip(old == null ? 1 : 0),
          }),
          episodeCount: feature == Feature.movie ? 1 : null,
        ), const {}, begin, platform: item['type'] is String ? item['type'] as String : null,
            endDate: _date(item['end']));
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
      final stamp = result.isEmpty ? null : cachedAt;
      for (final (id, first, type, title, aliases) in packaged.values) {
        if (rows.containsKey(id)) continue;
        final date = _date(first)!;
        final labels = [title, ...aliases].map(TitleEvidence.parse);
        final seasons = labels.map((e) => e.season).whereType<int>().toSet();
        rows[id] = OfflineSubject(
          id: id, series: 'bgm:$id', title: title, year: parseBangumiDate(first)!.year,
          aliases: aliases, season: seasons.singleOrNull ?? 1,
          part: labels.first.part,
        );
        result[id] = withSearchMetadata(
          BangumiSubjectCandidate(
            id: id, name: title, nameCn: aliases.first,
            aliases: List.unmodifiable(aliases.skip(1)),
          ),
          const {}, date, platform: type,
        );
        weekly.add(id);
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
        Set<int>.unmodifiable(weekly),
        stamp,
      );
    });
  }

  static DateTime? _date(Object? value) {
    if (parseBangumiDate(value) == null) return null;
    final local = DateTime.tryParse(value as String)?.toLocal();
    return local == null ? null : DateTime.utc(local.year, local.month, local.day);
  }

  /// Only the most recent flight for this physical destination can publish.
  /// Shared readers of the same quarter may cancel independently.
  Future<List<BroadcastEntry>> load({DateTime? now, Future<void>? abortTrigger}) async {
    final network = VelaNetworkSettingsStore.instance;
    var aborted = false;
    final reader = Object();
    Set<Object>? readers;
    abortTrigger?.then((_) {
      aborted = true;
      readers?.remove(reader);
    });
    if (network.loading) await network.ensureLoaded();
    if (aborted) return [];
    final date = now ?? DateTime.now();
    final path = p.canonicalize(_file.path);
    final key = (path, network.revision, date.year, (date.month - 1) ~/ 3);
    final previous = _pending[key];
    if (previous != null && identical(_owners[path], previous.readers) &&
        previous.readers.isNotEmpty) {
      readers = previous.readers..add(reader);
      final rows = await previous.result;
      return aborted ? [] : rows;
    }
    final active = readers = <Object>{reader};
    _owners[path] = active;
    bool current() => active.isNotEmpty && identical(_owners[path], active) &&
        identical(network, VelaNetworkSettingsStore.instance) &&
        network.revision == key.$2 && p.canonicalize(_file.path) == path;
    final first = Completer<List<BroadcastEntry>>();
    _pending[key] = (readers: active, result: first.future);
    unawaited(_load(date, current, first).whenComplete(() {
      if (identical(_owners[path], active)) _owners.remove(path);
      if (identical(_pending[key]?.readers, active)) _pending.remove(key);
      if (!first.isCompleted) first.complete([]);
    }));
    final rows = await first.future;
    return aborted ? [] : rows;
  }

  Future<List<BroadcastEntry>> _local(DateTime now) async {
    try {
      final size = await _file.length();
      if (size > 0 && size <= _limit) {
        return await _decode(await _file.readAsBytes(), now);
      }
    } on FileSystemException {
      // Missing or unreadable cache.
    } on FormatException {
      // A corrupt cache can be replaced by a valid download.
    }
    return [];
  }

  Future<String> localStatus() async {
    final now = DateTime.now();
    final rows = await _local(now);
    final state = rows.isEmpty ? '无可用本地缓存'
        : await _fresh(now) ? '本地缓存可用' : '本地缓存已过期，可离线使用';
    if (!bundled) return state;
    return '随包资料 · $broadcastCredit 节选 · 2026-12-25 · 2026 秋至 2027 冬'
        ' · $state · 最近更新：$diagnostic';
  }

  Future<bool> _fresh(DateTime now) async {
    final age = now.difference((await _file.stat()).modified);
    return !age.isNegative && age < const Duration(hours: 12);
  }

  Future<void> _load(DateTime now, bool Function() current,
      Completer<List<BroadcastEntry>> first) async {
    try {
      final local = await _local(now);
      final fresh = local.isNotEmpty && await _fresh(now);
      if (!current()) return;
      final rows = bundled ? await _season(now) : local;
      if (!current()) return;
      usingStale = rows.isNotEmpty && !fresh;
      final network = VelaNetworkSettingsStore.instance;
      if (fresh || !network.canRequestBangumi || network.value.usesCustomBangumiBaseUrl) {
        if (fresh) diagnostic = '本地缓存可用';
        first.complete(rows);
        return;
      }
      if (rows.isNotEmpty) first.complete(rows);
      final retryAt = _retryAt;
      if (retryAt != null && DateTime.now().isBefore(retryAt)) {
        diagnostic = 'HTTP 429 · 放送表限流中，请稍后重试';
        return;
      }
      final bytes = await (download ?? _fetch)().timeout(const Duration(seconds: 10));
      if (!current()) return;
      if (bytes.length > _limit) throw const FormatException('oversize');
      final entries = await _decode(bytes, now, validate: true);
      if (!current()) return;
      if (entries.isEmpty || (bundled && !entries.any((e) => e.subject.id > 0))) {
        diagnostic = '当季筛选为空';
        return;
      }
      final file = _file;
      await file.parent.create(recursive: true);
      if (!current()) return;
      final temp = File('${file.path}.$pid.${_tempId++}.tmp');
      try {
        await temp.writeAsBytes(bytes, flush: true);
        if (!current()) return;
        temp.renameSync(file.path);
      } finally {
        if (temp.existsSync()) temp.deleteSync();
      }
      _publishRevision();
      if (current()) {
        diagnostic = '放送表下载成功';
        if (!first.isCompleted) first.complete(entries.where((e) => !bundled || e.subject.id > 0).toList());
      }
    } catch (error) {
      if (current()) {
        if (error is HttpException && error.message == 'HTTP 429') {
          _retryAt = BangumiBudget.retryDeadline(
            error is _ScheduleLimit ? error.retryAfter : null,
          );
        }
        diagnostic = switch (error) {
          TimeoutException() => '下载超时',
          HttpException(:final message) => message,
          FormatException() => '放送表解析失败',
          FileSystemException() => '放送表写入失败，保留本地资料',
          _ => '放送表下载失败',
        };
      }
    }
  }

  Future<List<BroadcastEntry>> _season(DateTime now) async {
    final data = await _offlineIndex();
    return [
      for (final item in data.$1.values)
        if (item.seriesAirDate case final DateTime day)
          if (day.year == now.year && (day.month - 1) ~/ 3 == (now.month - 1) ~/ 3 &&
              const {'tv', 'web'}.contains(item.discoveryPlatform))
            (weekday: day.weekday, subject: item),
    ];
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
    if (response.statusCode == 429) {
      throw _ScheduleLimit(response.headers['retry-after']);
    }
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

  static Future<List<BroadcastEntry>> _decode(Uint8List bytes, DateTime now, {bool validate = false}) =>
      Isolate.run(() {
        final data = jsonDecode(utf8.decode(bytes));
        if (data is! Map || data['items'] is! List || hasBangumiError(data)) {
          throw const FormatException();
        }
        final rows = parse(data, now);
        if (validate) {
          final ids = <int>{};
          for (final item in data['items'] as List<Object?>) {
            if (item is! Map) throw const FormatException('bad row');
            if (!const {'tv', 'web'}.contains(item['type'])) continue;
            final date = _date(item['begin']);
            if (date == null) throw const FormatException('bad date');
            final sites = item['sites'];
            if (sites == null) continue;
            if (sites is! List) throw const FormatException('invalid sites');
            final keys = sites.whereType<Map<Object?, Object?>>().where((e) => e['site'] == 'bangumi');
            if (keys.isEmpty) continue;
            final raw = keys.singleOrNull?['id'].toString();
            final id = int.tryParse(raw ?? '');
            if (id == null || id <= 0 || '$id' != raw ||
                item['title'] is! String || (item['title'] as String).trim().isEmpty) {
              throw const FormatException('invalid subject');
            }
            if (date.year == now.year && (date.month - 1) ~/ 3 == (now.month - 1) ~/ 3 &&
                !ids.add(id)) {
              throw const FormatException('ambiguous subject');
            }
          }
        }
        return rows;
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
