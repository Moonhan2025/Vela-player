import 'package:meta/meta.dart';

import '../media/media_source.dart';
import 'library_catalog.dart';
import 'library_records.dart';
import 'media_source_endpoint.dart';

enum ConnectionStatus {
  ok('连接成功'),
  authFailed('认证失败'),
  forbidden('没有访问权限，请检查媒体库授权'),
  unreachable('无法连接服务器'),
  tlsError('安全连接失败'),
  timeout('连接超时'),
  protocolError('服务器响应异常'),
  notFound('找不到指定资源'),
  redirectedCrossOrigin('无法确认跨域重定向的凭据安全性'),
  unsupported('不支持该能力'),
  unknown('未知连接错误');

  const ConnectionStatus(this.safeMessage);
  final String safeMessage;
}

/// Never accept arbitrary diagnostic text, server nicknames or exception
/// strings. Only a known product and a numeric version can leave the adapter.
@immutable
final class ConnectionReport {
  ConnectionReport({
    required this.status,
    String? serverName,
    String? serverVersion,
    this.latencyMs,
  }) : serverName = switch (serverName?.toLowerCase()) {
         'emby' => 'Emby',
         'jellyfin' => 'Jellyfin',
         'webdav' => 'WebDAV',
         _ => null,
       },
       serverVersion = serverVersion != null && _version.hasMatch(serverVersion)
           ? serverVersion : null {
    if ((latencyMs ?? 0) < 0) throw ArgumentError('Invalid latency');
  }

  static final _version = RegExp(r'^[0-9]{1,5}(?:\.[0-9]{1,5}){1,3}$');
  final ConnectionStatus status;
  final String? serverName;
  final String? serverVersion;
  final int? latencyMs;
  bool get ok => status == ConnectionStatus.ok;
  String get safeMessage => status.safeMessage;
}

/// Optional alongside RemoteMediaSourceAdapter.testConnection() (bool).
/// Convert failures to this safe value inside the credential callback.
abstract interface class ConnectionDiagnostics {
  Future<ConnectionReport> testConnectionReport();
}

/// Use browse for roots' children. Cursor and update hints must be opaque
/// non-secret IDs. Incremental results never establish absence of other items.
abstract interface class RemoteCatalogCapabilities
    implements RemoteMediaSourceAdapter, ConnectionDiagnostics {
  Future<MediaCatalogPage> discoverViews({String? cursor, int limit = 50});
  bool get supportsIncrementalListing;
  Future<MediaCatalogPage> listChanges({
    required DateTime since,
    String? folderId,
    String? cursor,
    int limit = 50,
  });
}

abstract interface class ExternalSubtitleProvider {
  Future<List<RemoteSubtitleTrack>> listExternalSubtitles(SourceItemKey source);
  Future<SubtitleFetchDescriptor> describeSubtitle(
    SourceItemKey source, RemoteSubtitleTrack track,
  );
}

abstract interface class PlaybackReporter implements ConnectionDiagnostics {
  Future<ConnectionReport> reportPlayback(PlaybackReportPayload payload);
}
