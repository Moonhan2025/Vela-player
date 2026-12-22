import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../quality/network_settings.dart';
import 'bangumi_search_client.dart';

String? bangumiCoverUrl(Object? raw) {
  if (raw is! String) return null;
  final value = raw.trim();
  return value.startsWith('http://lain.bgm.tv/')
      ? value.replaceFirst('http:', 'https:')
      : value;
}

BangumiSubjectCandidate mergeBangumiAliases(
  BangumiSubjectCandidate latest,
  BangumiSubjectCandidate? previous,
) {
  if (previous == null || previous.id != latest.id) return latest;
  return BangumiSubjectCandidate(
    id: latest.id,
    name: latest.name.trim().isEmpty ? previous.name : latest.name,
    nameCn: latest.nameCn.isEmpty ? previous.nameCn : latest.nameCn,
    type: latest.type,
    episodeCount: latest.episodeCount ?? previous.episodeCount,
    aliases: List.unmodifiable({...latest.aliases, ...previous.aliases}),
    coverUrl: bangumiCoverUrl(latest.coverUrl ?? previous.coverUrl),
    score: latest.score ?? previous.score,
    rank: latest.rank ?? previous.rank,
  );
}

/// Disk cache snapshot for a Bangumi discovery payload.
@immutable
final class BangumiDiscoveryCacheEntry<T> {
  const BangumiDiscoveryCacheEntry({
    required this.value,
    required this.cachedAt,
    required this.expiresAt,
  });

  final T value;
  final DateTime cachedAt;
  final DateTime expiresAt;

  bool isExpiredAt(DateTime now) => !now.isBefore(expiresAt);
}

/// Summary of discovery cache disk usage for the Control Center.
@immutable
final class BangumiDiscoveryCacheStats {
  const BangumiDiscoveryCacheStats({
    required this.entryCount,
    required this.totalBytes,
  });

  static const BangumiDiscoveryCacheStats empty = BangumiDiscoveryCacheStats(
    entryCount: 0,
    totalBytes: 0,
  );

  final int entryCount;
  final int totalBytes;
}

/// Persistent 6-hour JSON disk cache for Bangumi discovery feeds
/// (current season / weekly calendar / popular).
///
/// Expired entries remain readable so offline fallback can render stale data
/// instead of an error screen.
final class BangumiDiscoveryCache {
  BangumiDiscoveryCache({
    Directory? directory,
    DateTime Function()? clock,
    this.ttl = defaultTtl,
  }) : _directoryOverride = directory,
       _clock = clock ?? DateTime.now;

  static const Duration defaultTtl = Duration(hours: 6);
  static const int _schemaVersion = 1;

  static BangumiDiscoveryCache instance = BangumiDiscoveryCache();

  final Directory? _directoryOverride;
  final DateTime Function() _clock;
  final Duration ttl;
  int _tempSeq = 0;

  Directory get directory =>
      _directoryOverride ??
      Directory(VelaDataDir.current().child('bangumi_discovery_cache'));

  File _fileForKey(String key) {
    final hash = deriveThumbnailCacheKey(key);
    return File(p.join(directory.path, '$hash.json'));
  }

  Future<BangumiDiscoveryCacheEntry<BangumiSubjectPage>?> readSubjectPage(
    String key,
  ) async {
    final envelope = await _readEnvelope(key);
    if (envelope == null) return null;
    final payload = envelope.payload;
    if (payload is! Map<Object?, Object?>) return null;
    final page = _decodeSubjectPage(payload);
    if (page == null ||
        (key.startsWith('season:') && page.offset == 0 && page.items.isEmpty)) {
      return null;
    }
    return BangumiDiscoveryCacheEntry<BangumiSubjectPage>(
      value: page,
      cachedAt: envelope.cachedAt,
      expiresAt: envelope.expiresAt,
    );
  }

  Future<void> writeSubjectPage(String key, BangumiSubjectPage page) async {
    if (page.status != BangumiFetchStatus.complete) return;
    rememberSubjects(page.items);
    await _writeEnvelope(key, _encodeSubjectPage(page));
  }

  Future<BangumiDiscoveryCacheEntry<BangumiCalendarResult>?> readCalendar(
    String key,
  ) async {
    final envelope = await _readEnvelope(key);
    if (envelope == null) return null;
    final payload = envelope.payload;
    if (payload is! Map<Object?, Object?>) return null;
    final calendar = _decodeCalendar(payload);
    if (calendar == null || !calendar.days.any((day) => day.items.isNotEmpty)) {
      return null;
    }
    return BangumiDiscoveryCacheEntry<BangumiCalendarResult>(
      value: calendar,
      cachedAt: envelope.cachedAt,
      expiresAt: envelope.expiresAt,
    );
  }

  Future<void> writeCalendar(String key, BangumiCalendarResult calendar) async {
    if (!calendar.isComplete) return;
    rememberSubjects(calendar.days.expand((day) => day.items));
    await _writeEnvelope(key, _encodeCalendar(calendar));
  }

