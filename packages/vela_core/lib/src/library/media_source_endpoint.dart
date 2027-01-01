import 'dart:async';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../config/vela_profile_backup.dart';
import '../json_fields.dart';
import '../media/media_source.dart';
import '../playback/player_backend.dart';
import 'library_records.dart';

part 'source_item_facts.dart';

enum MediaSourceProtocol { localDirectory, webdav, emby, jellyfin }

/// Persistable endpoint configuration. A local root uses a file URI.
/// Authentication and signed URLs belong to request resolution only.
@immutable
final class MediaSourceEndpoint {
  MediaSourceEndpoint({
    required this.endpointId,
    required this.kind,
    required this.displayName,
    required this.baseUri,
    this.readOnly = true,
    this.supportsSearch = false,
    this.supportsBrowse = true,
    this.credentialRef,
    MediaSourceProtocol? protocol,
    this.enabled = true,
    this.lastScannedAt,
  }) : protocol = protocol ?? _inferProtocol(kind, baseUri) {
    if (!_validKey(endpointId) ||
        (this.protocol == MediaSourceProtocol.localDirectory &&
            (kind != MediaSourceKind.localFile || baseUri.scheme != 'file')) ||
        (this.protocol != null && this.protocol != MediaSourceProtocol.localDirectory &&
            kind != MediaSourceKind.privateCloud) ||
        (credentialRef != null && !_validKey(credentialRef!)) ||
        displayName.trim().isEmpty ||
        !baseUri.hasScheme ||
        (baseUri.scheme == 'file'
            ? kind != MediaSourceKind.localFile || !baseUri.hasAbsolutePath
            : baseUri.host.isEmpty) ||
        baseUri.userInfo.isNotEmpty ||
        baseUri.hasQuery ||
        baseUri.hasFragment ||
        _unsafeText(displayName) ||
        _unsafeText(baseUri.authority) ||
        _unsafeText(baseUri.path)) {
      throw const FormatException('Invalid media endpoint');
    }
  }

  final String endpointId;
  final MediaSourceKind kind;
  final String displayName;
  final Uri baseUri;
  final bool readOnly;
  final bool supportsSearch;
  final bool supportsBrowse;
  final String? credentialRef;
  final MediaSourceProtocol? protocol;
  final bool enabled;
  final DateTime? lastScannedAt;

  // An HTTP origin alone cannot distinguish DAV, Emby and Jellyfin.
  static MediaSourceProtocol? _inferProtocol(MediaSourceKind kind, Uri uri) =>
      switch ((kind, uri.scheme)) {
        (MediaSourceKind.localFile, 'file') => MediaSourceProtocol.localDirectory,
        (MediaSourceKind.privateCloud, 'dav' || 'davs' || 'webdav' || 'webdavs') =>
          MediaSourceProtocol.webdav,
        _ => null,
      };

  static bool _validKey(String value) =>
      RegExp(r'^[a-zA-Z0-9_.:-]+$').hasMatch(value) &&
      !_assignment.hasMatch(value);

  static bool _unsafeText(String value, {bool forbidUrl = false}) {
    // Local paths and private addresses are valid on a device. The portable
    // profile scanner also flags these, so check decoded assignments directly.
    for (var depth = 0; depth < 8; depth++) {
      if (_assignment.hasMatch(value) ||
          (forbidUrl && value.contains('://'))) {
        return true;
      }
      if (!_encoded.hasMatch(value)) {
        final risks = VelaProfileBackup.scanForbiddenSecretsOrPaths(value);
        return risks.any((risk) => risk == 'credentials' ||
            risk == 'forbidden_field' || risk == 'nesting_limit');
      }
      try {
        value = Uri.decodeComponent(value);
      } on FormatException {
        return true;
      } on ArgumentError {
        return true;
      }
    }
    return true;
  }

  static final _encoded = RegExp(r'%[a-f0-9]{2}', caseSensitive: false);
  static final _assignment = RegExp(
    r'(?:password|token|cookies?|secret|api[-_]?key|authorization)\s*[:=/]'
    r'|\b(?:sig(?:nature)?|credentials?|auth|passwd)\s*='
    r'|\b(?:basic|bearer)\s+\S+|[\x00-\x1f]|://[^/\s]*@',
    caseSensitive: false,
  );

  Map<String, Object?> toJson() => {
    'endpointId': endpointId,
    'kind': kind.name,
    'displayName': displayName,
    'baseUri': baseUri.toString(),
    'readOnly': readOnly,
    'supportsSearch': supportsSearch,
    'supportsBrowse': supportsBrowse,
    'credentialRef': ?credentialRef,
    'protocol': ?protocol?.name,
    'enabled': enabled,
    'lastScannedAt': ?lastScannedAt?.toUtc().toIso8601String(),
  };

  factory MediaSourceEndpoint.fromJson(Object? raw) {
    const keys = {
      'endpointId', 'kind', 'displayName', 'baseUri', 'readOnly',
      'supportsSearch', 'supportsBrowse', 'credentialRef',
      'protocol', 'enabled', 'lastScannedAt',
    };
    const invalid = FormatException('Invalid media endpoint');
    if (raw is! Map<String, Object?> || !raw.keys.every(keys.contains)) {
      throw invalid;
    }
    bool flag(String key, bool fallback) => !raw.containsKey(key)
        ? fallback
        : jsonBool(raw[key]) ?? (throw invalid);
    final ref = raw['credentialRef'];
    if (ref != null && ref is! String) throw invalid;
    final scanned = raw['lastScannedAt'];
    return MediaSourceEndpoint(
      protocol: raw['protocol'] == null ? null :
          jsonEnum(raw['protocol'], MediaSourceProtocol.values) ?? (throw invalid),
      enabled: flag('enabled', true),
      lastScannedAt: scanned == null ? null :
          DateTime.tryParse(jsonString(scanned) ?? '') ?? (throw invalid),
      endpointId: jsonString(raw['endpointId']) ?? (throw invalid),
      kind: jsonEnum(raw['kind'], MediaSourceKind.values) ?? (throw invalid),
      displayName: jsonString(raw['displayName']) ?? (throw invalid),
      baseUri: Uri.tryParse(jsonString(raw['baseUri']) ?? '') ?? (throw invalid),
      readOnly: flag('readOnly', true),
      supportsSearch: flag('supportsSearch', false),
      supportsBrowse: flag('supportsBrowse', true),
      credentialRef: jsonString(ref),
    );
  }
}

/// The implementation scopes credential access to its own endpoint, wiping
/// temporary bytes after the callback. Anonymous access receives null.
/// Both resolvePlayable and resolveSource return transient MediaOpenRequest
/// headers and must not write them into the endpoint or source record.
abstract interface class RemoteMediaSourceAdapter implements MediaSourceProvider {
  MediaSourceEndpoint get endpoint;
  Future<bool> testConnection();
  Future<T> withEndpointCredential<T>(
    FutureOr<T> Function(Uint8List? bytes) action,
  );

  /// Works without a locator. Reject items from other endpoints.
  Future<MediaOpenRequest> resolveSource(SourceItemRef item);
}

/// Provider-local identity is distinct from an admitted library series ID.
abstract interface class MetadataProvider {
  String get providerId;
  Future<List<MediaIdentity>> search(String query, {int limit = 20});
  Future<MediaIdentity?> details(String externalId);
  Future<Uri?> cover(String externalId);
}
