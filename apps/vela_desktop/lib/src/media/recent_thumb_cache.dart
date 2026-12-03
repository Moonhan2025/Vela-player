import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import 'bangumi_search_client.dart';
import 'local_file_media_source_provider.dart';

/// Disk-backed home covers. Only prepared files are handed to the home view.
class RecentThumbCache {
  RecentThumbCache({
    VelaDataDir? dataDir,
    this.maxEntries = 60,
    this._coverClient,
    this._coverTimeout = const Duration(seconds: 5),
  })
    : assert(maxEntries > 0),
      _directory = Directory((dataDir ?? VelaDataDir.current()).child('thumbs'));

  static const int homeEntryLimit = 8;
  static final _safeKey = RegExp(r'^[0-9a-f]{16}$');
  static int _tempSequence = 0;

  final Directory _directory;
  final int maxEntries;
  final http.Client? _coverClient;
  final Duration _coverTimeout;
  final _writes = <String, Future<File?>>{};
  final _failedCoverUrls = <String>{};

  File? _fileFor(String key, {bool bangumi = false}) => _safeKey.hasMatch(key)
      ? File(p.join(_directory.path, '${bangumi ? 'bgm_' : ''}$key.jpg'))
      : null;

  /// Calls the background encoder with a temporary path on the same volume.
  Future<File?> store(
    String key,
    Future<bool> Function(String tempPath) encode,
  ) {
    final file = _fileFor(key);
    if (file == null) return Future<File?>.value();
    return _store(file, encode, _hasJpegMarkers);
  }

  Future<File?> ensureRemoteCover(String key, String coverUrl) async {
    final url = MediaDisplayInfo.normalizeCoverUrl(coverUrl);
    final file = _fileFor(key, bangumi: true);
    if (url == null || file == null) return null;
    final cover = await _store(file, (tempPath) async {
      if (_failedCoverUrls.contains(url)) return false;
      final clientFuture = _coverClient == null
          ? HttpBangumiSearchClient.createProxiedClient()
          : Future<http.Client>.value(_coverClient);
      var expired = false;
      try {
        final response = await clientFuture.then((client) async {
          if (expired) return null;
          return client.get(
            Uri.parse(url),
            headers: const {'User-Agent': HttpBangumiSearchClient.userAgent},
          );
        }).timeout(_coverTimeout);
        if (response == null ||
            response.statusCode != 200 ||
            response.bodyBytes.isEmpty) {
          return false;
        }
        await File(tempPath).writeAsBytes(response.bodyBytes, flush: true);
        return true;
      } finally {
        expired = true;
        if (_coverClient == null) {
          unawaited(clientFuture.then((client) => client.close()));
        }
      }
    }, _isDecodableImage, bangumi: true);
    if (cover == null) _failedCoverUrls.add(url);
    return cover;
  }

  Future<File?> _store(
    File file,
    Future<bool> Function(String tempPath) encode,
    Future<bool> Function(File file) validate, {
    bool bangumi = false,
  }) => _writes.putIfAbsent(file.path, () async {
    try {
      return await _write(file, encode, validate, bangumi: bangumi);
    } finally {
      _writes.remove(file.path);
    }
  });

  Future<File?> _write(
    File file,
    Future<bool> Function(String tempPath) encode,
    Future<bool> Function(File file) validate, {
    required bool bangumi,
  }) async {
    final temp = File('${file.path}.$pid.${_tempSequence++}.tmp');
    try {
      if (await validate(file)) return file;
      await _directory.create(recursive: true);
      if (!await encode(temp.path) || !await validate(temp)) return null;
      final cover = await temp.rename(file.path);
      await _prune(bangumi: bangumi);
      return cover;
    } catch (_) {
      return null;
    } finally {
      await _deleteIfPresent(temp);
    }
  }

  Future<bool> _isDecodableImage(File file) async {
    try {
      final codec = await ui.instantiateImageCodec(await file.readAsBytes());
      try {
        final frame = await codec.getNextFrame();
        frame.image.dispose();
        return true;
      } finally {
        codec.dispose();
      }
    } catch (_) {
      return false;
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

  Future<void> _prune({required bool bangumi}) async {
    try {
      final covers = <({File file, DateTime accessed})>[];
      await for (final file in _directory.list(followLinks: false)) {
        if (file is! File || p.extension(file.path) != '.jpg') continue;
        final name = p.basenameWithoutExtension(file.path);
        if (bangumi && !name.startsWith('bgm_')) continue;
        final key = bangumi ? name.substring(4) : name;
        if (!_safeKey.hasMatch(key)) continue;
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

  /// Starts first-page decodes together. The startup splash can take the
  /// ready subset at its deadline while the home view can wait in background.
  Future<Map<String, File>> precacheTopEntries(
    BuildContext context,
    Iterable<RecentWatchEntry> entries, {
    Duration? timeout = const Duration(milliseconds: 450),
  }) async {
    if (timeout != null && timeout <= Duration.zero) return const {};
    final files = <String, File>{};
    for (final entry in entries.take(homeEntryLimit)) {
      final screenshot = entry.thumbnailKey;
      final bangumiKey = entry.bangumiCoverKey;
      if (screenshot != null) {
        final file = _fileFor(screenshot);
        if (file != null) files[screenshot] = file;
      }
      if (bangumiKey != null) {
        files['bgm_$bangumiKey'] = _fileFor(bangumiKey, bangumi: true)!;
      }
    }
    if (files.isEmpty) return const {};

    final ready = <String, File>{};
    final decodes = Future.wait<void>(files.entries.map((entry) async {
      final file = entry.value;
      try {
        if (!await file.exists() || !context.mounted) return;
        var failed = false;
        await precacheImage(
          FileImage(file),
          context,
          onError: (_, _) => failed = true,
        );
        if (failed) return;
        await _touch(file);
        ready[entry.key] = file;
      } catch (_) {
        // Missing, unreadable or undecodable covers use the home placeholder.
      }
    }));
    if (timeout == null) {
      await decodes;
    } else {
      await decodes.timeout(timeout, onTimeout: () => <void>[]);
    }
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
