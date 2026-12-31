import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'vela_data_dir.dart';

enum _WriteBlock { unreadable, unarchivedCorruption }

/// Serializes access to each config file, including across store instances.
final class VersionedFileStore {
  VersionedFileStore({
    required String fileName,
    required this.schemaVersion,
    File? file,
    Directory? directory,
    this.writeEnvelope = true,
  }) : assert(file == null || directory == null),
       _file = file ?? File(
         directory == null
             ? VelaDataDir.current().child(fileName)
             : p.join(directory.path, fileName),
       );

  final File _file;
  final int schemaVersion;
  final bool writeEnvelope;
  _WriteBlock? _writeBlock;
  static final _pendingWrite = <String, Future<void>>{};

  // A negative exists() can also mean access denied. Only a confirmed
  // missing path may use the first-run fast path.
  bool get missingOnFirstRead {
    if (_file.existsSync() || _pendingWrite.isNotEmpty) return false;
    try {
      _file.openSync().closeSync();
    } on PathNotFoundException {
      return FileSystemEntity.typeSync(_file.path, followLinks: false) == FileSystemEntityType.notFound;
    } on FileSystemException {
      return false;
    }
    return false;
  }

  File get _temp => File('${_file.path}.tmp');
  File get _backupTemp => File('${_file.path}.corrupt.bak.tmp');

  Future<T> _serial<T>(Future<T> Function() operation) {
    final path = p.normalize(_file.absolute.path);
    final key = Platform.isWindows ? path.toLowerCase() : path;
    final next = (_pendingWrite[key] ?? Future<void>.value())
        .then((_) => operation());
    final settled = next.then<void>((_) {}, onError: (Object _) {});
    _pendingWrite[key] = settled;
    return next.whenComplete(() {
      if (identical(_pendingWrite[key], settled)) _pendingWrite.remove(key);
    });
  }

  Future<Map<String, Object?>?> read({bool sweepTemp = true}) async =>
      (await readChecked(sweepTemp: sweepTemp)).payload;

  /// An archived document still exists. Only a cold start may treat its
  /// backup as permission to edit defaults, never as a verified rollback.
  Future<({Map<String, Object?>? payload, bool missing, bool archived})>
  readChecked({bool sweepTemp = true}) => _serial(() async {
    if (sweepTemp) await _deleteTemp(_temp);
    await _deleteTemp(_backupTemp);
    _writeBlock = null;
    try {
      final raw = await _file.readAsBytes();
      final decoded = decodeVersionedJsonEnvelope(
        utf8.decode(raw),
        currentSchemaVersion: schemaVersion,
      );
      if (decoded.isUsable) {
        return (payload: decoded.payload, missing: false, archived: false);
      }
    } on PathNotFoundException {
      final type = await FileSystemEntity.type(_file.path, followLinks: false);
      final missing = type == FileSystemEntityType.notFound;
      if (!missing) _writeBlock = _WriteBlock.unreadable;
      return (payload: null, missing: missing, archived: false);
    } on FormatException {
      // Invalid UTF-8 needs the same byte-for-byte evidence as malformed JSON.
    } on FileSystemException {
      _writeBlock = _WriteBlock.unreadable;
      return (payload: null, missing: false, archived: false);
    }
    final archived = await _backupCorruptFile();
    if (!archived) _writeBlock = _WriteBlock.unarchivedCorruption;
    return (payload: null, missing: false, archived: archived);
  });

  Future<void> write(Map<String, Object?> payload) => _serial(() async {
    // A sharing lock may have lifted, but the writer still lacks a snapshot.
    if (_writeBlock == _WriteBlock.unreadable) {
      throw FileSystemException('Could not read config before write', _file.path);
    }
    if (_writeBlock == _WriteBlock.unarchivedCorruption) {
      if (!await _backupCorruptFile()) {
        throw FileSystemException('Could not archive corrupt config', _file.path);
      }
      _writeBlock = null;
    }
    final contents = writeEnvelope
        ? encodeVersionedJsonEnvelope(
            schemaVersion: schemaVersion,
            payload: payload,
          )
        : const JsonEncoder.withIndent('  ').convert(payload);
    await _file.parent.create(recursive: true);
    try {
      final temp = await _temp.writeAsString(contents, flush: true);
      // File.rename replaces an existing file, including on Windows. Keep the
      // destination in place if the replacement fails (e.g. a sharing lock).
      await replaceFlushed(temp, _file.path);
    } on FileSystemException {
      await _deleteTemp(_temp);
      rethrow;
    }
  });

  /// The caller owns the temporary file, path queue and failure cleanup.
  static Future<void> replaceFlushed(File temp, String destination) async {
    try {
      await temp.rename(destination);
    } on FileSystemException catch (error) {
      // Keep the same flushed bytes and the per-path queue slot. Retrying
      // outside _serial could overwrite a newer successful writer.
      if (!Platform.isWindows || !const {5, 32, 33}.contains(error.osError?.errorCode)) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 35));
      await temp.rename(destination);
    }
  }

  Future<bool> _backupCorruptFile() async {
    try {
      final backup = await _file.copy(_backupTemp.path);
      try {
        await backup.rename('${_file.path}.corrupt.bak');
      } on FileSystemException {
        final suffix = DateTime.now().microsecondsSinceEpoch;
        await backup.rename('${_file.path}.$suffix.corrupt.bak');
      }
      return true;
    } on FileSystemException {
      await _deleteTemp(_backupTemp);
      return false;
    }
  }

  static Future<void> _deleteTemp(File temp) async {
    try {
      if (await temp.exists()) await temp.delete();
    } on FileSystemException {
      // Stale temp state must not prevent reads of the primary file.
    }
  }
}
