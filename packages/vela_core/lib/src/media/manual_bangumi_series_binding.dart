import 'package:meta/meta.dart';

import 'media_display_info.dart';
import 'recent_watch_dedup.dart';

final _scopeTitleSeparators = RegExp(r'[\p{P}\p{Z}\s]+', unicode: true);

/// User-selected manual Bangumi subject binding scoped to an entire series
/// (hashed parent folder or normalized series title). Never stores raw local
/// drive paths in its scope key.
@immutable
final class ManualBangumiSeriesBinding {
  const ManualBangumiSeriesBinding({
    required this.seriesScopeKey,
    required this.bangumiSubjectId,
    required this.bangumiChineseTitle,
    this.bangumiOriginalTitle = '',
    this.bangumiCoverUrl,
    required this.updatedAtUtcIso,
  });

  final String seriesScopeKey;
  final int bangumiSubjectId;
  final String bangumiChineseTitle;
  final String bangumiOriginalTitle;
  final String? bangumiCoverUrl;
  final String updatedAtUtcIso;

  /// Effective official display title (prefers Chinese title, falls back to
  /// original title).
  String get displayTitle {
    final cn = bangumiChineseTitle.trim();
    if (cn.isNotEmpty) return cn;
    return bangumiOriginalTitle.trim();
  }

  /// Derives a stable, path-free series scope key.
  /// Priority:
  /// 1) Non-empty [seriesFolderKey] -> `'folder:${deriveThumbnailCacheKey(normalized)}'`
  /// 2) Non-empty [normalizedSeriesTitle] -> `'title:<lowercased-stripped>'`
  /// 3) Non-empty [fallbackLocatorKey] -> `'item:${deriveThumbnailCacheKey(normalized)}'`
  static String buildScopeKey({
    String? seriesFolderKey,
    String? normalizedSeriesTitle,
    String? fallbackLocatorKey,
  }) {
    final candidates = candidateScopeKeys(
      seriesFolderKey: seriesFolderKey,
      normalizedSeriesTitle: normalizedSeriesTitle,
      fallbackLocatorKey: fallbackLocatorKey,
    );
    return candidates.isEmpty ? '' : candidates.first;
  }

  /// Returns candidate scope keys in lookup precedence order (folder scope
  /// first, then normalized title scope, then fallback item scope).
  static List<String> candidateScopeKeys({
    String? seriesFolderKey,
    String? normalizedSeriesTitle,
    String? fallbackLocatorKey,
  }) {
    final keys = <String>[];
    final folder = _normalizeFolder(seriesFolderKey);
    if (folder.isNotEmpty) {
      keys.add('folder:${deriveThumbnailCacheKey(folder)}');
    }
    final title = _normalizeScopeTitle(normalizedSeriesTitle);
    if (title.isNotEmpty) {
      keys.add('title:$title');
    }
    final item = _normalizeLocator(fallbackLocatorKey);
    if (item.isNotEmpty) {
      keys.add('item:${deriveThumbnailCacheKey(item)}');
    }
    return List<String>.unmodifiable(keys);
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'seriesScopeKey': seriesScopeKey,
        'bangumiSubjectId': bangumiSubjectId,
        'bangumiChineseTitle': bangumiChineseTitle,
        if (bangumiOriginalTitle.isNotEmpty)
          'bangumiOriginalTitle': bangumiOriginalTitle,
        if (bangumiCoverUrl != null && bangumiCoverUrl!.isNotEmpty)
          'bangumiCoverUrl': bangumiCoverUrl,
        'updatedAtUtcIso': updatedAtUtcIso,
      };

  static ManualBangumiSeriesBinding? fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final scopeKey = (raw['seriesScopeKey'] as String?)?.trim() ?? '';
    final subjectId = (raw['bangumiSubjectId'] as num?)?.toInt();
    if (scopeKey.isEmpty || subjectId == null || subjectId <= 0) {
      return null;
    }
    final chineseTitle =
        (raw['bangumiChineseTitle'] as String?)?.trim() ?? '';
    final originalTitle =
        (raw['bangumiOriginalTitle'] as String?)?.trim() ?? '';
    if (chineseTitle.isEmpty && originalTitle.isEmpty) {
      return null;
    }
    final rawUpdated = raw['updatedAtUtcIso'];
    final updatedAtUtcIso =
        rawUpdated is String ? rawUpdated.trim() : '';
    return ManualBangumiSeriesBinding(
      seriesScopeKey: scopeKey,
      bangumiSubjectId: subjectId,
      bangumiChineseTitle: chineseTitle,
      bangumiOriginalTitle: originalTitle,
      bangumiCoverUrl: MediaDisplayInfo.normalizeCoverUrl(raw['bangumiCoverUrl']),
      updatedAtUtcIso: updatedAtUtcIso,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ManualBangumiSeriesBinding &&
          seriesScopeKey == other.seriesScopeKey &&
          bangumiSubjectId == other.bangumiSubjectId &&
          bangumiChineseTitle == other.bangumiChineseTitle &&
          bangumiOriginalTitle == other.bangumiOriginalTitle &&
          bangumiCoverUrl == other.bangumiCoverUrl &&
          updatedAtUtcIso == other.updatedAtUtcIso;

  @override
  int get hashCode => Object.hash(
        seriesScopeKey,
        bangumiSubjectId,
        bangumiChineseTitle,
        bangumiOriginalTitle,
        bangumiCoverUrl,
        updatedAtUtcIso,
      );

  static String _normalizeFolder(String? value) {
    var normalized = value?.trim().replaceAll('\\', '/').toLowerCase() ?? '';
    while (normalized.length > 1 &&
        normalized.endsWith('/') &&
        !(normalized.length == 3 && normalized[1] == ':')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized;
  }

  static String _normalizeScopeTitle(String? value) {
    final raw = value?.trim() ?? '';
    if (raw.isEmpty) return '';
    final halfWidth = String.fromCharCodes(
      raw.runes.map(
        (rune) => rune >= 0xff01 && rune <= 0xff5e ? rune - 0xfee0 : rune,
      ),
    );
    return halfWidth.toLowerCase().replaceAll(_scopeTitleSeparators, '');
  }

  static String _normalizeLocator(String? value) =>
      value?.trim().replaceAll('\\', '/').toLowerCase() ?? '';
}

/// Persistent storage contract for series-scoped manual Bangumi bindings.
abstract interface class ManualBangumiSeriesBindingStore {
  ManualBangumiSeriesBinding? getManualBangumiBinding(String scopeKey);

  Future<void> setManualBangumiBinding(ManualBangumiSeriesBinding binding);

  Future<void> removeManualBangumiBinding(String scopeKey);
}

/// In-memory implementation for tests and ephemeral sessions.
class InMemoryManualBangumiSeriesBindingStore
    implements ManualBangumiSeriesBindingStore {
  final Map<String, ManualBangumiSeriesBinding> _bindings =
      <String, ManualBangumiSeriesBinding>{};

  @override
  ManualBangumiSeriesBinding? getManualBangumiBinding(String scopeKey) {
    final key = scopeKey.trim();
    if (key.isEmpty) return null;
    return _bindings[key];
  }

  @override
  Future<void> setManualBangumiBinding(
    ManualBangumiSeriesBinding binding,
  ) async {
    final key = binding.seriesScopeKey.trim();
    if (key.isEmpty) return;
    _bindings[key] = binding;
  }

  @override
  Future<void> removeManualBangumiBinding(String scopeKey) async {
    _bindings.remove(scopeKey.trim());
  }
}
