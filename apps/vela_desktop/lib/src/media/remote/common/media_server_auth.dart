import 'dart:convert';
import 'dart:typed_data';

import 'package:vela_core/vela_core.dart';

import '../../../storage/credentials/credential_store.dart';
import 'direct_play_validator.dart';
import 'remote_credentials.dart';
import 'remote_http_transport.dart';

/// Shared Emby / Jellyfin authentication & public-info helper used by both
/// [MediaServerAdapterBase] and [SessionsPlaybackReporter].
abstract final class MediaServerAuth {
  static String serverNameFor(MediaSourceProtocol protocol) => switch (protocol) {
    MediaSourceProtocol.emby => 'Emby',
    MediaSourceProtocol.jellyfin => 'Jellyfin',
    _ => throw const FormatException('Expected Emby or Jellyfin protocol'),
  };

  static Uri normalizeHttpBaseUri(Uri baseUri) {
    final scheme = baseUri.scheme.toLowerCase();
    if ((scheme != 'http' && scheme != 'https') ||
        baseUri.host.isEmpty ||
        baseUri.userInfo.isNotEmpty ||
        baseUri.hasQuery ||
        baseUri.hasFragment) {
      throw const FormatException('Unsafe media server base URI');
    }
    final path = baseUri.path.isEmpty ? '' : baseUri.path;
    final cleanPath = path.length > 1 && path.endsWith('/')
        ? path.substring(0, path.length - 1)
        : (path == '/' ? '' : path);
    return Uri(
      scheme: scheme,
      host: baseUri.host,
      port: baseUri.hasPort ? baseUri.port : null,
      path: cleanPath,
    );
  }

  static Future<({ConnectionReport report, String? version})> fetchPublicInfo({
    required RemoteHttpTransport transport,
    required Uri baseHttpUri,
    required String serverName,
  }) async {
    final uri = DirectPlayValidator.resolveServerPath(
      baseHttpUri,
      '/System/Info/Public',
    );
    if (uri == null) {
      return (
        report: ConnectionReport(
          status: ConnectionStatus.protocolError,
          serverName: serverName,
        ),
        version: null,
      );
    }
    final result = await transport.send(
      method: 'GET',
      uri: uri,
      serverName: serverName,
    );
    if (!result.report.ok || result.response == null) {
      return (report: result.report, version: null);
    }
    final json = decodeJsonObject(result.response!.bodyBytes);
    if (json == null) {
      return (
        report: ConnectionReport(
          status: ConnectionStatus.protocolError,
          serverName: serverName,
        ),
        version: null,
      );
    }
    final version = json['Version'] is String ? json['Version'] as String : null;
    return (
      report: ConnectionReport(
        status: ConnectionStatus.ok,
        serverName: serverName,
        serverVersion: version,
      ),
      version: version,
    );
  }

  static Future<({ConnectionReport report, RemoteCredentialPayload? updated})>
      authenticateByName({
    required RemoteHttpTransport transport,
    required Uri baseHttpUri,
    required String serverName,
    required RemoteCredentialPayload credential,
    required String deviceId,
    CredentialStore? store,
    String? credentialRef,
  }) async {
    if (!credential.hasBasicCredentials) {
      return (
        report: ConnectionReport(
          status: ConnectionStatus.authFailed,
          serverName: serverName,
        ),
        updated: null,
      );
    }
    final uri = DirectPlayValidator.resolveServerPath(
      baseHttpUri,
      '/Users/AuthenticateByName',
    );
    if (uri == null) {
      return (
        report: ConnectionReport(
          status: ConnectionStatus.protocolError,
          serverName: serverName,
        ),
        updated: null,
      );
    }
    final headers = <String, String>{
      ...credential.mediaServerHeaders(
        deviceId: deviceId,
        includeToken: false,
      ),
      'Content-Type': 'application/json; charset=utf-8',
    };
    final body = jsonEncode(<String, Object?>{
      'Username': credential.username ?? '',
      'Pw': credential.password ?? '',
    });
    final result = await transport.send(
      method: 'POST',
      uri: uri,
      serverName: serverName,
      headers: headers,
      bodyText: body,
      expectedStatuses: const {200},
    );
    if (!result.report.ok || result.response == null) {
      return (report: result.report, updated: null);
    }
    final json = decodeJsonObject(result.response!.bodyBytes);
    final accessToken = json?['AccessToken'];
    final userObj = json?['User'];
    final userId = userObj is Map<Object?, Object?> ? userObj['Id'] : null;
    final serverId = json?['ServerId'];
    if (accessToken is! String ||
        accessToken.isEmpty ||
        userId is! String ||
        userId.isEmpty) {
      return (
        report: ConnectionReport(
          status: ConnectionStatus.protocolError,
          serverName: serverName,
        ),
        updated: null,
      );
    }

    final updated = credential.withSession(
      accessToken: accessToken,
      userId: userId,
      serverId: serverId is String && serverId.isNotEmpty ? serverId : null,
    );
    if (store != null && credentialRef != null) {
      await writeEndpointCredential(store, credentialRef, updated);
    }
    return (
      report: ConnectionReport(
        status: ConnectionStatus.ok,
        serverName: serverName,
      ),
      updated: updated,
    );
  }

  static Future<({ConnectionReport report, RemoteCredentialPayload? active})>
      ensureSession({
    required RemoteHttpTransport transport,
    required Uri baseHttpUri,
    required String serverName,
    required RemoteCredentialPayload? credential,
    required String deviceId,
    CredentialStore? store,
    String? credentialRef,
  }) async {
    if (credential == null) {
      return (
        report: ConnectionReport(
          status: ConnectionStatus.authFailed,
          serverName: serverName,
        ),
        active: null,
      );
    }
    if (credential.hasAccessToken && (credential.userId?.isNotEmpty ?? false)) {
      return (
        report: ConnectionReport(
          status: ConnectionStatus.ok,
          serverName: serverName,
        ),
        active: credential,
      );
    }
    final auth = await authenticateByName(
      transport: transport,
      baseHttpUri: baseHttpUri,
      serverName: serverName,
      credential: credential,
      deviceId: deviceId,
      store: store,
      credentialRef: credentialRef,
    );
    return (report: auth.report, active: auth.updated);
  }

  static Map<String, Object?>? decodeJsonObject(Uint8List bytes) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map<Object?, Object?>) {
        return decoded.cast<String, Object?>();
      }
      return null;
    } catch (_) {
      return null;
    }
  }
}
