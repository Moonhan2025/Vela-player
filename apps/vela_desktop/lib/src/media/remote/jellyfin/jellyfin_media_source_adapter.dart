import 'package:vela_core/vela_core.dart';

import '../common/media_server_adapter_base.dart';

/// Jellyfin media server adapter implementing [RemoteMediaSourceAdapter],
/// [RemoteCatalogCapabilities], [ExternalSubtitleProvider], and [PlaybackReporter].
final class JellyfinMediaSourceAdapter extends MediaServerAdapterBase {
  JellyfinMediaSourceAdapter({
    required super.endpoint,
    super.credentialStore,
    super.createClient,
    super.timeout,
    super.deviceId,
  }) : super(protocol: MediaSourceProtocol.jellyfin);
}
