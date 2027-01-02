import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:file_selector/file_selector.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import '../storage/index.dart' show SqliteLibraryRepository;
import 'bangumi/local_history_merge.dart';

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
    this.localFileRevision,
    this.strongVersionKey,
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
  /// Original source file revision (size + filesystem timestamps) used only
  /// for single unchanged source compatibility and replacement detection.
  final String? localFileRevision;
  /// Existing trusted same-version evidence supplied by a strong source or
  /// explicit user confirmation, never derived from partial MD5 alone.
  final String? strongVersionKey;
  final String? _manualTitle;

  Object get _bangumiMetadata => (
    bangumiSubjectId, bangumiChineseTitle, bangumiCoverUrl,
    failureReason, nextRetryAt, retryCount, rejectedBangumiSubjectId,
  );

  Object get _persistedFields => (
    locator, displayTitle, episodeKey, lastPosition, duration, lastOpenedAt, lastSlot,
    partialHash16Mb, localFileRevision, strongVersionKey, seriesKey, episodeNumber,
    thumbnailKey, _bangumiMetadata,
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

  // Only the immutable filename parse can be shared. Folder and binding keys depend on each entry.
  static (String, FilenameMediaClaims)? _lastTitle;
  FilenameMediaClaims get titleClaims {
    final last = _lastTitle;
    if (last != null && last.$1 == displayTitle) return last.$2;
    final claims = MediaTitleSanitizer.parseFilename(displayTitle);
    _lastTitle = (displayTitle, claims);
    return claims;
  }

  String get homeTitle {
    if (_manualTitle case final title?) return title;
    final chinese = bangumiChineseTitle?.trim();
    if (chinese != null && chinese.isNotEmpty) return chinese;
    final claims = titleClaims;
    return claims.cleanSeriesTitle.isEmpty ? claims.rawFileName : claims.cleanSeriesTitle;
  }

  String get thumbnailSourceKey => deriveThumbnailCacheKey(
    jsonEncode([normalizeHistoryLocator(locator), localFileRevision, partialHash16Mb, episodeKey, normalizedStrongVersionKey]),
  );

  String get versionToken => _localVersionToken(
        locator: locator,
        fileRevision: localFileRevision,
        partialHash16Mb: partialHash16Mb,
      );

  String? get normalizedStrongVersionKey {
    final key = strongVersionKey?.trim();
    return key == null || key.isEmpty ? null : key;
  }

  HistoryEvidence get _evidence => historyEvidence(locator, localFileRevision, episodeIdentity);

  bool conflictsWithEpisodeMetadata(MediaEpisodeIdentity? identity) =>
      identity != null && conflictingChapters(_evidence, historyEvidence(locator, null, identity));

  bool conflictsWithEpisodeIdentity(MediaEpisodeIdentity? identity) {
    if (identity == null) return false;
    final entryHash = normalizedPartialHash(partialHash16Mb);
    final queryHash = normalizedPartialHash(identity.partialFileHash16Mb);
    return entryHash != null && queryHash != null && entryHash != queryHash ||
        conflictsWithEpisodeMetadata(identity);
  }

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

  RecentWatchEntry _withBinding(ManualBangumiSeriesBinding? binding) =>
      binding == null ? this : _withMetadata(
        replaceBangumi: true,
        subjectId: binding.bangumiSubjectId,
        chineseTitle: binding.displayTitle,
        bangumiCoverUrl: binding.bangumiCoverUrl,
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
    String? localFileRevision,
    String? strongVersionKey,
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
    rejectedBangumiSubjectId: rejectedBangumiSubjectId ??
        (replaceBangumi ? null : this.rejectedBangumiSubjectId),
    localFileRevision: localFileRevision ?? this.localFileRevision,
    strongVersionKey: strongVersionKey ?? this.strongVersionKey,
    manualTitle: manualTitle,
  );

  static bool restartsAtEnd(Duration position, Duration duration) =>
      duration > const Duration(seconds: 30)
          ? position >= duration - const Duration(seconds: 15)
          : duration.inMilliseconds > 0 && position.inMilliseconds / duration.inMilliseconds >= 0.98;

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
        if (rejectedBangumiSubjectId != null) 'rejectedBangumiSubjectId': rejectedBangumiSubjectId,
        if (localFileRevision != null) 'localFileRevision': localFileRevision,
        if (strongVersionKey != null) 'strongVersionKey': strongVersionKey,
      };

  static RecentWatchEntry? fromJson(Object? raw) => _fromJson(raw, null);

  static RecentWatchEntry? _fromJson(Object? raw, DateTime? owner) {
    if (raw is! Map<Object?, Object?>) return null;
    final locator = raw['locator'];
    final displayTitle = raw['displayTitle'];
    if (locator is! String || locator.isEmpty || displayTitle is! String) return null;
    int? intField(Object? value) => value is num && value.isFinite ? value.toInt() : null;
    final posMs = intField(raw['lastPositionMs']) ?? 0;
    final durMs = intField(raw['durationMs']) ?? 0;
    final openedRaw = raw['lastOpenedAt'];
    final openedAt = (openedRaw is String ? DateTime.tryParse(openedRaw) : null) ?? DateTime.now();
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
    final rawRevision = raw['localFileRevision'];
    final rawStrong = raw['strongVersionKey'];
    final localFileRevision =
        rawRevision is String &&
                LibraryWatchRecord.isValidLocalFileRevision(rawRevision.trim())
            ? rawRevision.trim()
            : null;
    final strongVersionKey =
        rawStrong is String &&
                LibraryWatchRecord.isValidStrongVersionKey(rawStrong.trim())
            ? rawStrong.trim()
            : null;
    return RecentWatchEntry(
      locator: locator,
      displayTitle: displayTitle,
      episodeKey: episodeKey is String ? episodeKey : locator,
      lastPosition: Duration(milliseconds: posMs),
      duration: Duration(milliseconds: durMs),
      lastOpenedAt: owner != null && owner == openedAt ? owner : openedAt,
      lastSlot: intField(raw['lastSlot']) ?? 0,
      partialHash16Mb: partialHash is String ? partialHash : null,
      bangumiSubjectId: subjectId is int && subjectId > 0 ? subjectId : null,
      bangumiChineseTitle: chineseTitle is String ? chineseTitle : null,
      bangumiCoverUrl: MediaDisplayInfo.normalizeCoverUrl(raw['bangumiCoverUrl']),
      thumbnailKey: coverKey is String ? coverKey : null,
      seriesKey: seriesKey,
      episodeNumber: rawEpisodeNumber != null && rawEpisodeNumber > 0 ? rawEpisodeNumber : null,
      failureReason: reason is String && reason.trim().isNotEmpty ? reason : null,
      nextRetryAt: reason is String && reason.trim().isNotEmpty && retryAt is String
          ? DateTime.tryParse(retryAt)
          : null,
      retryCount: count is int && count > 0 ? count.clamp(1, 3) : 0,
      rejectedBangumiSubjectId: rejectedId is int && rejectedId > 0 ? rejectedId : null,
      localFileRevision: localFileRevision,
      strongVersionKey: strongVersionKey,
    );
  }
}

