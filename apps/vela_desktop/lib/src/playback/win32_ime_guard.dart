import 'dart:ffi';
import 'dart:io';

/// Platform abstraction for detaching/reattaching the OS Input Method Editor
/// (IME) context when focus enters or leaves text-editing widgets.
abstract interface class PlatformImeGuard {
  void setImeEnabled(bool enabled);
  void dispose();
}

/// No-op [PlatformImeGuard] used on non-Windows platforms and in headless tests.
class NoopImeGuard implements PlatformImeGuard {
  const NoopImeGuard();

  @override
  void setImeEnabled(bool enabled) {}

  @override
  void dispose() {}
}

// ---------------------------------------------------------------------------
// Kernel32 / User32 / Imm32 FFI typedefs (zero-dependency pattern).
// ---------------------------------------------------------------------------
typedef _GetCurrentProcessIdNative = Uint32 Function();
typedef _GetCurrentProcessIdDart = int Function();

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

typedef _GetFocusNative = IntPtr Function();
typedef _GetFocusDart = int Function();

typedef _GetForegroundWindowNative = IntPtr Function();
typedef _GetForegroundWindowDart = int Function();

typedef _GetWindowThreadProcessIdNative =
    Uint32 Function(IntPtr hWnd, Pointer<Uint32> lpdwProcessId);
typedef _GetWindowThreadProcessIdDart =
    int Function(int hWnd, Pointer<Uint32> lpdwProcessId);

typedef _FindWindowExWNative = IntPtr Function(
  IntPtr hWndParent,
  IntPtr hWndChildAfter,
  Pointer<Uint16> lpszClass,
  Pointer<Uint16> lpszWindow,
);
typedef _FindWindowExWDart = int Function(
  int hWndParent,
  int hWndChildAfter,
  Pointer<Uint16> lpszClass,
  Pointer<Uint16> lpszWindow,
);

typedef _ImmGetContextNative = IntPtr Function(IntPtr hWnd);
typedef _ImmGetContextDart = int Function(int hWnd);

typedef _ImmReleaseContextNative = Int32 Function(IntPtr hWnd, IntPtr hIMC);
typedef _ImmReleaseContextDart = int Function(int hWnd, int hIMC);

typedef _ImmNotifyIMENative = Int32 Function(
  IntPtr hIMC,
  Uint32 dwAction,
  Uint32 dwIndex,
  Uint32 dwValue,
);
typedef _ImmNotifyIMEDart = int Function(
  int hIMC,
  int dwAction,
  int dwIndex,
  int dwValue,
);

typedef _ImmAssociateContextExNative = Int32 Function(
  IntPtr hWnd,
  IntPtr hIMC,
  Uint32 dwFlags,
);
typedef _ImmAssociateContextExDart = int Function(
  int hWnd,
  int hIMC,
  int dwFlags,
);

final class _Win32ImeBindings {
  _Win32ImeBindings._({
    required this.heap,
    required this.currentPid,
    required this.heapAlloc,
    required this.heapFree,
    required this.getFocus,
    required this.getForegroundWindow,
    required this.getWindowThreadProcessId,
    required this.findWindowExW,
    required this.immGetContext,
    required this.immReleaseContext,
    required this.immNotifyIME,
    required this.immAssociateContextEx,
  });

  final Pointer<Void> heap;
  final int currentPid;
  final _HeapAllocDart heapAlloc;
  final _HeapFreeDart heapFree;
  final _GetFocusDart getFocus;
  final _GetForegroundWindowDart getForegroundWindow;
  final _GetWindowThreadProcessIdDart getWindowThreadProcessId;
  final _FindWindowExWDart findWindowExW;
  final _ImmGetContextDart immGetContext;
  final _ImmReleaseContextDart immReleaseContext;
  final _ImmNotifyIMEDart immNotifyIME;
  final _ImmAssociateContextExDart immAssociateContextEx;

