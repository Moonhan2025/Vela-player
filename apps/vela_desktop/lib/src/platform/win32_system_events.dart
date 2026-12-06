import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

abstract interface class SystemPlaybackEventProbe {
  String? readDefaultAudioRenderEndpointId();
  bool? isSessionLocked();
}

abstract interface class SystemImageClipboard {
  Future<bool> copyImageFileToClipboard(String pngFilePath);
}

abstract interface class SystemFolderOpener {
  Future<bool> revealFileInFolder(String filePath);
}

class Win32SystemPlaybackEventProbe implements SystemPlaybackEventProbe {
  static const _waveMapper = 0xFFFFFFFF;
  static const _queryInstanceId = 0x0811;
  static const _queryInstanceIdSize = 0x0812;
  static const _mapperPreferredGet = 0x2015;
  static const _sessionInfoEx = 25;
  static const _currentSession = 0xFFFFFFFF;
  // WTSINFOEXW starts with a DWORD level and 4 bytes of alignment padding.
  // The level-1 union starts at 8, with SessionId, SessionState, SessionFlags.
  static const _sessionFlagsOffset = 16;

  late final _memory = _LocalMemory();
  late final _winmm = ffi.DynamicLibrary.open('winmm.dll');
  late final _wts = ffi.DynamicLibrary.open('wtsapi32.dll');
  late final _waveOutMessage = _winmm.lookupFunction<
      ffi.Uint32 Function(ffi.UintPtr, ffi.Uint32, ffi.UintPtr, ffi.UintPtr),
      int Function(int, int, int, int)>('waveOutMessage');
  late final _querySession = _wts.lookupFunction<
      ffi.Int32 Function(ffi.IntPtr, ffi.Uint32, ffi.Int32,
          ffi.Pointer<ffi.Pointer<ffi.Void>>, ffi.Pointer<ffi.Uint32>),
      int Function(int, int, int, ffi.Pointer<ffi.Pointer<ffi.Void>>,
          ffi.Pointer<ffi.Uint32>)>('WTSQuerySessionInformationW');
  late final _freeSession = _wts.lookupFunction<
      ffi.Void Function(ffi.Pointer<ffi.Void>),
      void Function(ffi.Pointer<ffi.Void>)>('WTSFreeMemory');
  late final _unbiasedTime = _memory.kernel.lookupFunction<
      ffi.Int32 Function(ffi.Pointer<ffi.Uint64>),
      int Function(ffi.Pointer<ffi.Uint64>)>('QueryUnbiasedInterruptTime');

  @override
  String? readDefaultAudioRenderEndpointId() {
    if (!Platform.isWindows) return null;
    try {
      return _memory.withBuffer(8, (out) {
        final mapped = _readEndpointId(_waveMapper, out);
        if (mapped != null) return mapped;
        // Some drivers return an empty ID for WAVE_MAPPER. Resolve its
        // preferred waveOut device index before asking for the MMDevice ID.
        final flags = out.cast<ffi.Uint32>() + 1;
        if (_waveOutMessage(_waveMapper, _mapperPreferredGet, out.address, flags.address) != 0) {
          return null;
        }
        final preferredDevice = out.cast<ffi.Uint32>().value;
        return preferredDevice == _waveMapper ? null : _readEndpointId(preferredDevice, out);
      });
    } catch (_) {
      return null;
    }
  }

  String? _readEndpointId(int device, ffi.Pointer<ffi.Void> sizeOut) {
    if (_waveOutMessage(device, _queryInstanceIdSize, sizeOut.address, 0) != 0) return null;
    final bytes = sizeOut.cast<ffi.Uint32>().value;
    if (bytes < 4 || bytes.isOdd || bytes > 65536) return null;
    return _memory.withBuffer(bytes, (buffer) {
      if (_waveOutMessage(device, _queryInstanceId, buffer.address, bytes) != 0) return null;
      final units = buffer.cast<ffi.Uint16>().asTypedList(bytes ~/ 2);
      final end = units.indexOf(0);
      return end <= 0 ? null : String.fromCharCodes(units, 0, end);
    });
  }

