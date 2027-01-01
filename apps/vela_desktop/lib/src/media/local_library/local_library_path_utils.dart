import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

/// Resolves an OS filesystem directory path from a `file://` [MediaSourceEndpoint].
/// Returns `null` if [endpoint] is not a valid local directory endpoint.
String? endpointRootPath(MediaSourceEndpoint endpoint) {
  if (endpoint.kind != MediaSourceKind.localFile ||
      endpoint.baseUri.scheme.toLowerCase() != 'file') {
    return null;
  }
  try {
    final filePath = endpoint.baseUri.toFilePath(windows: Platform.isWindows);
    final trimmed = filePath.trim();
    if (trimmed.isEmpty) return null;
    return normalizeLocalDirectoryPath(trimmed);
  } catch (_) {
    return null;
  }
}

/// Normalizes a local filesystem path into a canonical OS directory path.
String normalizeLocalDirectoryPath(String rawPath) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty) return '';
  var normalized = p.normalize(p.absolute(trimmed));
  if (Platform.isWindows) {
    // Keep drive roots (`C:\`) and UNC share roots intact, strip trailing
    // separators from subdirectories.
    if (normalized.length > 3 &&
        (normalized.endsWith(r'\') || normalized.endsWith('/'))) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
  } else if (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized;
}

/// Normalizes a local filesystem path into a comparison key (`/` separators,
/// lowercased on Windows, no trailing separator except drive/POSIX roots).
String localPathKey(String rawPath) {
  final normalized = normalizeLocalDirectoryPath(rawPath).replaceAll('\\', '/');
  final cased = Platform.isWindows ? normalized.toLowerCase() : normalized;
  if (cased.length > 3 && cased.endsWith('/')) {
    return cased.substring(0, cased.length - 1);
  }
  if (!Platform.isWindows && cased.length > 1 && cased.endsWith('/')) {
    return cased.substring(0, cased.length - 1);
  }
  return cased;
}

/// Returns `true` when [candidateKey] equals [rootKey] or is strictly inside it.
/// Guards against sibling-prefix traps such as `d:/anime2` vs `d:/anime`.
bool isSameOrSubPathKey(String candidateKey, String rootKey) {
  if (candidateKey.isEmpty || rootKey.isEmpty) return false;
  if (candidateKey == rootKey) return true;
  final prefix = rootKey.endsWith('/') ? rootKey : '$rootKey/';
  return candidateKey.startsWith(prefix);
}

/// Deterministic ownership plan for a local directory endpoint relative to
/// other enabled local directory endpoints.
final class LocalRootOwnership {
  const LocalRootOwnership({
    required this.endpointId,
    required this.rootPath,
    required this.rootKey,
    required this.ownsRoot,
    required this.excludedChildRootKeys,
  });

  final String endpointId;
  final String rootPath;
  final String rootKey;

  /// `false` only when another enabled endpoint has the exact same [rootKey]
  /// and wins the deterministic `endpointId` tie-breaker.
  final bool ownsRoot;

  /// Strict descendant roots owned by more-specific enabled endpoints.
  final List<String> excludedChildRootKeys;

  /// Returns `true` if a file previously stored under [endpointId] at
  /// [filePathKey] is now owned by another overlapping enabled endpoint.
  bool isDelegatedToOther(String filePathKey) {
    if (!ownsRoot && isSameOrSubPathKey(filePathKey, rootKey)) {
      return true;
    }
    for (final childKey in excludedChildRootKeys) {
      if (isSameOrSubPathKey(filePathKey, childKey)) {
        return true;
      }
    }
    return false;
  }
}

/// Resolves deterministic ownership across all enabled local endpoints.
///
/// Most-specific (deepest) root wins for overlapping parent/child directories;
/// identical roots break ties by ascending `endpointId`.
Map<String, LocalRootOwnership> resolveLocalRootOwnership(
  Iterable<MediaSourceEndpoint> endpoints,
) {
  final locals = <({String id, String rootPath, String rootKey})>[];
  final seenIds = <String>{};
  for (final endpoint in endpoints) {
    if (!endpoint.enabled || !seenIds.add(endpoint.endpointId)) continue;
    final rootPath = endpointRootPath(endpoint);
    if (rootPath == null || rootPath.isEmpty) continue;
    locals.add((
      id: endpoint.endpointId,
      rootPath: rootPath,
      rootKey: localPathKey(rootPath),
    ));
  }

  final byRoot = <String, List<({String id, String rootPath, String rootKey})>>{};
  for (final entry in locals) {
    (byRoot[entry.rootKey] ??= []).add(entry);
  }
  for (final group in byRoot.values) {
    group.sort((a, b) => a.id.compareTo(b.id));
  }

  final result = <String, LocalRootOwnership>{};
  for (final entry in locals) {
    final ownerForSameRoot = byRoot[entry.rootKey]!.first.id;
    final ownsRoot = ownerForSameRoot == entry.id;
    final excluded = <String>[];
    for (final otherRootKey in byRoot.keys) {
      if (otherRootKey == entry.rootKey) continue;
      if (isSameOrSubPathKey(otherRootKey, entry.rootKey)) {
        excluded.add(otherRootKey);
      }
    }
    excluded.sort();
    result[entry.id] = LocalRootOwnership(
      endpointId: entry.id,
      rootPath: entry.rootPath,
      rootKey: entry.rootKey,
      ownsRoot: ownsRoot,
      excludedChildRootKeys: List<String>.unmodifiable(excluded),
    );
  }
  return result;
}
