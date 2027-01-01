import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import 'bangumi/catalog_models.dart';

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
  return withSearchMetadata(BangumiSubjectCandidate(
    id: latest.id,
    name: latest.name.trim().isEmpty ? previous.name : latest.name,
    nameCn: latest.nameCn.isEmpty ? previous.nameCn : latest.nameCn,
    type: latest.type,
    episodeCount: latest.episodeCount ?? previous.episodeCount,
    aliases: List.unmodifiable({...latest.aliases, ...previous.aliases}),
    coverUrl: bangumiCoverUrl(latest.coverUrl ?? previous.coverUrl),
    score: latest.score ?? previous.score,
    rank: latest.rank ?? previous.rank,
  ), latest.seriesTags, latest.seriesAirDate, discoveryTags: latest.discoveryTags,
      endDate: latest.discoveryEndDate, platform: latest.discoveryPlatform);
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
  static int _tempSeq = 0;

  Directory get directory =>
      _directoryOverride ??
      Directory(VelaDataDir.current().child('bangumi_discovery_cache'));

  static String sourcePolicyHash({String? baseUrl, bool? official}) {
    final settings = VelaNetworkSettingsStore.instance.value;
    return deriveThumbnailCacheKey(jsonEncode([
      'discovery-v2',
      baseUrl ?? settings.effectiveBangumiBaseUrl,
      official ?? !settings.usesCustomBangumiBaseUrl,
      settings.bangumiAutoFallback,
      settings.bangumiFallbackBaseUrl,
      settings.bangumiImageFollowApi,
      settings.bangumiImageMirrorBaseUrl,
    ]));
  }

  File _fileForKey(String key) {
    final hash = deriveThumbnailCacheKey(key);
    return File(p.join(directory.path, '$hash.json'));
  }

  Future<BangumiDiscoveryCacheEntry<BangumiSubjectPage>?> readSubjectPage(
    String key, {
    String? policy,
  }) async {
    final envelope = await _readFile(_fileForKey(key), key, policy);
    if (envelope == null) return null;
    final payload = envelope.payload;
    if (payload is! Map<Object?, Object?>) return null;
    final page = _decodeSubjectPage(payload);
    if (page == null) return null;
    final rows = page.searchRowCount ?? page.items.length;
    if (key.startsWith('season:') && page.offset == 0 && rows == 0) return null;
    return BangumiDiscoveryCacheEntry<BangumiSubjectPage>(
      value: page,
      cachedAt: envelope.cachedAt,
      expiresAt: envelope.expiresAt,
    );
  }

  Future<void> writeSubjectPage(String key, BangumiSubjectPage page, {String? policy, int? requestStamp}) async {
    if (page.status != BangumiFetchStatus.complete) return;
    rememberSubjects(page.items, policy: policy);
    await _writeEnvelope(key, _encodeSubjectPage(page), policy ?? sourcePolicyHash(), requestStamp);
  }

  Future<BangumiDiscoveryCacheEntry<BangumiCalendarResult>?> readCalendar(
    String key, {
    String? policy,
  }) async {
    final envelope = await _readFile(_fileForKey(key), key, policy);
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

  Future<void> writeCalendar(String key, BangumiCalendarResult calendar, {String? policy, int? requestStamp}) async {
    if (!calendar.isComplete) return;
    rememberSubjects(calendar.days.expand((day) => day.items), policy: policy);
    await _writeEnvelope(key, _encodeCalendar(calendar), policy ?? sourcePolicyHash(), requestStamp);
  }

  final _memory = <int, BangumiSubjectCandidate>{};
  Future<Map<int, BangumiSubjectCandidate>>? _diskIndex;

  void rememberSubjects(Iterable<BangumiSubjectCandidate> subjects, {String? policy}) {
    _syncMemory(policy);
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
    final network = VelaNetworkSettingsStore.instance;
    if (network.loading) await network.ensureLoaded();
    if (!network.canRequestBangumi) return const {};
    _syncMemory();
    final epoch = generation;
    final policy = sourcePolicyHash();
    final disk = await (_diskIndex ??= _readIndex(policy));
    if (epoch != generation || policy != sourcePolicyHash() || _memoryEpoch != (epoch, policy)) {
      return const {};
    }
    return Map.unmodifiable({
      ...disk,
      for (final e in _memory.entries)
        e.key: mergeBangumiAliases(e.value, disk[e.key]),
    });
  }

  Future<Map<int, BangumiSubjectCandidate>> _readIndex(String policy) async {
    final subjects = <int, BangumiSubjectCandidate>{};
    final dates = <int, DateTime>{};
    try {
      await for (final file in directory.list(followLinks: false)) {
        if (file is! File || p.basename(file.path).startsWith('ep-v1-') || !file.path.endsWith('.json')) {
          continue;
        }
        final envelope = await _readFile(file, null, policy);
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
      if (!await directory.exists()) return BangumiDiscoveryCacheStats.empty;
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

  static final _changes = ValueNotifier<int>(0);
  static Listenable get changes => _changes;
  static final _generations = <String, int>{};
  String get _scope => p.canonicalize(directory.absolute.path);
  bool sharesDirectory(BangumiDiscoveryCache other) => _scope == other._scope;
  int get generation => _generations[_scope] ?? 0;
  File get _marker => File(p.join(directory.path, '.generation'));
  static final _stamps = <String, int>{};
  int _nextStamp() {
    final now = DateTime.now().microsecondsSinceEpoch;
    final previous = _stamps[_scope] ?? 0;
    return now > previous ? now : previous + 1;
  }

  Future<void> _replaceMarker(int stamp) async {
    final temp = File('${_marker.path}.$pid.${_tempSeq++}.tmp');
    try {
      await temp.writeAsString('$stamp', flush: true);
      await temp.rename(_marker.path);
    } finally {
      try {
        if (await temp.exists()) await temp.delete();
      } on FileSystemException {
        // Orphaned temporary files are ignored by readers.
      }
    }
  }

  Future<int?> _diskStamp() async {
    try {
      final stamp = int.parse(await _marker.readAsString());
      if (stamp > 0) return stamp;
    } on PathNotFoundException {
      return 0;
    } on FormatException {
      // Never select generation zero after corruption.
    }
    return null;
  }

  // A cached stamp may predate a clear in another process. Sample even on
  // forced refresh and cold misses, before the caller starts network work.
  static final _clearing = <String>{};
  static final _reads = <(String, int), Future<(int, int)>>{};
  int get _stamp => _stamps[_scope] ?? -1;
  Future<int> _initialStamp() async => _stamps[_scope] ?? await captureFeedStamp();
  Future<int> captureFeedStamp() async => (await sampleFeedGeneration()).$1;
  Future<(int, int)> sampleFeedGeneration() {
    final key = (_scope, generation);
    if (_clearing.contains(key.$1)) return Future.value((-1, key.$2));
    return _reads.putIfAbsent(key, () => _sample(key).whenComplete(() { _reads.remove(key); }));
  }

  Future<(int, int)> _sample((String, int) key) async {
    try {
      final disk = await _diskStamp() ?? -1;
      if (key != (_scope, generation)) return (-1, key.$2);
      final previous = _stamps[_scope];
      if (previous == null) {
        _stamps[_scope] = disk;
      } else if (previous != disk) {
        _observeGeneration(disk);
      }
      return (disk, generation);
    } on FileSystemException {
      return (-1, key.$2);
    }
  }

  // Only repair a corrupt marker while holding the same lock as clear().
  // A different valid stamp invalidates all outstanding work in this isolate.
  Future<bool> _checkStamp(int captured, int epoch) async {
    final disk = await _diskStamp();
    if (generation != epoch) return false;
    if (disk == null) {
      if (captured != -1) {
        _observeGeneration(-1);
        return false;
      }
      final fresh = _nextStamp();
      await _replaceMarker(fresh);
      if (generation != epoch) return false;
      _stamps[_scope] = fresh;
      return true;
    }
    if (disk == captured) return true;
    _observeGeneration(disk);
    return false;
  }

  void _observeGeneration(int disk) {
    _stamps[_scope] = disk;
    _generations[_scope] = generation + 1;
    _syncMemory();
    _changes.value++;
  }
  int clearFailures = 0;
  (int, String)? _memoryEpoch;
  void _syncMemory([String? policy]) {
    final scope = (generation, policy ?? sourcePolicyHash());
    if (_memoryEpoch == scope) return;
    _memoryEpoch = scope;
    _memory.clear();
    _diskIndex = null;
  }
  static Future<void>? _writes;

  // Only retain the active tail. Even a completed Future retains its zone
  // and can otherwise schedule the next operation on an obsolete event loop.
  static Future<T> _enqueue<T>(
    Future<T> Function() operation,
    T Function() onFailure,
  ) {
    final previous = _writes ?? Future<void>.value();
    final result = previous.then((_) => operation()).catchError((Object _) => onFailure());
    late final Future<void> tail;
    tail = result.then<void>((_) {
      if (identical(_writes, tail)) _writes = null;
    });
    _writes = tail;
    return result;
  }
  static const _episodeLimit = 1024 * 1024;

  File _episodeFile(int id, String policy) =>
      File(p.join(directory.path, 'ep-v1-${deriveThumbnailCacheKey('$policy:$id')}.json'));

  Future<BangumiDiscoveryCacheEntry<BangumiEpisodeCatalog>?> readEpisodes(int id, String policy) async {
    final epoch = generation;
    // Capture even a cold miss before the caller starts its network request.
    final stamp = await _initialStamp();
    if (stamp < 0) return null;
    try {
      final file = _episodeFile(id, policy);
      if (!await file.exists() || await file.length() > _episodeLimit) return null;
      final data = jsonDecode(await file.readAsString()) as Map;
      if (epoch != generation ||
          (data['generation'] ?? 0) != stamp ||
          data['schema'] != 'episode-catalog-v1' ||
          data['subjectId'] != id ||
          data['sourcePolicyHash'] != policy) {
        return null;
      }
      final at = DateTime.parse(data['cachedAt'] as String);
      final age = _clock().difference(at);
      if (at.toUtc().toIso8601String() != data['cachedAt'] ||
          age.isNegative ||
          age >= const Duration(days: 30)) {
        return null;
      }
      final rows = data['episodes'] as List;
      if (rows.isEmpty || data['total'] is! int || rows.length != data['total']) return null;
      final seen = <int>{};
      final entries = <BangumiEpisodeEntry>[];
      for (final row in rows.cast<Map<Object?, Object?>>()) {
        final external = row['id'] as int;
        final sort = row['sort'] as num;
        final type = row['type'] as int;
        final date = row['date'] as String?;
        final airDate = date == null ? null : DateTime.parse(date);
        if (external <= 0 ||
            !seen.add(external) ||
            !sort.isFinite ||
            sort < 0 ||
            type < 0 ||
            airDate?.toIso8601String() != date) {
          return null;
        }
        entries.add(
          BangumiEpisodeEntry(
            externalId: external,
            type: type,
            rawSort: sort,
            displayNumber: BangumiEpisodeEntry.formatDisplayNumber(type, sort),
            title: row['title'] as String,
            order: entries.length,
            airDate: airDate,
          ),
        );
      }
      return BangumiDiscoveryCacheEntry(
        cachedAt: at,
        expiresAt: at.add(defaultTtl),
        value: BangumiEpisodeCatalog(
          subjectId: id,
          episodes: List.unmodifiable(entries),
          status: BangumiFetchStatus.complete,
          issue: null,
          expectedTotal: entries.length,
        ),
      );
    } catch (_) {
      return null;
    }
  }

  // Keep the lock name stable across renames and cache clears. Removing it
  // while a waiter holds an open handle can create two independent locks.
  Future<RandomAccessFile?> _lockCache(File file) async {
    final locks = await Directory(p.join(directory.path, '.locks')).create(recursive: true);
    final handle = await File(p.join(locks.path, '${p.basename(file.path)}.lock'))
        .open(mode: FileMode.append);
    var locked = false;
    try {
      for (var attempt = 0; attempt < 20; attempt++) {
        try {
          await handle.lock(FileLock.exclusive);
          locked = true;
          return handle;
        } on FileSystemException {
          await Future<void>.delayed(const Duration(milliseconds: 15));
        }
      }
      return null;
    } finally {
      if (!locked) await handle.close();
    }
  }

  Future<BangumiDiscoveryCacheEntry<BangumiEpisodeCatalog>?> writeEpisodes(
    BangumiEpisodeCatalog catalog,
    String policy,
    DateTime at,
    bool Function() current,
  ) {
    final epoch = generation;
    final id = catalog.subjectId;
    final rows = catalog.episodes;
    if (id <= 0 ||
        !catalog.isComplete ||
        catalog.issue != null ||
        rows.isEmpty ||
        catalog.expectedTotal != rows.length ||
        rows.any((r) => r.externalId <= 0 || r.type < 0 || r.rawSort < 0 || !r.rawSort.isFinite) ||
        rows.map((r) => r.externalId).toSet().length != rows.length) {
      return Future.value();
    }
    final sample = _initialStamp();
    return _enqueue<BangumiDiscoveryCacheEntry<BangumiEpisodeCatalog>?>(() async {
      final captured = await sample;
      if (!current() || epoch != generation) return null;
      // A write started during a local clear is queued behind its marker.
      final expected = captured < 0 ? _stamp : captured;
      final file = _episodeFile(id, policy);
      final temp = File('${file.path}.$pid.${_tempSeq++}.tmp');
      RandomAccessFile? lock;
      RandomAccessFile? generationLock;
      try {
        lock = await _lockCache(file);
        if (lock == null || !current() || epoch != generation) return null;
        generationLock = await _lockCache(_marker);
        if (generationLock == null || !current() || epoch != generation || !await _checkStamp(expected, epoch)) return null;
        final committed = await readEpisodes(id, policy);
        if (!current() || epoch != generation) return null;
        if (committed != null && catalog.weakerThan(committed.value)) {
          return committed;
        }
        final bytes = utf8.encode(
          jsonEncode({
            'generation': _stamp,
            'schema': 'episode-catalog-v1',
            'sourcePolicyHash': policy,
            'subjectId': id,
            'cachedAt': at.toUtc().toIso8601String(),
            'total': rows.length,
            'episodes': [
              for (final r in rows)
                {
                  'id': r.externalId,
                  'type': r.type,
                  'sort': r.rawSort,
                  'title': r.title,
                  'date': r.airDate?.toIso8601String(),
                },
            ],
          }),
        );
        if (bytes.length > _episodeLimit) return null;
        await temp.writeAsBytes(bytes, flush: true);
        final files = <(File, FileStat)>[];
        var size = bytes.length;
        await for (final f in directory.list(followLinks: false)) {
          if (f is! File ||
              f.path == file.path ||
              !p.basename(f.path).startsWith('ep-v1-') ||
              !f.path.endsWith('.json')) {
            continue;
          }
          final stat = await f.stat();
          if (at.difference(stat.modified) >= const Duration(days: 30)) {
            if (!current() || epoch != generation) return null;
            await f.delete();
            continue;
          }
          size += stat.size;
          files.add((f, stat));
        }
        files.sort((a, b) => b.$2.modified.compareTo(a.$2.modified));
        while (files.length >= 256 || size > 32 * _episodeLimit) {
          if (!current() || epoch != generation) return null;
          final victim = files.removeLast();
          await victim.$1.delete();
          size -= victim.$2.size;
        }
        await temp.setLastModified(at);
        if (current() && epoch == generation) temp.renameSync(file.path);
      } on FileSystemException {
        // Disk cache is optional.
      } finally {
        // Closing releases the OS lock even on failed writes.
        try {
          await generationLock?.close();
        } finally {
          await lock?.close();
        }
        try {
          if (await temp.exists()) await temp.delete();
        } on FileSystemException {
          /* best effort */
        }
      }
      return null;
    }, () => null);
  }

  Future<bool> clear() {
    final scope = _scope;
    final epoch = _generations[scope] = generation + 1;
    // Block reads immediately, including while we wait for a remote writer.
    _stamps[scope] = -1;
    _clearing.add(scope);
    _syncMemory();
    final result = _enqueue<bool>(() async {
      clearFailures = 0;
      final lock = await _lockCache(_marker);
      if (lock == null) {
        clearFailures++;
        return false;
      }
      try {
        try {
          final previous = await _diskStamp() ?? 0;
          final next = _nextStamp();
          final stamp = next > previous ? next : previous + 1;
          await _replaceMarker(stamp);
          if (epoch == generation) _stamps[scope] = stamp;
        } on FileSystemException {
          clearFailures++;
        }
        // A failed marker makes physical deletion especially important.
        try {
          await for (final entity in directory.list(followLinks: false)) {
            if (entity is! File || entity.path == _marker.path) continue;
            try {
              await entity.delete();
            } on FileSystemException {
              clearFailures++;
            }
          }
        } on FileSystemException {
          clearFailures++;
        }
      } finally {
        await lock.close();
      }
      return clearFailures == 0;
    }, () {
      clearFailures++;
      return false;
    });
    _changes.value++;
    return result.whenComplete(() { if (epoch == generation) _clearing.remove(scope); });
  }

  Future<({DateTime cachedAt, DateTime expiresAt, Object? payload})?> _readFile(
    File file, [
    String? key,
    String? policy,
  ]) async {
    final network = VelaNetworkSettingsStore.instance;
    if (network.loading) await network.ensureLoaded();
    if (!network.canRequestBangumi) return null;
    final active = sourcePolicyHash();
    final expected = policy ?? active;
    final epoch = generation;
    try {
      if (!await file.exists()) return null;
      final text = await file.readAsString();
      final decoded = jsonDecode(text);
      if (decoded is! Map<Object?, Object?>) return null;
      final stamp = await _initialStamp();
      if (epoch != generation || stamp < 0 || (decoded['generation'] ?? 0) != stamp) return null;
      if (decoded['sourcePolicyHash'] != expected ||
          active != sourcePolicyHash()) {
        return null;
      }
      if (decoded['version'] != _schemaVersion) return null;
      final actual = decoded['key'];
      if (actual is! String || (key != null && key != actual) || file.path != _fileForKey(actual).path) return null;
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

  Future<void> _writeEnvelope(
    String key,
    Map<String, Object?> payload,
    String policy,
    int? requestStamp,
  ) {
    final epoch = generation;
    final revision = VelaNetworkSettingsStore.instance.bangumiScopeRevision;
    final sample = requestStamp == null ? _initialStamp() : Future.value(requestStamp);
    return _enqueue<void>(() async {
      final captured = await sample;
      if (epoch != generation || revision != VelaNetworkSettingsStore.instance.bangumiScopeRevision) return;
      final expected = requestStamp == null && captured < 0 ? _stamp : captured;
      final lock = await _lockCache(_marker);
      if (lock == null) return;
      try {
        if (epoch != generation || !await _checkStamp(expected, epoch)) return;
        final now = _clock();
        final doc = <String, Object?>{
          'generation': _stamp,
          'version': _schemaVersion,
          'sourcePolicyHash': policy,
          'key': key,
          'cachedAtEpochMs': now.millisecondsSinceEpoch,
          'expiresAtEpochMs': now.add(ttl).millisecondsSinceEpoch,
          'payload': payload,
        };
        final target = _fileForKey(key);
        final temp = File('${target.path}.tmp.$pid.${++_tempSeq}');
        await temp.writeAsString(jsonEncode(doc), flush: true);
        if (epoch != generation || revision != VelaNetworkSettingsStore.instance.bangumiScopeRevision) {
          await temp.delete();
          return;
        }
        temp.renameSync(target.path);
      } finally {
        await lock.close();
      }
    }, () {});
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
        'rank': ?item.discoveryRank,
        'date': ?item.seriesAirDate?.toIso8601String(),
        'end': ?item.discoveryEndDate?.toIso8601String(),
        'platform': ?item.discoveryPlatform,
        if (item.discoveryTags.isNotEmpty) 'tags': item.discoveryTags.toList(),
      };

  static BangumiSubjectCandidate? _decodeCandidate(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final id = raw['id'];
    final name = raw['name'];
    if (id is! int || id <= 0 || name is! String) return null;
    final nameCn = raw['nameCn'] is String ? raw['nameCn'] as String : '';
    final episodeCount = raw['episodeCount'] is int ? raw['episodeCount'] as int : null;
    final type = raw['type'] is int ? raw['type'] as int : 2;
    final aliasesRaw = raw['aliases'];
    final aliases = <String>[
      if (aliasesRaw is List<Object?>)
        for (final entry in aliasesRaw)
          if (entry is String && entry.isNotEmpty) entry,
    ];
    final coverUrl = bangumiCoverUrl(raw['coverUrl']);
    final rawScore = raw['score'];
    final score = rawScore is num && rawScore.isFinite && rawScore > 0 ? rawScore.toDouble() : null;
    final rawRank = raw['rank'];
    final rank = rawRank is int && rawRank > 0 ? rawRank : null;
    final tags = raw['tags'] is List ? (raw['tags'] as List).whereType<String>().toSet() : <String>{};
    return withSearchMetadata(BangumiSubjectCandidate(
      id: id,
      name: name,
      nameCn: nameCn,
      episodeCount: episodeCount,
      type: type,
      aliases: List<String>.unmodifiable(aliases),
      coverUrl: coverUrl,
      score: score,
      rank: rank,
    ), tags.where((t) => t.endsWith('系列')).toSet(), parseBangumiDate(raw['date']),
        discoveryTags: tags, endDate: parseBangumiDate(raw['end']),
        platform: raw['platform'] is String ? raw['platform'] as String : null);
  }

  Map<String, Object?> _encodeSubjectPage(BangumiSubjectPage page) =>
      <String, Object?>{
        'total': page.total,
        'searchRowCount': ?page.searchRowCount,
        'offset': page.offset,
        'limit': page.limit,
        'items': [for (final item in page.items) _encodeCandidate(item)],
      };

  static BangumiSubjectPage? _decodeSubjectPage(Map<Object?, Object?> raw) {
    final total = raw['total'];
    final offset = raw['offset'];
    final limit = raw['limit'];
    final itemsRaw = raw['items'];
    final count = raw['searchRowCount'];
    if (count != null && (count is! int || count < 0)) return null;
    if (total is! int || offset is! int || limit is! int || itemsRaw is! List<Object?>) return null;
    final items = <BangumiSubjectCandidate>[];
    for (final entry in itemsRaw) {
      final candidate = _decodeCandidate(entry);
      if (candidate != null) items.add(candidate);
    }
    return BangumiSubjectPage(
      items: List<BangumiSubjectCandidate>.unmodifiable(items),
      searchRowCount: count as int?,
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
          weekdayCn: rawDay['weekdayCn'] is String ? rawDay['weekdayCn'] as String : '',
          weekdayEn: rawDay['weekdayEn'] is String ? rawDay['weekdayEn'] as String : '',
          weekdayJa: rawDay['weekdayJa'] is String ? rawDay['weekdayJa'] as String : '',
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
