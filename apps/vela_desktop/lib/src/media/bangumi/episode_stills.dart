import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../bangumi_data_fallback_client.dart';
import '../episode_still_cache.dart';
import '../stream_cover_cache.dart';
import 'catalog_models.dart';
import 'proxy_transport.dart';
import 'request_transport.dart';
import 'still_matching.dart';
import 'subject_details.dart';

typedef _StillRows = ({StillMapping mapping, List<DateTime> rawDates, Set<int> dateOnly});

/// Holds the per-subject mapping and generation used by memory and disk.
final class BangumiEpisodeStills {
  BangumiEpisodeStills(this._requests, this._details, this._clock, this._fallback, this._stillDisk);

  final BangumiRequests _requests;
  final BangumiSubjectDetails _details;
  final DateTime Function() _clock;
  String get baseUrl => _requests.baseUrl;

  static const _stillEvidenceVersion = 12;
  final BangumiDataFallbackClient? _fallback;
  final EpisodeStillCache? _stillDisk;
  final _episodeStillsCache = <int, _StillRows>{};
  final _pending = <(int, String, int?), ({
    Completer<void> stop,
    Set<Object> readers,
    Future<_StillRows?> result,
  })>{};
  final _stillGenerations = <int, int>{};

  _StillRows _rememberStill(int subjectId, StillMapping mapping, List<DateTime> rawDates,
      [Set<int> dateOnly = const {}]) {
    final value = (mapping: mapping, rawDates: rawDates, dateOnly: dateOnly);
    _episodeStillsCache[subjectId] = value;
    if (_episodeStillsCache.length > 256) {
      _episodeStillsCache.remove(_episodeStillsCache.keys.first);
    }
    return value;
  }

  void clearMemory() => _episodeStillsCache.clear();

  void clearEpisodeStillsCache(int subjectId) {
    _stillGenerations[subjectId] = (_stillGenerations[subjectId] ?? 0) + 1;
    _episodeStillsCache.remove(subjectId);
    for (final key in _pending.keys.where((k) => k.$1 == subjectId).toList()) {
      _pending.remove(key)!.stop.complete();
    }
    _stillDisk?.clear(baseUrl, subjectId);
  }

