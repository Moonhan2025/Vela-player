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
    required this.label,
    required this.serverUrl,
    required this.serverLabel,
    required this.updatedAt,
    this.isManual = false,
  });

  final String mediaCanonicalId;
  final String episodeKey;
  final int episodeId;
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
      label: label,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      updatedAt: updatedAt,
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

/// Pure-Dart LRU in-memory binding cache (used directly in tests or wrapped by
/// a disk-backed JSON store in `apps/vela_desktop`).
class InMemoryDanmakuBindingCacheStore implements DanmakuBindingCacheStore {
  InMemoryDanmakuBindingCacheStore({this.maxEntries = 256});

  final int maxEntries;
  final Map<String, DanmakuEpisodeBinding> _entries =
      <String, DanmakuEpisodeBinding>{};

  int get length => _entries.length;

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
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  @override
  Future<void> remove(DanmakuBindingKey key) async {
    _entries.remove(key.storageKey);
  }

  @override
  Future<void> clear() async {
    _entries.clear();
  }

  List<DanmakuEpisodeBinding> exportAll() =>
      List<DanmakuEpisodeBinding>.unmodifiable(_entries.values);

  void importAll(Iterable<DanmakuEpisodeBinding> bindings) {
    _entries.clear();
    for (final b in bindings) {
      if (!b.key.isValid) continue;
      _entries[b.key.storageKey] = b;
    }
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }
}

