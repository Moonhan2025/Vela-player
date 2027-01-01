import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:vela_core/vela_core.dart';

import 'thumbnail_preview_service.dart';

// ---------------------------------------------------------------------------
// Verified libmpv C ABI constants (do not alter).
// ---------------------------------------------------------------------------
const int _mpvRenderParamInvalid = 0;
const int _mpvRenderParamApiType = 1;
const int _mpvRenderParamSwSize = 17;
const int _mpvRenderParamSwFormat = 18;
const int _mpvRenderParamSwStride = 19;
const int _mpvRenderParamSwPointer = 20;
const int _mpvRenderUpdateFrame = 1;

const int _mpvEventNone = 0;
const int _mpvEventEndFile = 7;
const int _mpvEventFileLoaded = 8;
const int _mpvEventSeek = 20;
const int _mpvEventPlaybackRestart = 21;

const int _heapZeroMemory = 0x00000008;

final class _MpvRenderParam extends Struct {
  @UnsignedInt()
  external int type;

  external Pointer<Void> data;
}

final class _MpvEvent extends Struct {
  @Int32()
  external int eventId;

  @Int32()
  external int error;

  @Uint64()
  external int replyUserdata;

  external Pointer<Void> data;
}

// ---------------------------------------------------------------------------
// Kernel32 ProcessHeap FFI typedefs (zero-dependency pattern).
// ---------------------------------------------------------------------------
typedef _GetProcessHeapNative = Pointer<Void> Function();
typedef _GetProcessHeapDart = Pointer<Void> Function();

typedef _HeapAllocNative =
    Pointer<Void> Function(Pointer<Void> hHeap, Uint32 dwFlags, IntPtr dwBytes);
typedef _HeapAllocDart =
    Pointer<Void> Function(Pointer<Void> hHeap, int dwFlags, int dwBytes);

typedef _HeapFreeNative =
    Int32 Function(Pointer<Void> hHeap, Uint32 dwFlags, Pointer<Void> lpMem);
typedef _HeapFreeDart =
    int Function(Pointer<Void> hHeap, int dwFlags, Pointer<Void> lpMem);

// ---------------------------------------------------------------------------
// libmpv C API typedefs.
// ---------------------------------------------------------------------------
typedef _MpvCreateNative = Pointer<Void> Function();
typedef _MpvCreateDart = Pointer<Void> Function();

typedef _MpvSetOptionStringNative =
    Int32 Function(
      Pointer<Void> ctx,
      Pointer<Uint8> name,
      Pointer<Uint8> data,
    );
typedef _MpvSetOptionStringDart =
    int Function(Pointer<Void> ctx, Pointer<Uint8> name, Pointer<Uint8> data);

typedef _MpvInitializeNative = Int32 Function(Pointer<Void> ctx);
typedef _MpvInitializeDart = int Function(Pointer<Void> ctx);

typedef _MpvCommandNative =
    Int32 Function(Pointer<Void> ctx, Pointer<Pointer<Uint8>> args);
typedef _MpvCommandDart =
    int Function(Pointer<Void> ctx, Pointer<Pointer<Uint8>> args);

typedef _MpvWaitEventNative =
    Pointer<_MpvEvent> Function(Pointer<Void> ctx, Double timeout);
typedef _MpvWaitEventDart =
    Pointer<_MpvEvent> Function(Pointer<Void> ctx, double timeout);

typedef _MpvGetPropertyStringNative =
    Pointer<Uint8> Function(Pointer<Void> ctx, Pointer<Uint8> name);
typedef _MpvGetPropertyStringDart =
    Pointer<Uint8> Function(Pointer<Void> ctx, Pointer<Uint8> name);

typedef _MpvFreeNative = Void Function(Pointer<Void> data);
typedef _MpvFreeDart = void Function(Pointer<Void> data);

typedef _MpvTerminateDestroyNative = Void Function(Pointer<Void> ctx);
typedef _MpvTerminateDestroyDart = void Function(Pointer<Void> ctx);

typedef _MpvRenderContextCreateNative =
    Int32 Function(
      Pointer<Pointer<Void>> res,
      Pointer<Void> mpv,
      Pointer<_MpvRenderParam> params,
    );
typedef _MpvRenderContextCreateDart =
    int Function(
      Pointer<Pointer<Void>> res,
      Pointer<Void> mpv,
      Pointer<_MpvRenderParam> params,
    );

typedef _MpvRenderContextUpdateNative = Uint64 Function(Pointer<Void> ctx);
typedef _MpvRenderContextUpdateDart = int Function(Pointer<Void> ctx);

typedef _MpvRenderContextRenderNative =
    Int32 Function(Pointer<Void> ctx, Pointer<_MpvRenderParam> params);
typedef _MpvRenderContextRenderDart =
    int Function(Pointer<Void> ctx, Pointer<_MpvRenderParam> params);

typedef _MpvRenderContextFreeNative = Void Function(Pointer<Void> ctx);
typedef _MpvRenderContextFreeDart = void Function(Pointer<Void> ctx);

