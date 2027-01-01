import 'package:vela_core/vela_core.dart';
import 'package:http/http.dart' as http;

import '../../../quality/vela_http_client_factory.dart';

import '../common/media_server_adapter_base.dart';

/// Emby media server adapter implementing [RemoteMediaSourceAdapter],
/// [RemoteCatalogCapabilities], [ExternalSubtitleProvider], and [PlaybackReporter].
final class EmbyMediaSourceAdapter extends MediaServerAdapterBase {
  EmbyMediaSourceAdapter({
    required super.endpoint,
    super.credentialStore,
    http.Client Function()? createClient,
    super.timeout,
    super.deviceId,
  }) : super(
         createClient: createClient ?? VelaHttpClientFactory.privateMedia,
         protocol: MediaSourceProtocol.emby,
       );
}
