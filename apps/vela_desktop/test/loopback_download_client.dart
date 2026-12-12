import 'dart:io';

/// Preserve logical URIs and all transfer/verification code. Only the socket
/// endpoint is replaced so no fixture can reach a public service.
class LoopbackDownloadClient implements HttpClient {
  LoopbackDownloadClient(this.server, this.onRequest);
  final HttpServer server;
  final void Function(Uri) onRequest;
  final HttpClient _client = HttpClient()..findProxy = (_) => 'DIRECT';

  @override
  Future<HttpClientRequest> getUrl(Uri url) {
    onRequest(url);
    return _client.getUrl(
      Uri(
        scheme: 'http',
        host: server.address.address,
        port: server.port,
        path: '/${url.pathSegments.last}',
      ),
    );
  }

  @override
  set connectionTimeout(Duration? timeout) =>
      _client.connectionTimeout = timeout;

  @override
  set findProxy(String Function(Uri)? proxy) {}

  @override
  void close({bool force = false}) => _client.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