// ---------------------------------------------------------------------------
// Isolate message protocol.
// ---------------------------------------------------------------------------
enum _WorkerCommand { open, decode, stop }

final class _WorkerHandshake {
  const _WorkerHandshake(this.commandPort);
  final SendPort commandPort;
}

final class _WorkerInit {
  const _WorkerInit(this.replyPort, this.libmpvPath);
  final SendPort replyPort;
  final String libmpvPath;
}

final class _WorkerRequest {
  const _WorkerRequest({
    required this.id,
    required this.command,
    this.locator,
    this.positionMs = 0,
    this.width = 0,
    this.height = 0,
    this.exact = true,
  });

  final int id;
  final _WorkerCommand command;
  final String? locator;
  final int positionMs;
  final int width;
  final int height;
  final bool exact;
}

final class _WorkerResponse {
  const _WorkerResponse({
    required this.id,
    this.ok = false,
    this.frame,
    this.error,
  });
  final int id;
  final bool ok;
  final TransferableTypedData? frame;
  final String? error;
}

/// Pure-CPU, offscreen `libmpv` [ThumbnailFrameDecoder] running in an isolated
/// background Dart [Isolate] via zero-dependency `dart:ffi` + `kernel32.dll`.
///
/// Strictly isolated from the Plan B Vulkan/NVDEC main player (`vo=libmpv`,
/// `hwdec=no`, `audio=no`, `ao=null`) and 100% fail-open on non-Windows hosts,
/// missing DLLs, invalid files, or decode errors.
class LibmpvThumbnailFrameDecoder implements ThumbnailFrameDecoder {
  LibmpvThumbnailFrameDecoder({this.libmpvPath});

  final String? libmpvPath;

  /// A one-shot offscreen session, independent of the hover seek queue.
  /// [temporaryPath] is allocated by the caller under the thumbnail cache.
  static Future<bool> writeRecentCoverJpeg({
    required String libmpvPath,
    required String locator,
    required Duration position,
    required String temporaryPath,
    Duration? mediaDuration,
  }) async {
    if (!Platform.isWindows) return false;
    try {
      return await Isolate.run(() {
        final session = _OffscreenMpvWorker(libmpvPath);
        try {
          return session.open(_normalizeLocalFilePath(locator), jpegCover: true)
              && session.writeCoverJpeg(position, temporaryPath, mediaDuration);
        } finally {
          session.close();
        }
      }, debugName: 'vela_recent_cover');
    } catch (_) {
      return false;
    }
  }

  static const _coverWidth = 320;
  static const _coverHeight = 180;

  @visibleForTesting
  static bool captureCover(
    Duration position, {
    Duration? mediaDuration,
    required Uint8List? Function(int positionMs) decode,
    required bool Function() save,
  }) {
    var saved = false;
    final candidates = <int>{
      for (final candidate in buildCoverCaptureSamplePositions(
        position, mediaDuration: mediaDuration,
      ))
        candidate.inMilliseconds,
    };
    for (final candidate in candidates) {
      final frame = decode(candidate);
      if (frame == null) continue;
      final metrics = evaluateRgb0FrameLuma(
        frame, width: _coverWidth, height: _coverHeight,
      );
      if (metrics == null) continue;
      if (!metrics.isNearBlack && save()) return true;
      // Capture the first decodable dark frame before seeking away from it.
      // A later bright screenshot replaces it at the same temporary path.
      if (metrics.isNearBlack && !saved) saved = save();
    }
    return saved;
  }

  ReceivePort? _receivePort;
  ReceivePort? _exitPort;
  ReceivePort? _errorPort;
  SendPort? _workerPort;
  Isolate? _isolate;
  Future<SendPort?>? _spawning;

  final Map<int, Completer<_WorkerResponse>> _pending =
      <int, Completer<_WorkerResponse>>{};
  int _nextId = 1;
  int _workerGeneration = 0;
  int _sessionGeneration = 0;
  Future<void>? _stopping;
  // Only stage identifiers and numeric mpv return codes cross this boundary.
  String? _lastError;
  String? get lastError => _lastError;

  bool _opened = false;
  bool _disposed = false;

  @override
  bool get isOpen => !_disposed && _opened && _workerPort != null;

  @override
  Future<bool> open(String locator) async {
    final generation = ++_sessionGeneration;
    _opened = false;
    final stopping = _stopping;
    if (stopping != null) await stopping;
    if (_disposed || generation != _sessionGeneration) return false;
    _lastError = 'open.platform';
    if (!Platform.isWindows) {
      return false;
    }
    _lastError = 'open.dll';
    final dllPath = libmpvPath?.trim();
    if (dllPath == null || dllPath.isEmpty) return false;
    try {
      if (!File(dllPath).existsSync()) return false;
    } catch (_) {
      return false;
    }

    _lastError = 'open.worker';
    final port = await _ensureWorker(dllPath);
    if (port == null || _disposed || generation != _sessionGeneration) {
      return false;
    }

    final response = await _sendRequest(
      port,
      _WorkerRequest(
        id: _nextId++,
        command: _WorkerCommand.open,
        locator: _normalizeLocalFilePath(locator),
      ),
    );
    if (_disposed || generation != _sessionGeneration) return false;
    if (response?.ok != true) {
      _lastError = 'open.${response?.error ?? 'transport'}';
      await close();
      return false;
    }
    _lastError = null;
    _opened = true;
    return true;
  }

