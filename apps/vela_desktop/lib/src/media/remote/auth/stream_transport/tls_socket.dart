import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'request_context.dart';
import 'transport_types.dart';

Future<void> closeRawSocket(RawSocket socket) async {
  try {
    await socket.close();
  } catch (_) {
    // Best-effort close.
  }
}

Future<RawSecureSocket> performRawTlsHandshake(
  RawSocket socket,
  String host,
  RequestContext context,
) {
  final completer = Completer<RawSecureSocket>();
  if (context.aborted) {
    unawaited(closeRawSocket(socket));
    completer.completeError(const Cancelled());
    return completer.future;
  }
  unawaited(
    context.whenAborted.then((_) {
      if (!completer.isCompleted) completer.completeError(const Cancelled());
      try {
        socket.shutdown(SocketDirection.both);
      } catch (_) {
        // Best-effort shutdown.
      }
      unawaited(closeRawSocket(socket));
    }),
  );
  unawaited(
    RawSecureSocket.secure(socket, host: host).then<void>(
      (secure) {
        if (completer.isCompleted) {
          unawaited(closeRawSocket(secure));
        } else {
          completer.complete(secure);
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!completer.isCompleted) completer.completeError(error, stack);
      },
    ),
  );
  return completer.future;
}

final class TlsSocketAdapter extends Stream<Uint8List> implements Socket {
  TlsSocketAdapter(
    this._secure,
    this._raw,
    this._localAddress,
    this._localPort,
    this._remoteAddress,
    this._remotePort,
  ) {
    _controller.onPause = () => _secure.readEventsEnabled = false;
    _controller.onResume = () {
      if (!_destroyed && !_controller.isClosed) {
        _secure.readEventsEnabled = true;
        _drain();
      }
    };
    _subscription = _secure.listen(
      (event) {
        if (event == RawSocketEvent.read) {
          _drain();
        } else if (event == RawSocketEvent.write) {
          _flushPending();
        } else if (event == RawSocketEvent.readClosed) {
          _drain();
          _finish();
        } else {
          _finish();
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!_controller.isClosed) _controller.addError(error, stackTrace);
        _finish();
      },
      onDone: _finish,
      cancelOnError: false,
    );
  }

  final RawSecureSocket _secure;
  final RawSocket _raw;
  final InternetAddress _localAddress;
  final int _localPort;
  final InternetAddress _remoteAddress;
  final int _remotePort;
  late final StreamSubscription<RawSocketEvent> _subscription;
  final StreamController<Uint8List> _controller = StreamController<Uint8List>();
  final Completer<void> _done = Completer<void>();
  final List<int> _pending = <int>[];
  int _pendingOffset = 0;
  Encoding _encoding = utf8;
  bool _sinkClosed = false;
  bool _destroyed = false;

  void _drain() {
    while (!_controller.isClosed && !_controller.isPaused) {
      final data = _secure.read();
      if (data == null || data.isEmpty) return;
      _controller.add(data);
    }
  }

  void _flushPending() {
    while (_pendingOffset < _pending.length) {
      final written = _secure.write(
        _pending,
        _pendingOffset,
        _pending.length - _pendingOffset,
      );
      if (written <= 0) {
        _secure.writeEventsEnabled = true;
        return;
      }
      _pendingOffset += written;
    }
    _pending.clear();
    _pendingOffset = 0;
  }

  void _finish() {
    if (!_controller.isClosed) unawaited(_controller.close());
    if (!_done.isCompleted) _done.complete();
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _controller.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  bool get isBroadcast => false;

  @override
  Encoding get encoding => _encoding;

  @override
  set encoding(Encoding value) => _encoding = value;

  @override
  InternetAddress get address => _localAddress;

  @override
  InternetAddress get remoteAddress => _remoteAddress;

  @override
  int get port => _localPort;

  @override
  int get remotePort => _remotePort;

  @override
  void add(List<int> data) {
    if (_sinkClosed || _destroyed) return;
    _pending.addAll(data);
    _flushPending();
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    if (!_controller.isClosed) _controller.addError(error, stackTrace);
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
    }
  }

  @override
  Future<void> flush() async {
    _flushPending();
  }

  @override
  Future<void> close() async {
    if (_sinkClosed || _destroyed) return;
    _sinkClosed = true;
    _flushPending();
    try {
      _secure.shutdown(SocketDirection.send);
    } catch (_) {
      // Best-effort half close.
    }
  }

  @override
  Future<void> get done => _done.future;

  @override
  void write(Object? object) => add(_encoding.encode(object.toString()));

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) {
    var first = true;
    for (final object in objects) {
      if (!first) add(_encoding.encode(separator));
      first = false;
      write(object);
    }
  }

  @override
  void writeln([Object? object = '']) {
    write(object);
    write('\n');
  }

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  @override
  bool setOption(SocketOption option, bool enabled) {
    try {
      return _secure.setOption(option, enabled);
    } catch (_) {
      return false;
    }
  }

  @override
  Uint8List getRawOption(RawSocketOption option) =>
      _secure.getRawOption(option);

  @override
  void setRawOption(RawSocketOption option) {
    try {
      _secure.setRawOption(option);
    } catch (_) {
      // Option unsupported.
    }
  }

  @override
  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    try {
      _secure.shutdown(SocketDirection.both);
    } catch (_) {
      // Best-effort shutdown.
    }
    try {
      _raw.shutdown(SocketDirection.both);
    } catch (_) {
      // Best-effort shutdown.
    }
    unawaited(closeRawSocket(_secure));
    unawaited(closeRawSocket(_raw));
    final subscription = _subscription;
    unawaited(subscription.cancel());
    _finish();
  }
}
