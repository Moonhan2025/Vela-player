import 'package:meta/meta.dart';

/// Composite binding key decoupling cached danmaku episode bindings from raw
/// filesystem paths: `(MediaIdentity.canonicalId, episodeKey)`.
@immutable
class DanmakuBindingKey {
  const DanmakuBindingKey({
    required this.mediaCanonicalId,
    required this.episodeKey,
  });

  final String mediaCanonicalId;
  final String episodeKey;

  /// Canonical storage key safe for map lookup and JSON persistence.
  String get storageKey =>
      '${mediaCanonicalId.trim().toLowerCase()}::${episodeKey.trim()}';

  bool get isValid => episodeKey.trim().isNotEmpty;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is DanmakuBindingKey && other.storageKey == storageKey);

  @override
  int get hashCode => storageKey.hashCode;
}

/// Cached remote episode binding for a specific `(MediaIdentity, episodeKey)`.
@immutable
class DanmakuEpisodeBinding {
  const DanmakuEpisodeBinding({
    required this.mediaCanonicalId,
    required this.episodeKey,
    required this.episodeId,
    this.sidecarSessionId = initialSession,
    this.catalogId,
    this.bangumiTitle,
    this.providerEpisodeNumber,
    required this.label,
    required this.serverUrl,
    required this.serverLabel,
    required this.updatedAt,
    this.isManual = false,
  });

  final String mediaCanonicalId;
  final String episodeKey;

  /// Diagnostic and offline fingerprint only unless the live session matches.
  final int episodeId;
  // Never serialized. Neither restarts nor imports can revive an old handle.
  final Object? sidecarSessionId;

  /// Legacy in-memory producers issue a handle for their initial live child.
  /// Deserialization and archive reconstruction must always opt out.
  static const initialSession = Object();

  final String? catalogId;
  final String? bangumiTitle;
  final int? providerEpisodeNumber;
  final String label;
  final String serverUrl;
  final String serverLabel;
  final DateTime updatedAt;

  /// Manual user bindings take precedence over auto-matched bindings and carry
  /// a longer expiration policy.
  final bool isManual;

  DanmakuBindingKey get key => DanmakuBindingKey(
        mediaCanonicalId: mediaCanonicalId,
        episodeKey: episodeKey,
      );

  bool isExpired(
    DateTime now, {
    Duration autoTtl = const Duration(days: 14),
    Duration manualTtl = const Duration(days: 180),
  }) {
    final ttl = isManual ? manualTtl : autoTtl;
    return now.difference(updatedAt) > ttl;
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'mediaCanonicalId': mediaCanonicalId,
        'episodeKey': episodeKey,
        'episodeId': episodeId,
        'catalogId': ?catalogId,
        'bangumiTitle': ?bangumiTitle,
        'providerEpisodeNumber': ?providerEpisodeNumber,
        'label': label,
        'serverUrl': serverUrl,
        'serverLabel': serverLabel,
        'updatedAt': updatedAt.toUtc().toIso8601String(),
        'isManual': isManual,
      };

  static DanmakuEpisodeBinding? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final canonicalId = (raw['mediaCanonicalId'] as String?)?.trim() ?? '';
    final episodeKey = (raw['episodeKey'] as String?)?.trim() ?? '';
    final episodeId = (raw['episodeId'] as num?)?.toInt();
    final label = (raw['label'] as String?)?.trim() ?? '';
    final serverUrl = (raw['serverUrl'] as String?)?.trim() ?? '';
    final serverLabel = (raw['serverLabel'] as String?)?.trim() ?? '';
    final updatedRaw = raw['updatedAt'] as String?;
    final updatedAt =
        updatedRaw != null ? DateTime.tryParse(updatedRaw) : null;
    if (episodeKey.isEmpty || episodeId == null || updatedAt == null) {
      return null;
    }
    return DanmakuEpisodeBinding(
      mediaCanonicalId: canonicalId,
      episodeKey: episodeKey,
      episodeId: episodeId,
      sidecarSessionId: null,
      catalogId: raw['catalogId']?.toString().trim(),
      bangumiTitle: raw['bangumiTitle'] as String?,
      providerEpisodeNumber: (raw['providerEpisodeNumber'] as num?)?.toInt(),
      label: label,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      updatedAt: updatedAt,
      isManual: raw['isManual'] == true,
    );
  }
}

/// Cached remote series-level bangumi binding for a normalized series key.
@immutable
class DanmakuSeriesBinding {
  const DanmakuSeriesBinding({
    required this.seriesKey,
    required this.bangumiId,
    this._catalogId,
    required this.bangumiTitle,
    required this.serverUrl,
    required this.serverLabel,
    required this.updatedAt,
    this.seasonNumber,
    this.partNumber,
    this.startEpisode,
    this.labelOffset,
    this.numberingMode,
    this.episodeOffset,
    this.mappingEvidence,
    this.isManual = false,
  });

  final String seriesKey;
  static bool validCatalogId(String id) =>
      id.isNotEmpty && id.length <= 256 && id != '.' && id != '..' &&
      !RegExp(r'[\x00-\x20/\x5c?#]').hasMatch(id);