  final _memory = <int, BangumiSubjectCandidate>{};
  Future<Map<int, BangumiSubjectCandidate>>? _diskIndex;

  void rememberSubjects(Iterable<BangumiSubjectCandidate> subjects) {
    for (final subject in subjects) {
      if (subject.id > 0 &&
          subject.type == 2 &&
          (subject.name.trim().isNotEmpty ||
              subject.nameCn.trim().isNotEmpty)) {
        _memory[subject.id] = mergeBangumiAliases(subject, _memory[subject.id]);
      }
    }
  }

  /// Warm once per profile, including expired pages for offline display.
  Future<Map<int, BangumiSubjectCandidate>> offlineSubjects() async {
    final disk = await (_diskIndex ??= _readIndex());
    return Map.unmodifiable({
      ...disk,
      for (final e in _memory.entries)
        e.key: mergeBangumiAliases(e.value, disk[e.key]),
    });
  }

  Future<Map<int, BangumiSubjectCandidate>> _readIndex() async {
    final subjects = <int, BangumiSubjectCandidate>{};
    final dates = <int, DateTime>{};
    try {
      await for (final file in directory.list(followLinks: false)) {
        if (file is! File || !file.path.endsWith('.json')) continue;
        final envelope = await _readFile(file);
        final payload = envelope?.payload;
        if (envelope == null || payload is! Map<Object?, Object?>) continue;
        final items =
            _decodeSubjectPage(payload)?.items ??
            _decodeCalendar(payload)?.days.expand((day) => day.items);
        if (items == null) continue;
        for (final item in items) {
          if (item.type != 2) continue;
          final date = dates[item.id];
          if (date != null && !envelope.cachedAt.isAfter(date)) {
            subjects[item.id] = mergeBangumiAliases(subjects[item.id]!, item);
            continue;
          }
          dates[item.id] = envelope.cachedAt;
          subjects[item.id] = mergeBangumiAliases(item, subjects[item.id]);
        }
      }
    } on FileSystemException {
      // Empty or read-only profile.
    }
    return subjects;
  }

