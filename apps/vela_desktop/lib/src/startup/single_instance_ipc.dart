import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

const _maxFrameBytes = 128 * 1024;
const _tokenLength = 64;
const _ack = 1;

/// Publishes a marker or endpoint using an atomic rename in its data directory.
Future<void> publishStartupFile(File file, String contents) async {
  final parent = await file.parent.create(recursive: true);
  final scratch = await parent.createTemp('.vela-startup-');
  final staged = File(p.join(scratch.path, 'publish'));
  try {
    await staged.writeAsString(contents, flush: true);
    await staged.rename(file.path);
  } finally {
    if (await staged.exists()) await staged.delete();
    await scratch.delete();
  }
}

/// Only the native mutex owner is given a session key and publishes an endpoint.
final class SingleInstanceIpc {
  SingleInstanceIpc._(this._server, this._onLaunch, this._receiveTimeout);

  static int? get nativeSession => Platform.isWindows
      ? int.tryParse(Platform.environment['VELA_STARTUP_MUTEX_SESSION'] ?? '')
      : null;

  final ServerSocket _server;
  final void Function(SingleInstanceLaunchPayload) _onLaunch;
  final Duration _receiveTimeout;
  final _connections = <Socket>{};

  static File endpoint(Directory directory, int session) =>
      File(p.join(directory.path, 'vela_single_instance_$session.ipc'));

  /// TCP stays on IPv4 loopback. The endpoint contains PID, port, and a fresh
  /// 256-bit token. Failure to bind or publish leaves the app usable locally.
  static Future<SingleInstanceIpc?> tryStart({
    required Directory directory,
    required int session,
    required void Function(SingleInstanceLaunchPayload) onLaunch,
    Duration receiveTimeout = const Duration(seconds: 2),
  }) async {
    ServerSocket? socket;
    try {
      final random = Random.secure();
      final token = List.generate(
        _tokenLength ~/ 2,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      final server = socket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final ipc = SingleInstanceIpc._(server, onLaunch, receiveTimeout);
      server.listen(
        (client) => ipc._receive(client, token),
        onError: (Object _) {},
      );
      await publishStartupFile(
        endpoint(directory, session),
        '$pid ${server.port} $token\n',
      );
      return ipc;
    } catch (_) {
      await socket?.close();
      return null;
    }
  }

  // Match main.cpp: uint32 big-endian byte length, then the token and
  // NUL-terminated UTF-8 arguments. A token-only frame requests activation.
  void _receive(Socket client, String token) {
    _connections.add(client);
    final buffer = BytesBuilder(copy: false);
    final header = ByteData(4);
    var headerBytes = 0;
    int? length;
    var finished = false;
    late final Timer timer;

    void finish({bool accepted = false}) {
      if (finished) return;
      finished = true;
      timer.cancel();
      _connections.remove(client);
      if (accepted) {
        client.add(const [_ack]);
        unawaited(
          client.close().then<void>(
            (_) => client.destroy(),
            onError: (Object _) => client.destroy(),
          ),
        );
      } else {
        client.destroy();
      }
    }

    timer = Timer(_receiveTimeout, finish);
    client.listen(
      (bytes) {
        if (finished) return;
        var bodyStart = 0;
        while (headerBytes < 4 && bodyStart < bytes.length) {
          header.setUint8(headerBytes++, bytes[bodyStart++]);
        }
        if (headerBytes < 4) return;
        final expected = length ??= header.getUint32(0);
        if (expected < _tokenLength ||
            expected > _maxFrameBytes ||
            buffer.length + bytes.length - bodyStart > expected) {
          finish();
          return;
        }
        buffer.add(Uint8List.sublistView(bytes, bodyStart));
        if (buffer.length != expected) return;

        try {
          final payload = _decode(buffer.takeBytes(), token);
          _onLaunch(payload);
          finish(accepted: true);
        } catch (_) {
          finish();
        }
      },
      onError: (Object _) => finish(),
      onDone: finish,
    );
  }

  SingleInstanceLaunchPayload _decode(Uint8List frame, String token) {
    var mismatch = 0;
    for (var i = 0; i < _tokenLength; i++) {
      mismatch |= frame[i] ^ token.codeUnitAt(i);
    }
    if (mismatch != 0 || (frame.length > _tokenLength && frame.last != 0)) {
      throw const FormatException('Invalid launch frame');
    }
    final arguments = <String>[];
    var start = _tokenLength;
    for (var i = start; i < frame.length; i++) {
      if (frame[i] != 0) continue;
      final path = utf8.decode(Uint8List.sublistView(frame, start, i));
      if (path.trim().isEmpty ||
          path.codeUnits.any((unit) => unit < 32) ||
          path.contains('://')) {
        throw const FormatException('Invalid launch argument');
      }
      arguments.add(path);
      start = i + 1;
    }
    return SingleInstanceLaunchPayload(arguments);
  }

  Future<void> close() async {
    for (final socket in _connections.toList()) {
      socket.destroy();
    }
    await _server.close();
  }

  /// Reuses the runner's window lookup and activation. The shell already
  /// reapplies Win32ImeGuard when Windows restores Flutter focus.
  static void activateMainWindow() {
    try {
      ffi.DynamicLibrary.executable()
          .lookupFunction<ffi.Void Function(), void Function()>(
            'VelaActivatePrimaryFromLaunch',
          )();
    } catch (_) {
      // Missing export or foreground permission leaves playback usable.
    }
  }
}