typedef _Side = ({String token, String scope, String? series, int? episode, String? key});
typedef _SavedWatch = ({String id, _Side side, Set<String> digests});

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
  // Immutable entry instances keep distinct IDs even when their version tokens coincide.
  final _saved = <RecentWatchEntry, _SavedWatch>{};
  final _byLocator = <String, Set<RecentWatchEntry>>{};
  final _legacyIds = <String>{};
  String? _legacyJson;
  int _savedDigestEntries = 0;
  Map<String, String> _savedTitles = {};
  Map<String, ManualBangumiSeriesBinding> _savedManual = {};
  final _retiredManual = <String, int>{};
  final String _stateFilePath;
  final bool persistToDisk;
  final List<RecentWatchEntry> _entries = <RecentWatchEntry>[];
  final Map<String, String> _displayOverrides = <String, String>{};
  Map<String, ManualBangumiSeriesBinding> _manualBangumiBindings = {};
  final Set<String> _versionConfirmations = <String>{};
  final _confirmationsBySide = <_Side, Set<String>>{};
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

  // Only synchronous progress views may see the one SQLite write in flight.
  Iterable<RecentWatchEntry> Function()? _pendingEntries;
  Iterable<RecentWatchEntry> get _visibleEntries => _pendingEntries?.call() ?? _entries;
  List<RecentWatchEntry> get entries => List.unmodifiable(_visibleEntries);

  /// The home view groups series while locator lookups retain episode progress.
  List<RecentWatchEntry> get seriesEntries => deduplicateRecentWatch(
    _visibleEntries,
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
  Map<String, String> get displayOverrides => Map.unmodifiable(_displayOverrides);

  /// Read-only snapshot of persisted series-scoped manual Bangumi bindings.
  Map<String, ManualBangumiSeriesBinding> get manualBangumiBindings =>
      Map.unmodifiable(_manualBangumiBindings);

  /// Opaque same-folder key (normalized parent directory, lowercased).
  /// Local paths only; never transmitted over the network.
  static String? seriesFolderKeyFor(String rawPath) {
    final normalized = rawPath.trim().replaceAll('\\', '/');
    if (normalized.isEmpty || normalized.contains('://')) return null;
    final dir = p.dirname(normalized);
    return dir.isEmpty || dir == '.' || dir == normalized ? null : dir.toLowerCase();
  }

  /// Derives candidate series scope keys for [entry] in precedence order.
  static List<String> scopeKeysForEntry(RecentWatchEntry entry) {
    final episodeKey = entry.episodeKey.trim();
    return ManualBangumiSeriesBinding.candidateScopeKeys(
      seriesFolderKey: seriesFolderKeyFor(entry.locator),
      normalizedSeriesTitle: entry.titleClaims.cleanSeriesTitle,
      fallbackLocatorKey: episodeKey.isEmpty ? entry.locator : episodeKey,
    );
  }

  /// Derives the primary series scope key for persisting a manual binding.
  static String primaryScopeKeyForEntry(RecentWatchEntry entry) => scopeKeysForEntry(entry).firstOrNull ?? '';

  ManualBangumiSeriesBinding? findManualBangumiBindingForEntry(RecentWatchEntry entry) =>
      _bindingFor(scopeKeysForEntry(entry), _manualBangumiBindings);

  ManualBangumiSeriesBinding? _bindingFor(
    Iterable<String> scopes, Map<String, ManualBangumiSeriesBinding> bindings,
  ) => scopes.map((key) => bindings[key]).nonNulls.firstOrNull;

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
    return key.isEmpty ? null : _manualBangumiBindings[key];
  }

  @override
  Future<void> setManualBangumiBinding(ManualBangumiSeriesBinding binding) => _ordered(() async {
    final key = binding.seriesScopeKey.trim();
    if (key.isEmpty || _manualBangumiBindings[key] == binding) return;
    _manualBangumiBindings[key] = binding;
    await _save();
  });

  @override
  Future<void> removeManualBangumiBinding(String scopeKey) => _ordered(() async {
    final key = scopeKey.trim();
    if (key.isEmpty || _manualBangumiBindings.remove(key) == null) return;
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
    return _saveBindings({
      for (final current in entriesInSameSeries(target)) current: current._withBinding(binding),
    });
  });

  /// Removes any manual Bangumi series binding associated with [target]'s
  /// series and clears cached Bangumi fields on all matching series entries so
  /// automatic matching can run fresh.
  Future<List<RecentWatchEntry>> clearManualBangumiBindingForEntry(RecentWatchEntry target) => _ordered(() async {
    final keysToRemove = <String>{...scopeKeysForEntry(target)};
    final cleared = <RecentWatchEntry, RecentWatchEntry>{};
    for (final current in entriesInSameSeries(target)) {
      keysToRemove.addAll(scopeKeysForEntry(current));
      cleared[current] = current._withMetadata(replaceBangumi: true);
    }
    if (cleared.isEmpty && !keysToRemove.any(_manualBangumiBindings.containsKey)) return const <RecentWatchEntry>[];
    keysToRemove.forEach(_manualBangumiBindings.remove);
    return _saveBindings(cleared);
  });

  static bool _isSameSeriesEntry(RecentWatchEntry a, RecentWatchEntry b) {
    if (_normalizeLocator(a.locator) == _normalizeLocator(b.locator)) return true;
    final folderA = seriesFolderKeyFor(a.locator);
    final folderB = seriesFolderKeyFor(b.locator);
    if (folderA != null && folderB != null && folderA == folderB) return true;
    final seriesA = normalizedHistorySeriesKey(a.seriesKey);
    final seriesB = normalizedHistorySeriesKey(b.seriesKey);
    if (seriesA != null && seriesB != null && seriesA == seriesB) return true;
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
      if (seasonA == null || seasonB == null || seasonA == seasonB) return true;
    }
    return false;
  }

  static String defaultStateFilePath() => VelaDataDir.current().child('vela_state.json');

  String _sortedLegacyJson() => jsonEncode(_legacyIds.toList()..sort());

  void _index(RecentWatchEntry entry, [_SavedWatch? saved]) {
    (_byLocator[_normalizeLocator(entry.locator)] ??= {}).add(entry);
    if (saved == null) return;
    _saved[entry] = saved;
    if (saved.digests.isNotEmpty) _savedDigestEntries++;
    if (saved.id.startsWith('local-r-') && _legacyIds.add(saved.id)) _legacyJson = null;
  }

  void _forget(RecentWatchEntry entry) {
    final path = _normalizeLocator(entry.locator);
    final bucket = _byLocator[path]!;
    bucket.remove(entry);
    if (bucket.isEmpty) _byLocator.remove(path);
    final saved = _saved.remove(entry);
    if (saved == null) return;
    if (saved.digests.isNotEmpty) _savedDigestEntries--;
    if (_legacyIds.remove(saved.id)) _legacyJson = null;
  }

  void _syncRetiredManual(Map<String, ManualBangumiSeriesBinding> manual, [Set<String>? scopes]) {
    for (final key in scopes ?? _savedManual.keys) {
      final old = _savedManual[key];
      if (old != null && !manual.containsKey(key)) _retiredManual[key] = old.bangumiSubjectId;
    }
    if (_retiredManual.isNotEmpty) manual.keys.forEach(_retiredManual.remove);
  }

  Future<void> load() => _ordered(() async {
    if (repository case final repo?) {
      final saved = await repo.readSnapshot((v) async => (
        history: await v.watchHistory(),
        titles: await v.displayOverrides(),
        manual: await v.manualBangumiBindings(),
      ));
      _entries.clear();
      _saved.clear();
      _byLocator.clear();
      _legacyIds.clear();
      _savedDigestEntries = 0;
      _versionConfirmations.clear();
      _confirmationsBySide.clear();
      for (final row in saved.history) {
        final entry = RecentWatchEntry.fromJson(row.toHistoryRow());
        if (entry == null) continue;
        _entries.add(entry);
        final side = _side(entry);
        final digests = historyDigests(row);
        _index(entry, (id: row.recordId, side: side, digests: digests));
        if (digests.isNotEmpty) {
          _versionConfirmations.addAll(digests);
          _confirmationsBySide.putIfAbsent(side, () => <String>{}).addAll(digests);
        }
      }
      _legacyJson = _sortedLegacyJson();
      _displayOverrides
        ..clear()
        ..addAll(saved.titles);
      _savedTitles = saved.titles;
      _syncRetiredManual(saved.manual);
      _manualBangumiBindings = Map.of(saved.manual);
      _savedManual = Map.of(saved.manual);
      return;
    }
    _entries.clear();
    _byLocator.clear();
    _displayOverrides.clear();
    _manualBangumiBindings.clear();
    _versionConfirmations.clear();
    _confirmationsBySide.clear();
    if (!persistToDisk) return;
    // VersionedFileStore returns the payload of either the versioned envelope
    // or a legacy envelope-less document, and archives only real corruption.
    final decoded = await _fileStore.read();
    if (decoded == null) return;
    final recent = decoded['recent'];
    if (recent is List<Object?>) {
      _entries.addAll(recent.map(RecentWatchEntry.fromJson).nonNulls);
    }
    _entries.sort((a, b) => b.lastOpenedAt.compareTo(a.lastOpenedAt));
    _entries.forEach(_index);
    final overrides = decoded['displayOverrides'];
    if (overrides is Map<Object?, Object?>) {
      overrides.forEach((key, value) {
        if (key is String && key.isNotEmpty && value is String && value.trim().isNotEmpty) {
          _displayOverrides[key] = value.trim();
        }
      });
    }
    final bindings = switch (decoded['manualBangumiBindings']) {
      Map<Object?, Object?> map => map.values,
      List<Object?> list => list,
      _ => const <Object?>[],
    };
    for (final binding in bindings.map(ManualBangumiSeriesBinding.fromJson).nonNulls) {
      _manualBangumiBindings[binding.seriesScopeKey] = binding;
    }
    final confirmations = decoded['versionConfirmations'];
    if (confirmations is List<Object?>) {
      for (final item in confirmations) {
        if (item is! String) continue;
        for (final digest in item.split(',')) {
          if (LibraryWatchRecord.isValidConfirmationDigests(digest)) {
            _versionConfirmations.add(digest);
          }
        }
      }
    }
  });

  /// Resume and metadata writes must only target committed history.
  RecentWatchEntry? findByLocator(String locator, {String? fileRevision, String? partialHash16Mb}) {
    final normalized = _normalizeLocator(locator);
    final revision = fileRevision?.trim();
    final queryHash = normalizedPartialHash(partialHash16Mb);
    RecentWatchEntry? hashless;
    for (final entry in _entries) {
      if (_normalizeLocator(entry.locator) != normalized) continue;
      if (revision != null && revision.isNotEmpty) {
        final storedRevision = entry.localFileRevision?.trim();
        if (storedRevision != null && storedRevision.isNotEmpty && storedRevision != revision) {
          continue;
        }
      }
      if (queryHash != null) {
        final storedHash = normalizedPartialHash(entry.partialHash16Mb);
        if (storedHash == null) hashless ??= entry;
        if (storedHash != queryHash) continue;
      }
      return entry;
    }
    return hashless;
  }

  /// Finds breakpoint/slot inheritance with strong same-version evidence.
  ///
  /// Same-chapter metadata alone, partial MD5, size, duration or timestamps
  /// never prove two locators contain the same cut. A match requires either
  /// an identical explicit [RecentWatchEntry.strongVersionKey] or an explicit
  /// unordered user confirmation for the two version tokens.
  ({RecentWatchEntry entry, MediaEpisodeMatchTier tier})?
      findExactIdentityInheritance(
    MediaEpisodeIdentity query, {
    String? excludeLocator,
    String? queryLocator,
    String? queryFileRevision,
    String? queryStrongVersionKey,
  }) {
    final excluded = excludeLocator == null ? null : _normalizeLocator(excludeLocator);
    final currentLocator = queryLocator == null ? null : _normalizeLocator(queryLocator);
    final strongKey = _normalizeStrongVersionKey(queryStrongVersionKey);
    final queryToken = queryLocator == null
        ? null
        : _localVersionToken(
            locator: queryLocator,
            fileRevision: queryFileRevision,
            partialHash16Mb: query.partialFileHash16Mb,
          );
    final metadataQuery = MediaEpisodeIdentity(
      episodeKey: query.episodeKey,
      series: query.series,
      episodeIndex: query.episodeIndex,
      episodeNumber: query.episodeNumber,
      episodeTitle: query.episodeTitle,
      dandanEpisodeId: query.dandanEpisodeId,
      partialFileHash16Mb: null,
    );
    final queryScope = chapterScopeFor(metadataQuery);
    final querySeries = normalizedHistorySeriesKey(query.series.seriesKey);
    final candidates = _entries
        .where((entry) {
          final locator = _normalizeLocator(entry.locator);
          if (excluded != null && locator == excluded) return false;
          if (currentLocator != null && locator == currentLocator) return false;
          final strongMatch = strongKey != null && entry.normalizedStrongVersionKey == strongKey;
          if (strongMatch) return true;
          if (queryToken == null || _versionConfirmations.isEmpty) return false;
          final side = _side(entry);
          final digest = _versionConfirmationDigest(
            firstToken: queryToken, firstScope: queryScope,
            secondToken: side.token, secondScope: side.scope,
          );
          if (!_versionConfirmations.contains(digest)) return false;
          // A legacy digest has no series component. Consult its actual owners
          // when either token occurs in several incompatible history rows.
          for (final owner in _confirmationsBySide.entries) {
            if (!owner.value.contains(digest)) continue;
            if (owner.key.token == side.token && owner.key != side) return false;
            if (owner.key.token == queryToken && owner.key.series != null &&
                querySeries != null && owner.key.series != querySeries) {
              return false;
            }
          }
          return true;
        })
        .toList()
      ..sort((a, b) => b.lastOpenedAt.compareTo(a.lastOpenedAt));
    final eligible = candidates
        .map((entry) => (entry: entry, identity: entry.episodeIdentity))
        .toList(growable: false);
    if (eligible.isEmpty) return null;
    final logical = _newestDistinctCandidates(
      eligible,
      (candidate) => candidate.identity,
      _logicalEpisodeKey,
    );
    final chapter = matchExactMediaEpisode(
      metadataQuery,
      logical.map((candidate) => candidate.identity),
    );
    if (chapter == null) return null;
    return (entry: _candidateWithIdentity(logical, chapter.episode), tier: chapter.tier);
  }

  /// Metadata bindings can follow confirmed episode metadata across cuts;
  /// progress and slot inheritance must use [findExactIdentityInheritance].
  ({RecentWatchEntry entry, MediaEpisodeMatchTier tier})?
      findMetadataBindingInheritance(
    MediaEpisodeIdentity query, {
    String? excludeLocator,
  }) {
    final excluded = excludeLocator == null ? null : _normalizeLocator(excludeLocator);
    // Without a hash every match tier requires the same episode number.
    final noHash = normalizedPartialHash(query.partialFileHash16Mb) == null;
    if (noHash && !_entries.any((e) => e.episodeNumber == query.episodeNumber)) return null;
    final candidates = <_EntryCandidate>[
      for (final entry in _entries)
        if (excluded == null || _normalizeLocator(entry.locator) != excluded)
          (entry: entry, identity: entry.episodeIdentity),
    ]..sort((a, b) => b.entry.lastOpenedAt.compareTo(a.entry.lastOpenedAt));
    final match = _matchEntryCandidates(query, candidates);
    return match == null ? null : (entry: match.candidate, tier: match.tier);
  }

  String versionTokenFor({
    required String locator,
    String? fileRevision,
    String? partialHash16Mb,
  }) =>
      _localVersionToken(locator: locator, fileRevision: fileRevision, partialHash16Mb: partialHash16Mb);

  String chapterScopeFor(MediaEpisodeIdentity identity) {
    final subject = _positiveIdentityId(identity.series.bangumiId);
    final number = _positiveIdentityId(identity.episodeNumber);
    if (subject != null && number != null) return 'bgm:$subject:ep:$number';
    final series = normalizedHistorySeriesKey(identity.series.seriesKey);
    if (series != null && number != null) return 'series:$series:ep:$number';
    if (subject != null) return 'bgm:$subject';
    if (series != null) return 'series:$series';
    final key = identity.episodeKey.trim().toLowerCase();
    return key.isEmpty ? '' : 'key:$key';
  }

  // Keep the wire digest compatible, but distinguish owners whose explicit
  // series or provisional keys conflict within a Bangumi scope.
  _Side _side(RecentWatchEntry entry) {
    final e = entry._evidence;
    return (
      token: entry.versionToken,
      scope: chapterScopeFor(entry.episodeIdentity),
      series: e.series,
      episode: e.episode,
      key: e.episode == null || e.subject == null && e.series == null ? e.key : null,
    );
  }

  _Side? _confirmationSide(
    String locator, String? revision, String? hash, String? explicit,
  ) {
    if (!_isLocalConfirmationLocator(locator) ||
        !LibraryWatchRecord.isValidLocalFileRevision(revision?.trim()) ||
        (hash != null && hash.trim().isNotEmpty && normalizedPartialHash(hash) == null)) {
      return null;
    }
    final entry = findByLocator(locator, fileRevision: revision, partialHash16Mb: hash);
    final owner = entry == null ? null : _side(entry);
    final requested = explicit?.trim();
    final scope = requested == null || requested.isEmpty ? owner?.scope : requested;
    if (scope == null || scope.isEmpty) return null;
    final token = versionTokenFor(locator: locator, fileRevision: revision, partialHash16Mb: hash);
    if (owner != null && owner.token == token && owner.scope == scope) return owner;
    return (token: token, scope: scope, series: null, episode: null, key: null);
  }

  ({String digest, _Side first, _Side second})? _resolveConfirmation(_Side? a, _Side? b) {
    if (a == null || b == null || a.scope != b.scope || a.token == b.token) return null;
    final digest = _versionConfirmationDigest(
      firstToken: a.token, firstScope: a.scope,
      secondToken: b.token, secondScope: b.scope,
    );
    return (digest: digest, first: a, second: b);
  }

  Future<void> confirmSameVersion({
    required String firstLocator,
    String? firstFileRevision,
    String? firstPartialHash16Mb,
    String? firstChapterScope,
    required String secondLocator,
    String? secondFileRevision,
    String? secondPartialHash16Mb,
    String? secondChapterScope,
  }) => _ordered(() async {
    final pair = _resolveConfirmation(
      _confirmationSide(firstLocator, firstFileRevision, firstPartialHash16Mb, firstChapterScope),
      _confirmationSide(secondLocator, secondFileRevision, secondPartialHash16Mb, secondChapterScope),
    );
    if (pair == null || !_versionConfirmations.add(pair.digest)) return;
    for (final side in [pair.first, pair.second]) {
      _confirmationsBySide.putIfAbsent(side, () => <String>{}).add(pair.digest);
    }
    await _save();
  });

  Future<void> revokeSameVersion({
    required String firstLocator,
    String? firstFileRevision,
    String? firstPartialHash16Mb,
    String? firstChapterScope,
    required String secondLocator,
    String? secondFileRevision,
    String? secondPartialHash16Mb,
    String? secondChapterScope,
  }) => _ordered(() async {
    final digest = _resolveConfirmation(
      _confirmationSide(firstLocator, firstFileRevision, firstPartialHash16Mb, firstChapterScope),
      _confirmationSide(secondLocator, secondFileRevision, secondPartialHash16Mb, secondChapterScope),
    )?.digest;
    if (digest == null || !_versionConfirmations.remove(digest)) return;
    for (final digests in _confirmationsBySide.values) {
      digests.remove(digest);
    }
    _confirmationsBySide.removeWhere((_, digests) => digests.isEmpty);
    await _save();
  });

  bool isSameVersionConfirmed({
    required String firstLocator,
    String? firstFileRevision,
    String? firstPartialHash16Mb,
    String? firstChapterScope,
    required String secondLocator,
    String? secondFileRevision,
    String? secondPartialHash16Mb,
    String? secondChapterScope,
  }) {
    final digest = _resolveConfirmation(
      _confirmationSide(firstLocator, firstFileRevision, firstPartialHash16Mb, firstChapterScope),
      _confirmationSide(secondLocator, secondFileRevision, secondPartialHash16Mb, secondChapterScope),
    )?.digest;
    return digest != null && _versionConfirmations.contains(digest);
  }

  Set<String> _confirmationDigestsForEntry(_Side side, List<_Side> peers) {
    final digests = _confirmationsBySide[side] ?? const <String>{};
    if (peers.isEmpty) return digests;
    final restored = {...digests};
    for (final peer in peers) {
      if (peer.token == side.token || peer.scope != side.scope) continue;
      if (peer.series != null && side.series != null && peer.series != side.series) continue;
      if (peer.episode != null && side.episode != null && peer.episode != side.episode) continue;
      final digest = _versionConfirmationDigest(
        firstToken: side.token, firstScope: side.scope,
        secondToken: peer.token, secondScope: peer.scope,
      );
      if (_versionConfirmations.contains(digest)) restored.add(digest);
    }
    return restored;
  }

  bool _keepsConfirmation(RecentWatchEntry a, RecentWatchEntry b) =>
      a.versionToken == b.versionToken &&
      chapterScopeFor(a.episodeIdentity) == chapterScopeFor(b.episodeIdentity) &&
      !conflictingChapters(a._evidence, b._evidence);

  void _replaceSide(RecentWatchEntry prior, RecentWatchEntry next) {
    final old = _side(prior);
    final side = _side(next);
    if (old == side) return;
    if (!_keepsConfirmation(prior, next)) {
      _revokeSide(old);
      return;
    }
    final digests = _confirmationsBySide.remove(old);
    if (digests != null) _confirmationsBySide[side] = digests;
  }

  void _revokeSide(_Side side) {
    final digests = _confirmationsBySide.remove(side);
    if (digests == null) return;
    _versionConfirmations.removeAll(digests);
    for (final values in _confirmationsBySide.values) {
      values.removeAll(digests);
    }
    _confirmationsBySide.removeWhere((_, values) => values.isEmpty);
  }

  Future<void> upsert(RecentWatchEntry entry) => _commit(entry, forwardOnly: false);

  /// Compare inside the ordered mutation, after any preceding load or write.
  Future<bool> advanceProgress(RecentWatchEntry entry) => _commit(entry, forwardOnly: true);

  Future<bool> _commit(RecentWatchEntry entry, {required bool forwardOnly}) => _ordered(() async {
    if (repository case final repo?) {
      // Let the previous write's listeners see its commit before previewing the next one.
      return Future.microtask(() => _saveLibrary(repo, progress: entry, forwardOnly: forwardOnly));
    }
    entry = entry._withBinding(findManualBangumiBindingForEntry(entry));
    final query = entry._evidence;
    final choice = selectHistory(query, _entries.where(
      (e) => _normalizeLocator(e.locator) == query.locator,
    ), (e) => e._evidence);
    if (choice.decision == HistoryDecision.ambiguous) return false;
    final previous = choice.target;
    if (previous != null && forwardOnly && entry.lastPosition <= previous.lastPosition) return false;
    entry = _inheritProgress(entry, previous);
    if (previous != null) {
      _replaceSide(previous, entry);
      _entries.remove(previous);
      _forget(previous);
    }
    _entries.insert(0, entry);
    _index(entry);
    while (_entries.length > 24) {
      _forget(_entries.removeLast());
    }
    await _save();
    return true;
  });

  RecentWatchEntry _inheritProgress(RecentWatchEntry entry, RecentWatchEntry? current) {
    final source = current ?? findMetadataBindingInheritance(
      entry.episodeIdentity, excludeLocator: entry.locator,
    )?.entry;
    if (source == null) return entry;
    final rejected = current?.rejectedBangumiSubjectId;
    final retired = rejected != null && entry.bangumiSubjectId == rejected;
    final subject = retired ? source.bangumiSubjectId : entry.bangumiSubjectId ?? source.bangumiSubjectId;
    return entry._withMetadata(
      replaceBangumi: retired,
      subjectId: subject,
      chineseTitle: (retired ? null : entry.bangumiChineseTitle) ?? source.bangumiChineseTitle,
      bangumiCoverUrl: (retired ? null : entry.bangumiCoverUrl) ??
          (subject == source.bangumiSubjectId ? source.bangumiCoverUrl : null),
      coverKey: entry.thumbnailKey ?? source.thumbnailKey,
      seriesKey: entry.seriesKey ?? source.seriesKey,
      episodeNumber: entry.episodeNumber ?? source.episodeNumber,
      partialHash: current?.partialHash16Mb,
      failureReason: current?.failureReason,
      nextRetryAt: current?.nextRetryAt,
      retryCount: entry.retryCount == 0 ? current?.retryCount : entry.retryCount,
      rejectedBangumiSubjectId: rejected,
    );
  }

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
    final entry = _byLocator[_normalizeLocator(locator)]?.where(
      (e) => expectedThumbnailSourceKey == null || e.thumbnailSourceKey == expectedThumbnailSourceKey,
    ).singleOrNull;
    if (entry == null) return;
    if (seriesKey != null &&
        entry.seriesKey != null &&
        normalizedHistorySeriesKey(seriesKey) != normalizedHistorySeriesKey(entry.seriesKey)) {
      return;
    }
    if (episodeNumber != null && entry.episodeNumber != null && episodeNumber != entry.episodeNumber) {
      return;
    }
    final manualSeries = findManualBangumiBindingForEntry(entry);
    if (manualSeries != null || bangumiSubjectId != null && bangumiSubjectId == entry.rejectedBangumiSubjectId) {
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
    final next = entry._withMetadata(
      subjectId: bangumiSubjectId,
      chineseTitle: bangumiChineseTitle,
      bangumiCoverUrl: bangumiCoverUrl,
      coverKey: thumbnailKey,
      seriesKey: seriesKey,
      episodeNumber: episodeNumber,
    );
    await _save({entry: next});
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
    if (updated._bangumiMetadata == current._bangumiMetadata && repository == null) return current;
    return (await _saveBindings({current: updated})).singleOrNull;
  });

  Future<List<RecentWatchEntry>> _saveBindings(Map<RecentWatchEntry, RecentWatchEntry> edits) async {
    if (repository case final repo?) {
      final results = <RecentWatchEntry>[];
      var saved = false;
      try {
        saved = await _saveLibrary(repo, edits: edits, bindingResults: results);
        return List<RecentWatchEntry>.unmodifiable(results);
      } finally {
        if (!saved) _manualBangumiBindings = Map.of(_savedManual);
      }
    }
    await _save(edits);
    return List<RecentWatchEntry>.unmodifiable(edits.values);
  }

  Future<void> remove(String locator, {RecentWatchEntry? expected}) => _ordered(() async {
    final selected = _byLocator[_normalizeLocator(locator)]?.where((e) =>
        expected == null || identical(e.lastOpenedAt, expected.lastOpenedAt) &&
            e._persistedFields == expected._persistedFields).singleOrNull;
    if (selected == null) {
      if (expected != null) throw StateError('History selection changed');
      return;
    }
    if (repository case final repo?) {
      if (!await _saveLibrary(repo, removal: selected)) throw StateError('History changed');
    } else {
      _entries.remove(selected);
      _forget(selected);
      _revokeSide(_side(selected));
      await _save();
    }
  });

  bool _wasUnbound(Set<String> scopes, int? subject) => scopes.any((key) {
    final oldId = _savedManual[key]?.bangumiSubjectId ?? _retiredManual[key];
    return oldId != null && (subject == null || subject == oldId);
  });

  Iterable<RecentWatchEntry> _previewProgress(RecentWatchEntry progress, Set<String> scopes, bool forwardOnly) {
    final binding = _bindingFor(scopes, _manualBangumiBindings);
    final unbound = binding == null && _wasUnbound(scopes, progress.bangumiSubjectId);
    final bound = unbound ? progress._withMetadata(replaceBangumi: true) : progress._withBinding(binding);
    final query = bound._evidence;
    final local = _byLocator[query.locator] ?? const <RecentWatchEntry>{};
    final choice = selectHistory(query, local, (e) => e._evidence);
    final prior = choice.target;
    if (choice.decision == HistoryDecision.ambiguous) return _entries;
    if (forwardOnly && prior != null && progress.lastPosition <= prior.lastPosition) return _entries;
    var next = _inheritProgress(bound, prior);
    if (prior?.localFileRevision case final revision? when next.localFileRevision == null) {
      next = next._withMetadata(localFileRevision: revision);
    }
    if (unbound && prior == null) next = next._withMetadata(replaceBangumi: true);
    return [next].followedBy(_entries.where((e) => !identical(e, prior)));
  }

  // The ordered caller stages progress and binding edits. Only a committed
  // transaction may replace an entry or move its saved ID and digest baseline.
  Future<bool> _saveLibrary(
    LibraryRepository repo, {
    Map<RecentWatchEntry, RecentWatchEntry> edits = const {},
    List<RecentWatchEntry>? bindingResults,
    RecentWatchEntry? removal,
    RecentWatchEntry? progress,
    bool forwardOnly = false,
  }) async {
    final single = <String>{};
    for (final values in _confirmationsBySide.values) {
      for (final digest in values) {
        if (!single.add(digest)) single.remove(digest);
      }
    }
    final peers = [
      if (single.isNotEmpty)
        for (final side in _confirmationsBySide.entries)
          if (side.value.any(single.contains)) side.key,
    ];
    final changes = <RecentWatchEntry, RecentWatchEntry?>{
      ?progress: null,
      for (final edit in edits.entries) edit.value: edit.key,
    };
    final removed = <RecentWatchEntry>{?removal};
    final ids = <String>{for (final entry in removed) _saved[entry]!.id};
    final paths = <String, HistoryIds>{};
    for (final entry in changes.keys) {
      final evidence = entry._evidence;
      final keys = historyIds(evidence);
      paths[evidence.locator] = keys;
      ids.addAll(keys.exact);
    }
    final owners = <String, RecentWatchEntry>{
      for (final path in paths.keys)
        for (final entry in _byLocator[path] ?? const <RecentWatchEntry>{})
          if (!removed.contains(entry)) _saved[entry]!.id: entry,
    };
    ids.addAll(owners.keys);
    if (_savedDigestEntries != 0 || _confirmationsBySide.isNotEmpty) {
      for (final entry in _entries) {
        if (entry == removal || entry == progress || edits.containsKey(entry)) continue;
        final saved = _saved[entry]!;
        if (saved.digests.isEmpty && _confirmationsBySide.isEmpty) continue;
        final now = _confirmationDigestsForEntry(saved.side, peers);
        if (now.length != saved.digests.length || !now.containsAll(saved.digests)) {
          changes[entry] = entry;
          ids.add(saved.id);
        }
      }
    }
    final titles = displayOverrides;
    var manual = _manualBangumiBindings;
    final scopes = progress == null ? <String>{} : scopeKeysForEntry(progress).toSet();
    final committed = <RecentWatchEntry, _SavedWatch>{}, replacements = <RecentWatchEntry, RecentWatchEntry>{};
    final revoked = <String>{}, duplicates = <String>{};
    var legacyJson = _legacyJson;
    final prefixes = {for (final path in paths.values) path.prefix};
    Future<bool> write() => SqliteLibraryRepository.saveHistory(
        repo, progress == null ? null : scopes, ids, prefixes, (tx, read) async {
      var input = progress;
      var unbound = false, legacyAbsent = false;
      ManualBangumiSeriesBinding? binding;
      Map<String, LibraryWatchRecord>? prefetched;
      if (progress != null) {
        manual = read!.bindings;
        legacyAbsent = read.legacyAbsent;
        binding = _bindingFor(scopes, manual);
        unbound = binding == null && _wasUnbound(scopes, progress.bangumiSubjectId);
        input = unbound ? progress._withMetadata(replaceBangumi: true) : progress._withBinding(binding);
        // A rebind adds only local-r- keys. Only this transaction's first read can rule them all out.
        final expand = !legacyAbsent && progress.bangumiSubjectId != input.bangumiSubjectId;
        if (expand) ids.addAll(historyBindingIds(input._evidence, base: paths[_normalizeLocator(progress.locator)]!.base));
        prefetched = expand ? await read.expanded?.call(ids, prefixes) : read.history?.call();
      }
      final existing = prefetched ?? await SqliteLibraryRepository.watchHistoryByIds(tx, ids, prefixes: prefixes);
      final groups = <String, Map<String, RecentWatchEntry>>{};
      for (final row in existing.values) {
        final stored = RecentWatchEntry.fromJson(row.toHistoryRow());
        if (stored == null) continue;
        final path = _normalizeLocator(stored.locator);
        (groups[path] ??= {})[row.recordId] = stored;
      }
      final occupied = existing.keys.toSet();
      final deletes = <String>{};
      final cleared = <String>{};
      void revoke(Set<String> digests) {
        for (final digest in digests) {
          if (!revoked.add(digest)) cleared.add(digest);
        }
      }

      for (final entry in removed) {
        final id = _saved[entry]!.id;
        final group = groups[_normalizeLocator(entry.locator)];
        final old = group?[id];
        if (group == null || old == null || old._persistedFields != entry._persistedFields) return false;
        group.remove(id);
        revoke(historyDigests(existing[id]));
        deletes.add(id);
      }
      final writes = <String, LibraryWatchRecord>{};
      for (final change in changes.entries) {
        final entry = change.key;
        var prior = change.value;
        final saved = _saved[prior];
        if (saved != null && (duplicates.contains(saved.id) || writes.containsKey(saved.id))) continue;
        final isProgress = entry == progress;
        final query = isProgress ? input!._evidence : entry._evidence;
        final group = groups[query.locator] ??= <String, RecentWatchEntry>{};
        final observed = group[saved?.id];
        final bindingEdit = bindingResults != null && edits.containsKey(prior);
        if (bindingEdit && observed?._bangumiMetadata != prior?._bangumiMetadata) return false;
        // A late writer must not recreate a removed row or follow a recycled ID.
        if (saved != null && (observed == null ||
            !sameHistoryPartition(prior!._evidence, observed._evidence))) {
          if (isProgress || bindingEdit) return false;
          continue;
        }

        String id;
        if (isProgress) {
          final choice = selectHistory(query, group.keys, (key) => group[key]!._evidence);
          if (choice.decision == HistoryDecision.ambiguous) return false;
          for (final owner in owners.entries) {
            final missing = !group.containsKey(owner.key);
            if (choice.target != null && !missing) continue;
            final previous = owner.value._evidence;
            if (sameHistoryPartition(query, previous)) return false;
            // Only a vanished ID with no disk target needs the pre/post-rebind comparison.
            if (choice.target != null || !missing) continue;
            if (sameHistoryPartition(entry._evidence, previous)) return false;
            if (binding != null && sameHistoryPartition(query, owner.value._withBinding(binding)._evidence)) {
              return false;
            }
          }
          if (!legacyAbsent && needsLegacyProbe(query, choice.decision)) {
            final raw = await SqliteLibraryRepository.legacyWatchIdsJson(tx);
            final extra = existing.keys.where((id) => id.startsWith('local-r-') && !_legacyIds.contains(id));
            final known = extra.isEmpty ? _legacyIds : {..._legacyIds, ...extra};
            final expected = identical(known, _legacyIds) ? (legacyJson ??= _sortedLegacyJson()) : null;
            if (_hasUnseenLegacyId(raw, known, expected)) return false;
          }
          id = choice.target ?? allocateHistoryId(paths[query.locator]!, occupied);
          if (choice.duplicates.isNotEmpty) {
            if (!owners.containsKey(id)) id = choice.duplicates.where(owners.containsKey).firstOrNull ?? id;
            final copies = {choice.target!, ...choice.duplicates}..remove(id);
            for (final copy in copies) {
              final a = existing[id]!;
              final b = existing[copy]!;
              if (a.sourceKey != b.sourceKey || a.seriesCanonicalId != b.seriesCanonicalId ||
                  a.metadata['md5'] != b.metadata['md5'] ||
                  a.metadata['versionConfirmationDigests'] != b.metadata['versionConfirmationDigests']) {
                return false;
              }
              if (b.lastOpenedAt.isAfter(a.lastOpenedAt)) {
                existing[id] = b;
                group[id] = group[copy]!;
              }
              group.remove(copy);
            }
            deletes.addAll(copies);
            duplicates.addAll(copies);
          }
          prior = owners[id];
          final current = group[id];
          if (current != null && forwardOnly && entry.lastPosition <= current.lastPosition) return false;
          if (prior != null && current != null) {
            final rebound = prior._withMetadata(replaceBangumi: true, subjectId: current.bangumiSubjectId);
            if (!sameHistoryPartition(rebound._evidence, current._evidence)) return false;
          }
        } else {
          // A metadata edit targets the observed identity even when it clears
          // or replaces that identity's subject. Digest edits use the same ID.
          id = saved!.id;
        }
        final old = existing[id];
        final stored = group[id];
        var incoming = isProgress ? _inheritProgress(input!, stored) : entry;
        if (isProgress && unbound && stored == null) incoming = incoming._withMetadata(replaceBangumi: true);
        // A confirmation-only write must never overwrite a concurrent binding edit.
        final row = entry == prior && !isProgress
            ? old!.toHistoryRow()
            : mergeLocalHistory(incoming.toJson(), entry.lastOpenedAt, old,
                progress: isProgress ? query : null,
                bindingEdit: bindingEdit, observed: isProgress || bindingEdit ? null : prior?.toJson());
        // Playback identifies its unresolved write by the timestamp instance.
        DateTime? owner;
        if (isProgress) {
          if (old == null || !old.lastOpenedAt.isAfter(entry.lastOpenedAt)) owner = entry.lastOpenedAt;
        } else if (stored != null && prior != null && stored._persistedFields == prior._persistedFields) {
          owner = prior.lastOpenedAt;
        }
        final effective = RecentWatchEntry._fromJson(row, owner)!;
        if (isProgress && stored != null && !sameHistoryPartition(stored._evidence, effective._evidence)) return false;
        final side = _side(effective);
        final current = historyDigests(old);
        final sameSide = current.isNotEmpty && stored != null && _keepsConfirmation(stored, effective);
        if (current.isNotEmpty && !sameSide) {
          revoke(current);
          current.clear();
        }
        // Apply only the local delta. A stale observer cannot replay a remote
        // revoke, and a cold writer cannot claim an unseen confirmation.
        final source = prior != null && _keepsConfirmation(prior, effective) ? _saved[prior] : null;
        final before = source?.digests ?? const <String>{};
        final hasLocal = _confirmationsBySide.isNotEmpty || peers.isNotEmpty;
        final local = hasLocal && (source != null || _side(incoming) == side)
            ? _confirmationDigestsForEntry(source?.side ?? side, peers)
            : const <String>{};
        if (before.isNotEmpty) current.removeAll(before.difference(local));
        if (local.isNotEmpty) current.addAll(local.difference(before));
        if (sameSide && before.isNotEmpty) cleared.addAll(historyDigests(old).difference(current));
        final merged = historyRecord(id, old, row, current);
        writes[id] = merged;
        existing[id] = merged;
        occupied.add(id);
        group[id] = effective;
        replacements[entry] = effective;
        committed[effective] = (id: id, side: side, digests: local.toSet());
      }
      for (final id in deletes) {
        await tx.removeWatch(id);
      }
      for (final row in writes.values) {
        await tx.putWatch(row);
      }
      // Only a missing counterpart needs discovery beyond this batch.
      revoked.removeAll(cleared);
      if (revoked.isNotEmpty) {
        for (final row in removeHistoryConfirmations(await tx.watchHistory(), revoked)) {
          await tx.putWatch(row);
        }
      }
      for (final key in {...titles.keys, ..._savedTitles.keys}) {
        if (titles[key] != _savedTitles[key]) await tx.setDisplayOverride(key, titles[key]);
      }
      if (progress != null) return true;
      for (final key in {...manual.keys, ..._savedManual.keys}) {
        if (manual[key] != _savedManual[key]) await tx.setManualBangumiBinding(key, manual[key]);
      }
      return true;
    });

    if (progress != null && repo is SqliteLibraryRepository) {
      // Defer metadata inheritance until a reader actually needs the preview.
      late final view = _previewProgress(progress, scopes, forwardOnly);
      _pendingEntries = () => view;
    }
    try {
      if (!await write()) return false;
      _legacyJson = legacyJson;
      if (duplicates.isNotEmpty) {
        _entries.removeWhere((entry) {
          if (!duplicates.contains(_saved[entry]?.id)) return false;
          _forget(entry);
          return true;
        });
      }
      if (removal != null) {
        _entries.remove(removal);
        _forget(removal);
        _revokeSide(_side(removal));
      }
      final inPlace = <RecentWatchEntry, RecentWatchEntry>{};
      for (final change in replacements.entries) {
        final next = change.value;
        final snapshot = committed[next]!;
        // Only the committed physical ID identifies the cached owner after a remote rebind.
        final prior = changes[change.key] ?? owners[snapshot.id];
        if (edits.containsKey(prior)) bindingResults?.add(next);
        if (prior != null) {
          _forget(prior);
          if (_confirmationsBySide.isNotEmpty) _replaceSide(prior, next);
          if (change.key != progress) inPlace[prior] = next;
        }
        if (change.key == progress) {
          if (prior != null && identical(prior, _entries.firstOrNull)) {
            _entries[0] = next;
          } else {
            if (prior != null) _entries.remove(prior);
            _entries.insert(0, next);
          }
        }
        snapshot.digests.removeAll(revoked);
        if (snapshot.digests.isNotEmpty) {
          _confirmationsBySide[snapshot.side] = snapshot.digests.toSet();
        }
      }
      if (inPlace.isNotEmpty) {
        for (var i = 0; i < _entries.length; i++) {
          _entries[i] = inPlace[_entries[i]] ?? _entries[i];
        }
      }
      committed.forEach(_index);
      _savedTitles = titles;
      _syncRetiredManual(manual, progress == null ? null : scopes);
      if (progress == null) {
        _savedManual = Map.of(manual);
      } else {
        for (final cache in [_savedManual, _manualBangumiBindings]) {
          scopes.forEach(cache.remove);
          cache.addAll(manual);
        }
      }
      return true;
    } finally {
      _pendingEntries = null;
    }
  }

  // The shared repository is owned and closed by the session after both stores drain.
  Future<void> flush() async {
    await _saveTail;
    await repository?.flush();
  }

  Future<void>? _closing;
  Future<void> close() => _closing ??= flush().whenComplete(() { RecentWatchEntry._lastTitle = null; });

  // Queue the cache mutation itself behind any cold read. Enqueuing only
  // its disk write would let load() replace the caller's newer entry.
  Future<T> _ordered<T>(Future<T> Function() action) {
    if (repository == null) return action();
    if (_closing != null) return Future.error(StateError('History closed'));
    final result = _saveTail.then((_) => action());
    _saveTail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _save([Map<RecentWatchEntry, RecentWatchEntry> edits = const {}]) async {
    if (repository case final repo?) {
      await _saveLibrary(repo, edits: edits);
      return;
    }
    for (final change in edits.entries) {
      _replaceSide(change.key, change.value);
      _entries[_entries.indexOf(change.key)] = change.value;
      _forget(change.key);
      _index(change.value);
    }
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
        if (_versionConfirmations.isNotEmpty)
          'versionConfirmations': _versionConfirmations.toList()..sort(),
      });
    } catch (_) {
      // Non-fatal persistence failure.
    }
  }

  static String _normalizeLocator(String path) => normalizeHistoryLocator(path);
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
  final queryHash = normalizedPartialHash(query.partialFileHash16Mb);
  if (queryHash != null) {
    final hashHits = distinct
        .where((c) => normalizedPartialHash(c.identity.partialFileHash16Mb) == queryHash)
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
  final hash = normalizedPartialHash(identity.partialFileHash16Mb);
  final subject = _positiveIdentityId(identity.series.bangumiId);
  final series = normalizedHistorySeriesKey(identity.series.seriesKey);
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
  final series = normalizedHistorySeriesKey(identity.series.seriesKey);
  if (subject == null && series == null) return null;
  return '${subject ?? ''}|${series ?? ''}|$number';
}

