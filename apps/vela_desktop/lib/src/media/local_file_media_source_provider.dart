import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../config/versioned_file_store.dart';
import '../storage/legacy_library_migration.dart';

/// Recent watch entry stored locally for resume playback and empty-home cards.
class RecentWatchEntry {
  const RecentWatchEntry({
    required this.locator,
    required this.displayTitle,
    required this.episodeKey,
    required this.lastPosition,
    required this.duration,
    required this.lastOpenedAt,
    this.lastSlot = 0,
    this.partialHash16Mb,
    this.bangumiSubjectId,
    this.bangumiChineseTitle,
    this.bangumiCoverUrl,
    this.thumbnailKey,
    this.seriesKey,
    this.episodeNumber,
    this.failureReason,
    this.nextRetryAt,
    this.retryCount = 0,
    this.rejectedBangumiSubjectId,
    this._manualTitle,
  });

  final String locator;
  final String displayTitle;
  final String episodeKey;
  final Duration lastPosition;
  final Duration duration;
  final DateTime lastOpenedAt;
  final int lastSlot;
  final String? partialHash16Mb;
  final int? bangumiSubjectId;
  final String? bangumiChineseTitle;
  final String? bangumiCoverUrl;
  final String? thumbnailKey;
  final String? failureReason;
  final DateTime? nextRetryAt;
  final int retryCount;
  final int? rejectedBangumiSubjectId;
  final String? _manualTitle;

  Object get _bangumiMetadata => (
    bangumiSubjectId,
    bangumiChineseTitle,
    bangumiCoverUrl,
    failureReason,
    nextRetryAt,
    retryCount,
    rejectedBangumiSubjectId,
  );

  /// Confirmed identity evidence used for exact fallback. Both stay unset
  /// when the episode was only guessed from a filename; the frozen matcher
  /// must never treat a guess as an exact key.
  final String? seriesKey;
  final int? episodeNumber;

  String? get bangumiCoverKey {
    final url = bangumiCoverUrl;
    return url == null ? null : deriveThumbnailCacheKey(url);
  }

  FilenameMediaClaims get titleClaims =>
      MediaTitleSanitizer.parseFilename(displayTitle);

  String get homeTitle {
    if (_manualTitle case final title?) return title;
    final chinese = bangumiChineseTitle?.trim();
    if (chinese != null && chinese.isNotEmpty) return chinese;
    final claims = titleClaims;
    return claims.cleanSeriesTitle.isEmpty ? claims.rawFileName : claims.cleanSeriesTitle;
  }

  String get thumbnailSourceKey => deriveThumbnailCacheKey(
    '${partialHash16Mb ?? ''}\n${LocalWatchHistoryStore._normalizeLocator(locator)}',
  );

  /// Identity view for [matchExactMediaEpisode]. Only stored evidence is
  /// exposed: unconfirmed fields stay unset instead of defaulting to episode 1.
  MediaEpisodeIdentity get episodeIdentity => MediaEpisodeIdentity(
    episodeKey: episodeKey,
    series: MediaIdentity(
      canonicalId: seriesKey ?? episodeKey,
      title: displayTitle,
      bangumiId: bangumiSubjectId,
      seriesKey: seriesKey,
    ),
    episodeIndex: episodeNumber ?? 1,
    episodeNumber: episodeNumber,
    episodeTitle: displayTitle,
    partialFileHash16Mb: partialHash16Mb,
  );

  RecentWatchEntry _withMetadata({
    int? subjectId,
    String? chineseTitle,
    String? bangumiCoverUrl,
    String? coverKey,
    String? partialHash,
    String? seriesKey,
    int? episodeNumber,
    bool replaceBangumi = false,
    String? failureReason,
    DateTime? nextRetryAt,
    int? retryCount,
    int? rejectedBangumiSubjectId,
    String? manualTitle,
  }) => RecentWatchEntry(
    locator: locator,
    displayTitle: displayTitle,
    episodeKey: episodeKey,
    lastPosition: lastPosition,
    duration: duration,
    lastOpenedAt: lastOpenedAt,
    lastSlot: lastSlot,
    partialHash16Mb: partialHash16Mb ?? partialHash,
    bangumiSubjectId: replaceBangumi ? subjectId : subjectId ?? bangumiSubjectId,
    bangumiChineseTitle: replaceBangumi ? chineseTitle : chineseTitle ?? bangumiChineseTitle,
    bangumiCoverUrl: replaceBangumi ? bangumiCoverUrl : bangumiCoverUrl ??
        (subjectId == null || subjectId == bangumiSubjectId
            ? this.bangumiCoverUrl
            : null),
    thumbnailKey: coverKey ?? thumbnailKey,
    seriesKey: seriesKey ?? this.seriesKey,
    episodeNumber: episodeNumber ?? this.episodeNumber,
    failureReason: replaceBangumi ? failureReason : this.failureReason ?? failureReason,
    nextRetryAt: replaceBangumi ? nextRetryAt : this.nextRetryAt ?? nextRetryAt,
    retryCount: replaceBangumi ? retryCount ?? 0 : retryCount ?? this.retryCount,
    rejectedBangumiSubjectId: replaceBangumi
        ? rejectedBangumiSubjectId
        : this.rejectedBangumiSubjectId ?? rejectedBangumiSubjectId,
    manualTitle: manualTitle,
  );

