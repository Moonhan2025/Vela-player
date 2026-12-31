import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../config/vela_data_dir.dart';
import '../../config/versioned_file_store.dart';
import 'credential_store.dart';

const _invalid = CredentialStoreException(CredentialFailure.invalidCiphertext);
const _version = 1;
const _equal = ListEquality<int>();

/// User-scoped DPAPI. Only ciphertext enters the asynchronous write queue.
final class Win32DpapiCredentialStore implements CredentialStore {
  Win32DpapiCredentialStore({VelaDataDir? dataDir, bool? isWindows})
      : _directory = Directory((dataDir ?? VelaDataDir.current()).child('credentials')),
        _enabled = Platform.isWindows && (isWindows ?? true);

  final Directory _directory;
  final bool _enabled;
  static final _pending = <String, Future<void>>{};

  File _file(String ref) {
    if (!_enabled) throw const CredentialStoreUnavailableException();
    validateCredentialRef(ref);
    if (!p.isAbsolute(_directory.path)) {
      throw const CredentialStoreException(CredentialFailure.storage);
    }
    final id = sha256.convert(utf8.encode(ref));
    return File(p.join(_directory.path, '$id.dpapi'));
  }

  // Same per-path ordering as VersionedFileStore, shared across instances.
  // Callbacks run outside this queue so they can delete or rotate their key.
  Future<T> _serial<T>(File file, Future<T> Function() operation) {
    final key = p.normalize(file.path).toLowerCase();
    final next = (_pending[key] ?? Future<void>.value()).then((_) async {
      try {
        return await operation();
      } on PathNotFoundException {
        throw const CredentialStoreException(CredentialFailure.missing);
      } on FileSystemException {
        throw const CredentialStoreException(CredentialFailure.storage);
      }
    });
    final settled = next.then<void>((_) {}, onError: (Object _) {});
    _pending[key] = settled;
    return next.whenComplete(() {
      if (identical(_pending[key], settled)) _pending.remove(key);
    });
  }

  @override
  Future<void> write(String credentialRef, Uint8List secretBytes) async {
    final file = _file(credentialRef);
    final cipher = _Dpapi.instance.transform(credentialRef, secretBytes, seal: true);
    // Outer checksum catches truncated, extended or damaged DPAPI blobs.
    // Authentication and binding are inside DPAPI, independent of this check.
    final record = Uint8List(33 + cipher.length)
      ..[0] = _version
      ..setAll(1, sha256.convert(cipher).bytes)
      ..setAll(33, cipher);
    await _serial(file, () async {
      await _directory.create(recursive: true);
      final nonce = Random.secure().nextInt(1 << 32);
      final temp = File('${file.path}.$pid.$nonce.tmp');
      await temp.create(exclusive: true);
      try {
        await temp.writeAsBytes(record, flush: true);
        await VersionedFileStore.replaceFlushed(temp, file.path);
      } on FileSystemException {
        try {
          await temp.delete();
        } on FileSystemException {
          // Only ciphertext can remain. Preserve the original failure.
        }
        rethrow;
      }
    });
  }

  @override
  Future<T> withSecret<T>(
    String credentialRef,
    FutureOr<T> Function(Uint8List) action,
  ) async {
    final file = _file(credentialRef);
    final record = await _serial(file, file.readAsBytes);
    if (record.length <= 33) throw _invalid;
    if (record[0] != _version) {
      throw const CredentialStoreException(CredentialFailure.unsupportedVersion);
    }
    final cipher = Uint8List.sublistView(record, 33);
    if (!_equal.equals(record.sublist(1, 33), sha256.convert(cipher).bytes)) {
      throw _invalid;
    }
    final bytes = _Dpapi.instance.transform(credentialRef, cipher, seal: false);
    return useCredentialBytes(bytes, action);
  }

  @override
  Future<void> delete(String credentialRef) async {
    final file = _file(credentialRef);
    await _serial(file, () async {
      try {
        await file.delete();
      } on PathNotFoundException {
        // Already absent.
      }
    });
  }

  @override
  Future<bool> contains(String credentialRef) async {
    final file = _file(credentialRef);
    return _serial(file, file.exists);
  }
}

// Native ABI alignment supplies the DWORD-to-pointer padding on x64.
final class _Blob extends Struct {
  @Uint32()
  external int length;
  external Pointer<Uint8> data;
}

