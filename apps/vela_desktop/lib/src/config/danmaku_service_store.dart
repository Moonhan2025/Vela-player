import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'vela_runtime_config.dart';
import 'versioned_file_store.dart';

typedef DanmakuServicesState = ({
  String activeEndpoint,
  List<DanmakuSourcePreset> servers,
});

/// Owns user-scoped persistence and one-time legacy migration for external
/// danmaku service presets and the currently active endpoint.
///
/// Stored under `VelaDataDir` so installer and portable upgrades can replace
/// `<exeDir>/vela_runtime.json` without erasing user-configured services.
final class DanmakuServiceStore {
  const DanmakuServiceStore._();

  static const String userServicesFileName = 'danmaku_services.json';
  static const String legacyRuntimeSnapshotFileName =
      'danmaku_services_legacy_runtime.json';
  static const int schemaVersion = 1;
  static const DanmakuSourcePreset _local = DanmakuSourcePreset.localSidecar();

  static final String _localNormalized =
      VelaRuntimeConfig.canonicalDanmakuEndpointKey(_local.endpointUrl);

  /// Loads user-scoped danmaku services, migrating once from a legacy upgrade
  /// snapshot or from custom values inside `<exeDir>/vela_runtime.json`.
  static DanmakuServicesState loadOrMigrateSync({
    required String userServicesPath,
    String? legacySnapshotPath,
    required String fallbackEndpoint,
    required List<DanmakuSourcePreset> fallbackServers,
  }) {
    final snapshotPath = _resolveSnapshotPath(userServicesPath, legacySnapshotPath);
    final userType = FileSystemEntity.typeSync(userServicesPath, followLinks: false);
    if (userType != FileSystemEntityType.notFound) {
      if (userType != FileSystemEntityType.file) return _defaultState();
      final payload = _readPayloadSync(userServicesPath);
      // Keep the corrupt file untouched for evidence and fall back safely.
      if (payload == null) return _defaultState();
      final state = _sanitizePayload(payload);
      _deleteFileBestEffort(snapshotPath);
      return state;
    }

    if (snapshotPath != null &&
        FileSystemEntity.typeSync(snapshotPath, followLinks: false) ==
            FileSystemEntityType.file) {
      final payload = _readPayloadSync(snapshotPath);
      if (payload == null) {
        _deleteFileBestEffort(snapshotPath);
        return _sanitizeValues(
          rawEndpoint: fallbackEndpoint,
          rawServers: fallbackServers,
        );
      }
      final migrated = _sanitizePayload(payload);
      final wrote = _writeEnvelopeSyncBestEffort(
        userServicesPath,
        _toPayload(migrated.activeEndpoint, migrated.servers),
      );
      if (wrote) _deleteFileBestEffort(snapshotPath);
      return migrated;
    }

    if (!_hasCustom(fallbackEndpoint, fallbackServers)) return _defaultState();
    final sanitized = _sanitizeValues(
      rawEndpoint: fallbackEndpoint,
      rawServers: fallbackServers,
    );
    if (_hasCustom(sanitized.activeEndpoint, sanitized.servers)) {
      _writeEnvelopeSyncBestEffort(
        userServicesPath,
        _toPayload(sanitized.activeEndpoint, sanitized.servers),
      );
    }
    return sanitized;
  }

  /// Atomically persists user-scoped danmaku services using
  /// [VersionedFileStore] and clears any leftover one-time upgrade snapshot.
  static Future<File> persist({
    required String filePath,
    required String activeEndpoint,
    required List<DanmakuSourcePreset> servers,
    String? legacySnapshotPath,
  }) async {
    final target = File(filePath);
    final store = VersionedFileStore(
      fileName: p.basename(filePath),
      schemaVersion: schemaVersion,
      directory: Directory(p.dirname(filePath)),
    );
    await store.write(_toPayload(activeEndpoint, servers));
    _deleteFileBestEffort(_resolveSnapshotPath(filePath, legacySnapshotPath));
    return target;
  }

  static DanmakuServicesState _defaultState() => (
    activeEndpoint: _localNormalized,
    servers: const <DanmakuSourcePreset>[_local],
  );

