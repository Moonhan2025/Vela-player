import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:vela_core/vela_core.dart';

import '../../../app/app_version.dart';
import '../../../storage/credentials/credential_store.dart';
import '../auth/safe_redirect_guard.dart';

/// Transient, in-memory representation of decoded endpoint credentials.
///
/// Never persist, log, or include this object in diagnostics or error messages.
final class RemoteCredentialPayload {
  const RemoteCredentialPayload({
    this.username,
    this.password,
    this.accessToken,
    this.userId,
    this.serverId,
  });

  final String? username;
  final String? password;
  final String? accessToken;
  final String? userId;
  final String? serverId;

  bool get hasBasicCredentials =>
      (username?.isNotEmpty ?? false) || (password?.isNotEmpty ?? false);

  bool get hasAccessToken => accessToken != null && accessToken!.isNotEmpty;

  String? basicAuthHeader() {
    if (!hasBasicCredentials) return null;
    final encoded = base64Encode(utf8.encode('${username ?? ''}:${password ?? ''}'));
    return 'Basic $encoded';
  }

  String mediaBrowserAuthHeader({
    String clientName = 'Vela',
    String deviceName = 'Desktop',
    String deviceId = 'vela-desktop',
    String version = kAppVersion,
    bool includeToken = true,
  }) {
    String clean(String value) =>
        value.replaceAll(RegExp(r'["\\\r\n\x00-\x1f\x7f]'), '');

    final parts = <String>[
      'Client="${clean(clientName)}"',
      'Device="${clean(deviceName)}"',
      'DeviceId="${clean(deviceId)}"',
      'Version="${clean(version)}"',
      if (includeToken && hasAccessToken) 'Token="${clean(accessToken!)}"',
    ];
    return 'MediaBrowser ${parts.join(', ')}';
  }

  Map<String, String> mediaServerHeaders({
    String deviceId = 'vela-desktop',
    bool includeToken = true,
  }) {
    final headers = <String, String>{
      'Authorization': mediaBrowserAuthHeader(
        deviceId: deviceId,
        includeToken: includeToken,
      ),
    };
    if (includeToken && hasAccessToken) {
      headers['X-Emby-Token'] = accessToken!;
    }
    return headers;
  }

  RemoteCredentialPayload withSession({
    required String accessToken,
    required String userId,
    String? serverId,
  }) =>
      RemoteCredentialPayload(
        username: username,
        password: password,
        accessToken: accessToken,
        userId: userId,
        serverId: serverId ?? this.serverId,
      );

  Uint8List toBytes() {
    final map = <String, Object?>{
      if (username != null) 'username': username,
      if (password != null) 'password': password,
      if (accessToken != null) 'accessToken': accessToken,
      if (userId != null) 'userId': userId,
      if (serverId != null) 'serverId': serverId,
    };
    return Uint8List.fromList(utf8.encode(jsonEncode(map)));
  }

  static RemoteCredentialPayload fromBytes(Uint8List bytes) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<Object?, Object?>) {
        throw const FormatException('Invalid credential payload');
      }
      String? optString(String key) {
        final raw = decoded[key];
        if (raw == null) return null;
        if (raw is! String) throw const FormatException('Invalid credential field');
        return raw;
      }

      return RemoteCredentialPayload(
        username: optString('username'),
        password: optString('password'),
        accessToken: optString('accessToken'),
        userId: optString('userId'),
        serverId: optString('serverId'),
      );
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('Invalid credential payload');
    }
  }
}

/// Encodes and stores [payload] into [store], wiping temporary bytes afterwards.
Future<void> writeEndpointCredential(
  CredentialStore store,
  String credentialRef,
  RemoteCredentialPayload payload,
) async {
  final bytes = payload.toBytes();
  try {
    await store.write(credentialRef, bytes);
  } finally {
    bytes.fillRange(0, bytes.length, 0);
  }
}

/// Executes [action] with borrowed credential bytes for [endpoint] (or `null`
/// for anonymous endpoints), wiping borrowed bytes on completion.
Future<T> withEndpointCredentialBytes<T>(
  CredentialStore? store,
  MediaSourceEndpoint endpoint,
  FutureOr<T> Function(Uint8List? bytes) action,
) async {
  final ref = endpoint.credentialRef;
  if (ref == null) return await action(null);
  if (store == null) throw const CredentialStoreUnavailableException();
  return store.withSecret(ref, action);
}

typedef CredentialOperationOutcome<T> = ({ConnectionReport report, T? value});

/// Runs an authenticated network/parse operation inside [withEndpointCredentialBytes]
/// and wraps it with W2B [safeConnectionReport] so transport/parse failures keep
/// their exact sanitized [ConnectionStatus] instead of collapsing into
/// [CredentialFailure.actionFailed].
Future<CredentialOperationOutcome<T>> runSafeCredentialOperation<T>({
  required CredentialStore? store,
  required MediaSourceEndpoint endpoint,
  required String serverName,
  required Future<CredentialOperationOutcome<T>> Function(
    RemoteCredentialPayload? credential,
  ) action,
}) async {
  try {
    T? captured;
    final report = await withEndpointCredentialBytes(store, endpoint, (bytes) {
      return safeConnectionReport(() async {
        final cred = bytes == null || bytes.isEmpty
            ? null
            : RemoteCredentialPayload.fromBytes(bytes);
        final outcome = await action(cred);
        captured = outcome.value;
        return outcome.report;
      });
    });
    return (report: report, value: report.ok ? captured : null);
  } on CredentialStoreException catch (error) {
    final status = switch (error.reason) {
      CredentialFailure.missing ||
      CredentialFailure.invalidReference ||
      CredentialFailure.unavailable ||
      CredentialFailure.protectionFailed ||
      CredentialFailure.invalidCiphertext =>
        ConnectionStatus.authFailed,
      _ => ConnectionStatus.unknown,
    };
    return (
      report: ConnectionReport(status: status, serverName: serverName),
      value: null,
    );
  }
}