String? _normalizeStrongVersionKey(String? value) {
  final key = value?.trim();
  if (key == null || key.isEmpty) return null;
  return LibraryWatchRecord.isValidStrongVersionKey(key) ? key : null;
}

bool _isLocalConfirmationLocator(String locator) {
  final trimmed = locator.trim();
  if (trimmed.isEmpty || trimmed.contains('://')) return false;
  final scheme = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*):').firstMatch(trimmed);
  if (scheme != null && scheme.group(1)!.length > 1) return false;
  return true;
}

const legacyHistoryProbeSql = '''
  SELECT json_group_array(record_id) FROM watch_history
  WHERE record_id >= 'local-r-' AND record_id < 'local-r.' AND ? IS NOT NULL
''';

// A different JSON order or escaping still permits an exact membership check.
bool _hasUnseenLegacyId(String? raw, Set<String> known, String? expectedJson) {
  if (raw == null || (expectedJson != null && raw == expectedJson)) return false;
  final ids = jsonDecode(raw) as List<Object?>;
  return ids.length > known.length || ids.any((id) => !known.contains(id));
}

String _localVersionToken({
  required String locator,
  String? fileRevision,
  String? partialHash16Mb,
}) =>
    '${LocalWatchHistoryStore._normalizeLocator(locator)}'
    '|${fileRevision?.trim() ?? ''}'
    '|${normalizedPartialHash(partialHash16Mb) ?? ''}';