  @override
  Future<Uint8List?> decodeFrameAt(
    Duration position, {
    required int width,
    required int height,
    bool exact = true,
  }) async {
    if (_disposed ||
        !_opened ||
        !Platform.isWindows ||
        width <= 0 ||
        height <= 0) {
      _lastError = 'decode.invalid-state';
      return null;
    }
    final port = _workerPort;
    if (port == null) {
      _lastError = 'decode.worker';
      return null;
    }

    final generation = _sessionGeneration;
    final response = await _sendRequest(
      port,
      _WorkerRequest(
        id: _nextId++,
        command: _WorkerCommand.decode,
        positionMs: position < Duration.zero ? 0 : position.inMilliseconds,
        width: width,
        height: height,
        exact: exact,
      ),
    );

    if (generation != _sessionGeneration || _disposed) return null;
    if (response == null || response.frame == null) {
      _lastError = 'decode.${response?.error ?? 'transport'}';
      return null;
    }
    _lastError = 'decode.buffer';
    try {
      final buffer = response.frame!.materialize();
      final expectedBytes = width * height * 4;
      if (buffer.lengthInBytes < expectedBytes) {
        return null;
      }
      _lastError = null;
      return buffer.asUint8List(0, expectedBytes);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> close() {
    _sessionGeneration++;
    _opened = false;
    return _stopping ??= _stopWorker().whenComplete(() {
      _stopping = null;
    });
  }

  @override
  Future<void> dispose() {
    _disposed = true;
    return close();
  }

  Future<void> _stopWorker() async {
    final port = _workerPort ?? await _spawning;
    if (port != null) {
      // The worker acknowledges only after destroying the native mpv session.
      await _sendRequest(
        port,
        _WorkerRequest(id: _nextId++, command: _WorkerCommand.stop),
        timeout: null,
      );
    }
    _cleanupHostPorts();
  }

  Future<SendPort?> _ensureWorker(String dllPath) {
    if (_disposed) {
      return Future<SendPort?>.value(null);
    }
    if (_workerPort != null) {
      return Future<SendPort?>.value(_workerPort);
    }
    if (_spawning != null) {
      return _spawning!;
    }
    final future = _spawnWorker(dllPath);
    _spawning = future;
    return future.whenComplete(() {
      if (identical(_spawning, future)) {
        _spawning = null;
      }
    });
  }

  Future<SendPort?> _spawnWorker(String dllPath) async {
    final workerGen = ++_workerGeneration;
    final receivePort = ReceivePort();
    final exitPort = ReceivePort();
    final errorPort = ReceivePort();
    final handshake = Completer<SendPort?>();

    _receivePort = receivePort;
    _exitPort = exitPort;
    _errorPort = errorPort;

    receivePort.listen((Object? message) {
      if (workerGen != _workerGeneration) {
        return;
      }
      if (message is _WorkerHandshake) {
        if (!handshake.isCompleted) {
          handshake.complete(message.commandPort);
        }
        return;
      }
      if (message is _WorkerResponse) {
        final completer = _pending.remove(message.id);
        if (completer != null && !completer.isCompleted) {
          completer.complete(message);
        }
      }
    });

    void handleWorkerLost() {
      if (!handshake.isCompleted) {
        handshake.complete(null);
      }
      if (workerGen == _workerGeneration) {
        _cleanupHostPorts();
      }
    }

    exitPort.listen((Object? _) => handleWorkerLost());
    errorPort.listen((Object? _) => handleWorkerLost());

    try {
      final isolate = await Isolate.spawn<_WorkerInit>(
        _workerMain,
        _WorkerInit(receivePort.sendPort, dllPath),
        onExit: exitPort.sendPort,
        onError: errorPort.sendPort,
        errorsAreFatal: true,
        debugName: 'vela_libmpv_thumb_worker',
      );
      if (workerGen != _workerGeneration) {
        isolate.kill(priority: Isolate.immediate);
        return null;
      }
      _isolate = isolate;

      final port = await handshake.future.timeout(
        const Duration(seconds: 6),
        onTimeout: () => null,
      );
      if (port == null || _disposed || workerGen != _workerGeneration) {
        if (workerGen == _workerGeneration) {
          _cleanupHostPorts();
        }
        return null;
      }
      _workerPort = port;
      return port;
    } catch (_) {
      if (workerGen == _workerGeneration) {
        _cleanupHostPorts();
      }
      return null;
    }
  }

  Future<_WorkerResponse?> _sendRequest(
    SendPort port,
    _WorkerRequest request, {
    Duration? timeout = const Duration(seconds: 10),
  }) async {
    final completer = Completer<_WorkerResponse>();
    _pending[request.id] = completer;
    try {
      port.send(request);
      if (timeout == null) return await completer.future;
      return await completer.future.timeout(
        timeout,
        onTimeout: () {
          _pending.remove(request.id);
          // Let the worker run its queued close. Killing an isolate cannot
          // release libmpv's native handle while a command owns it.
          if (port == _workerPort) _opened = false;
          return _WorkerResponse(id: request.id, error: 'timeout');
        },
      );
    } catch (_) {
      _pending.remove(request.id);
      if (port == _workerPort) _opened = false;
      return null;
    }
  }

  void _failAllPending() {
    if (_pending.isEmpty) {
      return;
    }
    final entries = _pending.entries.toList(growable: false);
    _pending.clear();
    for (final entry in entries) {
      if (!entry.value.isCompleted) {
        entry.value.complete(
          _WorkerResponse(id: entry.key, error: 'worker-exit'),
        );
      }
    }
  }

  void _cleanupHostPorts() {
    _workerGeneration++;
    _opened = false;
    _failAllPending();
    _workerPort = null;
    _receivePort?.close();
    _receivePort = null;
    _exitPort?.close();
    _exitPort = null;
    _errorPort?.close();
    _errorPort = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
  }

  @visibleForTesting
  static List<String> seekCommand(int positionMs, {required bool exact}) => [
    'seek',
    ((positionMs < 0 ? 0 : positionMs) / 1000).toStringAsFixed(3),
    exact ? 'absolute+exact' : 'absolute+keyframes',
  ];

  static String _normalizeLocalFilePath(String locator) {
    final trimmed = locator.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.hasScheme && uri.scheme.toLowerCase() == 'file') {
      try {
        return uri.toFilePath(windows: Platform.isWindows);
      } catch (_) {
        return trimmed;
      }
    }
    return trimmed;
  }

  @pragma('vm:entry-point')
  static void _workerMain(_WorkerInit init) {
    final commandPort = ReceivePort();
    final session = _OffscreenMpvWorker(init.libmpvPath);
    init.replyPort.send(_WorkerHandshake(commandPort.sendPort));

    Future<void> chain = Future<void>.value();
    commandPort.listen((Object? message) {
      if (message is! _WorkerRequest) {
        return;
      }
      chain = chain.then((_) {
        switch (message.command) {
          case _WorkerCommand.open:
            final locator = message.locator;
            final ok = locator != null && session.open(locator);
            init.replyPort.send(
              _WorkerResponse(
                id: message.id,
                ok: ok,
                error: ok ? null : session.failureStage,
              ),
            );
          case _WorkerCommand.decode:
            final frame = session.decodeFrameAt(
              positionMs: message.positionMs,
              width: message.width,
              height: message.height,
              exact: message.exact,
            );
            init.replyPort.send(
              _WorkerResponse(
                id: message.id,
                frame: frame,
                error: frame == null ? session.failureStage : null,
              ),
            );
          case _WorkerCommand.stop:
            session.close();
            init.replyPort.send(_WorkerResponse(id: message.id));
            commandPort.close();
            Isolate.exit();
        }
      });
    });
  }
}

final class _MpvNativeBindings {
  _MpvNativeBindings._({
    required this.heap,
    required this.heapAlloc,
    required this.heapFree,
    required this.mpvCreate,
    required this.mpvSetOptionString,
    required this.mpvInitialize,
    required this.mpvCommand,
    required this.mpvWaitEvent,
    required this.mpvGetPropertyString,
    required this.mpvFree,
    required this.mpvTerminateDestroy,
    required this.mpvRenderContextCreate,
    required this.mpvRenderContextUpdate,
    required this.mpvRenderContextRender,
    required this.mpvRenderContextFree,
  });