  double get progress {
    if (duration <= Duration.zero) return 0.0;
    return (lastPosition.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'locator': locator,
        'displayTitle': displayTitle,
        'episodeKey': episodeKey,
        'lastPositionMs': lastPosition.inMilliseconds,
        'durationMs': duration.inMilliseconds,
        'lastOpenedAt': lastOpenedAt.toIso8601String(),
        'lastSlot': lastSlot,
        if (partialHash16Mb != null) 'partialHash16Mb': partialHash16Mb,
        if (bangumiSubjectId != null) 'bangumiSubjectId': bangumiSubjectId,
        if (bangumiChineseTitle != null) 'bangumiChineseTitle': bangumiChineseTitle,
        if (bangumiCoverUrl != null) 'bangumiCoverUrl': bangumiCoverUrl,
        if (thumbnailKey != null) 'thumbnailKey': thumbnailKey,
        if (seriesKey != null) 'seriesKey': seriesKey,
        if (episodeNumber != null) 'episodeNumber': episodeNumber,
        if (failureReason != null) 'failureReason': failureReason,
        if (nextRetryAt != null) 'nextRetryAt': nextRetryAt!.toIso8601String(),
        if (retryCount > 0) 'retryCount': retryCount,
        if (rejectedBangumiSubjectId != null)
          'rejectedBangumiSubjectId': rejectedBangumiSubjectId,
      };

  static RecentWatchEntry? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final locator = raw['locator'];
    final displayTitle = raw['displayTitle'];
    if (locator is! String || locator.isEmpty || displayTitle is! String) {
      return null;
    }
    int? intField(Object? value) => value is num && value.isFinite
        ? value.toInt()
        : null;
    final posMs = intField(raw['lastPositionMs']) ?? 0;
    final durMs = intField(raw['durationMs']) ?? 0;
    final openedRaw = raw['lastOpenedAt'];
    final openedAt = (openedRaw is String ? DateTime.tryParse(openedRaw) : null) ??
        DateTime.now();
    final episodeKey = raw['episodeKey'];
    final partialHash = raw['partialHash16Mb'];
    final subjectId = raw['bangumiSubjectId'];
    final chineseTitle = raw['bangumiChineseTitle'];
    final coverKey = raw['thumbnailKey'];
    final rawSeriesKey = raw['seriesKey'];
    final seriesKey = rawSeriesKey is String && rawSeriesKey.trim().isNotEmpty
        ? rawSeriesKey.trim()
        : null;
    final rawEpisodeNumber = intField(raw['episodeNumber']);
    final reason = raw['failureReason'];
    final retryAt = raw['nextRetryAt'];
    final count = raw['retryCount'];
    final rejectedId = raw['rejectedBangumiSubjectId'];
    return RecentWatchEntry(
      locator: locator,
      displayTitle: displayTitle,
      episodeKey: episodeKey is String ? episodeKey : locator,
      lastPosition: Duration(milliseconds: posMs),
      duration: Duration(milliseconds: durMs),
      lastOpenedAt: openedAt,
      lastSlot: intField(raw['lastSlot']) ?? 0,
      partialHash16Mb: partialHash is String ? partialHash : null,
      bangumiSubjectId: subjectId is int && subjectId > 0 ? subjectId : null,
      bangumiChineseTitle: chineseTitle is String ? chineseTitle : null,
      bangumiCoverUrl: MediaDisplayInfo.normalizeCoverUrl(raw['bangumiCoverUrl']),
      thumbnailKey: coverKey is String ? coverKey : null,
      seriesKey: seriesKey,
      episodeNumber:
          rawEpisodeNumber != null && rawEpisodeNumber > 0 ? rawEpisodeNumber : null,
      failureReason: reason is String && reason.trim().isNotEmpty ? reason : null,
      nextRetryAt: reason is String && reason.trim().isNotEmpty && retryAt is String
          ? DateTime.tryParse(retryAt)
          : null,
      retryCount: count is int && count > 0 ? count.clamp(1, 3) : 0,
      rejectedBangumiSubjectId: rejectedId is int && rejectedId > 0 ? rejectedId : null,
    );
  }
}