// Test diagnostic. The increment is compiled out in release builds.
int _digestCalls = 0;
int get debugVersionConfirmationDigestCalls => _digestCalls;

String _versionConfirmationDigest({
  required String firstToken,
  required String firstScope,
  required String secondToken,
  required String secondScope,
}) {
  assert(++_digestCalls > 0);
  final sides = <String>[
    '$firstToken\u0000$firstScope',
    '$secondToken\u0000$secondScope',
  ]..sort();
  return sha256
      .convert(
        utf8.encode(
          'vela-local-version-confirmation-v1\u0000'
          '${sides[0]}\u0000${sides[1]}',
        ),
      )
      .toString();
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
  static const revisionUnavailableKey = 'localFileRevisionUnavailable';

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
    String? strongVersionKey,
  }) {
    final normalized = filePath.trim().replaceAll('\\', '/');
    return _localItem(normalized, localFileRevisionFor(normalized), identity, strongVersionKey);
  }

  Future<MediaItem> createLocalPlaybackItemAsync(
    String filePath, {
    MediaEpisodeIdentity? identity,
    String? strongVersionKey,
  }) async {
    final normalized = filePath.trim().replaceAll('\\', '/');
    final revision = await localFileRevisionForAsync(normalized);
    return _localItem(normalized, revision, identity, strongVersionKey);
  }

  MediaItem _localItem(
    String normalized, String? revision, MediaEpisodeIdentity? identity, String? strongVersionKey,
  ) {
    final strongKey = _normalizeStrongVersionKey(strongVersionKey);
    final recent = _recentForLocator(
      normalized,
      identity,
      fileRevision: revision,
      strongVersionKey: strongKey,
    );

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
        'localFileRevision': ?revision,
        if (revision == null) revisionUnavailableKey: '1',
        'strongVersionKey': ?strongKey,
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
    // A failed probe cannot attest to the version behind a locator bookmark.
    if (item.metadata[revisionUnavailableKey] == '1') return MediaOpenRequest(uri: item.locator);
    final fileRevision = item.metadata['localFileRevision'];
    final strongVersionKey = item.metadata['strongVersionKey'];
    final recent = _recentForLocator(
      item.locator,
      item.episodeIdentity,
      fileRevision: fileRevision,
      strongVersionKey: strongVersionKey,
    );
    // Only the opening target changes. Keep the actual bookmark intact.
    final restart = recent == null ||
        RecentWatchEntry.restartsAtEnd(recent.lastPosition, recent.duration);
    return MediaOpenRequest(
      uri: item.locator,
      startPosition: restart ? Duration.zero : recent.lastPosition,
    );
  }

  /// Exact unchanged source revision first; cross-locator inheritance needs
  /// explicit strong evidence or user confirmation, never partial MD5 alone.
  RecentWatchEntry? _recentForLocator(
    String locator,
    MediaEpisodeIdentity? identity, {
    String? fileRevision,
    String? strongVersionKey,
  }) {
    final exact = _historyStore.findByLocator(
      locator,
      fileRevision: fileRevision,
      partialHash16Mb: identity?.partialFileHash16Mb,
    );
    if (identity == null) return exact;
    if (exact != null && !exact.conflictsWithEpisodeIdentity(identity)) {
      return exact;
    }
    return _historyStore
        .findExactIdentityInheritance(
          identity,
          excludeLocator: locator,
          queryLocator: locator,
          queryFileRevision: fileRevision,
          queryStrongVersionKey: strongVersionKey,
        )
        ?.entry;
  }

  static String? localFileRevisionFor(String filePath) {
    try {
      return _revision(File(filePath).statSync());
    } catch (_) {
      return null;
    }
  }

  static Future<String?> localFileRevisionForAsync(String filePath) async {
    try {
      return _revision(await File(filePath).stat());
    } catch (_) {
      return null;
    }
  }

  static String? _revision(FileStat stat) => stat.type != FileSystemEntityType.file ? null
      : 'size:${stat.size}:modified:${stat.modified.microsecondsSinceEpoch}:changed:${stat.changed.microsecondsSinceEpoch}';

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