  final Pointer<Void> heap;
  final _HeapAllocDart heapAlloc;
  final _HeapFreeDart heapFree;

  final _MpvCreateDart mpvCreate;
  final _MpvSetOptionStringDart mpvSetOptionString;
  final _MpvInitializeDart mpvInitialize;
  final _MpvCommandDart mpvCommand;
  final _MpvWaitEventDart mpvWaitEvent;
  final _MpvGetPropertyStringDart mpvGetPropertyString;
  final _MpvFreeDart mpvFree;
  final _MpvTerminateDestroyDart mpvTerminateDestroy;
  final _MpvRenderContextCreateDart mpvRenderContextCreate;
  final _MpvRenderContextUpdateDart mpvRenderContextUpdate;
  final _MpvRenderContextRenderDart mpvRenderContextRender;
  final _MpvRenderContextFreeDart mpvRenderContextFree;

  static _MpvNativeBindings? tryLoad(String libmpvPath) {
    if (!Platform.isWindows) {
      return null;
    }
    try {
      final kernel32 = DynamicLibrary.open('kernel32.dll');
      final getProcessHeap = kernel32
          .lookupFunction<_GetProcessHeapNative, _GetProcessHeapDart>(
            'GetProcessHeap',
          );
      final heap = getProcessHeap();
      if (heap == nullptr) {
        return null;
      }
      final heapAlloc = kernel32
          .lookupFunction<_HeapAllocNative, _HeapAllocDart>('HeapAlloc');
      final heapFree = kernel32
          .lookupFunction<_HeapFreeNative, _HeapFreeDart>('HeapFree');

      final mpv = DynamicLibrary.open(libmpvPath);
      return _MpvNativeBindings._(
        heap: heap,
        heapAlloc: heapAlloc,
        heapFree: heapFree,
        mpvCreate: mpv.lookupFunction<_MpvCreateNative, _MpvCreateDart>(
          'mpv_create',
        ),
        mpvSetOptionString: mpv
            .lookupFunction<
              _MpvSetOptionStringNative,
              _MpvSetOptionStringDart
            >('mpv_set_option_string'),
        mpvInitialize: mpv
            .lookupFunction<_MpvInitializeNative, _MpvInitializeDart>(
              'mpv_initialize',
            ),
        mpvCommand: mpv.lookupFunction<_MpvCommandNative, _MpvCommandDart>(
          'mpv_command',
        ),
        mpvWaitEvent: mpv.lookupFunction<_MpvWaitEventNative, _MpvWaitEventDart>(
          'mpv_wait_event',
        ),
        mpvGetPropertyString: mpv
            .lookupFunction<
              _MpvGetPropertyStringNative,
              _MpvGetPropertyStringDart
            >('mpv_get_property_string'),
        mpvFree: mpv.lookupFunction<_MpvFreeNative, _MpvFreeDart>('mpv_free'),
        mpvTerminateDestroy: mpv
            .lookupFunction<
              _MpvTerminateDestroyNative,
              _MpvTerminateDestroyDart
            >('mpv_terminate_destroy'),
        mpvRenderContextCreate: mpv
            .lookupFunction<
              _MpvRenderContextCreateNative,
              _MpvRenderContextCreateDart
            >('mpv_render_context_create'),
        mpvRenderContextUpdate: mpv
            .lookupFunction<
              _MpvRenderContextUpdateNative,
              _MpvRenderContextUpdateDart
            >('mpv_render_context_update'),
        mpvRenderContextRender: mpv
            .lookupFunction<
              _MpvRenderContextRenderNative,
              _MpvRenderContextRenderDart
            >('mpv_render_context_render'),
        mpvRenderContextFree: mpv
            .lookupFunction<
              _MpvRenderContextFreeNative,
              _MpvRenderContextFreeDart
            >('mpv_render_context_free'),
      );
    } catch (_) {
      return null;
    }
  }
}

final class _OffscreenMpvWorker {
  _OffscreenMpvWorker(this._libmpvPath);

