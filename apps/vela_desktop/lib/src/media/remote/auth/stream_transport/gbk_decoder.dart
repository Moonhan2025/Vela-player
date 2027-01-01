import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

// CP54936 includes GBK and four-byte GB18030 extensions.
final _kernel = DynamicLibrary.open('kernel32.dll');
final _alloc = _kernel
    .lookupFunction<
      Pointer<Uint8> Function(Uint32, UintPtr),
      Pointer<Uint8> Function(int, int)
    >('LocalAlloc');
final _free = _kernel
    .lookupFunction<
      Pointer<Uint8> Function(Pointer<Uint8>),
      Pointer<Uint8> Function(Pointer<Uint8>)
    >('LocalFree');
final _decode = _kernel
    .lookupFunction<
      Int32 Function(
        Uint32,
        Uint32,
        Pointer<Uint8>,
        Int32,
        Pointer<Uint16>,
        Int32,
      ),
      int Function(int, int, Pointer<Uint8>, int, Pointer<Uint16>, int)
    >('MultiByteToWideChar');
String? tryDecodeGbk(Uint8List bytes, {bool big5 = false, bool partial = false}) {
  if (!Platform.isWindows || bytes.isEmpty) return null;
  final n = bytes.length;
  final block = _alloc(0, n * 3);
  if (block == nullptr) return null;
  try {
    final input = block + n * 2;
    input.asTypedList(n).setAll(0, bytes);
    final output = block.cast<Uint16>();
    // A bounded evidence sample may end inside a multi-byte character.
    // Preserve preceding text in that case. Full responses stay strict.
    final count = _decode(big5 ? 950 : 54936, partial ? 0 : 8, input, n, output, n);
    return count <= 0 ? null : String.fromCharCodes(output.asTypedList(count));
  } finally {
    _free(block);
  }
}
