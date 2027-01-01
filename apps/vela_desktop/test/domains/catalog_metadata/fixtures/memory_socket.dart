import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

/// Explicit secondary transport for hosts without TCP loopback. Only transports
/// bytes. The SDK still serializes and parses both sides of the HTTP exchange.
final class MemoryListener extends Stream<Socket> implements ServerSocket {
  final _connections = StreamController<Socket>();
  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;
  @override
  int get port => 80;
  @override
  StreamSubscription<Socket> listen(
    void Function(Socket)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _connections.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  Future<ServerSocket> close() async {
    await _connections.close();
    return this;
  }

  Future<ConnectionTask<Socket>> connect(
    Uri uri,
    String? proxyHost,
    int? proxyPort,
  ) async {
    if (uri.host != address.address || uri.port != port || proxyHost != null) {
      throw StateError('Unexpected endpoint');
    }
    final a = StreamController<Uint8List>(), b = StreamController<Uint8List>();
    final socket = _Endpoint(a, b);
    _connections.add(_Endpoint(b, a));
    return ConnectionTask.fromSocket(
      Future<Socket>.value(socket),
      socket.destroy,
    );
  }
}

final class _Endpoint extends Stream<Uint8List> implements Socket {
  _Endpoint(this._in, this._out);
  final StreamController<Uint8List> _in, _out;
  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;
  @override
  InternetAddress get remoteAddress => address;
  @override
  int get port => 80;
  @override
  int get remotePort => 80;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      option == SocketOption.tcpNoDelay;
  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _in.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  void add(List<int> data) {
    if (!_out.isClosed) _out.add(Uint8List.fromList(data));
  }

  @override
  Future<void> addStream(Stream<List<int>> data) => data.forEach(add);
  @override
  Future<void> flush() async {}
  @override
  Future<void> get done => _out.done;
  @override
  Future<void> close() => _out.close();
  @override
  void destroy() {
    _out.close();
    _in.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('${invocation.memberName}');
}