  static const Map<String, String> _offscreenOptions = <String, String>{
    'vo': 'libmpv',
    'hwdec': 'no',
    'audio': 'no',
    'ao': 'null',
    'sid': 'no',
    'sub': 'no',
    'osc': 'no',
    'osd-level': '0',
    'config': 'no',
    'load-scripts': 'no',
    'input-default-bindings': 'no',
    'input-vo-keyboard': 'no',
    'terminal': 'no',
    'msg-level': 'all=no',
    'pause': 'yes',
    'keep-open': 'yes',
    'hr-seek': 'no',
    'vd-lavc-fast': 'yes',
    'vd-lavc-skiploopfilter': 'all',
    'vd-lavc-threads': '4',
    'cache': 'yes',
    'demuxer-max-bytes': '8MiB',
    'demuxer-max-back-bytes': '0',
    'demuxer-readahead-secs': '0',
  };

  final String _libmpvPath;
  _MpvNativeBindings? _bindings;
  Pointer<Void> _mpvHandle = nullptr;
  Pointer<Void> _renderCtx = nullptr;
  bool _hasVideo = false;
  String failureStage = 'idle';

  bool open(String locator, {bool jpegCover = false}) {
    close();
    failureStage = 'file';
    final trimmed = locator.trim();
    if (trimmed.isEmpty) {
      return false;
    }
    try {
      if (!File(trimmed).existsSync()) {
        return false;
      }
    } catch (_) {
      return false;
    }

    failureStage = 'bindings';
    final bindings = _bindings ??= _MpvNativeBindings.tryLoad(_libmpvPath);
    if (bindings == null) {
      return false;
    }

    failureStage = 'create';
    final h = bindings.mpvCreate();
    if (h == nullptr) {
      return false;
    }
    _mpvHandle = h;

    try {
      for (final entry in _offscreenOptions.entries) {
        _setOptionString(bindings, h, entry.key, entry.value);
      }
      if (jpegCover) {
        const options = {
          'screenshot-format': 'jpg',
          'screenshot-jpeg-quality': '75',
          'screenshot-sw': 'yes',
          'vf': 'lavfi=[scale=320:180:force_original_aspect_ratio=decrease:'
              'force_divisible_by=2,pad=320:180:(ow-iw)/2:(oh-ih)/2,'
              'setsar=1,format=yuv420p]',
        };
        for (final entry in options.entries) {
          _setOptionString(bindings, h, entry.key, entry.value);
        }
      }

      failureStage = 'initialize';
      final initCode = bindings.mpvInitialize(h);
      if (initCode < 0) {
        failureStage = 'initialize($initCode)';
        close();
        return false;
      }

      failureStage = 'sw-context';
      final ctx = _createSwRenderContext(bindings, h);
      if (ctx == nullptr) {
        close();
        return false;
      }
      _renderCtx = ctx;

      failureStage = 'loadfile';
      final loadCode = _runCommand(bindings, h, <String>[
        'loadfile',
        trimmed,
        'replace',
      ]);
      if (loadCode < 0) {
        failureStage = 'loadfile($loadCode)';
        close();
        return false;
      }

      failureStage = 'file-loaded-timeout';
      var fileLoaded = false;
      var sawRestart = false;
      final loadWatch = Stopwatch()..start();
      while (loadWatch.elapsedMilliseconds < 6000) {
        final ev = bindings.mpvWaitEvent(h, 0.05);
        if (ev == nullptr) {
          continue;
        }
        final eventId = ev.ref.eventId;
        if (eventId == _mpvEventFileLoaded) {
          fileLoaded = true;
          break;
        }
        if (eventId == _mpvEventPlaybackRestart) {
          sawRestart = true;
        }
        if (eventId == _mpvEventEndFile) {
          failureStage = 'end-file';
          break;
        }
      }

      if (!fileLoaded) {
        close();
        return false;
      }

      failureStage = 'video-params';
      var videoWidth = _getPropertyString(bindings, h, 'video-params/w');
      if ((videoWidth == null || videoWidth.trim().isEmpty) && !sawRestart) {
        final probeWatch = Stopwatch()..start();
        while (probeWatch.elapsedMilliseconds < 1500) {
          final ev = bindings.mpvWaitEvent(h, 0.02);
          if (ev == nullptr) {
            continue;
          }
          final eventId = ev.ref.eventId;
          if (eventId == _mpvEventPlaybackRestart) {
            break;
          }
          if (eventId == _mpvEventEndFile) {
            close();
            return false;
          }
          videoWidth = _getPropertyString(bindings, h, 'video-params/w');
          final probeParsed = int.tryParse((videoWidth ?? '').trim());
          if (probeParsed != null && probeParsed > 0) {
            break;
          }
        }
        videoWidth = _getPropertyString(bindings, h, 'video-params/w');
      }

      final parsedWidth = int.tryParse((videoWidth ?? '').trim());
      if (parsedWidth == null || parsedWidth <= 0) {
        close();
        return false;
      }
      _hasVideo = true;
      return true;
    } catch (_) {
      close();
      return false;
    }
  }