  static _Win32ImeBindings? tryLoad() {
    if (!Platform.isWindows) {
      return null;
    }
    try {
      final kernel32 = DynamicLibrary.open('kernel32.dll');
      final user32 = DynamicLibrary.open('user32.dll');
      final imm32 = DynamicLibrary.open('imm32.dll');

      final getProcessHeap = kernel32
          .lookupFunction<_GetProcessHeapNative, _GetProcessHeapDart>(
            'GetProcessHeap',
          );
      final heap = getProcessHeap();
      if (heap == nullptr) {
        return null;
      }

      final getCurrentProcessId = kernel32
          .lookupFunction<_GetCurrentProcessIdNative, _GetCurrentProcessIdDart>(
            'GetCurrentProcessId',
          );

      return _Win32ImeBindings._(
        heap: heap,
        currentPid: getCurrentProcessId(),
        heapAlloc: kernel32.lookupFunction<_HeapAllocNative, _HeapAllocDart>(
          'HeapAlloc',
        ),
        heapFree: kernel32.lookupFunction<_HeapFreeNative, _HeapFreeDart>(
          'HeapFree',
        ),
        getFocus: user32.lookupFunction<_GetFocusNative, _GetFocusDart>(
          'GetFocus',
        ),
        getForegroundWindow: user32
            .lookupFunction<_GetForegroundWindowNative, _GetForegroundWindowDart>(
              'GetForegroundWindow',
            ),
        getWindowThreadProcessId: user32.lookupFunction<
          _GetWindowThreadProcessIdNative,
          _GetWindowThreadProcessIdDart
        >('GetWindowThreadProcessId'),
        findWindowExW: user32
            .lookupFunction<_FindWindowExWNative, _FindWindowExWDart>(
              'FindWindowExW',
            ),
        immGetContext: imm32
            .lookupFunction<_ImmGetContextNative, _ImmGetContextDart>(
              'ImmGetContext',
            ),
        immReleaseContext: imm32
            .lookupFunction<_ImmReleaseContextNative, _ImmReleaseContextDart>(
              'ImmReleaseContext',
            ),
        immNotifyIME: imm32
            .lookupFunction<_ImmNotifyIMENative, _ImmNotifyIMEDart>(
              'ImmNotifyIME',
            ),
        immAssociateContextEx: imm32.lookupFunction<
          _ImmAssociateContextExNative,
          _ImmAssociateContextExDart
        >('ImmAssociateContextEx'),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Windows IMM32/TSF IME guard via zero-dependency `dart:ffi`.
///
/// Detaches the IME context (`ImmAssociateContextEx(..., NULL, 0)`) on owned
/// Flutter HWNDs whenever no `EditableText` is focused so bare single-key
/// hotkeys (`i`, `T`, `F`, `K`, `D`, `Space`) never trigger the Windows
/// Microsoft Pinyin candidate popup, and restores `IACE_DEFAULT` when entering
/// any text input or disposing.
class Win32ImeGuard implements PlatformImeGuard {
  Win32ImeGuard();

  static const int _heapZeroMemory = 0x00000008;
  static const int _niCompositionStr = 0x0015;
  static const int _cpsCancel = 0x0004;
  static const int _iaceDefault = 0x0010;
  static const String _flutterViewClass = 'FLUTTERVIEW';

  static final _Win32ImeBindings? _bindings = _Win32ImeBindings.tryLoad();

  bool? _lastEnabled;
  Set<int> _lastHwnds = const <int>{};
  bool _disposed = false;

  @override
  void setImeEnabled(bool enabled, {bool force = false}) {
    if (_disposed || !Platform.isWindows) {
      return;
    }
    final bindings = _bindings;
    if (bindings == null) {
      return;
    }

    try {
      final hwnds = _collectOwnedHwnds(bindings);
      if (hwnds.isEmpty) {
        return;
      }
      if (!force &&
          _lastEnabled == enabled &&
          _sameHwndSet(_lastHwnds, hwnds)) {
        return;
      }

      for (final hwnd in hwnds) {
        if (!enabled) {
          final himc = bindings.immGetContext(hwnd);
          if (himc != 0) {
            try {
              bindings.immNotifyIME(himc, _niCompositionStr, _cpsCancel, 0);
            } finally {
              bindings.immReleaseContext(hwnd, himc);
            }
          }
          bindings.immAssociateContextEx(hwnd, 0, 0);
        } else {
          bindings.immAssociateContextEx(hwnd, 0, _iaceDefault);
        }
      }

      _lastEnabled = enabled;
      _lastHwnds = Set<int>.of(hwnds);
    } catch (_) {
      // 100% fail-open: never crash UI or tests on Win32 IME calls.
    }
  }

  @override
  void dispose() {
    if (_disposed) {
      return;
    }
    setImeEnabled(true, force: true);
    _disposed = true;
    _lastHwnds = const <int>{};
  }

  Set<int> _collectOwnedHwnds(_Win32ImeBindings bindings) {
    final result = <int>{};

    final focusHwnd = bindings.getFocus();
    if (focusHwnd != 0 && _isOwnedByCurrentProcess(bindings, focusHwnd)) {
      result.add(focusHwnd);
    }

    final fgHwnd = bindings.getForegroundWindow();
    if (fgHwnd != 0 && _isOwnedByCurrentProcess(bindings, fgHwnd)) {
      result.add(fgHwnd);
      final flutterViewHwnd = _findFlutterViewChild(bindings, fgHwnd);
      if (flutterViewHwnd != 0 &&
          _isOwnedByCurrentProcess(bindings, flutterViewHwnd)) {
        result.add(flutterViewHwnd);
      }
    }

    return result;
  }

  bool _isOwnedByCurrentProcess(_Win32ImeBindings bindings, int hwnd) {
    final pidMem = bindings.heapAlloc(bindings.heap, _heapZeroMemory, 4);
    if (pidMem == nullptr) {
      return false;
    }
    try {
      final pidPtr = pidMem.cast<Uint32>();
      bindings.getWindowThreadProcessId(hwnd, pidPtr);
      return pidPtr.value == bindings.currentPid;
    } finally {
      bindings.heapFree(bindings.heap, 0, pidMem);
    }
  }

  int _findFlutterViewChild(_Win32ImeBindings bindings, int parentHwnd) {
    final codeUnits = _flutterViewClass.codeUnits;
    final byteCount = (codeUnits.length + 1) * 2;
    final classMem = bindings.heapAlloc(
      bindings.heap,
      _heapZeroMemory,
      byteCount,
    );
    if (classMem == nullptr) {
      return 0;
    }
    try {
      final classPtr = classMem.cast<Uint16>();
      for (var i = 0; i < codeUnits.length; i++) {
        classPtr[i] = codeUnits[i];
      }
      classPtr[codeUnits.length] = 0;
      return bindings.findWindowExW(parentHwnd, 0, classPtr, nullptr);
    } finally {
      bindings.heapFree(bindings.heap, 0, classMem);
    }
  }

  static bool _sameHwndSet(Set<int> a, Set<int> b) {
    if (a.length != b.length) return false;
    for (final item in a) {
      if (!b.contains(item)) return false;
    }
    return true;
  }
}