/// Persistent store for recent watched items, preferred quality slot,
/// user manual display-title overrides (`displayOverrides`), and series-scoped
/// manual Bangumi bindings (`manualBangumiBindings`) in `vela_state.json`.
class LocalWatchHistoryStore
    implements ManualTitleOverrideStore, ManualBangumiSeriesBindingStore {
  LocalWatchHistoryStore({
    String? stateFilePath,
    this.repository,
    this.persistToDisk = true,
  }) : _stateFilePath = stateFilePath ?? defaultStateFilePath();

  final LibraryRepository? repository;
  Map<String, RecentWatchEntry> _savedEntries = {};
  Map<String, String> _savedTitles = {};
  Map<String, ManualBangumiSeriesBinding> _savedManual = {};
  final String _stateFilePath;
  final bool persistToDisk;
  final List<RecentWatchEntry> _entries = <RecentWatchEntry>[];
  final Map<String, String> _displayOverrides = <String, String>{};
  final Map<String, ManualBangumiSeriesBinding> _manualBangumiBindings =
      <String, ManualBangumiSeriesBinding>{};
  Future<void> _saveTail = Future<void>.value();

  /// Schema 2 adds the confirmed `seriesKey`/`episodeNumber` evidence inside
  /// the versioned envelope. Envelope-less v0.9.6 documents still decode as
  /// legacy payloads and upgrade on the next write.
  static const int schemaVersion = 2;

  late final _fileStore = VersionedFileStore(
    file: File(_stateFilePath),
    fileName: 'vela_state.json',
    schemaVersion: schemaVersion,
  );

  List<RecentWatchEntry> get entries => List<RecentWatchEntry>.unmodifiable(_entries);

  /// The home view groups series while locator lookups retain episode progress.
  List<RecentWatchEntry> get seriesEntries => deduplicateRecentWatch(
    _entries,
    series: (entry) {
      final claims = entry.titleClaims;
      final season = claims.seasonNumber;
      final title = claims.cleanSeriesTitle;
      return (
        subjectId: entry.bangumiSubjectId,
        chineseTitle: entry.bangumiChineseTitle,
        fallbackTitle: season != null &&
                MediaTitleSanitizer.extractSeasonHint(title) == null
            ? '$title S$season'
            : title,
      );
    },
    lastOpenedAt: (entry) => entry.lastOpenedAt,
  ).map((entry) {
    final manual = getManualTitle(entry.episodeKey);
    return manual == null ? entry : entry._withMetadata(manualTitle: manual);
  }).toList(growable: false);

  /// Read-only snapshot of persisted manual display titles keyed by identityKey.
  Map<String, String> get displayOverrides =>
      Map<String, String>.unmodifiable(_displayOverrides);

  /// Read-only snapshot of persisted series-scoped manual Bangumi bindings.
  Map<String, ManualBangumiSeriesBinding> get manualBangumiBindings =>
      Map<String, ManualBangumiSeriesBinding>.unmodifiable(
        _manualBangumiBindings,
      );

  /// Opaque same-folder key (normalized parent directory, lowercased).
  /// Local paths only; never transmitted over the network.
  static String? seriesFolderKeyFor(String rawPath) {
    final normalized = rawPath.trim().replaceAll('\\', '/');
    if (normalized.isEmpty || normalized.contains('://')) return null;
    final dir = p.dirname(normalized);
    if (dir.isEmpty || dir == '.' || dir == normalized) return null;
    return dir.toLowerCase();
  }

  /// Derives candidate series scope keys for [entry] in precedence order.
  static List<String> scopeKeysForEntry(RecentWatchEntry entry) {
    final fallback = entry.episodeKey.trim().isNotEmpty
        ? entry.episodeKey.trim()
        : entry.locator;
    return ManualBangumiSeriesBinding.candidateScopeKeys(
      seriesFolderKey: seriesFolderKeyFor(entry.locator),
      normalizedSeriesTitle: entry.titleClaims.cleanSeriesTitle,
      fallbackLocatorKey: fallback,
    );
  }

  /// Derives the primary series scope key for persisting a manual binding.
  static String primaryScopeKeyForEntry(RecentWatchEntry entry) {
    final keys = scopeKeysForEntry(entry);
    return keys.isEmpty ? '' : keys.first;
  }

  ManualBangumiSeriesBinding? findManualBangumiBindingForEntry(
    RecentWatchEntry entry,
  ) {
    for (final key in scopeKeysForEntry(entry)) {
      final hit = getManualBangumiBinding(key);
      if (hit != null) return hit;
    }
    return null;
  }

  @override
  String? getManualTitle(String identityKey) => _displayOverrides[identityKey];

  @override
  Future<void> setManualTitle(String identityKey, String? customTitle) => _ordered(() async {
    if (identityKey.isEmpty) return;
    final trimmed = customTitle?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      if (_displayOverrides.remove(identityKey) == null) return;
    } else {
      if (_displayOverrides[identityKey] == trimmed) return;
      _displayOverrides[identityKey] = trimmed;
    }
    await _save();
  });

  @override
  ManualBangumiSeriesBinding? getManualBangumiBinding(String scopeKey) {
    final key = scopeKey.trim();
    if (key.isEmpty) return null;
    return _manualBangumiBindings[key];
  }

  @override
  Future<void> setManualBangumiBinding(
    ManualBangumiSeriesBinding binding,
  ) => _ordered(() async {
    final key = binding.seriesScopeKey.trim();
    if (key.isEmpty) return;
    if (_manualBangumiBindings[key] == binding) return;
    _manualBangumiBindings[key] = binding;
    await _save();
  });

  @override
  Future<void> removeManualBangumiBinding(String scopeKey) => _ordered(() async {
    final key = scopeKey.trim();
    if (key.isEmpty) return;
    if (_manualBangumiBindings.remove(key) == null) return;
    await _save();
  });

  /// Returns all persisted recent entries belonging to the same series as [target].
  List<RecentWatchEntry> entriesInSameSeries(RecentWatchEntry target) => [
    for (final entry in _entries)
      if (_isSameSeriesEntry(target, entry)) entry,
  ];

  /// Persists [binding] and immediately applies its Bangumi metadata to every
  /// recent watch entry belonging to the same series as [target].
  Future<List<RecentWatchEntry>> applyManualBangumiBinding(
    RecentWatchEntry target,
    ManualBangumiSeriesBinding binding,
  ) => _ordered(() async {
    final scopeKey = binding.seriesScopeKey.trim();
    if (scopeKey.isEmpty) return const <RecentWatchEntry>[];
    _manualBangumiBindings[scopeKey] = binding;
    final updated = <RecentWatchEntry>[];
    for (var i = 0; i < _entries.length; i++) {
      final current = _entries[i];
      if (!_isSameSeriesEntry(target, current)) continue;
      final next = current._withMetadata(
        replaceBangumi: true,
        subjectId: binding.bangumiSubjectId,
        chineseTitle: binding.displayTitle,
        bangumiCoverUrl: binding.bangumiCoverUrl,
        failureReason: null,
        nextRetryAt: null,
        retryCount: 0,
        rejectedBangumiSubjectId: null,
      );
      _entries[i] = next;
      updated.add(next);
    }
    await _save();
    return List<RecentWatchEntry>.unmodifiable(updated);
  });

  /// Removes any manual Bangumi series binding associated with [target]'s
  /// series and clears cached Bangumi fields on all matching series entries so
  /// automatic matching can run fresh.
  Future<List<RecentWatchEntry>> clearManualBangumiBindingForEntry(
    RecentWatchEntry target,
  ) => _ordered(() async {
    final keysToRemove = <String>{...scopeKeysForEntry(target)};
    final cleared = <RecentWatchEntry>[];
    for (var i = 0; i < _entries.length; i++) {
      final current = _entries[i];
      if (!_isSameSeriesEntry(target, current)) continue;
      keysToRemove.addAll(scopeKeysForEntry(current));
      final next = current._withMetadata(
        replaceBangumi: true,
        subjectId: null,
        chineseTitle: null,
        bangumiCoverUrl: null,
        failureReason: null,
        nextRetryAt: null,
        retryCount: 0,
        rejectedBangumiSubjectId: null,
      );
      _entries[i] = next;
      cleared.add(next);
    }
    var removedBinding = false;
    for (final key in keysToRemove) {
      if (_manualBangumiBindings.remove(key) != null) {
        removedBinding = true;
      }
    }
    if (removedBinding || cleared.isNotEmpty) {
      await _save();
    }
    return List<RecentWatchEntry>.unmodifiable(cleared);
  });

  static bool _isSameSeriesEntry(RecentWatchEntry a, RecentWatchEntry b) {
    if (_normalizeLocator(a.locator) == _normalizeLocator(b.locator)) {
      return true;
    }
    final folderA = seriesFolderKeyFor(a.locator);
    final folderB = seriesFolderKeyFor(b.locator);
    if (folderA != null && folderB != null && folderA == folderB) {
      return true;
    }
    final seriesA = _normalizedSeriesKey(a.seriesKey);
    final seriesB = _normalizedSeriesKey(b.seriesKey);
    if (seriesA != null && seriesB != null && seriesA == seriesB) {
      return true;
    }
    final claimsA = a.titleClaims;
    final claimsB = b.titleClaims;
    final titleKeyA = ManualBangumiSeriesBinding.buildScopeKey(
      normalizedSeriesTitle: claimsA.cleanSeriesTitle,
    );
    final titleKeyB = ManualBangumiSeriesBinding.buildScopeKey(
      normalizedSeriesTitle: claimsB.cleanSeriesTitle,
    );
    if (titleKeyA.isNotEmpty && titleKeyA == titleKeyB) {
      final seasonA = claimsA.seasonNumber;
      final seasonB = claimsB.seasonNumber;
      if (seasonA == null || seasonB == null || seasonA == seasonB) {
        return true;
      }
    }
    return false;
  }

  static String defaultStateFilePath() {
    return VelaDataDir.current().child('vela_state.json');
  }

  Future<void> load() => _ordered(() async {
    if (repository case final repo?) {
      final saved = await repo.readSnapshot((v) async => (
        history: await v.watchHistory(),
        titles: await v.displayOverrides(),
        manual: await v.manualBangumiBindings(),
      ));
      _entries
        ..clear()
        ..addAll(saved.history.map((w) => RecentWatchEntry.fromJson(w.toHistoryRow()))
            .whereType<RecentWatchEntry>());
      _displayOverrides
        ..clear()
        ..addAll(saved.titles);
      _manualBangumiBindings
        ..clear()
        ..addAll(saved.manual);
      _savedEntries = _byLocator();
      _savedTitles = saved.titles;
      _savedManual = saved.manual;
      return;
    }
    _entries.clear();
    _displayOverrides.clear();
    _manualBangumiBindings.clear();
    if (!persistToDisk) return;
    // VersionedFileStore returns the payload of either the versioned envelope
    // or a legacy envelope-less document, and archives only real corruption.
    final decoded = await _fileStore.read();
    if (decoded == null) return;
    final recent = decoded['recent'];
    if (recent is List<Object?>) {
      for (final item in recent) {
        final parsed = RecentWatchEntry.fromJson(item);
        if (parsed != null) {
          _entries.add(parsed);
        }
      }
    }
    _entries.sort((a, b) => b.lastOpenedAt.compareTo(a.lastOpenedAt));
    final overrides = decoded['displayOverrides'];
    if (overrides is Map<Object?, Object?>) {
      overrides.forEach((key, value) {
        if (key is String &&
            key.isNotEmpty &&
            value is String &&
            value.trim().isNotEmpty) {
          _displayOverrides[key] = value.trim();
        }
      });
    }
    final manualBindings = decoded['manualBangumiBindings'];
    if (manualBindings is Map<Object?, Object?>) {
      manualBindings.forEach((_, value) {
        final parsed = ManualBangumiSeriesBinding.fromJson(value);
        if (parsed != null) {
          _manualBangumiBindings[parsed.seriesScopeKey] = parsed;
        }
      });
    } else if (manualBindings is List<Object?>) {
      for (final item in manualBindings) {
        final parsed = ManualBangumiSeriesBinding.fromJson(item);
        if (parsed != null) {
          _manualBangumiBindings[parsed.seriesScopeKey] = parsed;
        }
      }
    }
  });

  RecentWatchEntry? findByLocator(String locator) {
    final normalized = _normalizeLocator(locator);
    for (final entry in _entries) {
      if (_normalizeLocator(entry.locator) == normalized) {
        return entry;
      }
    }
    return null;
  }

  /// Finds the history entry that is exactly the same episode as [query].
  ///
  /// Uses the frozen `matchExactMediaEpisode` tiers over every other entry:
  /// identical content hash, confirmed `(bangumiId, episodeNumber)`, then a
  /// season-scoped `(seriesKey, episodeNumber)`. Ambiguity returns `null`
  /// instead of guessing across seasons, SP/OVA records or subject conflicts.
  ({RecentWatchEntry entry, MediaEpisodeMatchTier tier})?
      findExactIdentityInheritance(
    MediaEpisodeIdentity query, {
    String? excludeLocator,
  }) {
    final excluded =
        excludeLocator == null ? null : _normalizeLocator(excludeLocator);
    final candidates = <({RecentWatchEntry entry, MediaEpisodeIdentity identity})>[
      for (final entry in _entries)
        if (excluded == null || _normalizeLocator(entry.locator) != excluded)
          (entry: entry, identity: entry.episodeIdentity),
    ]..sort((a, b) => b.entry.lastOpenedAt.compareTo(a.entry.lastOpenedAt));
    final match = _matchEntryCandidates(query, candidates);
    return match == null ? null : (entry: match.candidate, tier: match.tier);
  }

  Future<void> upsert(RecentWatchEntry entry) => _ordered(() async {
    final previous = findByLocator(entry.locator);
    if (previous != null &&
        (previous.partialHash16Mb == null ||
            entry.partialHash16Mb == null ||
            previous.partialHash16Mb == entry.partialHash16Mb)) {
      final rejectedId = previous.rejectedBangumiSubjectId;
      final retired = rejectedId != null && entry.bangumiSubjectId == rejectedId;
      final subjectId = retired ? previous.bangumiSubjectId : entry.bangumiSubjectId;
      entry = entry._withMetadata(
        replaceBangumi: retired,
        subjectId: subjectId ?? previous.bangumiSubjectId,
        chineseTitle: (retired ? null : entry.bangumiChineseTitle) ?? previous.bangumiChineseTitle,
        bangumiCoverUrl: (retired ? null : entry.bangumiCoverUrl) ??
            (subjectId == null || subjectId == previous.bangumiSubjectId
                ? previous.bangumiCoverUrl
                : null),
        coverKey: entry.thumbnailKey ?? previous.thumbnailKey,
        partialHash: previous.partialHash16Mb,
        seriesKey: entry.seriesKey ?? previous.seriesKey,
        episodeNumber: entry.episodeNumber ?? previous.episodeNumber,
        failureReason: previous.failureReason,
        nextRetryAt: previous.nextRetryAt,
        retryCount: entry.retryCount == 0 ? previous.retryCount : entry.retryCount,
        rejectedBangumiSubjectId: previous.rejectedBangumiSubjectId,
      );
    } else if (previous == null) {
      // A replaced file (BDrip swap, moved folder, renamed release) inherits
      // the exact episode's confirmed evidence. The caller's new hash is kept,
      // so the next open takes the fast hash tier instead of falling back.
      final inherited = findExactIdentityInheritance(
        entry.episodeIdentity,
        excludeLocator: entry.locator,
      );
      if (inherited != null) {
        final source = inherited.entry;
        final subjectId = entry.bangumiSubjectId ?? source.bangumiSubjectId;
        entry = entry._withMetadata(
          subjectId: subjectId,
          chineseTitle: entry.bangumiChineseTitle ?? source.bangumiChineseTitle,
          bangumiCoverUrl: entry.bangumiCoverUrl ??
              (subjectId == source.bangumiSubjectId
                  ? source.bangumiCoverUrl
                  : null),
          coverKey: entry.thumbnailKey ?? source.thumbnailKey,
          seriesKey: entry.seriesKey ?? source.seriesKey,
          episodeNumber: entry.episodeNumber ?? source.episodeNumber,
        );
      }
    }
    final manualSeries = findManualBangumiBindingForEntry(entry);
    if (manualSeries != null) {
      entry = entry._withMetadata(
        replaceBangumi: true,
        subjectId: manualSeries.bangumiSubjectId,
        chineseTitle: manualSeries.displayTitle,
        bangumiCoverUrl: manualSeries.bangumiCoverUrl,
        failureReason: null,
        nextRetryAt: null,
        retryCount: 0,
        rejectedBangumiSubjectId: null,
      );
    }
    final normalized = _normalizeLocator(entry.locator);
    _entries.removeWhere((e) => _normalizeLocator(e.locator) == normalized);
    _entries.insert(0, entry);
    if (repository == null && _entries.length > 24) {
      _entries.removeRange(24, _entries.length);
    }
    await _save();
  });

  /// Patches async match/capture results without changing progress or order.
  Future<void> updateRecentMetadata(
    String locator, {
    String? expectedThumbnailSourceKey,
    int? bangumiSubjectId,
    String? bangumiChineseTitle,
    String? bangumiCoverUrl,
    String? thumbnailKey,
    String? seriesKey,
    int? episodeNumber,
  }) => _ordered(() async {
    final normalized = _normalizeLocator(locator);
    final index = _entries.indexWhere((e) => _normalizeLocator(e.locator) == normalized);
    if (index < 0) return;
    final entry = _entries[index];
    if (expectedThumbnailSourceKey != null &&
        entry.thumbnailSourceKey != expectedThumbnailSourceKey) {
      return;
    }
    final manualSeries = findManualBangumiBindingForEntry(entry);
    if (manualSeries != null &&
        bangumiSubjectId != null &&
        bangumiSubjectId != manualSeries.bangumiSubjectId) {
      bangumiSubjectId = null;
      bangumiChineseTitle = null;
      bangumiCoverUrl = null;
    }
    if (bangumiSubjectId != null && bangumiSubjectId == entry.rejectedBangumiSubjectId) {
      bangumiSubjectId = null;
      bangumiChineseTitle = null;
      bangumiCoverUrl = null;
    }
    if ((bangumiSubjectId == null || bangumiSubjectId == entry.bangumiSubjectId) &&
        (bangumiChineseTitle == null || bangumiChineseTitle == entry.bangumiChineseTitle) &&
        (bangumiCoverUrl == null || bangumiCoverUrl == entry.bangumiCoverUrl) &&
        (thumbnailKey == null || thumbnailKey == entry.thumbnailKey) &&
        (seriesKey == null || seriesKey == entry.seriesKey) &&
        (episodeNumber == null || episodeNumber == entry.episodeNumber)) {
      return;
    }
    _entries[index] = entry._withMetadata(
      subjectId: bangumiSubjectId,
      chineseTitle: bangumiChineseTitle,
      bangumiCoverUrl: bangumiCoverUrl,
      coverKey: thumbnailKey,
      seriesKey: seriesKey,
      episodeNumber: episodeNumber,
    );
    await _save();
  });

  /// Replaces only the binding observed by the background inspection. A
  /// concurrent screenshot or progress update can coexist with the repair.
  Future<RecentWatchEntry?> updateRecentBangumi(
    RecentWatchEntry expected, {
    int? subjectId,
    String? chineseTitle,
    String? coverUrl,
    String? failureReason,
    DateTime? nextRetryAt,
    int retryCount = 0,
    int? rejectedSubjectId,
  }) => _ordered(() async {
    final current = findByLocator(expected.locator);
    if (current == null ||
        current.thumbnailSourceKey != expected.thumbnailSourceKey ||
        current.episodeKey != expected.episodeKey ||
        current._bangumiMetadata != expected._bangumiMetadata ||
        findManualBangumiBindingForEntry(current) != null) {
      return null;
    }
    final updated = current._withMetadata(
      replaceBangumi: true,
      subjectId: subjectId,
      chineseTitle: chineseTitle,
      bangumiCoverUrl: coverUrl,
      failureReason: failureReason,
      nextRetryAt: nextRetryAt,
      retryCount: retryCount,
      rejectedBangumiSubjectId: rejectedSubjectId,
    );
    if (updated._bangumiMetadata == current._bangumiMetadata) return current;
    _entries[_entries.indexOf(current)] = updated;
    await _save();
    return updated;
  });

  Future<void> remove(String locator) => _ordered(() async {
    final normalized = _normalizeLocator(locator);
    _entries.removeWhere((e) => _normalizeLocator(e.locator) == normalized);
    await _save();
  });

  Map<String, RecentWatchEntry> _byLocator() => {
    for (final entry in _entries.reversed) locatorKey(entry.locator): entry,
  };

  // Persist only the changes made here. A stale cache must not replace
  // unrelated rows committed by another instance or a profile import.
  Future<void> _saveLibrary(LibraryRepository repo) async {
    final entries = _byLocator();
    final titles = displayOverrides;
    final manual = manualBangumiBindings;
    final changed = {...entries.keys, ..._savedEntries.keys}
        .where((k) => entries[k] != _savedEntries[k]).toList();
    await repo.transaction((tx) async {
      if (changed.isNotEmpty) {
        final existing = {
          for (final w in (await tx.watchHistory()).reversed)
            if (w.locator != null) locatorKey(w.locator!): w,
        };
        for (final key in changed) {
          final entry = entries[key];
          final old = existing[key];
          if (entry == null) {
            if (old != null) await tx.removeWatch(old.recordId);
          } else {
            final row = entry.toJson();
            if (old != null) {
              row['md5'] = old.metadata['md5'];
              if (old.lastOpenedAt.isAfter(entry.lastOpenedAt)) {
                row.addAll({
                  'lastOpenedAt': old.lastOpenedAt.toIso8601String(),
                  'lastPositionMs': old.lastPositionMs,
                  'durationMs': old.durationMs,
                  'lastSlot': old.metadata['lastSlot'],
                });
              }
            }
            await tx.putWatch(locatedWatch(row, previous: old));
          }
        }
      }
      for (final key in {...titles.keys, ..._savedTitles.keys}) {
        if (titles[key] != _savedTitles[key]) await tx.setDisplayOverride(key, titles[key]);
      }
      for (final key in {...manual.keys, ..._savedManual.keys}) {
        if (manual[key] != _savedManual[key]) await tx.setManualBangumiBinding(key, manual[key]);
      }
    });
    _savedEntries = entries;
    _savedTitles = titles;
    _savedManual = manual;
  }

  // The shared repository is owned and closed by the session after both stores drain.
  Future<void> flush() async {
    await _saveTail;
    await repository?.flush();
  }

  Future<void>? _closing;
  Future<void> close() => _closing ??= flush();

  // Queue the cache mutation itself behind any cold read. Enqueuing only
  // its disk write would let load() replace the caller's newer entry.
  Future<T> _ordered<T>(Future<T> Function() action) {
    if (repository == null) return action();
    if (_closing != null) return Future.error(StateError('History closed'));
    final result = _saveTail.then((_) => action());
    _saveTail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _save() {
    if (repository case final repo?) return _saveLibrary(repo);
    if (!persistToDisk) return Future<void>.value();
    return _saveTail = _saveTail.then((_) => _writeState());
  }

  Future<void> _writeState() async {
    try {
      await _fileStore.write(<String, Object?>{
        'recent': _entries.map((e) => e.toJson()).toList(growable: false),
        'displayOverrides': Map<String, String>.of(_displayOverrides),
        'manualBangumiBindings': <String, Object?>{
          for (final entry in _manualBangumiBindings.entries)
            entry.key: entry.value.toJson(),
        },
      });
    } catch (_) {
      // Non-fatal persistence failure.
    }
  }

  static String _normalizeLocator(String path) =>
      path.replaceAll('\\', '/').toLowerCase();
}