  bool writeCoverJpeg(Duration position, String temporaryPath, Duration? mediaDuration) {
    final bindings = _bindings!;
    final h = _mpvHandle;
    if (mediaDuration == null) {
      final seconds = double.tryParse(_getPropertyString(bindings, h, 'duration') ?? '');
      if (seconds != null && seconds.isFinite && seconds > 0) {
        mediaDuration = Duration(milliseconds: (seconds * 1000).round());
      }
    }
    return LibmpvThumbnailFrameDecoder.captureCover(
      position,
      mediaDuration: mediaDuration,
      decode: (ms) => decodeFrameAt(
        positionMs: ms,
        width: LibmpvThumbnailFrameDecoder._coverWidth,
        height: LibmpvThumbnailFrameDecoder._coverHeight,
        exact: true,
      )?.materialize().asUint8List(),
      save: () => _runCommand(bindings, h, [
        'screenshot-to-file', temporaryPath, 'video',
      ]) >= 0,
    );
  }

  TransferableTypedData? decodeFrameAt({
    required int positionMs,
    required int width,
    required int height,
    required bool exact,
  }) {
    final bindings = _bindings;
    final h = _mpvHandle;
    final ctx = _renderCtx;
    failureStage = 'invalid-state';
    if (bindings == null ||
        h == nullptr ||
        ctx == nullptr ||
        !_hasVideo ||
        width <= 0 ||
        height <= 0) {
      return null;
    }

    try {
      // Drain stale queued events and clear any pending render-update bit
      // before issuing a new seek so an earlier frame cannot satisfy this seek.
      while (true) {
        final ev = bindings.mpvWaitEvent(h, 0.0);
        if (ev == nullptr || ev.ref.eventId == _mpvEventNone) {
          break;
        }
      }
      bindings.mpvRenderContextUpdate(ctx);

      final command = LibmpvThumbnailFrameDecoder.seekCommand(
        positionMs,
        exact: exact,
      );
      failureStage = 'seek';
      final seekCode = _runCommand(bindings, h, command);
      if (seekCode < 0) {
        failureStage = 'seek($seekCode)';
        return null;
      }

      failureStage = 'seek-timeout';
      var sawSeek = false;
      var restarted = false;
      var frameReady = false;
      final seekWatch = Stopwatch()..start();
      while (seekWatch.elapsedMilliseconds < 3000) {
        if (sawSeek &&
            (bindings.mpvRenderContextUpdate(ctx) & _mpvRenderUpdateFrame) !=
                0) {
          frameReady = true;
          break;
        }
        final ev = bindings.mpvWaitEvent(h, 0.005);
        if (ev == nullptr) {
          continue;
        }
        final eventId = ev.ref.eventId;
        if (eventId == _mpvEventSeek) {
          sawSeek = true;
          if ((bindings.mpvRenderContextUpdate(ctx) & _mpvRenderUpdateFrame) !=
              0) {
            frameReady = true;
            break;
          }
          continue;
        }
        if (eventId == _mpvEventPlaybackRestart) {
          restarted = true;
          if ((bindings.mpvRenderContextUpdate(ctx) & _mpvRenderUpdateFrame) !=
              0) {
            frameReady = true;
          }
          break;
        }
        if (eventId == _mpvEventEndFile) {
          failureStage = 'end-file';
          return null;
        }
      }
      if (!frameReady && !restarted) {
        return null;
      }

      if (!frameReady) {
        final renderWatch = Stopwatch()..start();
        while (renderWatch.elapsedMilliseconds < 50) {
          final updateFlags = bindings.mpvRenderContextUpdate(ctx);
          if ((updateFlags & _mpvRenderUpdateFrame) != 0) {
            frameReady = true;
            break;
          }
          final ev = bindings.mpvWaitEvent(h, 0.005);
          if (ev == nullptr) {
            sleep(const Duration(milliseconds: 2));
          }
        }
      }
      // After MPV_EVENT_PLAYBACK_RESTART, vo_libmpv may already hold the
      // decoded frame even if the edge-triggered update bit cleared before
      // polling; attempt one software render while restarted is true.
      failureStage = 'render';
      final bytes = _renderFrameSw(bindings, ctx, width: width, height: height);
      if (bytes == null) {
        return null;
      }
      return TransferableTypedData.fromList(<Uint8List>[bytes]);
    } catch (_) {
      return null;
    }
  }