  Future<Map<int, String>> fetchEpisodeStills(
    int subjectId, {
    String? name,
    String? nameCn,
    required List<String> aliases,
    int? year,
    int? episodeCount,
    String? format,
    required Map<int, DateTime?> airDates,
    required bool catalogComplete,
    int? seasonNumber,
    Future<void>? abortTrigger,
  }) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    if (!_requests.officialDefault || subjectId <= 0) return const {};
    final watcher = BangumiAbortWatcher(abortTrigger);
    final base = baseUrl;
    final revision = bangumiNetwork.bangumiScopeRevision;
    final generation = _stillGenerations[subjectId];
    final official = _details.malId(base, subjectId);
    final catalogRevision = official == null ? _fallback?.catalogRevision : null;
    bool current() =>
        (official != null || catalogRevision == _fallback?.catalogRevision) &&
        generation == _stillGenerations[subjectId] &&
        revision == bangumiNetwork.bangumiScopeRevision &&
        baseUrl == base &&
        _details.malId(base, subjectId) == official;
    if (await watcher.settled()) return const {};
    final offline = official == null ? await _fallback?.offlineExternalIds(subjectId) : null;
    if (!current() || watcher.cancelled) return const {};
    final seasons = {?seasonNumber, ?stillSeason(name ?? ''), ?stillSeason(nameCn ?? '')};
    final edition = stillEdition([?name, ?nameCn]);
    if (edition == null) return const {};
    final targetSeason = seasons.singleOrNull;
    if (seasons.length > 1 || (targetSeason ?? 1) <= 0) return const {};
    final direct = official != null || offline?.malId != null || offline?.aniDbId != null;
    final evidence = jsonEncode([
      _stillEvidenceVersion, base, subjectId, revision, catalogRevision,
      official, offline?.malId, offline?.aniDbId,
      // Direct IDs identify raw rows. Only AniList needs projection evidence.
      if (!direct) ...[
        seasonNumber,
        name,
        nameCn,
        aliases,
        year,
        episodeCount,
        format,
        airDates[1]?.toIso8601String(),
      ],
    ]);
    Map<int, String> project(_StillRows directory) {
      final (:mapping, :rawDates, :dateOnly) = directory;
      final snapshot = mapping.snapshot;
      // Direct identifiers bypass AniList. The current target, not the
      // parameters of the first cache fill, decides whether gaps are safe.
      final finished = catalogComplete
          ? episodeCount ?? airDates.length
          : snapshot.finishedCount == airDates.length
          ? snapshot.finishedCount
          : null;
      // Never use a duplicate ordinal as proof. The one pictured row may
      // still have an exact key, season and independently unique broadcast day.
      // Check the current reader, including on a warm cache hit.
      final eligible = Map.of(snapshot.rows);
      for (final key in dateOnly) {
        final row = eligible[key]!, date = row.date;
        if (!catalogComplete || targetSeason == null || targetSeason != row.seasonNumber ||
            row.episodeNumber != key || date == null || airDates[key] != date ||
            airDates.values.nonNulls.where((d) => d.difference(date).inDays.abs() <= 1).length != 1 ||
            rawDates.where((d) => d.difference(date).inDays.abs() <= 1).length != 1) {
          eligible.remove(key);
        }
      }
      final aligned = alignStills(
        eligible,
        airDates,
        finished,
        rawDates: rawDates,
        continuous:
            catalogComplete &&
            mapping.continuous &&
            seasons.length <= 1 &&
            (targetSeason ?? 1) > 0 &&
            (targetSeason == null || mapping.season == null || targetSeason == mapping.season),
        targetSeason: targetSeason,
        sameSeason: targetSeason != null && targetSeason == mapping.season,
        expected: episodeCount ?? snapshot.finishedCount ?? airDates.length,
      );
      // Compare against every raw episode, including rows outside this projection.
      final seen = <String>{};
      final cover = _details.cachedDetail(subjectId)?.coverUrl;
      final blocked = <String>{if (cover != null) EpisodeStillCache.imageKey(cover)};
      for (final row in snapshot.rows.values) {
        if (row.url.isEmpty) continue;
        final key = EpisodeStillCache.imageKey(row.url);
        if (!seen.add(key)) blocked.add(key);
      }
      final projected = blocked.isEmpty ? aligned : Map<int, String>.unmodifiable({
        for (final entry in aligned.entries)
          if (!blocked.contains(EpisodeStillCache.imageKey(entry.value))) entry.key: entry.value,
      });
      if (targetSeason == null || targetSeason != mapping.season || projected.isEmpty) return projected;
      final confirmed = <int>{};
      for (final entry in projected.entries) {
        final row = snapshot.rows[entry.key];
        if (row != null && row.seasonNumber == targetSeason &&
            row.episodeNumber == entry.key && row.url == entry.value &&
            EpisodeStillCache.validUrl(row.url)) {
          confirmed.add(entry.key);
        }
      }
      return AlignedEpisodeStills(projected, subjectId, targetSeason, Set.unmodifiable(confirmed));
    }