typedef _EntryCandidate = ({RecentWatchEntry entry, MediaEpisodeIdentity identity});

({RecentWatchEntry candidate, MediaEpisodeMatchTier tier})? _matchEntryCandidates(
  MediaEpisodeIdentity query,
  List<_EntryCandidate> candidates,
) {
  final distinct = _newestDistinctCandidates(
    candidates,
    (candidate) => candidate.identity,
    _recordEvidenceKey,
  );
  final direct = matchExactMediaEpisode(query, distinct.map((c) => c.identity));
  if (direct != null) {
    return (
      candidate: _candidateWithIdentity(distinct, direct.episode),
      tier: direct.tier,
    );
  }

  // An ambiguous hash tier must not fall through to weaker metadata tiers.
  final queryHash = _normalizedPartialHash(query.partialFileHash16Mb);
  if (queryHash != null) {
    final hashHits = distinct
        .where((c) => _normalizedPartialHash(c.identity.partialFileHash16Mb) == queryHash)
        .length;
    if (hashHits > 1) return null;
  }

  // Distinct versions of one episode are the same evidence record; only the
  // newest may answer, otherwise a third version would look ambiguous.
  final logical = _newestDistinctCandidates(
    candidates,
    (candidate) => candidate.identity,
    _logicalEpisodeKey,
  );
  if (logical.length >= distinct.length) return null;
  final fallback = matchExactMediaEpisode(query, logical.map((c) => c.identity));
  if (fallback == null) return null;
  return (
    candidate: _candidateWithIdentity(logical, fallback.episode),
    tier: fallback.tier,
  );
}

