import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Read-only probe returning available free disk bytes for [directoryPath],
/// or `null` when disk space cannot be queried safely.
abstract interface class DiskSpaceProbe {
  Future<int?> queryAvailableBytes(String directoryPath);
}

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

typedef _GetDiskFreeSpaceExWNative = Int32 Function(
  Pointer<Uint16> lpDirectoryName,
  Pointer<Uint64> lpFreeBytesAvailableToCaller,
  Pointer<Uint64> lpTotalNumberOfBytes,
  Pointer<Uint64> lpTotalNumberOfFreeBytes,
);
typedef _GetDiskFreeSpaceExWDart = int Function(
  Pointer<Uint16> lpDirectoryName,
  Pointer<Uint64> lpFreeBytesAvailableToCaller,
  Pointer<Uint64> lpTotalNumberOfBytes,
  Pointer<Uint64> lpTotalNumberOfFreeBytes,
);

/// Default Windows read-only [DiskSpaceProbe] using Win32 `GetDiskFreeSpaceExW`
/// via `kernel32.dll` (zero third-party dependencies, zero child processes).
class WindowsDiskSpaceProbe implements DiskSpaceProbe {
  const WindowsDiskSpaceProbe();

  static final DynamicLibrary? _kernel32 = _openKernel32();
  static final _GetProcessHeapDart? _getProcessHeap = _kernel32
      ?.lookupFunction<_GetProcessHeapNative, _GetProcessHeapDart>(
        'GetProcessHeap',
      );
  static final _HeapAllocDart? _heapAlloc = _kernel32
      ?.lookupFunction<_HeapAllocNative, _HeapAllocDart>('HeapAlloc');
  static final _HeapFreeDart? _heapFree = _kernel32
      ?.lookupFunction<_HeapFreeNative, _HeapFreeDart>('HeapFree');
  static final _GetDiskFreeSpaceExWDart? _getDiskFreeSpaceExW = _kernel32
      ?.lookupFunction<_GetDiskFreeSpaceExWNative, _GetDiskFreeSpaceExWDart>(
        'GetDiskFreeSpaceExW',
      );

  static DynamicLibrary? _openKernel32() {
    if (!Platform.isWindows) {
      return null;
    }
    try {
      return DynamicLibrary.open('kernel32.dll');
    } catch (_) {
      return null;
    }
  }

  @override
  Future<int?> queryAvailableBytes(String directoryPath) async {
    if (!Platform.isWindows) {
      return null;
    }
    final target = await _resolveExistingAncestor(directoryPath);
    if (target == null) {
      return null;
    }
    return _queryWin32FreeBytes(target);
  }

  static Future<String?> _resolveExistingAncestor(String rawPath) async {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    var current = p.normalize(trimmed);
    for (var depth = 0; depth < 32; depth++) {
      try {
        if (await Directory(current).exists()) {
          return current;
        }
      } catch (_) {
        return null;
      }
      final parent = p.dirname(current);
      if (parent == current || parent.isEmpty) {
        break;
      }
      current = parent;
    }
    return null;
  }

  static int? _queryWin32FreeBytes(String existingDirectory) {
    final getProcessHeap = _getProcessHeap;
    final heapAlloc = _heapAlloc;
    final heapFree = _heapFree;
    final getDiskFreeSpaceExW = _getDiskFreeSpaceExW;
    if (getProcessHeap == null ||
        heapAlloc == null ||
        heapFree == null ||
        getDiskFreeSpaceExW == null) {
      return null;
    }

    final heap = getProcessHeap();
    if (heap == nullptr) {
      return null;
    }

    final codeUnits = existingDirectory.codeUnits;
    final pathBytes = (codeUnits.length + 1) * 2;
    const u64Bytes = 8;
    const heapZeroMemory = 0x00000008;

    final pathMem = heapAlloc(heap, heapZeroMemory, pathBytes);
    final freeMem = heapAlloc(heap, heapZeroMemory, u64Bytes);
    if (pathMem == nullptr || freeMem == nullptr) {
      if (pathMem != nullptr) heapFree(heap, 0, pathMem);
      if (freeMem != nullptr) heapFree(heap, 0, freeMem);
      return null;
    }

    try {
      final pathPtr = pathMem.cast<Uint16>();
      for (var i = 0; i < codeUnits.length; i++) {
        pathPtr[i] = codeUnits[i];
      }
      pathPtr[codeUnits.length] = 0;

      final freePtr = freeMem.cast<Uint64>();
      final ok = getDiskFreeSpaceExW(pathPtr, freePtr, nullptr, nullptr);
      if (ok == 0) {
        return null;
      }
      final value = freePtr.value;
      return value < 0 ? null : value;
    } catch (_) {
      return null;
    } finally {
      heapFree(heap, 0, pathMem);
      heapFree(heap, 0, freeMem);
    }
  }
}
