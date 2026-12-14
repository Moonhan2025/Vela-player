import 'package:vela_core/vela_core.dart';

import '../common/media_server_adapter_base.dart';

/// Emby media server adapter implementing [RemoteMediaSourceAdapter],
/// [RemoteCatalogCapabilities], [ExternalSubtitleProvider], and [PlaybackReporter].
final class EmbyMediaSourceAdapter extends MediaServerAdapterBase {
  EmbyMediaSourceAdapter({
    required super.endpoint,
    super.credentialStore,
    super.createClient,
    super.timeout,
    super.deviceId,
  }) : super(protocol: MediaSourceProtocol.emby);
}