List<T> _newestDistinctCandidates<T>(
  List<T> sortedCandidates,
  MediaEpisodeIdentity Function(T) identityOf,
  String? Function(MediaEpisodeIdentity) keyOf,
) {
  final seen = <String>{};
  final kept = <T>[];
  for (final candidate in sortedCandidates) {
    final key = keyOf(identityOf(candidate));
    if (key != null && !seen.add(key)) continue;
    kept.add(candidate);
  }
  return kept;
}

RecentWatchEntry _candidateWithIdentity(
  List<_EntryCandidate> candidates,
  MediaEpisodeIdentity identity,
) =>
    candidates
        .firstWhere((candidate) => identical(candidate.identity, identity))
        .entry;

String? _recordEvidenceKey(MediaEpisodeIdentity identity) {
  final hash = _normalizedPartialHash(identity.partialFileHash16Mb);
  final subject = _positiveIdentityId(identity.series.bangumiId);
  final series = _normalizedSeriesKey(identity.series.seriesKey);
  final number = _positiveIdentityId(identity.episodeNumber);
  if (hash == null && subject == null && series == null && number == null) {
    return null;
  }
  return '${hash ?? ''}|${subject ?? ''}|${series ?? ''}|${number ?? ''}';
}

String? _logicalEpisodeKey(MediaEpisodeIdentity identity) {
  final number = _positiveIdentityId(identity.episodeNumber);
  if (number == null) return null;
  final subject = _positiveIdentityId(identity.series.bangumiId);
  final series = _normalizedSeriesKey(identity.series.seriesKey);
  if (subject == null && series == null) return null;
  return '${subject ?? ''}|${series ?? ''}|$number';
}