  void close() {
    _hasVideo = false;
    final bindings = _bindings;
    final ctx = _renderCtx;
    if (ctx != nullptr) {
      _renderCtx = nullptr;
      bindings?.mpvRenderContextFree(ctx);
    }
    final h = _mpvHandle;
    if (h != nullptr) {
      _mpvHandle = nullptr;
      bindings?.mpvTerminateDestroy(h);
    }
  }

  Pointer<Uint8> _allocUtf8(_MpvNativeBindings bindings, String value) {
    final encoded = utf8.encode(value);
    final raw = bindings.heapAlloc(
      bindings.heap,
      _heapZeroMemory,
      encoded.length + 1,
    );
    if (raw == nullptr) {
      throw StateError('HeapAlloc failed for UTF-8 buffer');
    }
    final ptr = raw.cast<Uint8>();
    if (encoded.isNotEmpty) {
      ptr.asTypedList(encoded.length).setAll(0, encoded);
    }
    ptr[encoded.length] = 0;
    return ptr;
  }

  void _freeHeap(_MpvNativeBindings bindings, Pointer<Void> ptr) {
    if (ptr != nullptr) {
      bindings.heapFree(bindings.heap, 0, ptr);
    }
  }

  void _setOptionString(
    _MpvNativeBindings bindings,
    Pointer<Void> h,
    String name,
    String value,
  ) {
    Pointer<Uint8> namePtr = nullptr;
    Pointer<Uint8> valuePtr = nullptr;
    try {
      namePtr = _allocUtf8(bindings, name);
      valuePtr = _allocUtf8(bindings, value);
      bindings.mpvSetOptionString(h, namePtr, valuePtr);
    } finally {
      _freeHeap(bindings, namePtr.cast<Void>());
      _freeHeap(bindings, valuePtr.cast<Void>());
    }
  }

  int _runCommand(
    _MpvNativeBindings bindings,
    Pointer<Void> h,
    List<String> args,
  ) {
    final argPtrs = <Pointer<Uint8>>[];
    Pointer<Pointer<Uint8>> argv = nullptr;
    try {
      argv = bindings
          .heapAlloc(
            bindings.heap,
            _heapZeroMemory,
            (args.length + 1) * sizeOf<Pointer<Void>>(),
          )
          .cast<Pointer<Uint8>>();
      if (argv == nullptr) {
        return -1;
      }
      for (var i = 0; i < args.length; i++) {
        final argPtr = _allocUtf8(bindings, args[i]);
        argPtrs.add(argPtr);
        argv[i] = argPtr;
      }
      argv[args.length] = nullptr;
      return bindings.mpvCommand(h, argv);
    } finally {
      for (final ptr in argPtrs) {
        _freeHeap(bindings, ptr.cast<Void>());
      }
      _freeHeap(bindings, argv.cast<Void>());
    }
  }

