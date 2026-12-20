import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:vela_core/vela_core.dart';

import '../../../app/app_version.dart';
import '../../../storage/credentials/credential_store.dart';
import '../auth/safe_redirect_guard.dart';
import '../webdav/webdav_path.dart';

/// Bind to the wire origin, including the effective port, plus the service.
String remoteCredentialScope(MediaSourceProtocol? protocol, Uri base) {
  final uri = protocol == MediaSourceProtocol.webdav
      ? WebdavPath.toHttpBaseUri(base)
      : base;
  if (protocol == null ||
      protocol == MediaSourceProtocol.localDirectory ||
      !{'https', 'http'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.port < 1 ||
      uri.port > 65535) {
    throw const FormatException('Invalid credential origin');
  }
  final host = uri.host.toLowerCase();
  final address = InternetAddress.tryParse(host);
  final normalized = address == null || host.contains('%')
      ? host
      : InternetAddress.fromRawAddress(address.rawAddress).address;
  return jsonEncode([protocol.name, uri.scheme, normalized, uri.port]);
}

bool matchesCredentialScope(
  MediaSourceEndpoint old,
  MediaSourceProtocol? protocol,
  Uri base,
) {
  try {
    return remoteCredentialScope(old.protocol, old.baseUri) ==
        remoteCredentialScope(protocol, base);
  } on FormatException {
    return false;
  }
}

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
    this.scope,
  });

  final String? username;
  final String? password;
  final String? accessToken;
  final String? userId;
  final String? serverId;
  final String? scope;

  bool get hasBasicCredentials =>
      (username?.isNotEmpty ?? false) || (password?.isNotEmpty ?? false);

  bool get hasAccessToken => accessToken != null && accessToken!.isNotEmpty;

  String? basicAuthHeader() {
    if (!hasBasicCredentials) return null;
    final encoded = base64Encode(
      utf8.encode('${username ?? ''}:${password ?? ''}'),
    );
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
  }) => RemoteCredentialPayload(
    username: username,
    password: password,
    accessToken: accessToken,
    userId: userId,
    serverId: serverId ?? this.serverId,
    scope: scope,
  );

  Uint8List toBytes({MediaSourceEndpoint? endpoint}) {
    final binding = endpoint == null
        ? scope
        : remoteCredentialScope(endpoint.protocol, endpoint.baseUri);
    if (binding == null || (scope != null && scope != binding)) {
      throw const CredentialStoreException(CredentialFailure.invalidReference);
    }
    final map = <String, Object?>{
      'scope': binding,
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
        if (raw is! String) {
          throw const FormatException('Invalid credential field');
        }
        return raw;
      }

      return RemoteCredentialPayload(
        scope: optString('scope'),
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

// The DPAPI store serializes individual file operations. Keep a session
// refresh's existence check and write together with respect to retirement.
// Only completion signals are retained, never credentials or borrowed bytes.
final _mutations = <String, Future<void>>{};

Future<void> _mutate(String ref, Future<void> Function() operation) async {
  final previous = _mutations[ref];
  final done = Completer<void>();
  _mutations[ref] = done.future;
  try {
    if (previous != null) await previous;
    await operation();
  } finally {
    if (identical(_mutations[ref], done.future)) _mutations.remove(ref);
    done.complete();
  }
}

Future<void> retireEndpointCredential(CredentialStore store, String ref) =>
    _mutate(ref, () => store.delete(ref));

/// Encodes and stores [payload] into [store], wiping temporary bytes afterwards.
Future<void> writeEndpointCredential(
  CredentialStore store,
  String credentialRef,
  RemoteCredentialPayload payload, {
  MediaSourceEndpoint? endpoint,
}) => _mutate(credentialRef, () async {
  // Only a new, explicitly scoped login may create a reference.
  if (endpoint == null && !await store.contains(credentialRef)) return;
  final bytes = payload.toBytes(endpoint: endpoint);
  try {
    await store.write(credentialRef, bytes);
  } finally {
    bytes.fillRange(0, bytes.length, 0);
  }
});

/// Executes [action] with borrowed credential bytes for [endpoint] (or `null`
/// for anonymous endpoints), wiping borrowed bytes on completion.
Future<T> withEndpointCredentialBytes<T>(
  CredentialStore? store,
  MediaSourceEndpoint endpoint,
  FutureOr<T> Function(Uint8List? bytes) action,
) async {
  return _withVerifiedCredential(store, endpoint, (bytes, _) => action(bytes));
}

Future<T> _withVerifiedCredential<T>(
  CredentialStore? store,
  MediaSourceEndpoint endpoint,
  FutureOr<T> Function(Uint8List?, RemoteCredentialPayload?) action,
) async {
  final ref = endpoint.credentialRef;
  if (ref == null) return await action(null, null);
  if (store == null) throw const CredentialStoreUnavailableException();
  // Never bind a legacy payload on first use: an imported endpoint
  // may already point to a different server.
  final result = await store.withSecret(ref, (bytes) async {
    late RemoteCredentialPayload payload;
    try {
      payload = RemoteCredentialPayload.fromBytes(bytes);
      if (payload.scope !=
          remoteCredentialScope(endpoint.protocol, endpoint.baseUri)) {
        return null;
      }
    } on FormatException {
      return null;
    }
    return (value: await action(bytes, payload));
  });
  if (result == null) {
    throw const CredentialStoreException(CredentialFailure.invalidReference);
  }
  return result.value;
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
  )
  action,
}) async {
  try {
    T? captured;
    final report = await _withVerifiedCredential(store, endpoint, (_, cred) {
      return safeConnectionReport(() async {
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
      CredentialFailure.invalidCiphertext => ConnectionStatus.authFailed,
      _ => ConnectionStatus.unknown,
    };
    return (
      report: ConnectionReport(status: status, serverName: serverName),
      value: null,
    );
  }
}