final _partialHashPattern = RegExp(r'^[0-9a-f]{32}$');
final _seriesWhitespacePattern = RegExp(r'\s+', unicode: true);

String? _normalizedPartialHash(String? value) {
  final hash = value?.trim().toLowerCase();
  return hash != null && _partialHashPattern.hasMatch(hash) ? hash : null;
}

String? _normalizedSeriesKey(String? value) {
  if (value == null) return null;
  final halfWidth = String.fromCharCodes(
    value.runes.map(
      (rune) => rune >= 0xff01 && rune <= 0xff5e ? rune - 0xfee0 : rune,
    ),
  ).replaceAll('\u3000', ' ');
  final key = halfWidth.trim().toLowerCase().replaceAll(_seriesWhitespacePattern, ' ');
  return key.isEmpty ? null : key;
}

int? _positiveIdentityId(int? value) => value != null && value > 0 ? value : null;

/// Contract 4 implementation for local files, drag-and-drop paths, recent watch
/// history, and 16MB partial MD5 identity resolution.
class LocalFileMediaSourceProvider
    implements MediaSourceProvider, MediaIdentityResolver {
  LocalFileMediaSourceProvider({
    required this._historyStore,
    this.defaultDirectory = '',
  });

  static const Set<String> videoExtensions = <String>{
    '.mkv',
    '.mp4',
    '.mov',
    '.avi',
    '.webm',
    '.m2ts',
    '.ts',
    '.flv',
    '.m4v',
  };

  static const Set<String> subtitleExtensions = <String>{
    '.ass',
    '.ssa',
    '.srt',
    '.vtt',
  };

  static const int partialHashByteLimit = 16 * 1024 * 1024; // 16 MiB

  final LocalWatchHistoryStore _historyStore;
  final String defaultDirectory;

  @override
  String get providerId => 'local_file';

  @override
  String get displayName => '本地文件';

  @override
  MediaSourceKind get kind => MediaSourceKind.localFile;

  @override
  bool get supportsSearch => true;

  static bool isSupportedVideoPath(String filePath) {
    final ext = p.extension(filePath).toLowerCase();
    return videoExtensions.contains(ext);
  }

  static bool isSupportedDanmakuPath(String filePath) {
    final ext = p.extension(filePath).toLowerCase();
    return ext == '.xml' || ext == '.json';
  }

  /// Natural filename ordering: `EP2` sorts before `EP10`.
  static int naturalCompare(String a, String b) {
    final ta = _naturalTokens(a.toLowerCase());
    final tb = _naturalTokens(b.toLowerCase());
    final shared = math.min(ta.length, tb.length);
    for (var i = 0; i < shared; i++) {
      final x = int.tryParse(ta[i]);
      final y = int.tryParse(tb[i]);
      final cmp = (x != null && y != null) ? x.compareTo(y) : ta[i].compareTo(tb[i]);
      if (cmp != 0) return cmp;
    }
    return ta.length.compareTo(tb.length);
  }

  static List<String> _naturalTokens(String value) => RegExp(r'\d+|\D+')
      .allMatches(value)
      .map((match) => match[0]!)
      .toList(growable: false);

  /// Lists playable videos in the same folder as [filePath], naturally sorted.
  Future<List<String>> listSiblingVideoPaths(String filePath) async {
    final normalized = filePath.trim().replaceAll('\\', '/');
    final dir = Directory(p.dirname(normalized));
    if (!await dir.exists()) return const <String>[];
    try {
      final files = <String>[];
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && isSupportedVideoPath(entity.path)) {
          files.add(entity.path.replaceAll('\\', '/'));
        }
      }
      files.sort((a, b) => naturalCompare(p.basename(a), p.basename(b)));
      return files;
    } catch (_) {
      return const <String>[];
    }
  }

  /// Opens the native OS file picker and wraps the chosen video as a [MediaItem].
  Future<MediaItem?> pickLocalVideo({String? initialDirectory}) async {
    final path = await pickLocalVideoPath(initialDirectory: initialDirectory);
    return path == null ? null : createMediaItemFromPath(path);
  }

  /// Returns the selected path as soon as the picker closes.
  Future<String?> pickLocalVideoPath({String? initialDirectory}) async {
    final dirCandidate = initialDirectory ?? defaultDirectory;
    final validDir =
        dirCandidate.isNotEmpty && await Directory(dirCandidate).exists()
            ? dirCandidate
            : null;

    final picked = await openFile(
      acceptedTypeGroups: <XTypeGroup>[
        XTypeGroup(
          label: '视频文件',
          extensions: videoExtensions
              .map((e) => e.substring(1))
              .toList(growable: false),
        ),
      ],
      initialDirectory: validDir,
    );
    return picked?.path;
  }

  /// Builds a [MediaItem] for a local file path or dropped path.
  Future<MediaItem> createMediaItemFromPath(String filePath) async {
    final normalized = filePath.trim().replaceAll('\\', '/');
    final identity = await resolveFromLocalFile(normalized);
    return createLocalPlaybackItem(normalized, identity: identity);
  }

  /// Builds the filename-based item without waiting for media identification.
  MediaItem createLocalPlaybackItem(
    String filePath, {
    MediaEpisodeIdentity? identity,
  }) {
    final normalized = filePath.trim().replaceAll('\\', '/');
    final recent = _recentForLocator(normalized, identity);

    return MediaItem(
      id: identity?.episodeKey ?? normalized,
      providerId: providerId,
      kind: kind,
      displayTitle: p.basename(normalized),
      locator: normalized,
      duration: recent?.duration,
      episodeIdentity: identity,
      metadata: <String, String>{
        if (identity != null) 'seriesTitle': identity.series.title,
        if (identity != null) 'episodeIndex': '${identity.episodeIndex}',
        if (identity?.partialFileHash16Mb != null)
          'partialHash16Mb': identity!.partialFileHash16Mb!,
      },
    );
  }

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async {
    if (folderId == null || folderId.isEmpty) {
      final items = <MediaItem>[];
      for (final entry in _historyStore.entries.take(limit)) {
        items.add(
          MediaItem(
            id: entry.episodeKey,
            providerId: providerId,
            kind: kind,
            displayTitle: entry.displayTitle,
            locator: entry.locator,
            duration: entry.duration,
          ),
        );
      }
      return MediaCatalogPage(items: items);
    }

    final dir = Directory(folderId);
    if (!await dir.exists()) {
      return const MediaCatalogPage(items: <MediaItem>[]);
    }

    final files = <FileSystemEntity>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is File && isSupportedVideoPath(entity.path)) {
        files.add(entity);
      }
    }
    files.sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));

    final items = <MediaItem>[];
    for (final file in files.take(limit)) {
      final normalized = file.path.replaceAll('\\', '/');
      items.add(
        MediaItem(
          id: normalized,
          providerId: providerId,
          kind: kind,
          displayTitle: p.basename(normalized),
          locator: normalized,
        ),
      );
    }
    return MediaCatalogPage(items: items);
  }

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async {
    final trimmed = query.trim().toLowerCase();
    final page = await browse(limit: 100);
    if (trimmed.isEmpty) return page;
    final filtered = page.items
        .where((item) =>
            item.displayTitle.toLowerCase().contains(trimmed) ||
            item.locator.toLowerCase().contains(trimmed))
        .take(limit)
        .toList(growable: false);
    return MediaCatalogPage(items: filtered);
  }

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async {
    final request = resolveLocalPlaybackStart(item);
    return MediaOpenRequest(
      uri: request.uri,
      startPosition: request.startPosition,
      autoPlay: request.autoPlay,
      externalSubtitles: await findSiblingSubtitles(item.locator),
    );
  }

  /// The player can open immediately and attach discovered subtitles later.
  MediaOpenRequest resolveLocalPlaybackStart(MediaItem item) {
    final recent = _recentForLocator(item.locator, item.episodeIdentity);
    var resumeAt = recent?.lastPosition ?? Duration.zero;
    if (recent != null &&
        recent.duration > const Duration(seconds: 30) &&
        resumeAt >= recent.duration - const Duration(seconds: 15)) {
      // Near EOF on previous play: start fresh from beginning.
      resumeAt = Duration.zero;
    }

    return MediaOpenRequest(
      uri: item.locator,
      startPosition: resumeAt,
    );
  }

  /// Exact path first; a replaced file (BDrip swap, moved folder, renamed
  /// release) falls back to the frozen exact episode matcher.
  RecentWatchEntry? _recentForLocator(
    String locator,
    MediaEpisodeIdentity? identity,
  ) {
    final exact = _historyStore.findByLocator(locator);
    if (exact != null || identity == null) return exact;
    return _historyStore.findExactIdentityInheritance(identity)?.entry;
  }

  /// Discovers external subtitle tracks in the same folder matching the video basename.
  Future<List<String>> findSiblingSubtitles(String videoPath) async {
    final file = File(videoPath);
    final dir = file.parent;
    if (!await dir.exists()) return const <String>[];

    final stem = p.basenameWithoutExtension(videoPath).toLowerCase();
    final matches = <String>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final ext = p.extension(entity.path).toLowerCase();
      if (!subtitleExtensions.contains(ext)) continue;
      final candidateStem = p.basenameWithoutExtension(entity.path).toLowerCase();
      if (candidateStem == stem || candidateStem.startsWith('$stem.')) {
        matches.add(entity.path.replaceAll('\\', '/'));
      }
    }
    matches.sort();
    return matches;
  }

  /// Looks for a local `.xml` or `.json` danmaku sidecar alongside [videoPath].
  Future<String?> findSiblingDanmakuSidecar(String videoPath) async {
    final dir = File(videoPath).parent;
    if (!await dir.exists()) return null;
    final stem = p.basenameWithoutExtension(videoPath);
    for (final ext in const <String>['.xml', '.json']) {
      final candidate = File(p.join(dir.path, '$stem$ext'));
      if (await candidate.exists()) {
        return candidate.path.replaceAll('\\', '/');
      }
    }
    return null;
  }

  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) =>
      resolveLocalFileIdentity(filePath);

  /// Path-only worker entry point for the desktop playback isolate.
  static Future<MediaEpisodeIdentity?> resolveLocalFileIdentity(
    String filePath,
  ) async {
    final normalized = filePath.trim().replaceAll('\\', '/');
    if (normalized.isEmpty) return null;

    final fileName = p.basenameWithoutExtension(normalized);
    final parsed = parseTitleAndEpisode(fileName);
    final claims = MediaTitleSanitizer.parseFilename(fileName);
    final confirmed = _confirmedLocalClaims(fileName, claims);
    final partialHash = await computePartial16MbMd5(normalized);
    final episodeKey = partialHash != null
        ? 'md5-$partialHash'
        : 'local-${md5.convert(utf8.encode(normalized.toLowerCase()))}';

    return MediaEpisodeIdentity(
      episodeKey: episodeKey,
      series: MediaIdentity(
        canonicalId: parsed.title.toLowerCase(),
        title: parsed.title,
        seriesKey: confirmed.seriesKey,
      ),
      episodeIndex: parsed.episodeNumber ?? 1,
      episodeNumber: confirmed.episodeNumber,
      episodeTitle: fileName,
      partialFileHash16Mb: partialHash,
    );
  }

  /// Only unambiguous filename claims become exact identity evidence. Season
  /// and installment markers stay verbatim so a different season or an SP can
  /// never answer another record's tier-3 match.
  static ({String? seriesKey, int? episodeNumber}) _confirmedLocalClaims(
    String fileName,
    FilenameMediaClaims claims,
  ) {
    final title = claims.cleanSeriesTitle.trim();
    final episode = claims.episodeNumber;
    if (title.isEmpty ||
        episode == null ||
        episode <= 0 ||
        claims.isSpecialOrExtra ||
        _hasMergedEpisodeClaims(fileName)) {
      return (seriesKey: null, episodeNumber: null);
    }
    final season = claims.seasonNumber;
    final seriesKey = season != null &&
            season > 0 &&
            MediaTitleSanitizer.extractSeasonHint(title) == null
        ? '$title S$season'
        : title;
    return (seriesKey: seriesKey, episodeNumber: episode);
  }

  static final RegExp _mergedSeparatorPair = RegExp(
    r'(?<!\d)\d{1,4}(?:v\d+)?\s*[&+,，、]\s*\d{1,4}(?!\d)',
    caseSensitive: false,
  );
  static final RegExp _mergedSpacePair = RegExp(
    r'(?:^|[\s._\-\[（(])\d{1,4}(?:v\d+)?\s+\d{1,4}(?:v\d+)?(?=$|[\s._\-\]）)])',
    caseSensitive: false,
  );
  static final RegExp _batchMarker = RegExp(
    r'合集|全集|总集篇|總集篇|全\s*\d+\s*[话話集回]|batch|season\s*pack|complete',
    caseSensitive: false,
  );
  static final RegExp _bracketEpisodeToken = RegExp(r'\[(\d{1,4})(?:v\d+)?\]');

  /// Rejects merged batches and multi-episode tokens that the sanitizer may
  /// still reduce to one number (`05 & 06`, `05 06`, `[05][06]`).
  static bool _hasMergedEpisodeClaims(String fileName) {
    final stem = MediaTitleSanitizer.stripVideoExtension(
      MediaTitleSanitizer.stripDirectory(fileName),
    );
    final normalized = _normalizeGuardDigits(stem).replaceAll('_', ' ');
    if (_batchMarker.hasMatch(normalized) ||
        _mergedSeparatorPair.hasMatch(normalized) ||
        _mergedSpacePair.hasMatch(normalized)) {
      return true;
    }
    final bracketed = _bracketEpisodeToken
        .allMatches(normalized)
        .map((match) => match.group(1))
        .whereType<String>()
        .toSet();
    return bracketed.length > 1;
  }

  static String _normalizeGuardDigits(String input) {
    return String.fromCharCodes(
      input.codeUnits.map(
        (unit) => unit >= 0xff10 && unit <= 0xff19 ? unit - 0xff10 + 0x30 : unit,
      ),
    );
  }

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async {
    if (item.episodeIdentity != null) return item.episodeIdentity;
    if (item.kind == MediaSourceKind.localFile) {
      return resolveFromLocalFile(item.locator);
    }
    return null;
  }

  /// Computes the 16MB head MD5 hash used by DanDanPlay / `uosc_danmaku`.
  static Future<String?> computePartial16MbMd5(String filePath) async {
    final file = File(filePath);
    try {
      if (!await file.exists()) return null;
      final length = await file.length();
      if (length <= 0) return null;
      final limit = length < partialHashByteLimit ? length : partialHashByteLimit;
      final digest = await md5.bind(file.openRead(0, limit)).first;
      return digest.toString();
    } catch (_) {
      return null;
    }
  }

  /// Extracts clean series title and episode number from common anime filenames.
  /// Extracts clean series title, season and episode from a local filename.
  static ({String title, int? seasonNumber, int? episodeNumber})
      parseTitleAndEpisode(String rawFileStem) {
    final parsed = MediaTitleSanitizer.parseFilename(rawFileStem);
    return (
      title: parsed.cleanSeriesTitle,
      seasonNumber: parsed.seasonNumber,
      episodeNumber: parsed.episodeNumber,
    );
  }
}