    final cached = _episodeStillsCache[subjectId];
    if (cached != null &&
        cached.mapping.snapshot.evidence == evidence &&
        _clock().isBefore(cached.mapping.snapshot.expires)) {
      return project(cached);
    }
    final original = name?.trim() ?? '';
    final clean = original
        .replaceAll(RegExp(r'[～〜~：:―—]|\s[-－]\s'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final primary = {original, clean, nameCn?.trim() ?? ''}..remove('');
    final candidates = {
      ...primary,
      if (!direct) ...stillSeasonAliases(primary, targetSeason).take(3),
      ...aliases.map((a) => a.trim()),
    }..remove('');
    if (candidates.isEmpty && !direct) return const {};
    // Share only the source directory. Each reader projects its own absolute
    // ordinals, season, catalogue completeness and dates, even on a cache miss.
    final key = (subjectId, evidence, generation);
    final task = _pending.putIfAbsent(key, () {
      final stop = Completer<void>();
      final result = _load(
        subjectId, base, evidence, official, offline, episodeCount, stop.future,
        () => !stop.isCompleted && current(),
        (signal) => resolveAniListId(
          _requests,
          original,
          candidates,
          candidates.map(normalizeStillTitle).toSet()..remove(''),
          primary,
          edition,
          targetSeason,
          airDates[1],
          year,
          episodeCount,
          format,
          BangumiAbortWatcher(signal),
          signal,
        ),
      ).whenComplete(() {
        if (identical(_pending[key]?.stop, stop)) _pending.remove(key);
      });
      return (stop: stop, readers: <Object>{}, result: result);
    });
    final reader = Object();
    task.readers.add(reader);
    try {
      final raw = await Future.any<_StillRows?>([
        task.result,
        task.stop.future.then((_) => null),
        if (abortTrigger != null) abortTrigger.then((_) => null),
      ]);
      if (raw == null || watcher.cancelled || !current()) return const {};
      return project(raw);
    } finally {
      task.readers.remove(reader);
      if (task.readers.isEmpty && identical(_pending[key]?.stop, task.stop)) {
        _pending.remove(key);
        task.stop.complete();
      }
    }
  }

  static bool _isExtra(Object? kind) {
    const extras = {'SP', 'SPECIAL', 'OVA', 'OAD', 'RECAP', 'PV', 'TRAILER'};
    return kind is String && extras.contains(kind.trim().toUpperCase());
  }

  Future<_StillRows?> _load(
    int subjectId, String base, String evidence, int? official, BangumiExternalIds? offline,
    int? episodeCount, Future<void> abortTrigger, bool Function() valid,
    Future<({int id, int? count, bool finished})?> Function(Future<void>) resolve,
  ) async {
    final watcher = BangumiAbortWatcher(abortTrigger);
    final malId = official ?? offline?.malId;
    final aniDbId = malId == null ? offline?.aniDbId : null;
    final direct = malId != null || aniDbId != null;
    final disk = await _stillDisk?.read(base, subjectId, evidence, _clock());
    if (!valid()) return null;
    if (disk != null) {
      final rawDates = disk.snapshot.rows.values.map((row) => row.date).nonNulls.toList();
      return _rememberStill(subjectId, disk, rawDates);
    }
    try {
      final match = direct ? null : await resolve(abortTrigger);
      if (await watcher.settled() || !valid()) return null;
      final rows = <int, EpisodeStillRow>{};
      final rawDates = <DateTime>[];
      var allRowsRetained = true;
      var lastNumber = 0;
      var continuous = true;
      final sourceSeasons = <int?>{};
      final episodeNumbers = <int, List<int>>{}, absoluteNumbers = <int, List<int>>{};
      final dateOnly = <int>{};
      bool validNumber(Object? raw, Map<int, List<int>> seen, int key) {
        if (raw == null) return true;
        final value = int.tryParse('$raw');
        if (value == null || value <= 0 || '$value' != '$raw') return false;
        (seen[value] ??= []).add(key);
        return true;
      }

      if (direct || match != null) {
        final body = await _requests.stillJson(
          http.AbortableRequest(
            'GET',
            Uri.https('api.ani.zip', '/mappings', {
              if (malId != null)
                'mal_id': '$malId'
              else if (aniDbId != null)
                'anidb_id': '$aniDbId'
              else
                'anilist_id': match!.id.toString(),
            }),
            abortTrigger: abortTrigger,
          ),
        );
        if (await watcher.settled() || body is! Map || body['episodes'] is! Map) {
          return null;
        }
        final mappings = body['mappings'];
        if (mappings != null && mappings is! Map) return null;
        bool agrees(String field, int? expected, {bool required = false}) {
          if (expected == null) return true;
          final actual = mappings is Map ? mappings[field] : null;
          return actual == null ? !required : '$actual' == '$expected';
        }

        if (!agrees('mal_id', malId, required: official == null) ||
            !agrees('anidb_id', offline?.aniDbId, required: aniDbId != null) ||
            !agrees('anilist_id', match?.id)) {
          return null;
        }
        // Count every raw date before discarding malformed numbers or missing
        // images. Even a row that cannot supply a still can disprove uniqueness.
        final episodes = body['episodes'] as Map;
        final images = body['images'];
        final workArt = <String>{
          if (images is List)
            for (final item in images)
              if (item case {'url': final String url}) EpisodeStillCache.imageKey(url.trim()),
        };
        for (final entry in episodes.entries) {
          final key = entry.key;
          final value = entry.value;
          if (value is! Map) continue;
          final date = parseBangumiDate(value['airDate'] ?? value['airdate']);
          if (date != null) rawDates.add(date);
          if (key is! String || !RegExp(r'^[1-9]\d*$').hasMatch(key)) continue;
          if (_isExtra(value['episodeType']) || _isExtra(value['type'])) continue;
          final number = int.tryParse(key);
          final rawSeason = value['seasonNumber'];
          final season = int.tryParse('$rawSeason');
          if (number == null ||
              (rawSeason != null && (season == null || season <= 0 || '$season' != '$rawSeason'))) {
            continue;
          }
          final local = validNumber(value['episodeNumber'], episodeNumbers, number);
          final absolute = validNumber(value['absoluteEpisodeNumber'], absoluteNumbers, number);
          if (!local || !absolute) {
            continuous = false;
            continue;
          }
          sourceSeasons.add(season);
          if (number > lastNumber) lastNumber = number;
          final image = value['image'];
          if (image is! String || !EpisodeStillCache.validUrl(image.trim()) ||
              workArt.contains(EpisodeStillCache.imageKey(image.trim()))) {
            continuous = false;
            rows[number] = (
              url: '',
              date: date,
              seasonNumber: season,
              episodeNumber: int.tryParse('${value['episodeNumber']}'),
              absoluteEpisodeNumber: int.tryParse('${value['absoluteEpisodeNumber']}'),
            );
            continue;
          }
          final uri = Uri.parse(image.trim());
          final rawPath = image.trim().split(RegExp(r'[?#]')).first;
          final safe =
              rawPath.endsWith(uri.path) &&
              !RegExp(r'/(?:[.]|%2e){1,2}/', caseSensitive: false).hasMatch(rawPath);
          rows[number] = (
            url: safe ? StreamCoverCache.normalizeEpisodeStillUri(uri).toString() : image.trim(),
            date: date,
            seasonNumber: season,
            episodeNumber: int.tryParse('${value['episodeNumber']}'),
            absoluteEpisodeNumber: int.tryParse('${value['absoluteEpisodeNumber']}'),
          );
        }
        // Evaluate the complete group, independent of the API iteration order.
        final rejected = <int>{};
        for (final group in absoluteNumbers.values) {
          if (group.length > 1) rejected.addAll(group);
        }
        for (final group in episodeNumbers.values) {
          if (group.length < 2) continue;
          final pictured = group.where((k) => rows[k]?.url.isNotEmpty == true).singleOrNull;
          if (pictured != null && group.every((k) => rows[k]?.date != null) && !rejected.contains(pictured)) {
            dateOnly.add(pictured);
          }
          rejected.addAll(group.where((k) => !dateOnly.contains(k)));
        }
        for (final key in rejected) {
          rows.remove(key);
        }
        allRowsRetained = rows.length == episodes.length;
        continuous = continuous && sourceSeasons.length == 1 && allRowsRetained;
        if (rows.isEmpty && episodes.isNotEmpty) return null;
      }
      if (!valid()) return null;
      final expected = episodeCount ?? match?.count;
      final finishedCount = match?.finished == true ? expected : null;
      final complete =
          match?.finished == true &&
          expected != null &&
          expected > 0 &&
          (match?.count == null || match?.count == expected) &&
          continuous &&
          rows.length == expected &&
          rows.keys.every((n) => n <= expected);
      final ttl = rows.isEmpty
          ? const Duration(minutes: 15)
          : complete
          ? const Duration(days: 7)
          : const Duration(hours: 1);
      final StillMapping mapping = (
        snapshot: (
          evidence: evidence,
          expires: _clock().add(ttl),
          rows: Map<int, EpisodeStillRow>.unmodifiable(rows),
          finishedCount: finishedCount,
          lastNumber: lastNumber,
        ),
        continuous: continuous,
        season: sourceSeasons.singleOrNull,
      );
      final value = _rememberStill(subjectId, mapping, rawDates, dateOnly);
      // Disk rows require a valid URL. Never persist a lossy projection
      // which would drop a conflict when this subject is opened again.
      if (allRowsRetained && rows.values.every((row) => row.url.isNotEmpty)) {
        await _stillDisk?.write(
          base,
          subjectId,
          mapping,
          () => valid() && identical(_episodeStillsCache[subjectId]?.mapping, mapping),
        );
      }
      return valid() ? value : null;
    } catch (_) {
      return null;
    }
  }
}