  final String? _catalogId;
  /// Opaque provider identifier. The numeric field remains for legacy readers.
  String get catalogId => _catalogId ?? '$bangumiId';
  final int bangumiId;
  final String bangumiTitle;
  final String serverUrl;
  final String serverLabel;
  final DateTime updatedAt;
  final int? seasonNumber;
  final int? partNumber;
  final int? startEpisode;
  // Display number minus catalogue ordinal for a confirmed split clock.
  final int? labelOffset;
  final String? numberingMode;

  static String scopedKey(String key, int? season, int? part) {
    final base = key.trim().toLowerCase();
    if (base.isEmpty || (season == null && part == null)) return base;
    return '$base::season=${season ?? ""}::part=${part ?? ""}';
  }

  String get storageKey => scopedKey(seriesKey, seasonNumber, partNumber);
  final int? episodeOffset;
  final String? mappingEvidence;
  final bool isManual;

  /// Offsets apply exactly once to the selected input clock. An unversioned
  /// binding retains the original (absolute) numbering semantics.
  int? mapEpisode(
    int number, {
    int? season,
    int? part,
    int? seasonEpisode,
    bool nonMain = false,
  }) {
    if (nonMain ||
        number <= 0 ||
        (seasonNumber != null && seasonNumber != season) ||
        (partNumber != null && partNumber != part)) {
      return null;
    }
    final base = switch (numberingMode) {
      null || 'absolute' => number,
      'season' => seasonEpisode,
      _ => null,
    };
    if (base == null || base <= 0 || base < (startEpisode ?? 1)) return null;
    final target = base + (episodeOffset ?? 0);
    return target > 0 ? target : null;
  }

  bool isExpired(
    DateTime now, {
    Duration autoTtl = const Duration(days: 30),
    Duration manualTtl = const Duration(days: 180),
  }) {
    final ttl = isManual ? manualTtl : autoTtl;
    return now.difference(updatedAt) > ttl;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'seriesKey': seriesKey,
    if (seasonNumber != null || partNumber != null) 'storageKey': storageKey,
    'bangumiId': catalogId == '$bangumiId' ? bangumiId : catalogId,
    'bangumiTitle': bangumiTitle,
    'serverUrl': serverUrl,
    'serverLabel': serverLabel,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    if (seasonNumber != null) 'seasonNumber': seasonNumber,
    if (partNumber != null) 'partNumber': partNumber,
    if (startEpisode != null) 'startEpisode': startEpisode,
    if (labelOffset != null) 'labelOffset': labelOffset,
    if (numberingMode != null) 'numberingMode': numberingMode,
    if (episodeOffset != null) 'episodeOffset': episodeOffset,
    if (mappingEvidence != null) 'mappingEvidence': mappingEvidence,
    'isManual': isManual,
  };

  static DanmakuSeriesBinding? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final rawSeriesKey = raw['seriesKey'];
    final seriesKey = rawSeriesKey is String ? rawSeriesKey.trim() : '';
    final rawBangumiId = raw['bangumiId'];
    final catalog = rawBangumiId is String ? rawBangumiId.trim() : '';
    if (catalog.isNotEmpty && !validCatalogId(catalog)) return null;
    final bangumiId = rawBangumiId is num ? rawBangumiId.toInt() :
        catalog.isEmpty ? null : int.tryParse(catalog) ?? 0;
    final rawBangumiTitle = raw['bangumiTitle'];
    final bangumiTitle =
        rawBangumiTitle is String ? rawBangumiTitle.trim() : '';
    final rawServerUrl = raw['serverUrl'];
    final serverUrl = rawServerUrl is String ? rawServerUrl.trim() : '';
    final rawServerLabel = raw['serverLabel'];
    final serverLabel = rawServerLabel is String ? rawServerLabel.trim() : '';
    final updatedRaw = raw['updatedAt'];
    final updatedAt =
        updatedRaw is String ? DateTime.tryParse(updatedRaw) : null;
    if (seriesKey.isEmpty || bangumiId == null || updatedAt == null) {
      return null;
    }
    return DanmakuSeriesBinding(
      seriesKey: seriesKey,
      bangumiId: bangumiId,
      catalogId: catalog.isEmpty ? null : catalog,
      bangumiTitle: bangumiTitle,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      updatedAt: updatedAt,
      seasonNumber: raw['seasonNumber'] is int
          ? raw['seasonNumber'] as int
          : null,
      partNumber: raw['partNumber'] is int ? raw['partNumber'] as int : null,
      startEpisode: int.tryParse('${raw['startEpisode']}'),
      labelOffset: int.tryParse('${raw['labelOffset']}'),
      numberingMode: raw['numberingMode'] is String
          ? raw['numberingMode'] as String
          : null,
      episodeOffset: raw['episodeOffset'] is int
          ? raw['episodeOffset'] as int
          : null,
      mappingEvidence: raw['mappingEvidence'] is String
          ? raw['mappingEvidence'] as String
          : null,
      isManual: raw['isManual'] == true,
    );
  }
}

