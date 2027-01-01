import 'dart:async';
import 'dart:typed_data';

import 'credential_store.dart';

/// Explicit test double only. Never selected as a platform fallback.
final class MemoryCredentialStore implements CredentialStore {
  final _values = <String, Uint8List>{};

  @override
  Future<void> write(String credentialRef, Uint8List secretBytes) async {
    validateCredentialRef(credentialRef);
    final copy = Uint8List.fromList(secretBytes);
    _erase(credentialRef);
    _values[credentialRef] = copy;
  }

  void _erase(String ref) {
    final old = _values.remove(ref);
    if (old != null) old.fillRange(0, old.length, 0);
  }

  @override
  Future<T> withSecret<T>(
    String credentialRef,
    FutureOr<T> Function(Uint8List) action,
  ) async {
    validateCredentialRef(credentialRef);
    final stored = _values[credentialRef];
    if (stored == null) {
      throw const CredentialStoreException(CredentialFailure.missing);
    }
    return useCredentialBytes(Uint8List.fromList(stored), action);
  }

  @override
  Future<void> delete(String credentialRef) async {
    validateCredentialRef(credentialRef);
    _erase(credentialRef);
  }

  @override
  Future<bool> contains(String credentialRef) async {
    validateCredentialRef(credentialRef);
    return _values.containsKey(credentialRef);
  }
}