  @override
  bool? isSessionLocked() {
    if (!Platform.isWindows) return null;
    try {
      final freeSession = _freeSession;
      final pointerBytes = ffi.sizeOf<ffi.IntPtr>();
      return _memory.withBuffer(pointerBytes + 4, (out) {
        final bufferOut = out.cast<ffi.Pointer<ffi.Void>>();
        final sizeOut = (out.cast<ffi.Uint8>() + pointerBytes).cast<ffi.Uint32>();
        try {
          final ok = _querySession(0, _currentSession, _sessionInfoEx, bufferOut, sizeOut);
          final buffer = bufferOut.value;
          if (ok == 0 || buffer == ffi.nullptr ||
              sizeOut.value < _sessionFlagsOffset + 4 ||
              buffer.cast<ffi.Uint32>().value != 1) {
            return null;
          }
          final flags = buffer.cast<ffi.Int32>()[_sessionFlagsOffset ~/ 4];
          return switch (flags) { 0 => true, 1 => false, _ => null };
        } finally {
          if (bufferOut.value != ffi.nullptr) freeSession(bufferOut.value);
        }
      });
    } catch (_) {
      return null;
    }
  }

  /// Windows QPC includes time spent asleep. This clock counts awake time.
  Duration? readAwakeTime() {
    if (!Platform.isWindows) return null;
    try {
      return _memory.withBuffer(8, (buffer) {
        final ticks = buffer.cast<ffi.Uint64>();
        return _unbiasedTime(ticks) == 0 ? null : Duration(microseconds: ticks.value ~/ 10);
      });
    } catch (_) {
      return null;
    }
  }
}

class Win32SystemImageClipboard implements SystemImageClipboard {
  @override
  Future<bool> copyImageFileToClipboard(String pngFilePath) async {
    if (!Platform.isWindows) return false;
    try {
      final codec = await ui.instantiateImageCodec(await File(pngFilePath).readAsBytes());
      try {
        final frame = await codec.getNextFrame();
        try {
          final image = frame.image;
          final pixels = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
          return pixels != null && _writeDib(image.width, image.height, pixels);
        } finally {
          frame.image.dispose();
        }
      } finally {
        codec.dispose();
      }
    } catch (_) {
      return false;
    }
  }

