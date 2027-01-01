import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../config/index.dart';

typedef EpisodeStillRow = ({
  String url, DateTime? date,
  int? seasonNumber, int? episodeNumber, int? absoluteEpisodeNumber,
});
typedef EpisodeStillSnapshot = ({
  String evidence,
  DateTime expires,
  int? finishedCount,
  int lastNumber,
  Map<int, EpisodeStillRow> rows,
});

// Keep numbering evidence separate from the projected catalogue.
typedef StillMapping = ({
  EpisodeStillSnapshot snapshot,
  bool continuous,
  int? season,
});

class EpisodeStillCache {
  EpisodeStillCache([Directory? directory])
      : directory = directory ?? Directory(VelaDataDir.current().child('episode_stills'));

  final Directory directory;
  static const _limit = 2 * 1024 * 1024;
  File _file(String base, int id) =>
      File(p.join(directory.path, p.setExtension(sha256.convert(utf8.encode('$base|$id')).toString(), '.json')));

  void clear(String base, int id) {
    try {
      _file(base, id).deleteSync();
    } on FileSystemException {
      // Missing or read-only cache.
    }
  }

  // Equality only. Never rewrite a signed download URL or conflate different
  // query-selected resources on arbitrary hosts.
  static String imageKey(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null) return value;
    if (uri.scheme == 'https' && uri.host == 'image.tmdb.org' && uri.port == 443 && uri.userInfo.isEmpty &&
        RegExp(r'^/t/p/(?:original|[wh][0-9]+)/[A-Za-z0-9_-]+[.](?:jpe?g|png|webp)$').hasMatch(uri.path)) {
      return 'tmdb:${uri.pathSegments.last}';
    }
    return uri.removeFragment().toString();
  }

  static bool validUrl(String value) {
    final uri = Uri.tryParse(value);
    return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty &&
        uri.userInfo.isEmpty && !value.contains(String.fromCharCode(92)) && !RegExp(r'\s').hasMatch(value);
  }

  Future<StillMapping?> read(String base, int id, String evidence, DateTime now) async {
    try {
      final file = _file(base, id);
      if (await file.length() > _limit) return null;
      final bytes = await file.readAsBytes();
      if (bytes.length > _limit) return null;
      final map = jsonDecode(utf8.decode(bytes)) as Map;
      if (map['evidence'] != evidence) return null;
      final expires = DateTime.parse(map['expires'] as String);
      if (expires.toIso8601String() != map['expires'] || !now.isBefore(expires) ||
          expires.difference(now) > const Duration(days: 7)) { return null; }
      final last = map['lastNumber'] as int;
      final finished = map['finishedCount'] as int?;
      final season = map['season'] as int?;
      if (last < 0 || (finished ?? 1) <= 0 || (season ?? 1) <= 0) return null;
      final rows = <int, EpisodeStillRow>{};
      final absolutes = <int>{};
      for (final entry in (map['rows'] as Map).entries) {
        final number = int.parse(entry.key as String);
        final row = entry.value as Map;
        final url = row['url'] as String;
        final date = row['date'] == null ? null : DateTime.parse(row['date'] as String);
        if (number <= 0 || number > last || '$number' != entry.key ||
            !validUrl(url) || date?.toIso8601String() != row['date']) { return null; }
        final seasonNumber = row['seasonNumber'] as int?;
        final episode = row['episodeNumber'] as int?;
        final absolute = row['absoluteEpisodeNumber'] as int?;
        if ((seasonNumber ?? 1) <= 0 || (episode ?? 1) <= 0 ||
            (absolute != null && (absolute <= 0 || !absolutes.add(absolute)))) { return null; }
        rows[number] = (url: url, date: date, seasonNumber: seasonNumber,
            episodeNumber: episode, absoluteEpisodeNumber: absolute);
      }
      return (
        snapshot: (evidence: evidence, expires: expires, finishedCount: finished,
            lastNumber: last, rows: Map<int, EpisodeStillRow>.unmodifiable(rows)),
        continuous: map['continuous'] as bool,
        season: season,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> write(String base, int id, StillMapping mapping, bool Function() valid) async {
    File? temp;
    try {
      final value = mapping.snapshot;
      final bytes = utf8.encode(jsonEncode({
        'evidence': value.evidence,
        'expires': value.expires.toIso8601String(),
        'finishedCount': value.finishedCount,
        'lastNumber': value.lastNumber,
        'season': mapping.season,
        'continuous': mapping.continuous,
        'rows': {
          for (final e in value.rows.entries)
            e.key.toString(): {'url': e.value.url, 'date': e.value.date?.toIso8601String(),
              'seasonNumber': e.value.seasonNumber, 'episodeNumber': e.value.episodeNumber,
              'absoluteEpisodeNumber': e.value.absoluteEpisodeNumber},
        },
      }));
      if (bytes.length > _limit || !valid()) return;
      await directory.create(recursive: true);
      final file = _file(base, id);
      final nonce = Random.secure().nextInt(1 << 32);
      temp = File([file.path, pid, nonce, 'tmp'].join('.'));
      await temp.writeAsBytes(bytes, flush: true);
      // No asynchronous gap between validation and atomic replacement.
      if (valid()) {
        temp.renameSync(file.path);
        temp = null;
      }
    } catch (_) {
      // Disk persistence is optional.
    } finally {
      try {
        await temp?.delete();
      } on FileSystemException {
        // Best effort cleanup.
      }
    }
  }
}