  String? _getPropertyString(
    _MpvNativeBindings bindings,
    Pointer<Void> h,
    String name,
  ) {
    Pointer<Uint8> namePtr = nullptr;
    Pointer<Uint8> resultPtr = nullptr;
    try {
      namePtr = _allocUtf8(bindings, name);
      resultPtr = bindings.mpvGetPropertyString(h, namePtr);
      if (resultPtr == nullptr) {
        return null;
      }
      var length = 0;
      while (resultPtr[length] != 0 && length < 65536) {
        length++;
      }
      if (length == 0) {
        return '';
      }
      return utf8.decode(resultPtr.asTypedList(length), allowMalformed: true);
    } finally {
      if (resultPtr != nullptr) {
        bindings.mpvFree(resultPtr.cast<Void>());
      }
      _freeHeap(bindings, namePtr.cast<Void>());
    }
  }

  Pointer<Void> _createSwRenderContext(
    _MpvNativeBindings bindings,
    Pointer<Void> h,
  ) {
    Pointer<Pointer<Void>> ctxOutPtr = nullptr;
    Pointer<Uint8> apiTypePtr = nullptr;
    Pointer<_MpvRenderParam> params = nullptr;
    try {
      ctxOutPtr = bindings
          .heapAlloc(bindings.heap, _heapZeroMemory, sizeOf<Pointer<Void>>())
          .cast<Pointer<Void>>();
      if (ctxOutPtr == nullptr) {
        return nullptr;
      }
      apiTypePtr = _allocUtf8(bindings, 'sw');
      params = bindings
          .heapAlloc(
            bindings.heap,
            _heapZeroMemory,
            2 * sizeOf<_MpvRenderParam>(),
          )
          .cast<_MpvRenderParam>();
      if (params == nullptr) {
        return nullptr;
      }

      params[0].type = _mpvRenderParamApiType;
      params[0].data = apiTypePtr.cast<Void>();
      params[1].type = _mpvRenderParamInvalid;
      params[1].data = nullptr;

      final rc = bindings.mpvRenderContextCreate(ctxOutPtr, h, params);
      if (rc < 0) {
        failureStage = 'sw-context($rc)';
        return nullptr;
      }
      return ctxOutPtr.value;
    } finally {
      _freeHeap(bindings, ctxOutPtr.cast<Void>());
      _freeHeap(bindings, apiTypePtr.cast<Void>());
      _freeHeap(bindings, params.cast<Void>());
    }
  }

  Uint8List? _renderFrameSw(
    _MpvNativeBindings bindings,
    Pointer<Void> ctx, {
    required int width,
    required int height,
  }) {
    final byteCount = width * height * 4;
    final stride = width * 4;
    Pointer<Int32> sizePtr = nullptr;
    Pointer<Uint8> formatPtr = nullptr;
    Pointer<Size> stridePtr = nullptr;
    Pointer<Void> pixelBuffer = nullptr;
    Pointer<_MpvRenderParam> params = nullptr;

    try {
      sizePtr = bindings
          .heapAlloc(bindings.heap, _heapZeroMemory, 2 * sizeOf<Int32>())
          .cast<Int32>();
      formatPtr = _allocUtf8(bindings, 'rgb0');
      stridePtr = bindings
          .heapAlloc(bindings.heap, _heapZeroMemory, sizeOf<Size>())
          .cast<Size>();
      pixelBuffer = bindings.heapAlloc(
        bindings.heap,
        _heapZeroMemory,
        byteCount,
      );
      params = bindings
          .heapAlloc(
            bindings.heap,
            _heapZeroMemory,
            5 * sizeOf<_MpvRenderParam>(),
          )
          .cast<_MpvRenderParam>();

      if (sizePtr == nullptr ||
          stridePtr == nullptr ||
          pixelBuffer == nullptr ||
          params == nullptr) {
        return null;
      }

      sizePtr[0] = width;
      sizePtr[1] = height;
      stridePtr.value = stride;

      params[0].type = _mpvRenderParamSwSize;
      params[0].data = sizePtr.cast<Void>();
      params[1].type = _mpvRenderParamSwFormat;
      params[1].data = formatPtr.cast<Void>();
      params[2].type = _mpvRenderParamSwStride;
      params[2].data = stridePtr.cast<Void>();
      params[3].type = _mpvRenderParamSwPointer;
      params[3].data = pixelBuffer;
      params[4].type = _mpvRenderParamInvalid;
      params[4].data = nullptr;

      final rc = bindings.mpvRenderContextRender(ctx, params);
      if (rc < 0) {
        failureStage = 'render($rc)';
        return null;
      }

      final bytes = Uint8List.fromList(
        pixelBuffer.cast<Uint8>().asTypedList(byteCount),
      );
      for (var i = 3; i < byteCount; i += 4) {
        bytes[i] = 0xFF;
      }
      return bytes;
    } finally {
      _freeHeap(bindings, sizePtr.cast<Void>());
      _freeHeap(bindings, formatPtr.cast<Void>());
      _freeHeap(bindings, stridePtr.cast<Void>());
      _freeHeap(bindings, pixelBuffer);
      _freeHeap(bindings, params.cast<Void>());
    }
  }
}