  Future<BangumiDiscoveryCacheStats> stats() async {
    try {
      if (!await directory.exists()) {
        return BangumiDiscoveryCacheStats.empty;
      }
      var count = 0;
      var bytes = 0;
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        if (!entity.path.toLowerCase().endsWith('.json')) continue;
        try {
          bytes += await entity.length();
          count++;
        } catch (_) {}
      }
      return BangumiDiscoveryCacheStats(entryCount: count, totalBytes: bytes);
    } catch (_) {
      return BangumiDiscoveryCacheStats.empty;
    }
  }

  Future<void> clear() async {
    _memory.clear();
    _diskIndex = null;
    try {
      if (!await directory.exists()) return;
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is File) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<({DateTime cachedAt, DateTime expiresAt, Object? payload})?>
  _readEnvelope(String key) => _readFile(_fileForKey(key), key);

  Future<({DateTime cachedAt, DateTime expiresAt, Object? payload})?> _readFile(
    File file, [
    String? key,
  ]) async {
    try {
      if (!await file.exists()) return null;
      final text = await file.readAsString();
      final decoded = jsonDecode(text);
      if (decoded is! Map<Object?, Object?>) return null;
      if (decoded['version'] != _schemaVersion) return null;
      final actual = decoded['key'];
      if (actual is! String ||
          (key != null && key != actual) ||
          file.path != _fileForKey(actual).path) {
        return null;
      }
      final cachedMs = decoded['cachedAtEpochMs'];
      final expiresMs = decoded['expiresAtEpochMs'];
      if (cachedMs is! int || expiresMs is! int) return null;
      return (
        cachedAt: DateTime.fromMillisecondsSinceEpoch(cachedMs),
        expiresAt: DateTime.fromMillisecondsSinceEpoch(expiresMs),
        payload: decoded['payload'],
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeEnvelope(String key, Map<String, Object?> payload) async {
    try {
      final revision = VelaNetworkSettingsStore.instance.revision;
      await directory.create(recursive: true);
      final now = _clock();
      final doc = <String, Object?>{
        'version': _schemaVersion,
        'key': key,
        'cachedAtEpochMs': now.millisecondsSinceEpoch,
        'expiresAtEpochMs': now.add(ttl).millisecondsSinceEpoch,
        'payload': payload,
      };
      final target = _fileForKey(key);
      final temp = File('${target.path}.tmp.${++_tempSeq}');
      await temp.writeAsString(jsonEncode(doc), flush: true);
      if (revision != VelaNetworkSettingsStore.instance.revision) {
        await temp.delete();
        return;
      }
      temp.renameSync(target.path);
    } catch (_) {
      // Cache write failure is always fail-open.
    }
  }

  static Map<String, Object?> _encodeCandidate(BangumiSubjectCandidate item) =>
      <String, Object?>{
        'id': item.id,
        'name': item.name,
        'nameCn': item.nameCn,
        if (item.episodeCount != null) 'episodeCount': item.episodeCount,
        'type': item.type,
        'aliases': item.aliases,
        if (item.coverUrl != null) 'coverUrl': item.coverUrl,
        if (item.score != null) 'score': item.score,
        if (item.rank != null) 'rank': item.rank,
      };

  static BangumiSubjectCandidate? _decodeCandidate(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final id = raw['id'];
    final name = raw['name'];
    if (id is! int || id <= 0 || name is! String) return null;
    final nameCn = raw['nameCn'] is String ? raw['nameCn'] as String : '';
    final episodeCount = raw['episodeCount'] is int
        ? raw['episodeCount'] as int
        : null;
    final type = raw['type'] is int ? raw['type'] as int : 2;
    final aliasesRaw = raw['aliases'];
    final aliases = <String>[
      if (aliasesRaw is List<Object?>)
        for (final entry in aliasesRaw)
          if (entry is String && entry.isNotEmpty) entry,
    ];
    final coverUrl = bangumiCoverUrl(raw['coverUrl']);
    final rawScore = raw['score'];
    final score = rawScore is num && rawScore.isFinite && rawScore > 0
        ? rawScore.toDouble()
        : null;
    final rawRank = raw['rank'];
    final rank = rawRank is int && rawRank > 0 ? rawRank : null;
    return BangumiSubjectCandidate(
      id: id,
      name: name,
      nameCn: nameCn,
      episodeCount: episodeCount,
      type: type,
      aliases: List<String>.unmodifiable(aliases),
      coverUrl: coverUrl,
      score: score,
      rank: rank,
    );
  }

  Map<String, Object?> _encodeSubjectPage(BangumiSubjectPage page) =>
      <String, Object?>{
        'total': page.total,
        'offset': page.offset,
        'limit': page.limit,
        'items': <Map<String, Object?>>[
          for (final item in page.items) _encodeCandidate(_memory[item.id] ?? item),
        ],
      };

  static BangumiSubjectPage? _decodeSubjectPage(Map<Object?, Object?> raw) {
    final total = raw['total'];
    final offset = raw['offset'];
    final limit = raw['limit'];
    final itemsRaw = raw['items'];
    if (total is! int ||
        offset is! int ||
        limit is! int ||
        itemsRaw is! List<Object?>) {
      return null;
    }
    final items = <BangumiSubjectCandidate>[];
    for (final entry in itemsRaw) {
      final candidate = _decodeCandidate(entry);
      if (candidate != null) items.add(candidate);
    }
    return BangumiSubjectPage(
      items: List<BangumiSubjectCandidate>.unmodifiable(items),
      total: total,
      offset: offset,
      limit: limit,
      status: BangumiFetchStatus.complete,
      issue: null,
    );
  }

  Map<String, Object?> _encodeCalendar(BangumiCalendarResult calendar) =>
      <String, Object?>{
        'days': <Map<String, Object?>>[
          for (final day in calendar.days)
            <String, Object?>{
              'weekdayId': day.weekdayId,
              'weekdayCn': day.weekdayCn,
              'weekdayEn': day.weekdayEn,
              'weekdayJa': day.weekdayJa,
              'items': <Map<String, Object?>>[
                for (final item in day.items) _encodeCandidate(_memory[item.id] ?? item),
              ],
            },
        ],
      };

  static BangumiCalendarResult? _decodeCalendar(Map<Object?, Object?> raw) {
    final daysRaw = raw['days'];
    if (daysRaw is! List<Object?>) return null;
    final days = <BangumiCalendarDay>[];
    for (final rawDay in daysRaw) {
      if (rawDay is! Map<Object?, Object?>) return null;
      final weekdayId = rawDay['weekdayId'];
      final itemsRaw = rawDay['items'];
      if (weekdayId is! int || itemsRaw is! List<Object?>) return null;
      final items = <BangumiSubjectCandidate>[];
      for (final rawItem in itemsRaw) {
        final candidate = _decodeCandidate(rawItem);
        if (candidate != null) items.add(candidate);
      }
      days.add(
        BangumiCalendarDay(
          weekdayId: weekdayId,
          weekdayCn: rawDay['weekdayCn'] is String
              ? rawDay['weekdayCn'] as String
              : '',
          weekdayEn: rawDay['weekdayEn'] is String
              ? rawDay['weekdayEn'] as String
              : '',
          weekdayJa: rawDay['weekdayJa'] is String
              ? rawDay['weekdayJa'] as String
              : '',
          items: List<BangumiSubjectCandidate>.unmodifiable(items),
        ),
      );
    }
    return BangumiCalendarResult(
      days: List<BangumiCalendarDay>.unmodifiable(days),
      status: BangumiFetchStatus.complete,
      issue: null,
    );
  }
}
