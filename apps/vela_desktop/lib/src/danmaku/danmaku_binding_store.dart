import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import '../config/versioned_file_store.dart';
import '../storage/legacy_library_migration.dart';
import '../storage/library_recovery.dart';

/// Disk-backed [DanmakuBindingCacheStore] for `(MediaIdentity, episodeKey)`
/// episode bindings and the optional desktop danmaku preferences.
///
/// With a library, only preferences remain in the JSON file. Binding rows
/// and local identity evidence are owned by the repository.
///
/// The legacy mode owns its own file
/// (`%LOCALAPPDATA%\Vela\vela_danmaku_bindings.json`) instead of sharing
/// `vela_state.json`: watch history is rewritten on every progress tick, while
/// bindings change once per episode resolution, so sharing one document would
/// couple two unrelated write cadences and risk one schema clobbering the
/// other.
///
/// LRU eviction is delegated to [InMemoryDanmakuBindingCacheStore] so the
/// on-disk file can never grow past `maxEntries` records. Corrupt or partially
/// valid documents are tolerated. Cold-start reads preserve concurrent writes.
/// Explicit reloads replace the snapshot, even if the file is missing or
/// corrupt. Individually malformed or expired records are dropped.
class DiskDanmakuBindingStore
    implements DanmakuBindingCacheStore, DanmakuSeriesBindingStore {
  DiskDanmakuBindingStore({
    String? filePath,
    this.repository,
    this.persistToDisk = true,
    int maxEntries = 256,
    int maxSeriesEntries = 128,
    this.writeBarrier,
  })  : _filePath = filePath ?? libraryRoot(repository).child('vela_danmaku_bindings.json'),
        _memory = InMemoryDanmakuBindingCacheStore(
          maxEntries: maxEntries,
          maxSeriesEntries: maxSeriesEntries,
        );

  final LibraryRepository? repository;
  final String _filePath;
  Map<String, DanmakuEpisodeBinding> _savedEpisodes = {};
  Map<String, DanmakuSeriesBinding> _savedSeries = {};
  Future<void> _mutations = Future.value();
  Future<void>? _closing;

  Future<T> _mutate<T>(Future<T> Function() action) {
    if (_closing != null) return Future.error(StateError('Bindings closed'));
    final result = _mutations.then((_) async {
      // Legacy writes register their pending temp file before _writeOnce
      // awaits the cold read. Keep that ordering while serializing reloads.
      if (repository != null) await load();
      return action();
    });
    _mutations = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> flush() async {
    await _mutations;
    await _loadFuture;
    await _pendingWrite;
    await repository?.flush();
  }

  // Session owns the shared connection.
  Future<void> close() => _closing ??= flush();
  late final _fileStore = VersionedFileStore(
    file: File(_filePath),
    fileName: 'vela_danmaku_bindings.json',
    schemaVersion: schemaVersion,
    writeEnvelope: false,
  );
  final bool persistToDisk;
  final InMemoryDanmakuBindingCacheStore _memory;

  /// Test seam only: when non-null, [_writeOnce] awaits it before touching the
  /// filesystem. It lets a unit test hold a write at the temp-file step and
  /// prove that the load-time sweep never deletes a live `$filePath.tmp`.
  /// Production code always leaves this `null`.
  final Future<void>? writeBarrier;
  Future<void>? _loadFuture;
  Future<void>? _pendingWrite;
  bool _loaded = false;
  Map<String, Object?>? _danmakuPreferences;
  List<DanmakuSourceStateEntry> _danmakuSourceStates =
      const <DanmakuSourceStateEntry>[];
  final Map<String, DanmakuDirectTargetBinding> _directTargets =
      <String, DanmakuDirectTargetBinding>{};

  /// Confirmed identity evidence per binding, persisted in the same document.
  /// Lets a replaced file (BDrip swap, release-group rename) inherit its
  /// episode binding through the frozen exact matcher.
  final Map<String, _BindingIdentity> _identityIndex =
      <String, _BindingIdentity>{};

  Map<String, Object?>? get danmakuPreferences => _danmakuPreferences;

  List<DanmakuSourceStateEntry> get danmakuSourceStates => _danmakuSourceStates;

  Future<void> saveDanmakuPreferences(Map<String, Object?> preferences) => _mutate(() async {
    _danmakuPreferences = Map.unmodifiable(_sanitizeDanmakuPreferences(preferences));
    await _persistDocumentMetaOnlyOrFull();
  });

  /// The import transaction already wrote the merged document. Saving here
  /// would overwrite the imported preferences with our pre-import snapshot.
  void applyImportedSourceStates(List<DanmakuSourceStateEntry> states) {
    _danmakuSourceStates = _sanitizeSourceStates(states);
  }

  /// Persists per-source enable/disable states (`danmakuSourceStates`),
  /// stripping invalid or risky entries.
  Future<void> saveDanmakuSourceStates(List<DanmakuSourceStateEntry> states) =>
      _mutate(() async {
        _danmakuSourceStates = _sanitizeSourceStates(states);
        await _persistDocumentMetaOnlyOrFull();
      });

  /// Updates or inserts one source toggle in [danmakuSourceStates].
  Future<void> setDanmakuSourceEnabled(String sourceKey, bool enabled) =>
      _mutate(() async {
        final trimmed = sourceKey.trim();
        if (!_isSafeSourceKey(trimmed)) return;
        final next = <DanmakuSourceStateEntry>[
          for (final entry in _danmakuSourceStates)
            if (entry.sourceKey != trimmed) entry,
          DanmakuSourceStateEntry(sourceKey: trimmed, enabled: enabled),
        ];
        _danmakuSourceStates = List<DanmakuSourceStateEntry>.unmodifiable(next);
        await _persistDocumentMetaOnlyOrFull();
      });

  DanmakuDirectTargetBinding? getDirectTarget(DanmakuBindingKey key) {
    if (!key.isValid) return null;
    if (!_loaded) warmUp();
    return _directTargets[key.storageKey];
  }

  /// Persists only safe platform identity (`platformId` + `canonicalTargetKey`)
  /// for a direct URL load — never raw URLs, queries, or credentials.
  Future<void> putDirectTarget(DanmakuDirectTargetBinding binding) =>
      _mutate(() async {
        if (!binding.isSafeToPersist) return;
        _directTargets[binding.key.storageKey] = binding;
        await _persistDocumentMetaOnlyOrFull();
      });

  Future<void> removeDirectTarget(DanmakuBindingKey key) => _mutate(() async {
    if (!_loaded) await load();
    if (_directTargets.remove(key.storageKey) != null) {
      await _persistDocumentMetaOnlyOrFull();
    }
  });

  Future<void> _persistDocumentMetaOnlyOrFull() async {
    if (repository == null) {
      await _persist();
    } else if (persistToDisk || repository != null) {
      await withLibraryLock(
        File(p.join(File(_filePath).parent.path, 'library', '.profile.lock')),
        () => _fileStore.write(_buildLibraryMetaPayload()),
      );
    }
  }

  Map<String, Object?> _buildLibraryMetaPayload() => <String, Object?>{
    'version': schemaVersion,
    'danmakuPreferences': ?_danmakuPreferences,
    if (_danmakuSourceStates.isNotEmpty)
      'danmakuSourceStates': [
        for (final entry in _danmakuSourceStates) entry.toJson(),
      ],
    if (_directTargets.isNotEmpty)
      'directTargetBindings': [
        for (final entry in _directTargets.values) entry.toJson(),
      ],
  };

  /// Path of the JSON document backing this store.
  String get filePath => _filePath;

  /// Number of currently cached episode bindings.
  int get length => _memory.length;

  /// Number of currently cached series bindings.
  int get seriesLength => _memory.seriesLength;

  /// Whether the one-shot disk read has completed.
  bool get isLoaded => _loaded;

  static const int schemaVersion = 1;

  static String defaultFilePath() {
    return VelaDataDir.current().child('vela_danmaku_bindings.json');
  }

  /// Loads the persisted document once. Safe to call repeatedly and safe to
  /// await from the controller before the first auto-load.
  Future<void> load() => _loadFuture ??= _loadFromDisk();

  /// Bypass both the one-shot load and DesktopLibrary's ready future.
  Future<void> reload() => _mutate(() async {
    if (!persistToDisk && repository == null) return;
    await _loadFuture;
    await _pendingWrite;
    await _loadFromDisk(replace: true);
  });

  void _resetMetadata() {
    _danmakuPreferences = null;
    _danmakuSourceStates = const [];
    _directTargets.clear();
    _identityIndex.clear();
  }

  /// Starts the one-shot disk read without blocking the caller, so a cold
  /// start never waits on disk before showing local danmaku.
  void warmUp() {
    if (_loadFuture == null) {
      unawaited(_loadFuture = _loadFromDisk());
    }
  }

  Map<String, DanmakuEpisodeBinding> _episodes() => {
    for (final b in _memory.exportAll()) b.key.storageKey: b,
  };

  Map<String, DanmakuSeriesBinding> _series() => {
    for (final b in _memory.exportAllSeries()) b.storageKey: b,
  };

  Future<void> _loadFromDisk({bool replace = false}) async {
    if (repository case final repo?) {
      final saved = await repo.readSnapshot((v) async => (
        episodes: await v.episodeBindings(),
        series: await v.seriesBindings(),
        evidence: v is BindingEvidenceView
            ? await (v as BindingEvidenceView).bindingEvidence() : const <HistoryRow>[],
      ));
      final metaDoc = await _fileStore.read(sweepTemp: false);
      if (replace) _resetMetadata();
      final prefs = metaDoc?['danmakuPreferences'];
      if (prefs is Map<String, Object?>) {
        _danmakuPreferences ??= Map.unmodifiable(_sanitizeDanmakuPreferences(prefs));
      }
      if (_danmakuSourceStates.isEmpty) {
        _danmakuSourceStates = _parseSourceStates(metaDoc?['danmakuSourceStates']);
      }
      _importDirectTargets(metaDoc?['directTargetBindings']);
      final now = DateTime.now();
      _memory.importAll(saved.episodes.where((b) => !b.isExpired(now)));
      _memory.importAllSeries(saved.series.where((b) => !b.isExpired(now)));
      _savedEpisodes = _episodes();
      _savedSeries = _series();
      for (final row in saved.evidence) {
        final record = _BindingIdentity.fromJson(row);
        if (record != null) _identityIndex[record.storageKey] = record;
      }
      _loaded = true;
      return;
    }
    if (persistToDisk) {
      try {
        // A write waiting for this initial load owns the existing temp file.
        final decoded = await _fileStore.read(sweepTemp: _pendingWrite == null);
        if (replace) {
          _resetMetadata();
          _memory.importAll(const []);
          _memory.importAllSeries(const []);
        }
        if (decoded != null) {
          final preferences = decoded['danmakuPreferences'];
          if (preferences is Map<String, Object?>) {
            _danmakuPreferences ??=
                Map.unmodifiable(_sanitizeDanmakuPreferences(preferences));
          }
          if (_danmakuSourceStates.isEmpty) {
            _danmakuSourceStates =
                _parseSourceStates(decoded['danmakuSourceStates']);
          }
          _importDirectTargets(decoded['directTargetBindings']);
          final now = DateTime.now();
          final rawBindings = decoded['bindings'];
          if (rawBindings is List<Object?>) {
            final parsed = <DanmakuEpisodeBinding>[];
            for (final raw in rawBindings) {
              final binding = DanmakuEpisodeBinding.fromJson(raw);
              if (binding == null) continue;
              if (binding.isExpired(now)) continue;
              parsed.add(binding);
            }
            // A `put` can land while this read is in flight. Snapshot the
            // in-memory bindings first and replay them after the import so
            // the disk snapshot can never clobber a cold-start write.
            final currentWrites = _memory.exportAll();
            _memory.importAll(<DanmakuEpisodeBinding>[
              ...parsed,
              ...currentWrites,
            ]);
          }
          final rawSeriesBindings = decoded['seriesBindings'];
          if (rawSeriesBindings is List<Object?>) {
            final parsedSeries = <DanmakuSeriesBinding>[];
            for (final raw in rawSeriesBindings) {
              final seriesBinding = DanmakuSeriesBinding.fromJson(raw);
              if (seriesBinding == null) continue;
              if (seriesBinding.isExpired(now)) continue;
              parsedSeries.add(seriesBinding);
            }
            final currentSeriesWrites = _memory.exportAllSeries();
            _memory.importAllSeries(<DanmakuSeriesBinding>[
              ...parsedSeries,
              ...currentSeriesWrites,
            ]);
          }
          final rawIdentityIndex = decoded['identityIndex'];
          if (rawIdentityIndex is List<Object?>) {
            final parsedIdentities = <String, _BindingIdentity>{};
            for (final raw in rawIdentityIndex) {
              final record = _BindingIdentity.fromJson(raw);
              if (record == null) continue;
              parsedIdentities[record.storageKey] = record;
            }
            // Replay index writes that landed while the read was in flight.
            final currentIdentities =
                Map<String, _BindingIdentity>.of(_identityIndex);
            _identityIndex
              ..clear()
              ..addAll(parsedIdentities)
              ..addAll(currentIdentities);
          }
        }
      } catch (_) {
        // A malformed record must never block auto-load. Never roll back to
        // an old snapshot over writes made during the initial read.
      }
    }
    _loaded = true;
  }

  // Volatile sessions can display their current selection through get().
  // This slot never enters the LRU, inheritance, export or either disk format.
  DanmakuEpisodeBinding? _preview;
  void showPreview(DanmakuEpisodeBinding? preview) {
    if (!persistToDisk && repository == null) _preview = preview;
  }

  DanmakuEpisodeBinding? confirmed(DanmakuBindingKey key) => _memory.get(key);

  @override
  DanmakuEpisodeBinding? get(DanmakuBindingKey key) {
    if (!_loaded) warmUp();
    return confirmed(key) ?? (_preview?.key == key ? _preview : null);
  }

  @override
  Future<void> put(DanmakuEpisodeBinding binding) => _mutate(() async {
    if (_directTargets.remove(binding.key.storageKey) != null && repository != null) {
      await _persistDocumentMetaOnlyOrFull();
    }
    await _memory.put(binding);
    _recordIdentity(
      storageKey: binding.key.storageKey,
      mediaCanonicalId: binding.mediaCanonicalId,
      episodeKey: binding.episodeKey,
      partialHash16Mb: _hashFromEpisodeKey(binding.episodeKey),
    );
    await _persist(requireSave: binding.isManual);
  });

  /// Stores [binding] together with the confirmed identity evidence used to
  /// inherit it when the file is replaced (BDrip swap, group rename).
  Future<void> putWithIdentity(
    DanmakuEpisodeBinding binding,
    MediaEpisodeIdentity identity,
  ) => _mutate(() async {
    if (_directTargets.remove(binding.key.storageKey) != null && repository != null) {
      await _persistDocumentMetaOnlyOrFull();
    }
    await _memory.put(binding);
    _recordIdentity(
      storageKey: binding.key.storageKey,
      mediaCanonicalId: binding.mediaCanonicalId,
      episodeKey: binding.episodeKey,
      partialHash16Mb: _normalizedPartialHash(identity.partialFileHash16Mb) ??
          _hashFromEpisodeKey(binding.episodeKey),
      seriesKey: _normalizedSeriesKeyValue(identity.series.seriesKey),
      episodeNumber: _positiveIdentityId(identity.episodeNumber),
      bangumiId: _positiveIdentityId(identity.series.bangumiId ??
          int.tryParse(identity.series.externalIds['bangumi'] ?? '')),
    );
    await _persist(requireSave: binding.isManual);
  });

  /// A catalogue id from the sidecar is never a Bangumi subject id.
  /// Share an offline body only when the stored subject and logical episode
  /// agree, and never guess between multiple library projections.
  DanmakuBindingKey? archiveKeyForSubject(int subject, String episode) {
    final matches = _identityIndex.values.where((record) =>
        record.bangumiId == subject && record.episodeKey == episode);
    if (matches.length != 1) return null;
    return DanmakuBindingKey(mediaCanonicalId: matches.single.mediaCanonicalId,
        episodeKey: episode);
  }

  bool conflictsWithSubject(DanmakuBindingKey key, int? subject) {
    final previous = _identityIndex[key.storageKey]?.bangumiId;
    return subject != null && previous != null && previous != subject;
  }

  /// Exact-key lookup first; on a miss, inherits the unique exact episode
  /// match from another file and re-keys it under [key].
  ///
  /// Returns `null` when no tier matches or the match is ambiguous (multiple
  /// subjects under one series key, several records at the same tier), so a
  /// different season, SP/OVA or conflicting Bangumi ID is never borrowed.
  Future<DanmakuEpisodeBinding?> resolveInherited({
    required DanmakuBindingKey key,
    required MediaEpisodeIdentity identity,
  }) async {
    if (!key.isValid) return null;
    await load();
    final direct = confirmed(key);
    if (direct != null) return direct;

    final now = DateTime.now();
    final bindings = <String, DanmakuEpisodeBinding>{
      for (final binding in _memory.exportAll())
        binding.key.storageKey: binding,
    };
    final candidates = <_BindCandidate>[];
    final season = RegExp(r'^s(\d+)e\d+$', caseSensitive: false);
    final expectedSeason = season.firstMatch(key.episodeKey)?[1];
    for (final record in _identityIndex.values) {
      final recordedSeason = season.firstMatch(record.episodeKey)?[1];
      if (expectedSeason != null && recordedSeason != null &&
          int.parse(recordedSeason) != int.parse(expectedSeason)) {
        continue;
      }
      final binding = bindings[record.storageKey];
      if (binding == null || binding.isExpired(now)) continue;
      candidates.add(
        (record: record, binding: binding, identity: record.toEpisodeIdentity()),
      );
    }
    candidates.sort((a, b) => b.binding.updatedAt.compareTo(a.binding.updatedAt));

    final match = _matchBindingCandidates(identity, candidates);
    if (match == null) return null;
    final source = match.candidate;
    final inherited = DanmakuEpisodeBinding(
      mediaCanonicalId: key.mediaCanonicalId,
      episodeKey: key.episodeKey,
      episodeId: source.binding.episodeId,
      sidecarSessionId: source.binding.sidecarSessionId,
      catalogId: source.binding.catalogId,
      bangumiTitle: source.binding.bangumiTitle,
      providerEpisodeNumber: source.binding.providerEpisodeNumber,
      label: source.binding.label,
      serverUrl: source.binding.serverUrl,
      serverLabel: source.binding.serverLabel,
      updatedAt: now,
      isManual: source.binding.isManual,
    );
    await putWithIdentity(
      inherited,
      _mergedInheritedIdentity(key, identity, source.record),
    );
    return inherited;
  }

  @override
  Future<void> remove(DanmakuBindingKey key) => _mutate(() async {
    if (!_loaded) await load();
    if (_preview?.key == key) _preview = null;
    await _memory.remove(key);
    _identityIndex.remove(key.storageKey);
    await _persist();
  });

  @override
  Future<void> clear() => _mutate(() async {
    if (!_loaded) await load();
    _preview = null;
    await _memory.clear();
    _identityIndex.clear();
    _directTargets.clear();
    await _persist();
  });

  @override
  DanmakuSeriesBinding? getSeries(String seriesKey, {int? seasonNumber, int? partNumber}) {
    if (!_loaded) warmUp();
    final key = DanmakuSeriesBinding.scopedKey(seriesKey, seasonNumber, partNumber);
    return _pendingSeries[key] ?? _memory.getSeries(seriesKey, seasonNumber: seasonNumber, partNumber: partNumber);
  }

  // Read through a queued write even while a previous archive/DB write stalls.
  final _pendingSeries = <String, DanmakuSeriesBinding>{};

  @override
  Future<void> putSeries(DanmakuSeriesBinding binding) {
    final key = binding.storageKey;
    _pendingSeries[key] = binding;
    return _mutate(() async {
      await _memory.putSeries(binding);
      await _persist(requireSave: binding.isManual);
    }).whenComplete(() {
      if (identical(_pendingSeries[key], binding)) _pendingSeries.remove(key);
    });
  }

  @override
  Future<void> removeSeries(String seriesKey, {int? seasonNumber, int? partNumber}) => _mutate(() async {
    if (!_loaded) await load();
    await _memory.removeSeries(seriesKey, seasonNumber: seasonNumber, partNumber: partNumber);
    await _persist();
  });

  /// Removes non-manual (`!isManual`) episode and series danmaku bindings
  /// associated with a series while preserving manual danmaku bindings.
  Future<int> invalidateAutoBindingsForSeries({
    Set<DanmakuBindingKey>? removedKeys,
    Iterable<String> episodeKeys = const <String>[],
    Iterable<String> seriesKeys = const <String>[],
    int? oldBangumiId,
  }) => _mutate(() async {
    if (!_loaded) await load();
    final epKeySet = <String>{
      for (final raw in episodeKeys)
        if (raw.trim().isNotEmpty) raw.trim(),
    };
    final seriesKeySet = <String>{};
    for (final raw in seriesKeys) {
      final lowered = raw.trim().toLowerCase();
      if (lowered.isNotEmpty) seriesKeySet.add(lowered);
      final normalized = _normalizedSeriesKeyValue(raw);
      if (normalized != null) seriesKeySet.add(normalized);
    }
    final targetBangumiId = _positiveIdentityId(oldBangumiId);
    if (targetBangumiId != null) {
      seriesKeySet.addAll(['bangumi:$targetBangumiId', '$targetBangumiId']);
    }
    if (seriesKeySet.isEmpty) {
      return 0;
    }

    var removedCount = 0;
    _preview = null;
    for (final binding in _memory.exportAll()) {
      if (binding.isManual) continue;
      final storageKey = binding.key.storageKey;
      final identity = _identityIndex[storageKey];
      final canonical = seriesKeySet.contains(binding.mediaCanonicalId.trim().toLowerCase());
      final matchesSeries =
          identity?.seriesKey != null &&
          seriesKeySet.contains(identity!.seriesKey!);
      final matchesBangumi =
          targetBangumiId != null && identity?.bangumiId == targetBangumiId;
      if ((canonical || matchesSeries || matchesBangumi) &&
          (epKeySet.isEmpty || epKeySet.contains(binding.episodeKey.trim()) || matchesBangumi)) {
        removedKeys?.add(binding.key);
        await _memory.remove(binding.key);
        _identityIndex.remove(storageKey);
        removedCount++;
      }
    }

    for (final seriesBinding in _memory.exportAllSeries()) {
      if (seriesBinding.isManual) continue;
      final rawLower = seriesBinding.seriesKey.trim().toLowerCase();
      final norm = _normalizedSeriesKeyValue(seriesBinding.seriesKey);
      final matchesSeries =
          seriesKeySet.contains(rawLower) ||
          (norm != null && seriesKeySet.contains(norm));
      // Series bindings carry a server-local anime ID. Only the episode
      // identity index above carries a comparable Bangumi subject ID.
      if (matchesSeries) {
        await _memory.removeSeries(seriesBinding.storageKey);
        removedCount++;
      }
    }

    if (removedCount > 0) {
      await _persist();
    }
    return removedCount;
  });

  Future<void> _saveLibrary(LibraryRepository repo) async {
    await writeBarrier;
    final episodes = _episodes();
    final series = _series();
    await repo.transaction((tx) async {
      for (final key in {...episodes.keys, ..._savedEpisodes.keys}) {
        final binding = episodes[key];
        if (binding == _savedEpisodes[key]) continue;
        final id = binding?.key ?? _savedEpisodes[key]!.key;
        await tx.setEpisodeBinding(id, binding);
        if (binding != null && tx is BindingEvidenceWriter) {
          await (tx as BindingEvidenceWriter).setBindingEvidence(id, _identityIndex[key]?.toJson());
        }
      }
      for (final key in {...series.keys, ..._savedSeries.keys}) {
        if (series[key] != _savedSeries[key]) await tx.setSeriesBinding(key, series[key]);
      }
    });
    _savedEpisodes = episodes;
    _savedSeries = series;
    _identityIndex.removeWhere((key, _) => !episodes.containsKey(key));
  }

  /// Serializes writes so a fast episode switch cannot interleave two
  /// half-written documents.
  Future<void> _persist({bool requireSave = false}) async {
    if (repository case final repo?) return _saveLibrary(repo);
    if (!persistToDisk) return;
    final previous = _pendingWrite;
    final next = (previous ?? Future<void>.value()).then((_) => _writeOnce(requireSave));
    _pendingWrite = next;
    await next.whenComplete(() {
      if (identical(_pendingWrite, next)) _pendingWrite = null;
    });
  }

  Future<void> _writeOnce(bool requireSave) async {
    try {
      await load();
      final barrier = writeBarrier;
      if (barrier != null) {
        await barrier;
      }
      final bindings = _memory.exportAll();
      final liveKeys = <String>{for (final binding in bindings) binding.key.storageKey};
      _identityIndex.removeWhere((storageKey, _) => !liveKeys.contains(storageKey));
      final payload = <String, Object?>{
        'version': schemaVersion,
        'danmakuPreferences': ?_danmakuPreferences,
        if (_danmakuSourceStates.isNotEmpty)
          'danmakuSourceStates': [
            for (final entry in _danmakuSourceStates) entry.toJson(),
          ],
        if (_directTargets.isNotEmpty)
          'directTargetBindings': [
            for (final entry in _directTargets.values) entry.toJson(),
          ],
        'bindings': bindings
            .map((binding) => binding.toJson())
            .toList(growable: false),
        'identityIndex': _identityIndex.values
            .map((record) => record.toJson())
            .toList(growable: false),
        'seriesBindings': _memory
            .exportAllSeries()
            .map((binding) => binding.toJson())
            .toList(growable: false),
      };
      await _fileStore.write(payload);
    } catch (_) {
      if (requireSave) rethrow;
      // Non-fatal persistence failure; the in-memory cache still serves the
      // current session.
    }
  }

  void _recordIdentity({
    required String storageKey,
    required String mediaCanonicalId,
    required String episodeKey,
    String? partialHash16Mb,
    String? seriesKey,
    int? episodeNumber,
    int? bangumiId,
  }) {
    final existing = _identityIndex[storageKey];
    final record = _BindingIdentity(
      mediaCanonicalId: mediaCanonicalId,
      episodeKey: episodeKey,
      partialHash16Mb: partialHash16Mb ?? existing?.partialHash16Mb,
      seriesKey: seriesKey ?? existing?.seriesKey,
      episodeNumber: episodeNumber ?? existing?.episodeNumber,
      bangumiId: bangumiId ?? existing?.bangumiId,
    );
    if (!record.hasEvidence) {
      _identityIndex.remove(storageKey);
      return;
    }
    _identityIndex[storageKey] = record;
  }

  void _importDirectTargets(Object? rawTargets) {
    if (rawTargets is! List<Object?>) return;
    final parsed = <String, DanmakuDirectTargetBinding>{};
    for (final raw in rawTargets) {
      final entry = DanmakuDirectTargetBinding.fromJson(raw);
      if (entry != null && entry.isSafeToPersist) {
        parsed[entry.key.storageKey] = entry;
      }
    }
    if (parsed.isEmpty) return;
    final inFlight = Map<String, DanmakuDirectTargetBinding>.of(_directTargets);
    _directTargets
      ..clear()
      ..addAll(parsed)
      ..addAll(inFlight);
  }

  MediaEpisodeIdentity _mergedInheritedIdentity(
    DanmakuBindingKey key,
    MediaEpisodeIdentity query,
    _BindingIdentity source,
  ) {
    final seriesKey =
        _normalizedSeriesKeyValue(query.series.seriesKey) ?? source.seriesKey;
    final episodeNumber =
        _positiveIdentityId(query.episodeNumber) ?? source.episodeNumber;
    return MediaEpisodeIdentity(
      episodeKey: key.episodeKey,
      series: MediaIdentity(
        canonicalId: query.series.canonicalId,
        title: query.series.title,
        bangumiId:
            _positiveIdentityId(query.series.bangumiId) ?? source.bangumiId,
        seriesKey: seriesKey,
      ),
      episodeIndex: episodeNumber ?? 1,
      episodeNumber: episodeNumber,
      partialFileHash16Mb:
          _normalizedPartialHash(query.partialFileHash16Mb) ??
              _hashFromEpisodeKey(key.episodeKey) ??
              source.partialHash16Mb,
    );
  }
}

/// Safe, URL-free persisted identity for a direct-URL danmaku load.
///
/// Stores ONLY the sanitized `platformId` and `canonicalTargetKey` (e.g.
/// `bilibili` + `bilibili:video:BV1...`), never raw URLs, queries, or secrets.
class DanmakuDirectTargetBinding {
  const DanmakuDirectTargetBinding({
    required this.mediaCanonicalId,
    required this.episodeKey,
    required this.platformId,
    required this.canonicalTargetKey,
    required this.updatedAt,
  });

  final String mediaCanonicalId;
  final String episodeKey;
  final String platformId;
  final String canonicalTargetKey;
  final DateTime updatedAt;

  DanmakuBindingKey get key => DanmakuBindingKey(
    mediaCanonicalId: mediaCanonicalId,
    episodeKey: episodeKey,
  );

  bool get isSafeToPersist =>
      key.isValid &&
      _safePlatformIdRegex.hasMatch(platformId.trim()) &&
      _isSafeCanonicalTargetKey(canonicalTargetKey);

  Map<String, Object?> toJson() => <String, Object?>{
    'mediaCanonicalId': mediaCanonicalId,
    'episodeKey': episodeKey,
    'platformId': platformId.trim(),
    'canonicalTargetKey': canonicalTargetKey.trim(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  static DanmakuDirectTargetBinding? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final canonicalId = (raw['mediaCanonicalId'] as String?)?.trim() ?? '';
    final episodeKey = (raw['episodeKey'] as String?)?.trim() ?? '';
    final platformId = (raw['platformId'] as String?)?.trim() ?? '';
    final targetKey = (raw['canonicalTargetKey'] as String?)?.trim() ?? '';
    final updatedRaw = raw['updatedAt'] as String?;
    final updatedAt = updatedRaw != null ? DateTime.tryParse(updatedRaw) : null;
    if (episodeKey.isEmpty ||
        !_safePlatformIdRegex.hasMatch(platformId) ||
        !_isSafeCanonicalTargetKey(targetKey) ||
        updatedAt == null) {
      return null;
    }
    return DanmakuDirectTargetBinding(
      mediaCanonicalId: canonicalId,
      episodeKey: episodeKey,
      platformId: platformId,
      canonicalTargetKey: targetKey,
      updatedAt: updatedAt,
    );
  }
}

final RegExp _safePlatformIdRegex = RegExp(r'^[a-z0-9_-]{1,32}$');
final RegExp _safeSourceKeyRegex = RegExp(r'^[a-zA-Z0-9_.:-]{1,64}$');
final RegExp _forbiddenPreferenceKeyRegex = RegExp(
  r'proxy|token|secret|password|credential|cookie|auth|rawurl|directurl|endpointurl',
  caseSensitive: false,
);
final RegExp _forbiddenUrlOrDriveValueRegex = RegExp(
  r'https?://|socks[45]h?://|[a-zA-Z]:[/\\]|[\r\n]',
  caseSensitive: false,
);

bool _isSafeCanonicalTargetKey(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return true; // Opaque short link (e.g. b23.tv) stores platformId only.
  if (trimmed.contains('?') ||
      trimmed.contains('&') ||
      trimmed.contains('=') ||
      trimmed.contains('@') ||
      trimmed.contains('\\') ||
      trimmed.contains('://')) {
    return false;
  }
  return RegExp(r'^[a-z0-9_-]+:[A-Za-z0-9_:=-]+$').hasMatch(trimmed);
}

bool _isSafeSourceKey(String key) =>
    key.isNotEmpty &&
    _safeSourceKeyRegex.hasMatch(key) &&
    !_forbiddenPreferenceKeyRegex.hasMatch(key);

Map<String, Object?> _sanitizeDanmakuPreferences(
  Map<String, Object?> preferences,
) {
  final out = <String, Object?>{};
  for (final entry in preferences.entries) {
    final key = entry.key;
    final value = entry.value;
    if (_forbiddenPreferenceKeyRegex.hasMatch(key)) continue;
    if (value is String && _forbiddenUrlOrDriveValueRegex.hasMatch(value)) {
      continue;
    }
    switch (key) {
      case 'inlineInteractionEnabled':
      case 'hdrAdaptiveEnabled':
        if (value is bool) out[key] = value;
      case 'hdrAdaptiveStrength':
        if (value is num && value.isFinite) {
          out[key] = value.toDouble().clamp(0.0, 1.0);
        }
      case 'offlineArchiveMaxBytes':
        if (value is int && value > 0) {
          out[key] = value > kMaxOfflineArchiveMaxBytes
              ? kMaxOfflineArchiveMaxBytes
              : value;
        }
      default:
        out[key] = value;
    }
  }
  return out;
}

List<DanmakuSourceStateEntry> _parseSourceStates(Object? raw) {
  if (raw is! List<Object?>) return const <DanmakuSourceStateEntry>[];
  final parsed = <DanmakuSourceStateEntry>[];
  for (final item in raw) {
    final entry = DanmakuSourceStateEntry.fromJson(item);
    if (entry != null && _isSafeSourceKey(entry.sourceKey)) {
      parsed.add(entry);
    }
  }
  return _sanitizeSourceStates(parsed);
}

List<DanmakuSourceStateEntry> _sanitizeSourceStates(
  List<DanmakuSourceStateEntry> states,
) {
  final byKey = <String, DanmakuSourceStateEntry>{};
  for (final entry in states) {
    final key = entry.sourceKey.trim();
    if (!_isSafeSourceKey(key)) continue;
    byKey[key] = DanmakuSourceStateEntry(
      sourceKey: key,
      enabled: entry.enabled,
    );
  }
  return List<DanmakuSourceStateEntry>.unmodifiable(byKey.values);
}

typedef _BindCandidate = ({
  _BindingIdentity record,
  DanmakuEpisodeBinding binding,
  MediaEpisodeIdentity identity,
});

class _BindingIdentity {
  const _BindingIdentity({
    required this.mediaCanonicalId,
    required this.episodeKey,
    this.partialHash16Mb,
    this.seriesKey,
    this.episodeNumber,
    this.bangumiId,
  });

  final String mediaCanonicalId;
  final String episodeKey;
  final String? partialHash16Mb;
  final String? seriesKey;
  final int? episodeNumber;
  final int? bangumiId;

  bool get hasEvidence =>
      partialHash16Mb != null ||
      seriesKey != null ||
      episodeNumber != null ||
      bangumiId != null;

  String get storageKey => DanmakuBindingKey(
    mediaCanonicalId: mediaCanonicalId,
    episodeKey: episodeKey,
  ).storageKey;

  MediaEpisodeIdentity toEpisodeIdentity() => MediaEpisodeIdentity(
    episodeKey: episodeKey,
    series: MediaIdentity(
      canonicalId: mediaCanonicalId,
      title: mediaCanonicalId,
      bangumiId: bangumiId,
      seriesKey: seriesKey,
    ),
    episodeIndex: episodeNumber ?? 1,
    episodeNumber: episodeNumber,
    partialFileHash16Mb: partialHash16Mb,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'mediaCanonicalId': mediaCanonicalId,
    'episodeKey': episodeKey,
    'partialHash16Mb': ?partialHash16Mb,
    'seriesKey': ?seriesKey,
    'episodeNumber': ?episodeNumber,
    'bangumiId': ?bangumiId,
  };

  static _BindingIdentity? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final canonicalId = (raw['mediaCanonicalId'] as String?)?.trim() ?? '';
    final episodeKey = (raw['episodeKey'] as String?)?.trim() ?? '';
    if (episodeKey.isEmpty) return null;
    final rawHash = raw['partialHash16Mb'];
    final rawSeriesKey = raw['seriesKey'];
    return _BindingIdentity(
      mediaCanonicalId: canonicalId,
      episodeKey: episodeKey,
      partialHash16Mb:
          rawHash is String ? _normalizedPartialHash(rawHash) : null,
      seriesKey:
          rawSeriesKey is String ? _normalizedSeriesKeyValue(rawSeriesKey) : null,
      episodeNumber: _positiveIdentityId((raw['episodeNumber'] as num?)?.toInt()),
      bangumiId: _positiveIdentityId((raw['bangumiId'] as num?)?.toInt()),
    );
  }
}

({_BindCandidate candidate, MediaEpisodeMatchTier tier})? _matchBindingCandidates(
  MediaEpisodeIdentity query,
  List<_BindCandidate> candidates,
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
        .where(
          (c) =>
              _normalizedPartialHash(c.identity.partialFileHash16Mb) ==
              queryHash,
        )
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

_BindCandidate _candidateWithIdentity(
  List<_BindCandidate> candidates,
  MediaEpisodeIdentity identity,
) =>
    candidates.firstWhere(
      (candidate) => identical(candidate.identity, identity),
    );

String? _recordEvidenceKey(MediaEpisodeIdentity identity) {
  final hash = _normalizedPartialHash(identity.partialFileHash16Mb);
  final subject = _positiveIdentityId(identity.series.bangumiId);
  final series = _normalizedSeriesKeyValue(identity.series.seriesKey);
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
  final series = _normalizedSeriesKeyValue(identity.series.seriesKey);
  if (subject == null && series == null) return null;
  return '${subject ?? ''}|${series ?? ''}|$number';
}

final _partialHashPattern = RegExp(r'^[0-9a-f]{32}$');
final _episodeKeyHashPattern = RegExp(r'^md5-([0-9a-fA-F]{32})$');
final _seriesWhitespacePattern = RegExp(r'\s+', unicode: true);

String? _normalizedPartialHash(String? value) {
  final hash = value?.trim().toLowerCase();
  return hash != null && _partialHashPattern.hasMatch(hash) ? hash : null;
}

String? _hashFromEpisodeKey(String episodeKey) {
  final match = _episodeKeyHashPattern.firstMatch(episodeKey.trim());
  return match?.group(1)?.toLowerCase();
}

String? _normalizedSeriesKeyValue(String? value) {
  if (value == null) return null;
  final halfWidth = String.fromCharCodes(
    value.runes.map(
      (rune) => rune >= 0xff01 && rune <= 0xff5e ? rune - 0xfee0 : rune,
    ),
  ).replaceAll('\u3000', ' ');
  final key = halfWidth
      .trim()
      .toLowerCase()
      .replaceAll(_seriesWhitespacePattern, ' ');
  return key.isEmpty ? null : key;
}

int? _positiveIdentityId(int? value) => value != null && value > 0 ? value : null;
