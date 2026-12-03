import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import 'vela_data_dir.dart';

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
  bool _unarchivedCorruption = false;
  static final _pendingWrite = <String, Future<void>>{};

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

  Future<Map<String, Object?>?> read({bool sweepTemp = true}) => _serial(() async {
    if (sweepTemp) await _deleteTemp(_temp);
    await _deleteTemp(_backupTemp);
    try {
      if (!await _file.exists()) return null;
      final raw = await _file.readAsBytes();
      final decoded = decodeVersionedJsonEnvelope(
        utf8.decode(raw),
        currentSchemaVersion: schemaVersion,
      );
      if (decoded.isUsable) return decoded.payload;
      _unarchivedCorruption = !await _backupCorruptFile();
    } on FormatException {
      // Invalid UTF-8 needs the same byte-for-byte evidence as malformed JSON.
      _unarchivedCorruption = !await _backupCorruptFile();
    } on FileSystemException {
      // An unreadable config must not block startup.
    }
    return null;
  });

  Future<void> write(Map<String, Object?> payload) => _serial(() async {
    if (_unarchivedCorruption) {
      _unarchivedCorruption = !await _backupCorruptFile();
      if (_unarchivedCorruption) {
        throw FileSystemException('Could not archive corrupt config', _file.path);
      }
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
      await temp.rename(_file.path);
    } on FileSystemException {
      await _deleteTemp(_temp);
      rethrow;
    }
  });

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