// Both APIs take NULL for the unused description (LPCWSTR / LPWSTR*).
typedef _NativeCrypt = Int32 Function(
  Pointer<_Blob>, Pointer<Void>, Pointer<_Blob>, Pointer<Void>,
  Pointer<Void>, Uint32, Pointer<_Blob>,
);
typedef _Crypt = int Function(
  Pointer<_Blob>, Pointer<Void>, Pointer<_Blob>, Pointer<Void>,
  Pointer<Void>, int, Pointer<_Blob>,
);

final class _Dpapi {
  _Dpapi(DynamicLibrary kernel, DynamicLibrary crypt)
      : _allocate = kernel.lookupFunction<
            Pointer<Uint8> Function(Uint32, UintPtr),
            Pointer<Uint8> Function(int, int)>('LocalAlloc'),
        _free = kernel.lookupFunction<
            Pointer<Void> Function(Pointer<Uint8>),
            Pointer<Void> Function(Pointer<Uint8>)>('LocalFree'),
        _protect = crypt.lookupFunction<_NativeCrypt, _Crypt>('CryptProtectData'),
        _unprotect = crypt.lookupFunction<_NativeCrypt, _Crypt>('CryptUnprotectData');

  static final instance = _load();

  static _Dpapi _load() {
    try {
      return _Dpapi(
        DynamicLibrary.open('kernel32.dll'),
        DynamicLibrary.open('crypt32.dll'),
      );
    } catch (_) {
      throw const CredentialStoreUnavailableException();
    }
  }

  final Pointer<Uint8> Function(int, int) _allocate;
  final Pointer<Void> Function(Pointer<Uint8>) _free;
  final _Crypt _protect;
  final _Crypt _unprotect;

  static const _uiForbidden = 0x1;
  static const _zeroInit = 0x40;

  Uint8List transform(String ref, Uint8List bytes, {required bool seal}) {
    final entropy = utf8.encode('Vela/credentials/entropy/v$_version/$ref');
    // NUL terminator prevents a prefix match even with variable length keys.
    final header = utf8.encode('Vela/credentials/payload/v$_version/$ref\x00');
    final length = bytes.length + (seal ? header.length : 0);
    final offset = 3 * sizeOf<_Blob>();
    final size = offset + entropy.length + length;
    if (size > 0xffffffff) {
      throw const CredentialStoreException(CredentialFailure.protectionFailed);
    }

    // One fixed allocation owns the three descriptors, entropy and input.
    // Build the envelope directly here, without a Dart plaintext copy.
    final block = _allocate(_zeroInit, size);
    if (block == nullptr) throw const CredentialStoreUnavailableException();
    final input = block.cast<_Blob>();
    final salt = input + 1;
    final output = input + 2;
    try {
      salt.ref
        ..length = entropy.length
        ..data = block + offset;
      salt.ref.data.asTypedList(entropy.length).setAll(0, entropy);
      input.ref
        ..length = length
        ..data = block + offset + entropy.length;
      final data = input.ref.data.asTypedList(length);
      if (seal) data.setAll(0, header);
      data.setAll(seal ? header.length : 0, bytes);

      final call = seal ? _protect : _unprotect;
      final ok = call(input, nullptr, salt, nullptr, nullptr, _uiForbidden, output);
      if (ok == 0 || output.ref.data == nullptr || output.ref.length == 0) {
        if (!seal) throw _invalid;
        throw const CredentialStoreException(CredentialFailure.protectionFailed);
      }
      final result = output.ref.data.asTypedList(output.ref.length);
      if (seal) return Uint8List.fromList(result);
      if (result.length < header.length ||
          !_equal.equals(Uint8List.sublistView(result, 0, header.length), header)) {
        throw _invalid;
      }
      return Uint8List.fromList(Uint8List.sublistView(result, header.length));
    } finally {
      try {
        if (output.ref.data != nullptr) {
          _wipeAndFree(output.ref.data, output.ref.length);
        }
      } finally {
        _wipeAndFree(block, size);
      }
    }
  }

  void _wipeAndFree(Pointer<Uint8> pointer, int length) {
    try {
      pointer.asTypedList(length).fillRange(0, length, 0);
    } finally {
      _free(pointer);
    }
  }
}
