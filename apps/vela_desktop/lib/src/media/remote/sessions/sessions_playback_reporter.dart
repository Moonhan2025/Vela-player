import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../../../storage/credentials/credential_store.dart';
import '../common/direct_play_validator.dart';
import '../common/media_server_auth.dart';
import '../common/remote_credentials.dart';
import '../common/remote_http_transport.dart';

/// Standard Emby / Jellyfin `/Sessions/Playing*` reporter implementing [PlaybackReporter].
///
/// Converts [PendingPlaybackReport] / [PlaybackReportPayload] into standard
/// `PositionTicks` (`positionMs * 10000`) payloads and returns sanitized
/// [ConnectionReport]s on all transport/server failures.
final class SessionsPlaybackReporter implements PlaybackReporter {
  SessionsPlaybackReporter({
    required this.endpoint,
    this._credentialStore,
    http.Client Function()? createClient,
    Duration timeout = const Duration(seconds: 8),
    this._deviceId = 'vela-desktop',
  }) : _baseHttpUri = MediaServerAuth.normalizeHttpBaseUri(endpoint.baseUri),
       _serverName = MediaServerAuth.serverNameFor(
         endpoint.protocol ?? (throw const FormatException('Missing protocol')),
       ),
       _transport = RemoteHttpTransport(
         createClient: createClient ?? http.Client.new,
         timeout: timeout,
       ) {
    if (endpoint.kind != MediaSourceKind.privateCloud) {
      throw const FormatException('Expected privateCloud endpoint');
    }
  }

  final MediaSourceEndpoint endpoint;
  final CredentialStore? _credentialStore;
  final String _deviceId;
  final Uri _baseHttpUri;
  final String _serverName;
  final RemoteHttpTransport _transport;

  @override
  Future<ConnectionReport> testConnectionReport() async {
    final stopwatch = Stopwatch()..start();
    final publicInfo = await MediaServerAuth.fetchPublicInfo(
      transport: _transport,
      baseHttpUri: _baseHttpUri,
      serverName: _serverName,
    );
    if (!publicInfo.report.ok) {
      stopwatch.stop();
      return ConnectionReport(
        status: publicInfo.report.status,
        serverName: _serverName,
        latencyMs: stopwatch.elapsedMilliseconds,
      );
    }

    final authOutcome = await runSafeCredentialOperation<void>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: _serverName,
      action: (cred) async {
        final session = await MediaServerAuth.ensureSession(
          transport: _transport,
          baseHttpUri: _baseHttpUri,
          serverName: _serverName,
          credential: cred,
          deviceId: _deviceId,
          store: _credentialStore,
          credentialRef: endpoint.credentialRef,
        );
        if (!session.report.ok || session.active == null) {
          return (report: session.report, value: null);
        }
        final sysInfoUri =
            DirectPlayValidator.resolveServerPath(_baseHttpUri, '/System/Info');
        if (sysInfoUri == null) {
          return (
            report: ConnectionReport(
              status: ConnectionStatus.protocolError,
              serverName: _serverName,
            ),
            value: null,
          );
        }
        final res = await _transport.send(
          method: 'GET',
          uri: sysInfoUri,
          serverName: _serverName,
          headers: session.active!.mediaServerHeaders(deviceId: _deviceId),
        );
        return (report: res.report, value: null);
      },
    );
    stopwatch.stop();
    return ConnectionReport(
      status: authOutcome.report.status,
      serverName: _serverName,
      serverVersion: publicInfo.version,
      latencyMs: stopwatch.elapsedMilliseconds,
    );
  }

  @override
  Future<ConnectionReport> reportPlayback(PlaybackReportPayload payload) async {
    if (payload.endpointId != endpoint.endpointId) {
      return ConnectionReport(
        status: ConnectionStatus.protocolError,
        serverName: _serverName,
      );
    }

    final subPath = switch (payload.event) {
      PlaybackReportEvent.playing => '/Sessions/Playing',
      PlaybackReportEvent.progress => '/Sessions/Playing/Progress',
      PlaybackReportEvent.stopped => '/Sessions/Playing/Stopped',
    };
    final uri = DirectPlayValidator.resolveServerPath(_baseHttpUri, subPath);
    if (uri == null) {
      return ConnectionReport(
        status: ConnectionStatus.protocolError,
        serverName: _serverName,
      );
    }

    final bodyText = jsonEncode(<String, Object?>{
      'ItemId': payload.providerItemId,
      'PositionTicks': payload.positionMs * 10000,
      'IsPaused': payload.paused,
      if (payload.event == PlaybackReportEvent.stopped) 'Played': payload.played,
      'PlayMethod': 'DirectPlay',
      'CanSeek': true,
    });

    final outcome = await runSafeCredentialOperation<void>(
      store: _credentialStore,
      endpoint: endpoint,
      serverName: _serverName,
      action: (cred) async {
        final session = await MediaServerAuth.ensureSession(
          transport: _transport,
          baseHttpUri: _baseHttpUri,
          serverName: _serverName,
          credential: cred,
          deviceId: _deviceId,
          store: _credentialStore,
          credentialRef: endpoint.credentialRef,
        );
        if (!session.report.ok || session.active == null) {
          return (report: session.report, value: null);
        }

        Future<RemoteHttpResult> postWith(RemoteCredentialPayload activeCred) =>
            _transport.send(
              method: 'POST',
              uri: uri,
              serverName: _serverName,
              headers: <String, String>{
                ...activeCred.mediaServerHeaders(deviceId: _deviceId),
                'Content-Type': 'application/json; charset=utf-8',
              },
              bodyText: bodyText,
              expectedStatuses: const {200, 204},
            );

        var result = await postWith(session.active!);
        if (result.report.status == ConnectionStatus.authFailed &&
            session.active!.hasBasicCredentials) {
          final refreshed = await MediaServerAuth.authenticateByName(
            transport: _transport,
            baseHttpUri: _baseHttpUri,
            serverName: _serverName,
            credential: session.active!,
            deviceId: _deviceId,
            store: _credentialStore,
            credentialRef: endpoint.credentialRef,
          );
          if (refreshed.report.ok && refreshed.updated != null) {
            result = await postWith(refreshed.updated!);
          }
        }
        return (report: result.report, value: null);
      },
    );
    return outcome.report;
  }
}