/// Pluggable persistence contract for `(MediaIdentity, episodeKey)` bindings.
abstract interface class DanmakuBindingCacheStore {
  DanmakuEpisodeBinding? get(DanmakuBindingKey key);

  Future<void> put(DanmakuEpisodeBinding binding);

  Future<void> remove(DanmakuBindingKey key);

  Future<void> clear();
}

/// Pluggable persistence contract for series-level danmaku bangumi bindings.
abstract interface class DanmakuSeriesBindingStore {
  DanmakuSeriesBinding? getSeries(String seriesKey, {int? seasonNumber, int? partNumber});

  Future<void> putSeries(DanmakuSeriesBinding binding);

  Future<void> removeSeries(String seriesKey, {int? seasonNumber, int? partNumber});
}

/// Pure-Dart LRU in-memory binding cache (used directly in tests or wrapped by
/// a disk-backed JSON store in `apps/vela_desktop`).
class InMemoryDanmakuBindingCacheStore
    implements DanmakuBindingCacheStore, DanmakuSeriesBindingStore {
  InMemoryDanmakuBindingCacheStore({
    this.maxEntries = 256,
    this.maxSeriesEntries = 128,
  });

  final int maxEntries;
  final int maxSeriesEntries;
  final Map<String, DanmakuEpisodeBinding> _entries =
      <String, DanmakuEpisodeBinding>{};
  final Map<String, DanmakuSeriesBinding> _seriesEntries =
      <String, DanmakuSeriesBinding>{};

  int get length => _entries.length;
  int get seriesLength => _seriesEntries.length;

  @override
  DanmakuEpisodeBinding? get(DanmakuBindingKey key) {
    if (!key.isValid) return null;
    final storageKey = key.storageKey;
    final existing = _entries.remove(storageKey);
    if (existing == null) return null;
    // Refresh LRU recency.
    _entries[storageKey] = existing;
    return existing;
  }

  @override
  Future<void> put(DanmakuEpisodeBinding binding) async {
    final key = binding.key;
    if (!key.isValid) return;
    final storageKey = key.storageKey;
    _entries.remove(storageKey);
    _entries[storageKey] = binding;
    _evictIfNeeded(_entries, maxEntries);
  }

  @override
  Future<void> remove(DanmakuBindingKey key) async {
    _entries.remove(key.storageKey);
  }

  @override
  DanmakuSeriesBinding? getSeries(String seriesKey, {int? seasonNumber, int? partNumber}) {
    final norm = DanmakuSeriesBinding.scopedKey(seriesKey, seasonNumber, partNumber);
    if (norm.isEmpty) return null;
    final matches = _seriesEntries.values
        .where((b) => _normalizeSeriesKey(b.seriesKey) == norm);
    final key = _seriesEntries.containsKey(norm) ? norm :
        matches.length == 1 ? matches.single.storageKey : null;
    if (key == null) return null;
    final existing = _seriesEntries.remove(key);
    if (existing == null) return null;
    _seriesEntries[key] = existing;
    return existing;
  }

  @override
  Future<void> putSeries(DanmakuSeriesBinding binding) async {
    final norm = binding.storageKey;
    if (norm.isEmpty) return;
    _seriesEntries.remove(norm);
    _seriesEntries[norm] = binding;
    _evictIfNeeded(_seriesEntries, maxSeriesEntries);
  }

  @override
  Future<void> removeSeries(String seriesKey, {int? seasonNumber, int? partNumber}) async {
    final norm = DanmakuSeriesBinding.scopedKey(seriesKey, seasonNumber, partNumber);
    if (norm.isEmpty) return;
    final target = getSeries(norm);
    if (target != null) _seriesEntries.remove(target.storageKey);
  }

  @override
  Future<void> clear() async {
    _entries.clear();
    _seriesEntries.clear();
  }

  List<DanmakuEpisodeBinding> exportAll() =>
      List<DanmakuEpisodeBinding>.unmodifiable(_entries.values);

  void importAll(Iterable<DanmakuEpisodeBinding> bindings) {
    _entries.clear();
    for (final b in bindings) {
      if (!b.key.isValid) continue;
      final storageKey = b.key.storageKey;
      _entries.remove(storageKey);
      _entries[storageKey] = b;
    }
    _evictIfNeeded(_entries, maxEntries);
  }

  List<DanmakuSeriesBinding> exportAllSeries() =>
      List<DanmakuSeriesBinding>.unmodifiable(_seriesEntries.values);

  void importAllSeries(Iterable<DanmakuSeriesBinding> bindings) {
    _seriesEntries.clear();
    for (final b in bindings) {
      final norm = b.storageKey;
      if (norm.isEmpty) continue;
      _seriesEntries.remove(norm);
      _seriesEntries[norm] = b;
    }
    _evictIfNeeded(_seriesEntries, maxSeriesEntries);
  }

  static String _normalizeSeriesKey(String seriesKey) =>
      seriesKey.trim().toLowerCase();

  static void _evictIfNeeded<T>(Map<String, T> map, int limit) {
    if (limit <= 0) {
      map.clear();
      return;
    }
    while (map.length > limit) {
      map.remove(map.keys.first);
    }
  }
}

