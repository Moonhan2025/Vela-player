import 'dart:collection';
import 'dart:ffi';

import 'package:flutter/services.dart';

/// One bounded channel per worker. All buffers are copied before returning
/// from a synchronous turn. The native scratch page never escapes this class.
abstract interface class WorkerPort {
  bool start(int window, bool compatibility);
  int get window;
  int send(Uint8List bytes);
  Uint8List? read();
  int close();
}

final class NativeWorkerPort implements WorkerPort {
  final _dll = DynamicLibrary.executable();
  late final _start = _dll.lookupFunction<Int32 Function(Int64, Int32),
      int Function(int, int)>('VelaWorkerStart');
  late final _window = _dll.lookupFunction<Int64 Function(),
      int Function()>('VelaWorkerWindow');
  late final _close = _dll.lookupFunction<Int32 Function(),
      int Function()>('VelaWorkerClose');
  late final _send = _dll.lookupFunction<Int32 Function(Pointer<Uint8>, Int32),
      int Function(Pointer<Uint8>, int)>('VelaWorkerSend');
  late final _read = _dll.lookupFunction<Int32 Function(Pointer<Uint8>, Int32),
      int Function(Pointer<Uint8>, int)>('VelaWorkerRead');
  late final _page = _dll.lookupFunction<Pointer<Uint8> Function(),
      Pointer<Uint8> Function()>('VelaWorkerBuffer')();
  late final _bytes = _page.asTypedList(PlaybackWire.maximum);

  @override
  bool start(int window, bool compatibility) =>
      _start(window, compatibility ? 1 : 0) == 1;
  @override
  int get window => _window();
  @override
  int close() => _close();
  @override
  int send(Uint8List bytes) {
    _bytes.setRange(0, bytes.length, bytes);
    return _send(_page, bytes.length);
  }
  @override
  Uint8List? read() {
    final count = _read(_page, PlaybackWire.maximum);
    if (count < 0 || count > PlaybackWire.maximum) throw const WorkerDisconnected();
    return count == 0 ? null : _bytes.sublist(0, count);
  }
}

final class WorkerDisconnected implements Exception {
  const WorkerDisconnected();
}

typedef WorkerPacket = ({
  int media,
  int request,
  String name,
  Object? value,
});

/// Ordering is per direction, not per request. Cancellation may overtake an
/// in-flight method's completion, never its dispatch. New workers always get a
/// fresh OS mapping; no names, file paths or secrets appear on a command line.
final class PlaybackWire {
  PlaybackWire(this.port);
  static const maximum = 1024 * 1024;
  static const _codec = StandardMessageCodec();
  final WorkerPort port;
  final _out = Queue<Uint8List>();
  int _sent = 0;
  int _received = 0;
  int _queued = 0;
  bool get idle => _out.isEmpty;

  void queue(int media, int request, String name, [Object? value]) {
    // Never reserve a sequence or consume the control queue for a sample
    // while the peer is behind. Control and state transitions remain ordered.
    // Log entries also drive CUDA failure latching and filter shutdown.
    final sample = request == 0 && (name == 'heartbeat' || name == 'telemetry');
    if (sample && _out.isNotEmpty) return;
    final data = _codec.encodeMessage(
      <Object?>[1, _sent + 1, media, request, name, value],
    )!;
    if (data.lengthInBytes > maximum || _out.length >= 256 ||
        _queued + data.lengthInBytes > 4 * maximum) {
      throw const WorkerDisconnected();
    }
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    if (sample) {
      final result = port.send(bytes);
      if (result == 0) return;
      if (result != 1) throw const WorkerDisconnected();
      _sent++;
      return;
    }
    _sent++;
    _out.add(bytes);
    _queued += data.lengthInBytes;
    flush();
  }

  void flush() {
    while (_out.isNotEmpty) {
      final result = port.send(_out.first);
      if (result == 0) return;
      if (result != 1) throw const WorkerDisconnected();
      _queued -= _out.removeFirst().length;
    }
  }

  WorkerPacket? read() {
    final bytes = port.read();
    if (bytes == null) return null;
    final data = _codec.decodeMessage(ByteData.sublistView(bytes));
    if (data case [1, int sequence, int media, int id, String name, final value]
        when sequence == _received + 1 && media >= 0 && id >= 0 &&
             name.isNotEmpty && name.length <= 64) {
      _received = sequence;
      return (media: media, request: id, name: name, value: value);
    }
    throw const FormatException('Playback protocol mismatch');
  }
}
