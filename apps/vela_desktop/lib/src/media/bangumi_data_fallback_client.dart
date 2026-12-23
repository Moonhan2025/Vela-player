import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../quality/network_settings.dart';
import '../quality/vela_http_client_factory.dart';

typedef BangumiExternalIds = ({int? malId, int? aniDbId});
typedef _Index = (Map<int, BangumiSubjectCandidate>, Map<int, BangumiExternalIds>);
const _Index _emptyIndex = ({}, {});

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
  (String, int, DateTime)? _indexedFile;

  /// All seasons and movies. Never invokes the broadcast updater.
  Future<Map<int, BangumiSubjectCandidate>> offlineSubjects() async =>
      (await _offlineIndex()).$1;

  Future<BangumiExternalIds?> offlineExternalIds(int subjectId) async =>
      (await _offlineIndex()).$2[subjectId];

  Future<_Index> _offlineIndex() async {
    try {
      final file = _file;
      final stat = await file.stat();
      if (stat.size <= 0 || stat.size > _limit) return _emptyIndex;
      final stamp = (file.path, stat.size, stat.modified);
      if (stamp != _indexedFile) {
        _indexedFile = stamp;
        _index = _readIndex(file);
      }
      return await _index!;
    } catch (_) {
      return _emptyIndex;
    }
  }

  static Future<_Index> _readIndex(File file) async {
    final bytes = await file.readAsBytes();
    if (bytes.length > _limit) return _emptyIndex;
    return Isolate.run(() {
      final data = jsonDecode(utf8.decode(bytes));
      if (data is! Map || data['items'] is! List) {
        return _emptyIndex;
      }
      final result = <int, BangumiSubjectCandidate>{};
      final external = <int, (Set<int>, Set<int>)>{};
      for (final item
          in (data['items'] as List).whereType<Map<String, Object?>>()) {
        final sites = item['sites'];
        if (sites is! List) continue;
        Set<int> ids(String key) => {
          for (final site in sites.whereType<Map<Object?, Object?>>())
            if (site['site'] == key)
              if (int.tryParse(site['id'].toString()) case final int id)
                if (id > 0 && '$id' == site['id'].toString()) id,
        };
        final subjects = ids('bangumi');
        if (subjects.length == 1) {
          final pair = external.putIfAbsent(subjects.single, () => (<int>{}, <int>{}));
          pair.$1.addAll(ids('mal'));
          pair.$2.addAll(ids('anidb'));
        }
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
        if (title.isEmpty && names.isEmpty) continue;
        for (final site in sites.whereType<Map<String, Object?>>()) {
          if (site['site'] != 'bangumi') continue;
          final raw = site['id'].toString();
          final id = int.tryParse(raw);
          if (id == null || id <= 0 || '$id' != raw) continue;
          final previous = result[id];
          result[id] = BangumiSubjectCandidate(
            id: id,
            name: previous?.name ?? title,
            nameCn: previous?.nameCn ?? names.firstOrNull ?? '',
            aliases: List.unmodifiable({
              ...?previous?.aliases,
              ...names.skip(previous == null ? 1 : 0),
              if (previous != null &&
                  previous.name != title &&
                  title.isNotEmpty)
                title,
            }),
            episodeCount: item['type'] == 'movie' ? 1 : previous?.episodeCount,
          );
        }
      }
      return (
        Map<int, BangumiSubjectCandidate>.unmodifiable(result),
        <int, BangumiExternalIds>{
          for (final e in external.entries)
            if (e.value.$1.length == 1 || e.value.$2.length == 1)
              e.key: (malId: e.value.$1.singleOrNull, aniDbId: e.value.$2.singleOrNull),
        },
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
        _indexedFile = null;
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
        if (data is! Map || data['items'] is! List) {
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