  static bool _hasCustom(String endpoint, List<DanmakuSourcePreset> servers) =>
      servers.any((item) => !item.isDefault) ||
      VelaRuntimeConfig.canonicalDanmakuEndpointKey(endpoint) != _localNormalized;

  static String? _resolveSnapshotPath(String userPath, String? explicit) {
    final trimmed = explicit?.trim() ?? '';
    if (trimmed.isNotEmpty) return trimmed;
    final dir = p.dirname(userPath);
    if (dir.isEmpty || dir == '.') return null;
    return p.join(dir, legacyRuntimeSnapshotFileName);
  }

  static Map<String, Object?> _toPayload(
    String activeEndpoint,
    List<DanmakuSourcePreset> servers,
  ) {
    final normalizedActive = _normalizeEndpoint(activeEndpoint);
    return <String, Object?>{
      'danmuApiEndpoint': normalizedActive.isEmpty ? _localNormalized : normalizedActive,
      'danmuApiServers': <Map<String, Object?>>[
        for (final server in servers)
          if (!server.isDefault) server.toJson(),
      ],
    };
  }

  static Map<String, Object?>? _readPayloadSync(String path) {
    try {
      final raw = utf8.decode(File(path).readAsBytesSync());
      final decoded = decodeVersionedJsonEnvelope(
        raw,
        currentSchemaVersion: schemaVersion,
      );
      return decoded.isUsable ? decoded.payload : null;
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  static DanmakuServicesState _sanitizePayload(Map<String, Object?> payload) {
    final rawEndpoint = payload['danmuApiEndpoint'];
    return _sanitizeValues(
      rawEndpoint: rawEndpoint is String ? rawEndpoint : '',
      rawServers: VelaRuntimeConfig.parseDanmakuPresets(payload['danmuApiServers']),
    );
  }

  static DanmakuServicesState _sanitizeValues({
    required String rawEndpoint,
    required List<DanmakuSourcePreset> rawServers,
  }) {
    final validRows = <Object?>[];
    for (final preset in rawServers) {
      if (preset.isDefault) continue;
      final check = VelaRuntimeConfig.validateExternalDanmakuServiceUrl(
        preset.endpointUrl,
      );
      if (!check.isValid || check.normalizedUrl == null) continue;
      validRows.add(<String, Object?>{
        ...preset.toJson(),
        'endpointUrl': check.normalizedUrl!,
        'type': 'remote',
      });
    }
    final candidate = _normalizeEndpoint(rawEndpoint);
    var activeEndpoint = _localNormalized;
    if (candidate.isNotEmpty &&
        VelaRuntimeConfig.canonicalDanmakuEndpointKey(candidate) != _localNormalized) {
      final check = VelaRuntimeConfig.validateExternalDanmakuServiceUrl(candidate);
      if (check.isValid && check.normalizedUrl != null) {
        activeEndpoint = check.normalizedUrl!;
      }
    }
    return (
      activeEndpoint: activeEndpoint,
      servers: DanmakuSourcePreset.parse(validRows),
    );
  }

  static bool _writeEnvelopeSyncBestEffort(
    String filePath,
    Map<String, Object?> payload,
  ) {
    final temp = File('$filePath.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp');
    try {
      File(filePath).parent.createSync(recursive: true);
      final encoded = encodeVersionedJsonEnvelope(
        schemaVersion: schemaVersion,
        payload: payload,
      );
      temp.writeAsStringSync(encoded, flush: true);
      if (FileSystemEntity.typeSync(filePath, followLinks: false) !=
          FileSystemEntityType.notFound) {
        _deleteFileBestEffort(temp.path);
        return false;
      }
      temp.renameSync(filePath);
      return true;
    } on FileSystemException {
      _deleteFileBestEffort(temp.path);
      return false;
    }
  }

  static void _deleteFileBestEffort(String? path) {
    if (path == null || path.trim().isEmpty) return;
    try {
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.file) {
        File(path).deleteSync();
      }
    } on FileSystemException {
      // Stale snapshot cleanup must not block app startup or saves.
    }
  }

  static String _normalizeEndpoint(String raw) =>
      VelaRuntimeConfig.normalizePath(raw).replaceFirst(RegExp(r'/+$'), '');
}
