import 'dart:async';
import 'dart:typed_data';

abstract interface class CredentialStore {
  /// The caller retains ownership of the input and must clear it after use.
  Future<void> write(String credentialRef, Uint8List secretBytes);

  /// Borrowed bytes are wiped on completion. Do not copy or log them.
  Future<T> withSecret<T>(
    String credentialRef,
    FutureOr<T> Function(Uint8List secretBytes) action,
  );

  Future<void> delete(String credentialRef);
  Future<bool> contains(String credentialRef);
}

enum CredentialFailure {
  invalidReference, unavailable, missing, unsupportedVersion,
  invalidCiphertext, protectionFailed, storage, actionFailed,
}

class CredentialStoreException implements Exception {
  const CredentialStoreException(this.reason);
  final CredentialFailure reason;

  @override
  String toString() => 'CredentialStoreException(${reason.name})';
}

final class CredentialStoreUnavailableException extends CredentialStoreException {
  const CredentialStoreUnavailableException() : super(CredentialFailure.unavailable);
}

// W3A uses namespaced keys such as vault:1. Never use a key as a filename.
final _reference = RegExp(r'^[A-Za-z0-9_-]+(?:[.:][A-Za-z0-9_-]+)*$');

void validateCredentialRef(String ref) {
  if (!_reference.hasMatch(ref)) {
    throw const CredentialStoreException(CredentialFailure.invalidReference);
  }
}

Future<T> useCredentialBytes<T>(
  Uint8List bytes,
  FutureOr<T> Function(Uint8List) action,
) async {
  try {
    return await action(bytes);
  } catch (_) {
    // An arbitrary callback exception can carry the secret or a local path.
    throw const CredentialStoreException(CredentialFailure.actionFailed);
  } finally {
    bytes.fillRange(0, bytes.length, 0);
  }
}
