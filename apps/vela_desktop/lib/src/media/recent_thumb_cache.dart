import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

import '../config/vela_data_dir.dart';
import 'local_file_media_source_provider.dart';

/// Disk-backed home covers. Only prepared files are handed to the home view.
class RecentThumbCache {
  RecentThumbCache({VelaDataDir? dataDir, this.maxEntries = 60})
    : assert(maxEntries > 0),
      _directory = Directory((dataDir ?? VelaDataDir.current()).child('thumbs'));

  static const int homeEntryLimit = 8;
  static final _safeKey = RegExp(r'^[0-9a-f]{16}$');
  static int _tempSequence = 0;

  final Directory _directory;
  final int maxEntries;
  final _writes = <String, Future<File?>>{};

  File? _fileFor(String key) => _safeKey.hasMatch(key)
      ? File(p.join(_directory.path, '$key.jpg'))
      : null;

  /// Calls the background encoder with a temporary path on the same volume.
  Future<File?> store(
    String key,
    Future<bool> Function(String tempPath) encode,
  ) async {
    final file = _fileFor(key);
    if (file == null) return null;
    final running = _writes[key];
    if (running != null) return running;
    final write = _write(file, encode);
    _writes[key] = write;
    try {
      return await write;
    } finally {
      _writes.remove(key);
    }
  }

  Future<File?> _write(
    File file,
    Future<bool> Function(String tempPath) encode,
  ) async {
    final temp = File('${file.path}.$pid.${_tempSequence++}.tmp');
    try {
      if (await _hasJpegMarkers(file)) return file;
      await _directory.create(recursive: true);
      if (!await encode(temp.path) || !await _hasJpegMarkers(temp)) return null;
      final cover = await temp.rename(file.path);
      await _prune();
      return cover;
    } catch (_) {
      return null;
    } finally {
      await _deleteIfPresent(temp);
    }
  }

  Future<bool> _hasJpegMarkers(File file) async {
    try {
      final handle = await file.open();
      try {
        final length = await handle.length();
        if (length < 4 ||
            await handle.readByte() != 0xff ||
            await handle.readByte() != 0xd8) {
          return false;
        }
        await handle.setPosition(length - 2);
        return await handle.readByte() == 0xff &&
            await handle.readByte() == 0xd9;
      } finally {
        await handle.close();
      }
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _prune() async {
    try {
      final covers = <({File file, DateTime accessed})>[];
      await for (final file in _directory.list(followLinks: false)) {
        if (file is! File ||
            p.extension(file.path) != '.jpg' ||
            !_safeKey.hasMatch(p.basenameWithoutExtension(file.path))) {
          continue;
        }
        final stat = await file.stat();
        if (stat.type == FileSystemEntityType.file) {
          covers.add((file: file, accessed: stat.modified));
        }
      }
      covers.sort((a, b) => b.accessed.compareTo(a.accessed));
      for (final cover in covers.skip(maxEntries)) {
        await _deleteIfPresent(cover.file);
      }
    } on FileSystemException {
      // The next successful write can retry eviction.
    }
  }

  Future<void> _deleteIfPresent(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      // Already moved/removed, or temporarily in use.
    }
  }

  /// Starts all first-page decodes together and freezes the ready subset at
  /// the deadline. Files finishing later are eligible on a future visit.
  Future<Map<String, File>> precacheTopEntries(
    BuildContext context,
    Iterable<RecentWatchEntry> entries, {
    Duration timeout = const Duration(milliseconds: 450),
  }) async {
    final keys = entries.take(homeEntryLimit)
        .map((entry) => entry.thumbnailKey)
        .whereType<String>()
        .toSet();
    if (keys.isEmpty || timeout <= Duration.zero) return const {};

    final ready = <String, File>{};
    await Future.wait<void>(keys.map((key) async {
      final file = _fileFor(key);
      if (file == null) return;
      try {
        if (!await _hasJpegMarkers(file) || !context.mounted) return;
        var failed = false;
        await precacheImage(
          FileImage(file),
          context,
          onError: (_, _) => failed = true,
        );
        if (failed) return;
        ready[key] = file;
        unawaited(_touch(file));
      } catch (_) {
        // Missing, unreadable or undecodable covers use the home placeholder.
      }
    })).timeout(timeout, onTimeout: () => <void>[]);
    return Map<String, File>.unmodifiable(ready);
  }

  Future<void> _touch(File file) async {
    try {
      await file.setLastModified(DateTime.now());
    } on FileSystemException {
      // The cover may have been evicted after decoding.
    }
  }
}
