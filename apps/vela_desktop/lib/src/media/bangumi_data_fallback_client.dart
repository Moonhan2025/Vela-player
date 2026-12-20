import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import 'bangumi_search_client.dart';

typedef BroadcastEntry = ({int weekday, BangumiSubjectCandidate subject});

/// bangumi-data (https://github.com/bangumi-data/bangumi-data).
/// Only metadata is projected. Site URLs and playback links are never read.
final class BangumiDataFallbackClient {
  BangumiDataFallbackClient({this.cache, this.download});
  static final shared = BangumiDataFallbackClient();
  final File? cache;
  final Future<Uint8List> Function()? download;
  static const _limit = 16 * 1024 * 1024;
  Future<List<BroadcastEntry>>? _pending;

  Future<List<BroadcastEntry>> load({DateTime? now}) =>
      _pending ??= _load(now ?? DateTime.now())
          .whenComplete(() => _pending = null);

  Future<List<BroadcastEntry>> _load(DateTime now) async {
    final file =
        cache ?? File(VelaDataDir.current().child('bangumi_data.json'));
    List<BroadcastEntry> stale = [];
    try {
      final stat = await file.stat();
      if (stat.size > 0 && stat.size <= _limit) {
        stale = await _decode(await file.readAsBytes(), now);
        final age = now.difference(stat.modified);
        if (stale.isNotEmpty &&
            !age.isNegative &&
            age < const Duration(hours: 12)) {
          return stale;
        }
      }
    } catch (_) {
      // A corrupt cache can be replaced by a valid download.
    }
    try {
      final bytes = await (download ?? _fetch)();
      if (bytes.length > _limit) return stale;
      final entries = await _decode(bytes, now);
      if (entries.isEmpty) return stale;
      try {
        await file.parent.create(recursive: true);
        final temp = File('${file.path}.tmp');
        await temp.writeAsBytes(bytes, flush: true);
        await temp.rename(file.path);
      } on FileSystemException {
        // Read-only profiles can still use the downloaded schedule.
      }
      return entries;
    } catch (_) {
      return stale;
    }
  }

  static Future<Uint8List> _fetch() async {
    final client = await HttpBangumiSearchClient.createProxiedClient();
    try {
      return await _read(client).timeout(const Duration(seconds: 10));
    } finally {
      client.close();
    }
  }

  static Future<Uint8List> _read(http.Client client) async {
    final request = http.Request(
      'GET',
      Uri.parse('https://cdn.jsdelivr.net/npm/bangumi-data@0.3/dist/data.json'),
    )..followRedirects = false;
    final response = await client.send(request);
    if (response.statusCode != 200 || (response.contentLength ?? 0) > _limit) {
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
      Isolate.run(() => parse(jsonDecode(utf8.decode(bytes)), now));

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
      final names = translations is Map
          ? translations['zh-Hans'] ?? translations['zh-Hant']
          : null;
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
          nameCn: names is List
              ? names.whereType<String>().firstOrNull ?? ''
              : '',
        ),
      ));
    }
    return rows;
  }
}