  bool _writeDib(int width, int height, ByteData rgba) {
    const headerSize = 40;
    const cfDib = 8;
    const gmemMoveable = 0x0002;
    final bytes = width * height * 4;
    if (width <= 0 || height <= 0 || bytes != rgba.lengthInBytes ||
        bytes > 0xFFFFFFFF) {
      return false;
    }
    final memory = _LocalMemory();
    final kernel = memory.kernel;
    final user = ffi.DynamicLibrary.open('user32.dll');
    final globalAlloc = kernel.lookupFunction<
        ffi.IntPtr Function(ffi.Uint32, ffi.UintPtr), int Function(int, int)>('GlobalAlloc');
    final globalLock = kernel.lookupFunction<
        ffi.Pointer<ffi.Uint8> Function(ffi.IntPtr),
        ffi.Pointer<ffi.Uint8> Function(int)>('GlobalLock');
    final unlock = kernel.lookupFunction<ffi.Int32 Function(ffi.IntPtr), int Function(int)>(
      'GlobalUnlock',
    );
    final free = kernel.lookupFunction<ffi.IntPtr Function(ffi.IntPtr), int Function(int)>(
      'GlobalFree',
    );
    final openClipboard = user.lookupFunction<ffi.Int32 Function(ffi.IntPtr), int Function(int)>(
      'OpenClipboard',
    );
    final emptyClipboard = user.lookupFunction<ffi.Int32 Function(), int Function()>('EmptyClipboard');
    final setData = user.lookupFunction<
        ffi.IntPtr Function(ffi.Uint32, ffi.IntPtr), int Function(int, int)>('SetClipboardData');
    final closeClipboard = user.lookupFunction<ffi.Int32 Function(), int Function()>('CloseClipboard');
    final createWindow = user.lookupFunction<
        ffi.IntPtr Function(ffi.Uint32, ffi.Pointer<ffi.Uint16>, ffi.Pointer<ffi.Uint16>, ffi.Uint32,
            ffi.Int32, ffi.Int32, ffi.Int32, ffi.Int32, ffi.IntPtr, ffi.IntPtr, ffi.IntPtr,
            ffi.Pointer<ffi.Void>),
        int Function(int, ffi.Pointer<ffi.Uint16>, ffi.Pointer<ffi.Uint16>, int,
            int, int, int, int, int, int, int, ffi.Pointer<ffi.Void>)>('CreateWindowExW');
    final destroyWindow = user.lookupFunction<ffi.Int32 Function(ffi.IntPtr), int Function(int)>(
      'DestroyWindow',
    );

    final hGlobal = globalAlloc(gmemMoveable, headerSize + bytes);
    if (hGlobal == 0) return false;
    var transferred = false;
    try {
      final dib = globalLock(hGlobal);
      if (dib == ffi.nullptr) return false;
      try {
        final target = dib.asTypedList(headerSize + bytes);
        ByteData.sublistView(target, 0, headerSize)
          ..setUint32(0, headerSize, Endian.little)
          ..setInt32(4, width, Endian.little)
          ..setInt32(8, -height, Endian.little)
          ..setUint16(12, 1, Endian.little)
          ..setUint16(14, 32, Endian.little)
          ..setUint32(16, 0, Endian.little) // BI_RGB
          ..setUint32(20, bytes, Endian.little)
          ..setUint64(24, 0, Endian.little)
          ..setUint64(32, 0, Endian.little);
        final source = rgba.buffer.asUint8List(rgba.offsetInBytes, bytes);
        for (var i = 0; i < bytes; i += 4) {
          final offset = headerSize + i;
          target[offset] = source[i + 2];
          target[offset + 1] = source[i + 1];
          target[offset + 2] = source[i];
          target[offset + 3] = 255;
        }
      } finally {
        unlock(hGlobal);
      }
      // EmptyClipboard needs a real owner. Use a message-only built-in STATIC
      // window so the clipboard transaction is independent of the runner HWND.
      const windowClass = 'STATIC';
      final owner = memory.withBuffer((windowClass.length + 1) * 2, (buffer) {
        final name = buffer.cast<ffi.Uint16>();
        name.asTypedList(windowClass.length).setAll(0, windowClass.codeUnits);
        const hwndMessage = -3;
        return createWindow(0, name, ffi.nullptr, 0, 0, 0, 0, 0,
            hwndMessage, 0, 0, ffi.nullptr);
      });
      if (owner == null || owner == 0) return false;
      try {
        if (openClipboard(owner) == 0) return false;
        try {
          if (emptyClipboard() == 0) return false;
          transferred = setData(cfDib, hGlobal) != 0;
          return transferred;
        } finally {
          closeClipboard();
        }
      } finally {
        destroyWindow(owner);
      }
    } finally {
      if (!transferred) free(hGlobal);
    }
  }
}

class Win32SystemFolderOpener implements SystemFolderOpener {
  @override
  Future<bool> revealFileInFolder(String filePath) async {
    if (!Platform.isWindows || filePath.isEmpty) return false;
    try {
      await Process.start('explorer.exe', ['/select,${File(filePath).absolute.path}'],
          mode: ProcessStartMode.detached);
      return true;
    } catch (_) {
      return false;
    }
  }
}

final class _LocalMemory {
  final kernel = ffi.DynamicLibrary.open('kernel32.dll');
  late final _alloc = kernel.lookupFunction<
      ffi.Pointer<ffi.Void> Function(ffi.Uint32, ffi.UintPtr),
      ffi.Pointer<ffi.Void> Function(int, int)>('LocalAlloc');
  late final _free = kernel.lookupFunction<
      ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>),
      ffi.Pointer<ffi.Void> Function(ffi.Pointer<ffi.Void>)>('LocalFree');

  T? withBuffer<T>(int bytes, T? Function(ffi.Pointer<ffi.Void>) use) {
    final free = _free;
    const lptr = 0x0040;
    final buffer = _alloc(lptr, bytes);
    if (buffer == ffi.nullptr) return null;
    try {
      return use(buffer);
    } finally {
      free(buffer);
    }
  }
}
